"""Exercise the cluster alone and independent action modules in two disposable, serial-only QEMU guests."""
import argparse
from pathlib import Path

from integration import status, wait_for
from qemu import pair


def setup(node):
    node.run('ubus -t 10 wait_for routerha')
    initial = status(node)
    assert initial['state'] == 'disabled' and 'mode' not in initial and not any(initial['modules'].values()), initial
    assert not node.json('ubus call routerha check')['errors']
    node.run('test -f /etc/routerha/master.sh && test -f /etc/routerha/backup.sh')
    # The HTTP ubus bridge adds an optional session argument to both calls.
    session = """ '{"ubus_rpc_session":"00000000000000000000000000000000"}'"""
    assert node.json('ubus call routerha status' + session) == initial
    assert node.json('ubus call routerha check' + session) == node.json('ubus call routerha check')
    # No shared gateway, and deliberately incompatible gateway settings.
    node.run('set -e; uci set dhcp.lan.ignore=0; uci set dhcp.lan.dhcpv4=server; '
             'uci commit dhcp; uci set network.probe=interface; uci set network.probe.proto=none; '
             'uci set network.probe.disabled=1; uci commit network')
    node.run(f"""set -e
echo 'echo master >> /tmp/unexpected' > /etc/routerha/master.sh
echo 'echo backup >> /tmp/unexpected' > /etc/routerha/backup.sh
printf '%s\\n' '#!/bin/sh' 'echo "service $1" >> /tmp/unexpected' > /etc/init.d/rha_probe
chmod +x /etc/init.d/rha_probe
uci add_list routerha.managed.network=probe
uci add routerha service >/dev/null
uci set routerha.@service[-1].name=rha_probe
uci set routerha.@service[-1].master=start
uci set routerha.@service[-1].backup=stop
uci set routerha.main.interface=lan
uci set routerha.main.cluster_id=a82f6c39d1074eb2
uci set routerha.main.priority={109 - node.number}
uci commit routerha
! uci -q get routerha.gateway.ipaddr && ! uci -q get routerha.gateway.macaddr""")


def snapshot(node):
    # Compare persistent config and kernel state separately from the daemon's own report.
    return node.run("""set -e
test ! -e /tmp/unexpected
test ! -e /etc/routerha/network-owner
test ! -e /var/run/routerha/network.json
test ! -e /sys/class/net/ha-lan
sha256sum /etc/config/network /etc/config/dhcp /etc/config/firewall
ip -o link show
ip -o addr show
ip -4 rule show
ip -4 route show table all
ip -6 rule show
ip -6 route show table all""")


def elected(node, master, peers=1):
    role = 'MASTER' if node is master else 'BACKUP'
    data = wait_for(node, lambda s: s.get('master_ip') == master.ip and
                    len(s['peers']) == peers and
                    s.get('local', {}).get('role') == role)
    assert not any(data['modules'].values()) and data['state'] == 'running', data
    assert not data.get('execution') and 'mode' not in data
    assert 'gateway' not in data and data['resources'] == [], data
    return data


def check(node, original):
    assert not node.json('ubus call routerha check')['errors']
    assert node.json('ubus call routerha check')['protection']['lan']['lan'] == 'management'
    assert snapshot(node) == original, node.ip


def test_pair(a, b):
    for node in (a, b):
        setup(node)
    before = {node: snapshot(node) for node in (a, b)}
    for node in (a, b):
        node.run('uci set routerha.main.enabled=1 && uci commit routerha && /etc/init.d/routerha reload')
    for node in (a, b):
        elected(node, a)
        check(node, before[node])
    print('ok: election despite LAN DHCP, absent gateway and configured actions')

    a.run('/etc/init.d/routerha stop', timeout=45)
    assert snapshot(a) == before[a]
    elected(b, b, peers=0)
    check(b, before[b])
    a.run('/etc/init.d/routerha start && ubus -t 10 wait_for routerha')
    wait_for(a, lambda s: s.get('master_ip') == b.ip and not s.get('startup_remaining_ms'))
    elected(a, b)
    print('ok: STOP, takeover and non-preemptive rejoin')

    a.run('uci set routerha.main.preempt=1; uci set routerha.main.preempt_delay=3; '
          'uci commit routerha; /etc/init.d/routerha reload')
    wait_for(a, lambda s: s.get('preempt_remaining_ms') is not None)
    elected(a, a)
    elected(b, a)
    for node in (a, b):
        check(node, before[node])
        elected(node, a)
    for node in (b, a):
        node.run('/etc/init.d/routerha stop', timeout=45)
        assert snapshot(node) == before[node]
    print('ok: preemption, checks and final STOP left guest business state untouched')

    # Execute each module alone on one isolated node. The base LAN still has DHCP enabled.
    for key in ('scripts', 'services', 'interfaces'):
        if key == 'interfaces':
            a.run('set -e; ip link add link eth0 name test0 type macvlan mode bridge; '
                  'uci set network.probe.auto=0; uci set network.probe.device=test0; '
                  'uci set network.probe.proto=static; uci set network.probe.ipaddr=198.51.100.9/24; '
                  'uci commit network; ubus call network reload')
        a.run(f'uci set routerha.main.{key}=1; uci commit routerha; /etc/init.d/routerha start; '
              'ubus -t 10 wait_for routerha')
        s = wait_for(a, lambda s: (s.get('execution') or {}).get('last_result') == 'MASTER OK')
        assert not s['alerts'] and 'gateway' not in s and sum(s['modules'].values()) == 1, s
        if key == 'interfaces':
            a.run('test ! -f /tmp/unexpected && ! uci -q get network.probe.disabled && '
                  'ip -4 addr show dev test0 | grep -q 198.51.100.9')
        a.run('/etc/init.d/routerha stop', timeout=45)
        if key == 'interfaces':
            a.run('test ! -f /tmp/unexpected && test "$(uci get network.probe.disabled)" = 1 && '
                  'test "$(uci get network.probe.auto)" = 0 && ! ip -4 addr show dev test0 | grep -q 198.51.100.9')
        else:
            lines = a.run('cat /tmp/unexpected').splitlines()
            assert lines == (['backup', 'master', 'backup'] if key == 'scripts' else
                             ['service stop', 'service start', 'service stop']), lines
            a.run('rm /tmp/unexpected')
        a.run(f'uci set routerha.main.{key}=0; uci commit routerha; test ! -f /etc/routerha/network-owner')
        print(f'ok: {key} as the only action module')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=Path, default=Path('dist'), nargs='?')
    packages = list(parser.parse_args().directory.glob('*routerha-*.apk'))
    assert len(packages) == 2, 'Supply a directory containing one core APK and one LuCI APK'
    with pair(apks=packages) as guests:
        test_pair(*guests)
