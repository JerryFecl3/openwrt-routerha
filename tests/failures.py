"""Fault injection and optional offline upgrade, confined to the QEMU pair."""
import argparse
from pathlib import Path
import shutil
import time
from integration import status, wait_for, stable
from qemu import pair


def packages(directory):
    files = list(directory.glob('*routerha-*.apk'))
    assert len(files) == 2
    return files


def inject(a, b):
    for node in (a, b):
        node.run('ubus -t 10 wait_for routerha')
        node.configure()
    a.run('uci set dhcp.lan.ignore=0; uci set dhcp.lan.dhcpv4=server; uci commit dhcp; '
          '/etc/init.d/routerha reload')
    wait_for(a, lambda s: s['state'] == 'blocked' and any('DHCPv4' in e for e in s['alerts']))
    a.run('test ! -e /etc/routerha/network-owner && ! uci -q get network.lan_share')
    a.run('uci set dhcp.lan.ignore=1; uci set dhcp.lan.dhcpv4=disabled; uci commit dhcp; '
          '/etc/init.d/routerha reload')
    b.run('/etc/init.d/routerha reload')
    stable(a, 'MASTER')
    stable(b, 'BACKUP')
    print('ok: DHCP conflict blocks startup without edits, recovers after correction')

    # Block only the heartbeat, never touch the host or QEMU control plane.
    for node in (a, b):
        node.run("nft add table inet split && nft 'add chain inet split ingress "
                 "{ type filter hook input priority -100; policy accept; }' && "
                 "nft add rule inet split ingress udp dport 29025 drop")
    stable(b, 'MASTER')
    assert status(a)['local']['role'] == 'MASTER'
    for node in (a, b):
        node.run('nft delete table inet split')
    stable(b, 'BACKUP')
    stable(a, 'MASTER')
    b.run('test ! -e /sys/class/net/ha-lan && ping -c 1 -W 3 192.0.2.1')
    print('ok: deliberate partition and convergence without preemption')

    a.run('uci set dhcp.lan.ignore=0; uci set dhcp.lan.dhcpv4=server; uci commit dhcp; '
          'ubus call routerha check')
    s = status(a)
    assert s['alerts'] and s['local']['role'] == 'MASTER' and s['gateway']['up'], s
    a.run('uci set dhcp.lan.ignore=1; uci set dhcp.lan.dhcpv4=disabled; uci commit dhcp; '
          'ubus call routerha check')
    stable(a, 'MASTER')
    print('ok: runtime warning preserves existing role and gateway')

    a.close()
    before = time.monotonic()
    stable(b, 'MASTER')
    print(f'ok: abrupt guest power loss, replacement gateway ready after {time.monotonic()-before:.1f}s')


def upgrade(a, b):
    for node in (a, b):
        node.run('ubus -t 10 wait_for routerha')
        node.configure()
        node.run("echo '# preserve hooks' >> /etc/routerha/custom.sh; /etc/init.d/routerha reload")
    stable(a, 'MASTER')
    stable(b, 'BACKUP')
    for node in (b, a):
        before = node.run('ls -i /etc/routerha/network-owner')
        old = node.run('apk --no-network list --installed routerha 2>/dev/null')
        node.run('apk --no-network --allow-untrusted add /root/update/*.apk', timeout=80)
        assert node.run('apk --no-network list --installed routerha 2>/dev/null') != old
        assert before and node.run('ls -i /etc/routerha/network-owner') == before
        node.run('ubus -t 15 wait_for routerha && test "$(uci get routerha.main.enabled)" = 1 && '
                 'grep -q "preserve hooks" /etc/routerha/custom.sh')
        updated = wait_for(node, lambda s: s['state'] == 'running' and len(s['peers']) == 1 and
                           s['startup_remaining_ms'] is None)
        assert updated['mode'] == 'normal' and 'gateway' in updated, updated
    print('ok: package upgrade preserved normal mode, owner record, settings and hook')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=Path, default=Path('dist'), nargs='?')
    parser.add_argument('--from-directory', type=Path)
    args = parser.parse_args()

    def prepare(root, _):
        if args.from_directory:
            (root / 'root/update').mkdir()
            for path in packages(args.directory):
                shutil.copy2(path, root / 'root/update' / path.name)

    with pair(apks=packages(args.from_directory or args.directory), prepare=prepare) as guests:
        if args.from_directory:
            upgrade(*guests)
        else:
            inject(*guests)
