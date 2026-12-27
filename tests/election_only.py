"""Exercise election-only APKs in two disposable, serial-only QEMU guests."""
import argparse
from pathlib import Path

from integration import status, wait_for
from qemu import pair


def setup(node):
    node.run('ubus -t 10 wait_for routerha')
    initial = status(node)
    assert initial['state'] == 'disabled' and initial['mode'] == 'normal', initial
    # The HTTP ubus bridge adds an optional session argument to both calls.
    session = """ '{"ubus_rpc_session":"00000000000000000000000000000000"}'"""
    assert node.json('ubus call routerha status' + session) == initial
    assert node.json('ubus call routerha check' + session) == node.json('ubus call routerha check')
    # No shared gateway, and deliberately incompatible settings for normal mode.
    node.run('set -e; uci set dhcp.lan.ignore=0; uci set dhcp.lan.dhcpv4=server; '
             'uci commit dhcp; uci set network.probe=interface; uci set network.probe.proto=none; '
             'uci set network.probe.disabled=1; uci commit network')
    node.run(f"""set -e
echo 'echo "hook $1" >> /tmp/unexpected' > /etc/routerha/custom.sh
printf '%s\\n' '#!/bin/sh' 'echo "service $1" >> /tmp/unexpected' > /etc/init.d/rha_probe
chmod +x /etc/init.d/rha_probe
uci add_list routerha.managed.network=probe
uci add routerha service >/dev/null
uci set routerha.@service[-1].name=rha_probe
uci set routerha.@service[-1].master=enable_start
uci set routerha.@service[-1].backup=disable_stop
uci set routerha.main.mode=election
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


def simulated(node, master, peers=1):
    role = 'MASTER' if node is master else 'BACKUP'
    data = wait_for(node, lambda s: s.get('master_ip') == master.ip and
                    len(s['peers']) == peers and
                    s.get('local', {}).get('role') == role and
                    s['execution']['last_result'] == role + ' SIMULATED' and
                    not s['execution']['current'] and not s['execution']['pending'])
    assert data['mode'] == 'election' and data['state'] == 'running', data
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
        simulated(node, a)
        check(node, before[node])
    print('ok: simulated election despite LAN DHCP, absent gateway and configured actions')

    a.run('/etc/init.d/routerha stop', timeout=45)
    assert snapshot(a) == before[a]
    simulated(b, b, peers=0)
    check(b, before[b])
    a.run('/etc/init.d/routerha start && ubus -t 10 wait_for routerha')
    wait_for(a, lambda s: s.get('master_ip') == b.ip and not s.get('startup_remaining_ms'))
    simulated(a, b)
    print('ok: STOP, simulated takeover and non-preemptive rejoin')

    a.run('uci set routerha.main.preempt=1; uci set routerha.main.preempt_delay=3; '
          'uci commit routerha; /etc/init.d/routerha reload')
    wait_for(a, lambda s: s.get('preempt_remaining_ms') is not None)
    result = simulated(a, a)
    assert 0 < result['execution']['protection_remaining_ms'] <= 3000, result
    simulated(b, a)
    # Recheck after the simulation cooldown so a queued repair cannot escape detection.
    for node in (a, b):
        wait_for(node, lambda s: not s['execution']['protection_remaining_ms'])
        check(node, before[node])
        simulated(node, a)
    for node in (b, a):
        node.run('/etc/init.d/routerha stop', timeout=45)
        assert snapshot(node) == before[node]
    print('ok: preemption, cooldown, checks and final STOP left guest business state untouched')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=Path, default=Path('dist'), nargs='?')
    packages = list(parser.parse_args().directory.glob('*routerha-*.apk'))
    assert len(packages) == 2, 'Supply a directory containing one core APK and one LuCI APK'
    with pair(apks=packages) as guests:
        test_pair(*guests)
