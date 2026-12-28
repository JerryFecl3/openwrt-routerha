"""Two disposable OpenWrt guests. The serial console is the only control plane.

Set ROUTERHA_LAB to a directory with the OpenWrt x86/64 *-kernel.bin and a
matching root/ tree with the RouterHA dependencies and stock serial shell.
Requires Linux user+network namespaces, mke2fs and QEMU (installed or
unpacked with SeaBIOS and qemu-system-data below sys/). Run this file to
smoke-test the isolated link. Example for local APKs from the repository root:

    PYTHONPATH=tests python3 - <<'PY'
    import time
    from pathlib import Path
    from qemu import pair
    with pair(apks=list(Path('dist').glob('*.apk'))) as (a, b):
        for guest in (a, b):
            guest.configure()
            guest.run('/etc/init.d/routerha restart')
        time.sleep(15)
        print(a.json('ubus call routerha status'))
        print(b.run('ip route'))
    PY

Each virtual NIC is one end of a dedicated Unix socket pair. No bridge,
TAP, host port, NAT, default QEMU networking or shared folders are used.
The guest APK install accepts local unsigned test builds inside this fixture only.
"""
import contextlib
import json
import os
from pathlib import Path
import re
import select
import shlex
import shutil
import socket
import subprocess
import tempfile
import time
import uuid

LAB = Path(os.environ.get('ROUTERHA_LAB', '/tmp/routerha-lab')).resolve()
BASE = LAB / 'vm'
SYS = LAB / 'sys/usr'


def build_disk(work, number, apks, prepare):
    root = work / f'root{number}'
    shutil.copytree(LAB / 'root', root, symlinks=True)
    (root / 'etc/config/network').write_text(f"""config interface 'loopback'
    option device 'lo'
    option proto 'static'
    option ipaddr '127.0.0.1/8'

config interface 'lan'
    option device 'eth0'
    option proto 'static'
    option ipaddr '192.0.2.{number}/24'
    option metric '100'
""")
    # Run after the upstream odhcpd defaults, before netifd/dnsmasq.
    (root / 'etc/uci-defaults/99-routerha-test').write_text(f"""uci batch <<'END'
set dhcp.lan.ignore='1'
set dhcp.lan.dhcpv4='disabled'
set dhcp.lan.dhcpv6='disabled'
set dhcp.lan.ra='disabled'
set dhcp.lan.ndp='disabled'
set system.@system[0].hostname='router-{number}'
END
""")
    (root / 'etc/rc.local').write_text('echo RHA_BOOTED >/dev/ttyS0\n')
    (root / 'root').mkdir(exist_ok=True)
    for path in apks:
        shutil.copy2(path, root / 'root' / path.name)
    if prepare:
        prepare(root, number)
    disk = work / f'node{number}.img'
    with disk.open('wb') as file:
        file.truncate(96 * 1024 * 1024)
    # The mapped user is uid 0 inside the disposable image.
    subprocess.run(['unshare', '-Urn', shutil.which('mkfs.ext4') or '/usr/sbin/mkfs.ext4',
                    '-qF', '-d', root, disk], check=True)
    return disk


