"""Run the actual APK pair on two disposable, disconnected OpenWrt VMs."""
import argparse
import time
from pathlib import Path
from qemu import pair


def status(node):
    return node.json('ubus call routerha status')


def wait_for(node, predicate, seconds=30):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        value = status(node)
        if predicate(value):
            return value
        time.sleep(.5)
    raise AssertionError((node.ip, value))


def stable(node, role):
    data = wait_for(node, lambda s: s.get('local', {}).get('role') == role and
                    s['execution']['last_result'] == role + ' OK' and
                    not s['execution']['current'] and not s['execution']['pending'] and
                    s['gateway']['up'] == (role == 'MASTER'))
    assert not data['alerts'], data
    return data


def check_ra(master, client):
    # Observe packets on the peer, independently of the router's UCI and ubus state.
    link = master.run("ip -6 -o addr show dev ha-lan scope link | awk '{print $4}'").split('/')[0]
    assert link.startswith('fe80:'), link
    client.run("nft add table inet observe && nft 'add chain inet observe rx "
               "{ type filter hook input priority -100; policy accept; }' && "
               f"nft add rule inet observe rx ip6 saddr {link} icmpv6 type nd-router-advert counter")
    try:
        client.run("for n in $(seq 12); do nft list chain inet observe rx | "
                   "grep -qE 'counter packets [1-9]' && exit 0; sleep 1; done; exit 1")
    finally:
        client.run("nft delete table inet observe")
    return link


def check_modes(a, b):
    # Change the real MASTER into an even higher-ranked simulated voter.
    # The remaining normal peer must take over, despite the identical cluster ID.
    a.run('uci set routerha.main.mode=election && uci commit routerha && /etc/init.d/routerha reload')
    sim = wait_for(a, lambda s: s['state'] == 'running' and s['mode'] == 'election' and
                   s['execution']['last_result'] == 'MASTER SIMULATED')
    assert not sim['peers'] and 'gateway' not in sim
    assert not stable(b, 'MASTER')['peers']
    a.run('test ! -e /sys/class/net/ha-lan && ping -W 3 -c 1 192.0.2.1')
    actions = a.run('cat /tmp/transitions')
    assert actions.endswith('BACKUP'), actions
    print('ok: previous real master demoted, same cluster ID isolated across modes')

    # A simulation cannot bypass the full normal-mode startup checks.
    a.run('uci set routerha.main.mode=normal && uci delete routerha.gateway.macaddr && '
          'uci commit routerha && /etc/init.d/routerha reload')
    wait_for(a, lambda s: s['state'] == 'blocked' and s['mode'] == 'normal' and s['alerts'])
    assert a.run('cat /tmp/transitions') == actions
    a.run('uci set routerha.gateway.macaddr=02:00:00:00:01:01 && uci set routerha.main.preempt=0 && '
          'uci commit routerha && /etc/init.d/routerha reload')
    wait_for(a, lambda s: s.get('master_ip') == b.ip and s.get('startup_remaining_ms') is None)
    assert stable(a, 'BACKUP')['mode'] == 'normal'
    assert a.run('cat /tmp/transitions') == actions + '\nBACKUP'
    print('ok: full preflight and fresh BACKUP required on return to normal mode')


