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


def check_backup(master, backup):
    master.run('! ubus list | grep -qx network.interface.ha_backup && '
               '! grep -qs "^nameserver 192.0.2.1$" /tmp/resolv.conf.d/resolv.conf.auto && '
               '! ip -4 route show default | grep 192.0.2.1')
    info = backup.json('ubus call network.interface.ha_backup status')
    assert info['dynamic'] and info['up'] and info['proto'] == 'rhabackup'
    assert info['dns-server'] == ['192.0.2.1'] and not info['ipv4-address'] and not info['ipv6-address']
    backup.run('! uci -q get network.ha_backup && ip -4 route show default | grep -F 192.0.2.1 && '
               'grep -q "^nameserver 192.0.2.1$" /tmp/resolv.conf.d/resolv.conf.auto')


def check_dhcp(a, b):
    try:
        b.run('udhcpc -f -n -q -t 4 -T 2 -i eth0 -s /bin/true')
    except RuntimeError:
        print(a.run("logread | grep -E 'dnsmasq|routerha' | tail -40; uci show dhcp.lan_share; "
                    "grep -E 'dhcp-range|no-dhcp-interface' /var/etc/dnsmasq.conf.*", check=False))
        raise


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


def check_modules(a, b):
    # A live gateway must be retired before this node returns without actions.
    a.run('uci set routerha.main.gateway=0; uci set routerha.main.scripts=0; '
          'uci set routerha.main.preempt=0; uci set routerha.main.priority=90; '
          'uci commit routerha; /etc/init.d/routerha reload')
    idle = wait_for(a, lambda s: s['state'] == 'running' and not any(s['modules'].values()) and
                    s.get('master_ip') == b.ip and len(s['peers']) == 1)
    assert not idle.get('execution') and 'gateway' not in idle
    assert len(stable(b, 'MASTER')['peers']) == 1
    a.run('test ! -e /sys/class/net/ha-lan && ! uci -q get network.lan_share && '
          'test ! -f /etc/routerha/network-owner && ! ip -4 rule | grep 29025 && '
          '! ip -4 route show default | grep 192.0.2.1 && ping -W 3 -c 1 192.0.2.1')
    actions = a.run('cat /tmp/transitions')
    assert actions.endswith('BACKUP'), actions
    print('ok: old actions drained and gateway, membership and standby routes retired')

    # An actionless node can win a real election and displace a gateway.
    a.run('uci set routerha.main.priority=110; uci set routerha.main.preempt=1; '
          'uci commit routerha; /etc/init.d/routerha reload')
    wait_for(a, lambda s: s.get('master_ip') == a.ip)
    assert stable(b, 'BACKUP')['master_ip'] == a.ip
    a.run('test ! -e /sys/class/net/ha-lan')
    assert a.run('cat /tmp/transitions') == actions
    print('ok: same cluster, different modules, one master even without any active business')

    a.run('uci set routerha.main.gateway=1; uci set routerha.main.scripts=1; '
          'uci delete routerha.gateway.macaddr; uci commit routerha; /etc/init.d/routerha reload')
    wait_for(a, lambda s: s['alerts'] and any('MAC' in msg for msg in s['alerts']))
    assert a.run('cat /tmp/transitions') == actions
    a.run('uci set routerha.gateway.macaddr=02:00:00:00:01:01; uci set routerha.main.preempt=0; '
          'uci set routerha.main.priority=90; uci commit routerha; /etc/init.d/routerha reload')
    wait_for(a, lambda s: s['modules']['gateway'] and s.get('master_ip') == b.ip)
    stable(a, 'BACKUP')
    assert a.run('cat /tmp/transitions') == actions + '\nBACKUP'
    print('ok: preflight and fresh BACKUP required on gateway re-enable')


def test_pair(a, b):
    for node in (a, b):
        node.run('ubus -t 10 wait_for routerha')
        assert status(node)['state'] == 'disabled'
        node.run('test ! -e /etc/routerha/network-owner && ! uci -q get network.lan_share')
        node.configure()
        node.run('uci set routerha.main.scripts=1; uci set routerha.ipv4.enabled=1; uci set routerha.gateway.ipv6=1; '
                 'uci set routerha.ipv6.ra_mininterval=3; uci set routerha.ipv6.ra_maxinterval=5; '
                 'uci set routerha.gateway.ip6addr=fd42:100::1/64; uci commit routerha')
        for role in ('master', 'backup'):
            node.run(f"echo 'echo {role.upper()} >> /tmp/transitions' > /etc/routerha/{role}.sh")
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
    check_backup(a, b)
    a.run("uci add_list dhcp.@dnsmasq[0].address='/rha-lab.example/93.184.216.34' && "
          "uci commit dhcp && /etc/init.d/dnsmasq restart")
    b.run('for i in $(seq 8); do nslookup -type=A q$i.rha-lab.example 127.0.0.1 | '
          'grep -q 93.184.216.34 && exit 0; sleep 1; done; exit 1')
    print('ok: upstream DNS via dynamic ha_backup')
    check_dhcp(a, b)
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
    check_backup(b, a)
    check_dhcp(b, a)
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
    check_modules(a, b)
    for node in (a, b):
        node.run('apk --no-network del luci-app-routerha', timeout=60)
        assert status(node)['state'] == 'running'
        node.run('apk --no-network del routerha', timeout=60)
        node.run('test ! -e /etc/routerha/network-owner && test ! -d /sys/class/net/ha-lan && '
                 '! ubus list | grep -qx network.interface.ha_backup && '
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