class Guest:
    def __init__(self, work, number, disk, nic):
        self.number = number
        self.ip = f'192.0.2.{number}'
        self.buffer = b''
        self.log = work / f'console-{number}.log'
        binary = SYS / 'bin/qemu-system-x86_64'
        argv = ['unshare', '-Urn', 'env']
        if binary.exists():
            argv.extend([f'LD_LIBRARY_PATH={SYS}/lib/x86_64-linux-gnu', binary])
            for directory in (SYS / 'share/seabios', SYS / 'share/qemu', BASE / 'qemu-data/usr/share/qemu'):
                if directory.is_dir():
                    argv.extend(['-L', directory])
        else:
            argv.append('qemu-system-x86_64')
        argv.extend([
            '-nodefaults', '-machine', 'pc,accel=tcg', '-cpu', 'max', '-m', '192M',
            '-nographic', '-monitor', 'none', '-serial', 'stdio', '-no-reboot',
            '-kernel', next(LAB.glob('openwrt-*-x86-64-generic-kernel.bin')),
            '-append', 'root=/dev/vda rootfstype=ext4 rw console=ttyS0,115200n8 loglevel=3',
            '-drive', f'file={disk},if=virtio,format=raw',
            '-netdev', f'socket,id=lab,fd={nic.fileno()}',
            '-device', f'virtio-net-pci,netdev=lab,mac=02:00:00:00:02:{number:02x},romfile='
        ])
        self.proc = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.STDOUT, pass_fds=(nic.fileno(),))

    def close(self):
        if self.proc.poll() is None:
            self.proc.kill()
        self.proc.wait()
        self.proc.stdin.close()
        self.proc.stdout.close()

    def _read(self, pattern, timeout):
        deadline = time.monotonic() + timeout
        while True:
            match = re.search(pattern, self.buffer, re.S)
            if match:
                self.buffer = self.buffer[match.end():]
                return match
            wait = max(deadline - time.monotonic(), 0)
            if not wait or not select.select([self.proc.stdout], [], [], wait)[0]:
                raise TimeoutError(f'node {self.number}: {self.buffer[-1500:]!r}')
            data = os.read(self.proc.stdout.fileno(), 16384)
            if not data:
                raise RuntimeError(f'node {self.number} exited: {self.buffer[-1500:]!r}')
            with self.log.open('ab') as log:
                log.write(data)
            self.buffer += data.replace(b'\r', b'')

    def _write(self, line):
        self.proc.stdin.write(line.encode() + b'\n')
        self.proc.stdin.flush()

    def ready(self):
        self._read(b'RHA_BOOTED', 80)
        self._write('')
        self._read(b'root@[^\n]+# ', 15)
        self.run("test -e /sys/class/net/eth0 && test \"$(uci get dhcp.lan.ignore)\" = 1")

    def run(self, command, timeout=20, check=True):
        """Run one shell snippet over ttyS0. Raise on nonzero exit unless check=False."""
        tag = uuid.uuid4().hex[:10]
        self._write(f"printf '\\n{tag}:%s\\n' start; ( {command}\n); printf '\\n{tag}:%d\\n' $?")
        marker = tag.encode() + b':'
        result = self._read(marker + rb'start\n(.*?)\n' + marker + rb'(\d+)\n', timeout)
        output = result[1].decode(errors='replace').strip()
        if check and int(result[2]):
            raise RuntimeError(f'node {self.number}: {command} exited {result[2]!r}: {output}')
        return output

    def json(self, command, **kwargs):
        return json.loads(self.run(command, **kwargs))

    def configure(self):
        """Write lab-only UCI defaults. Callers start or reload the daemon explicitly."""
        settings = {
            'main.enabled': 1,
            'main.gateway': 1,
            'main.cluster_id': 'a82f6c39d1074eb2',
            'main.priority': 109 - self.number,
            'gateway.ipaddr': '192.0.2.1/24',
            'gateway.macaddr': '02:00:00:00:01:01',
        }
        commands = [f'uci set routerha.{key}={value}' for key, value in settings.items()]
        self.run(' && '.join([*commands, 'uci commit routerha']))
        # The APK was installed after netifd started. Only restart the guest network.
        if 'rhabackup' in self.json('ubus call network get_proto_handlers'):
            return
        errors = self.json('ubus call routerha check')['errors']
        assert any('rhabackup' in e for e in errors), errors
        self.run('test ! -e /etc/routerha/network-owner && /etc/init.d/network restart && '
                 'ubus -t 10 wait_for network.interface.lan && sleep 1', timeout=25)


@contextlib.contextmanager
def pair(apks=(), prepare=None):
    """prepare(root: Path, number: int) edits only each guest's private template."""
    BASE.mkdir(exist_ok=True)
    paths = [Path(p) for p in apks]
    with tempfile.TemporaryDirectory(dir=BASE) as tmp, contextlib.ExitStack() as stack:
        work = Path(tmp)
        links = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        for link in links:
            stack.callback(link.close)
        guests = []
        for n, nic in enumerate(links, 9):
            disk = build_disk(work, n, paths, prepare)
            guest = Guest(work, n, disk, nic)
            stack.callback(guest.close)
            guests.append(guest)
            nic.close()
        for guest in guests:
            guest.ready()
            if paths:
                args = shlex.join(['/root/' + p.name for p in paths])
                guest.run('apk --no-network --allow-untrusted add ' + args, timeout=60)
        yield tuple(guests)


if __name__ == '__main__':
    with pair() as (a, b):
        for guest, peer in ((a, b), (b, a)):
            print(guest.run('ip -4 addr show dev eth0'))
            print(guest.run(f'ping -c 1 -W 3 {peer.ip}'))