def test_pair(a, b):
    for node in (a, b):
        node.run('ubus -t 10 wait_for routerha')
        assert status(node)['state'] == 'disabled'
        node.run('test ! -e /etc/routerha/network-owner && ! uci -q get network.lan_share')
        node.configure()
        node.run('uci set routerha.ipv4.enabled=1; uci set routerha.gateway.ipv6=1; '
                 'uci set routerha.ipv6.ra_mininterval=3; uci set routerha.ipv6.ra_maxinterval=5; '
                 'uci set routerha.gateway.ip6addr=fd42:100::1/64; uci commit routerha')
        node.run('echo \'echo "$1" >> /tmp/transitions\' > /etc/routerha/custom.sh')
        assert not node.json('ubus call routerha check')['errors']
    print('ok: opt-in installation, privileged preflight')
    for node in (a, b):
        node.run('/etc/init.d/routerha reload')
    stable(a, 'MASTER')
    stable(b, 'BACKUP')
    for node in (a, b):
        assert status(node)['master_ip'] == a.ip
        assert len(status(node)['peers']) == 1
    b.run('ping -c 1 -W 3 192.0.2.1 && ping -c 1 -W 3 192.0.2.9')
    a.run('ip -6 addr show dev ha-lan | grep -F fd42:100::1/64')
    b.run('ip -4 route show default | grep -F 192.0.2.1')
    try:
        b.run('udhcpc -f -n -q -t 4 -T 2 -i eth0 -s /bin/true')
    except RuntimeError:
        print(a.run("logread | grep -E 'dnsmasq|routerha' | tail -40; uci show dhcp.lan_share; "
                    "grep -E 'dhcp-range|no-dhcp-interface' /var/etc/dnsmasq.conf.*", check=False))
        raise
    b.run('ip -6 addr add fd42:100::2/64 dev eth0 nodad && ping6 -c 1 -W 3 fd42:100::1')
    b.run('ip -6 addr del fd42:100::2/64 dev eth0')
    link = check_ra(a, b)
    print('ok: election, gateway, management return, DHCP lease, ULA and standby default route')
    a.run('uci set network.ha_lan.mode=vepa; uci commit network; ubus call routerha check')
    wait_for(a, lambda s: not s['execution']['current'] and not s['execution']['protection_remaining_ms'])
    time.sleep(2)
    a.run('test "$(uci get network.ha_lan.mode)" = bridge')
    assert a.run('cat /tmp/transitions').splitlines() == ['BACKUP', 'MASTER']
    print('ok: repair without repeating hook')
    a.run('/etc/init.d/routerha stop', timeout=60)
    stable(b, 'MASTER')
    a.run('test ! -d /sys/class/net/ha-lan && ping -W 3 -c 1 192.0.2.1')
    assert check_ra(b, a) == link
    print('ok: IPv6 router advertisements from the same link-local address before and after takeover')
    a.run('/etc/init.d/routerha start && ubus -t 10 wait_for routerha')
    wait_for(a, lambda s: s.get('master_ip') == b.ip and s.get('startup_remaining_ms') is None)
    stable(a, 'BACKUP')
    print('ok: STOP, takeover, non-preemptive rejoin')
    a.run('uci set routerha.main.preempt=1; uci set routerha.main.preempt_delay=3; '
          'uci commit routerha; /etc/init.d/routerha reload')
    wait_for(a, lambda s: s.get('preempt_remaining_ms') is not None)
    stable(a, 'MASTER')
    stable(b, 'BACKUP')
    print('ok: delayed preemption')
    check_modes(a, b)
    for node in (a, b):
        node.run('apk --no-network del luci-app-routerha', timeout=60)
        assert status(node)['state'] == 'running'
        node.run('apk --no-network del routerha', timeout=60)
        node.run('test ! -e /etc/routerha/network-owner && test ! -d /sys/class/net/ha-lan && '
                 '! uci -q get network.lan_share && ! uci -q get dhcp.lan_share && '
                 '! uci show firewall | grep lan_share && ! ip -4 rule | grep 29025 && '
                 'test "$(uci get network.lan.device)" = eth0')
    print('ok: separate LuCI and core uninstall')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=Path, default=Path('dist'), nargs='?')
    args = parser.parse_args()
    packages = list(args.directory.glob('*routerha-*.apk'))
    assert len(packages) == 2, 'Supply a directory containing one core APK and one LuCI APK'
    with pair(apks=packages) as guests:
        try:
            test_pair(*guests)
        except Exception:
            for node in guests:
                print(node.run('ubus call routerha status; logread -e routerha | tail -18; '
                               'ip -4 a; cat /tmp/transitions', check=False))
            raise
