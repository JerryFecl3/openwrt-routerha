#!/bin/bash
# Run from the repository root. Supply a trusted disposable OpenWrt x86-64
# rootfs with RouterHA dependencies installed. Never run against a live host.
set -euo pipefail
src=${1:?Pass the extracted OpenWrt rootfs directory}
test -x "$src/sbin/netifd" && test -x "$src/usr/bin/ucode" || exit 2
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp -a "$src" "$work/root"
r=$work/root
mkdir -p "$r/usr/share/routerha" "$r/tmp/run/routerha" "$r/etc/routerha" "$r"/{proc,sys,dev}
cp package/routerha/files/usr/share/routerha/*.uc "$r/usr/share/routerha/"
cp package/routerha/files/etc/config/routerha "$r/etc/config/"
cp package/routerha/files/lib/netifd/proto/rhabackup.sh "$r/lib/netifd/proto/"
mkdir -p "$r/tmp/resolv.conf.d"
# This test runs ubusd and netifd without procd, hotplug, dnsmasq or odhcpd.
rm -f "$r/etc/init.d/odhcpd" "$r/etc/init.d/dnsmasq"
cat > "$r/etc/config/network" <<'CFG'
config interface 'loopback'
	option proto 'static'
	option device 'lo'
	option ipaddr '127.0.0.1/8'
config device
	option type 'bridge'
	option name 'br0'
	list ports 'simlan'
config bridge-vlan
	option device 'br0'
	option vlan '1'
	list ports 'simlan:u*'
config interface 'lan'
	option proto 'static'
	option device 'br0.1'
	option ipaddr '192.0.2.241/24'
	option metric '100'
config interface 'wan'
	option proto 'static'
	option device 'simwan'
	option ipaddr '198.51.100.241/24'
	option auto '0'
CFG
cat > "$r/etc/config/firewall" <<'CFG'
config zone 'trusted'
	option name 'lan'
	list network 'lan'
CFG
cat > "$r/etc/config/dhcp" <<'CFG'
config dhcp 'lan'
	option interface 'lan'
	option ignore '1'
CFG
cat > "$r/tmp/check-network.uc" <<'UC'
import { inspect, apply } from '/usr/share/routerha/network.uc';
let cfg = {
	interface: 'lan', device: 'br0.1', ip: '192.0.2.241', prefix: 24,
	subnet: '192.0.2.0/24', zone: 'trusted', networks: [ 'wan' ],
	gateway: { ipaddr: '192.0.2.1/24', macaddr: '02:00:00:01:02:03', metric: '10' },
	dhcp: { dhcpv4: 'disabled', ra: 'disabled', dhcpv6: 'disabled', ignore: '1' }
};
if (ARGV[2] == 'interfaces')
	delete cfg.gateway;
let errors = inspect(cfg);
if (ARGV[2] == 'pending-dhcp' || ARGV[2] == 'pending-dhcp-setup')
	cfg.dhcp = { dhcpv4: 'server', ra: 'disabled', dhcpv6: 'disabled' };
if (ARGV[2] == 'blocked' || ARGV[2] == 'pending-dhcp') {
	assert(length(errors));
	let result = apply(cfg, ARGV[0], ARGV[1]);
	printf('%s %s with configuration warning: %J %J\n', ARGV[0], ARGV[1], errors, result);
	exit(0);
}
if (ARGV[2] == 'ipv6' || ARGV[2] == 'missing6') {
	cfg.gateway.ip6addr = 'fd42::1/64';
	cfg.dhcp = { dhcpv4: 'server', ra: 'server' };
}
if (!length(errors))
	errors = apply(ARGV[1] == 'cleanup' ? {} : cfg, ARGV[0], ARGV[1]);
printf('%s %s %J\n', ARGV[0], ARGV[1], errors);
if (ARGV[2] == 'missing6')
	assert(length(errors) == 1 && index(errors[0], 'ULA') >= 0);
else if (ARGV[2] == 'journal')
	assert(length(errors) == 1 && index(errors[0], 'network.json') >= 0);
else if (ARGV[2] == 'write-error')
	assert(length(errors) && index(join(' ', errors), 'network.json') >= 0);
else if (ARGV[2] == 'reserved')
	assert(length(errors) == 1 && index(errors[0], 'ha_backup') >= 0);
else if (ARGV[2] == 'conflict')
	assert(length(errors) == 1 && index(errors[0], 'FDB') >= 0);
else
	assert(!length(errors));
UC

unshare --user --map-root-user --mount --pid --fork --net bash -es -- "$r" <<'NS'
set -uo pipefail
r="$1"
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
test "$(ip -o link show | wc -l)" -eq 1
mount -t proc proc "$r/proc"
mount -t sysfs sysfs "$r/sys"
for d in null random zero urandom; do
	touch "$r/dev/$d"
	mount --bind "/dev/$d" "$r/dev/$d"
done
ip link set lo up
ip link add simwan type dummy
ip link add simlan type veth peer name upstream

ow() { chroot "$r" "$@"; }
check() { ow /usr/bin/ucode /tmp/check-network.uc "$@"; }
shared() { ip -4 -o addr show dev ha-lan | grep >/dev/null '192.0.2.1/24'; }
local_fdb() { ow bridge fdb show | grep >/dev/null '02:00:00:01:02:03 dev br0 vlan 1 master br0 permanent'; }
backup() { ip -4 route show default | grep >/dev/null 'via 192.0.2.1 dev br0.1'; }
dns() { grep -qs '^nameserver 192.0.2.1$' "$r/tmp/resolv.conf.d/resolv.conf.auto"; }
absent() {
	if backup || dns || ow ubus list | grep -qx network.interface.ha_backup; then exit 1; fi
}
wan() { ip -4 -o addr show dev simwan | grep >/dev/null '198.51.100.241/24'; }
chroot "$r" /sbin/ubusd &
sleep .2
chroot "$r" /sbin/netifd -S -h /bin/true &
netifd_pid=$!
sleep .6
ip -4 rule add pref 29025 from 203.0.113.1/32 table 29025

# An interface-only deployment has no gateway requirements or ownership.
mv "$r/etc/config/dhcp" "$r/tmp/dhcp"
mv "$r/etc/config/firewall" "$r/tmp/firewall"
check BACKUP switch interfaces
test "$(ow uci get network.wan.disabled)" = 1
check MASTER switch interfaces
wan
check BACKUP switch interfaces
if wan || backup || ip -4 rule show | grep >/dev/null 'lookup 29026'; then exit 1; fi
test ! -e "$r/etc/routerha/network-owner" && test ! -e "$r/tmp/run/routerha/network.json"
if ow uci -q get network.lan_share; then exit 1; fi
mv "$r/tmp/dhcp" "$r/etc/config/dhcp"
mv "$r/tmp/firewall" "$r/etc/config/firewall"

# Simulate the recorded proto 245 route left by an older BACKUP.
mkdir -p "$r/tmp/run/routerha"
echo '{"backup":{"device":"br0.1","via":"192.0.2.1"}}' >"$r/tmp/run/routerha/network.json"
ip -4 route add default via 192.0.2.1 dev br0.1 metric 29025 proto 245
ip -4 route add default via 192.0.2.23 dev br0.1 metric 20
check BACKUP switch
backup
dns
if ow uci -q get network.ha_backup; then exit 1; fi
ip -4 route show default | grep 'via 192.0.2.23'
ip -4 route show default | grep 'via 192.0.2.1 dev br0.1 proto static'
ow ubus call network.interface.ha_backup remove
sleep .2
absent
check BACKUP repair
backup
dns
ip -4 rule show | grep >/dev/null 'lookup 29026'
check BACKUP repair

# Learn the old MASTER's source MAC on the uplink before taking it over.
mac=02:00:00:01:02:03
ip link set upstream address "$mac"
ip link set upstream up
ip address replace 198.18.0.2/24 dev upstream
ow arping -q -U -c 1 -I upstream -s 198.18.0.2 198.18.0.2
ip link set upstream address 02:00:00:01:02:04
ow bridge fdb show | grep -E "^$mac dev simlan vlan 1 master br0 *$"
check MASTER switch
shared
local_fdb
if ow bridge fdb show | grep "$mac dev simlan vlan 1 master br0"; then exit 1; fi
grep -q '"fdb"' "$r/tmp/run/routerha/network.json"
wan
absent
ip -4 route del default via 192.0.2.23 dev br0.1 metric 20
ip -4 route get 192.0.2.5 from 192.0.2.241 | grep >/dev/null 'dev br0.1'
ow ubus call network.interface.wan down
ow uci set network.lan_share.metric=500
ow uci commit network
check MASTER repair
shared
test "$(ow uci get network.lan_share.metric)" = 10
if wan; then exit 1; fi
ow uci set network.ha_lan.mode=vepa
ow uci commit network
ow ubus call network reload
sleep .2
check MASTER repair
shared
test "$(ow uci get network.ha_lan.mode)" = bridge
ip link del dev ha-lan
sleep .1
check MASTER repair
shared
ip address del 192.0.2.1/24 dev ha-lan
check MASTER repair
shared
if wan; then exit 1; fi

# Demotion must surrender the live gateway without committing an administrator's edits.
check MASTER switch
wan
ow uci set network.lan.metric=99
check BACKUP switch blocked
if wan; then exit 1; fi
ow uci changes network | grep >/dev/null 'network.lan.metric'
if local_fdb || ip link show dev ha-lan 2>/dev/null; then exit 1; fi
ow uci revert network.lan.metric
test "$(ow uci get network.lan.metric)" = 100
check BACKUP switch
backup
if local_fdb || ip link show dev ha-lan 2>/dev/null; then exit 1; fi
test "$(ow uci get network.wan.auto)" = 0
test "$(ow uci get network.wan.disabled)" = 1

# A committed conflict must not leave the old MASTER serving the gateway.
check MASTER switch
ow uci set dhcp.other=dhcp
ow uci set dhcp.other.interface=lan_share
ow uci commit dhcp
check BACKUP switch blocked
if wan || local_fdb || ip link show dev ha-lan 2>/dev/null; then
	echo 'Old MASTER retained WAN, gateway or FDB after DHCP conflict' >&2
	exit 1
fi
test "$(ow uci get dhcp.other.interface)" = lan_share
check MASTER switch blocked
shared
wan
ow uci delete dhcp.other
ow uci commit dhcp

# A foreign DHCP section must not prevent saving or applying network changes.
ow uci delete dhcp.lan_share.routerha_managed
ow uci commit dhcp
check BACKUP switch blocked
test "$(ow uci get network.wan.disabled)" = 1
check MASTER switch blocked
wan
shared
if ow uci -q get dhcp.lan_share.routerha_managed; then exit 1; fi
ow uci set dhcp.lan_share.routerha_managed=1
ow uci commit dhcp

# Keep the broken runtime record for inspection without blocking role actions.
record="$r/tmp/run/routerha/network.json"
mv "$record" "$record.saved"
echo '[' > "$record"
check BACKUP switch journal
if wan || ip link show dev ha-lan 2>/dev/null; then exit 1; fi
check MASTER switch journal
wan
shared
test "$(cat "$record")" = '['
mv "$record.saved" "$record"

# Refuse to create an alias when its ownership cannot be saved.
mkdir "$record.new"
check BACKUP switch write-error
absent
if wan || ip link show dev ha-lan 2>/dev/null; then exit 1; fi
rmdir "$record.new"
check BACKUP repair
backup

# A damaged gateway owner file does not prevent a disabled WAN from starting.
owner="$r/etc/routerha/network-owner"
mv "$owner" "$owner.saved"
echo broken > "$owner"
check MASTER switch blocked
wan
test "$(cat "$owner")" = broken
check BACKUP switch blocked
test "$(ow uci get network.wan.disabled)" = 1
mv "$owner.saved" "$owner"
check MASTER switch
shared

# An unrelated pending package blocks its own writes only.
ow uci set firewall.trusted.name=staged
check BACKUP switch blocked
if wan || local_fdb || ip link show dev ha-lan 2>/dev/null; then exit 1; fi
check MASTER switch blocked
wan
shared
ow uci changes firewall | grep -q 'firewall.trusted.name'
ow uci revert firewall.trusted.name
test "$(ow uci get firewall.trusted.name)" = lan
check BACKUP switch
backup

# Never overwrite a manually pinned port. Retry the same MASTER after
# the pin is removed and a learned record reappears, without demotion.
ow bridge fdb add "$mac" dev simlan master static vlan 1
check MASTER switch conflict
ow bridge fdb show | grep "$mac dev simlan vlan 1 master br0 static"
if grep -q '"fdb"' "$r/tmp/run/routerha/network.json"; then exit 1; fi
ow bridge fdb del "$mac" dev simlan master static vlan 1
ow bridge fdb add "$mac" dev simlan master dynamic vlan 1
check MASTER repair
local_fdb
check BACKUP switch
if local_fdb; then exit 1; fi

# Inject a last frame's learned entry between the initial dump and add.
# Only this disposable rootfs sees the wrapper, and both writes hit the kernel.
mv "$r/usr/sbin/bridge" "$r/usr/sbin/bridge.real"
cat > "$r/usr/sbin/bridge" <<'BRIDGE'
#!/bin/sh
if [ "$1 $2" = 'fdb add' ]; then
	/usr/sbin/bridge.real fdb add "$3" dev simlan master dynamic vlan 1 || exit 1
	touch /tmp/late-learning
fi
exec /usr/sbin/bridge.real "$@"
BRIDGE
chmod 755 "$r/usr/sbin/bridge"
check MASTER switch
test -e "$r/tmp/late-learning"
mv "$r/usr/sbin/bridge.real" "$r/usr/sbin/bridge"
local_fdb
# An operator replaced our entry while MASTER. Don't delete their replacement.
ow bridge fdb replace "$mac" dev simlan master static vlan 1
check BACKUP switch
ow bridge fdb show | grep "$mac dev simlan vlan 1 master br0 static"
ow bridge fdb del "$mac" dev simlan master static vlan 1

# An existing user-owned local FDB entry must survive both role changes.
ow bridge fdb add "$mac" dev br0 self local vlan 1
check MASTER switch
check BACKUP switch
local_fdb
check BACKUP cleanup
check BACKUP cleanup
if backup || ip -4 rule show | grep >/dev/null 'lookup 29026'; then exit 1; fi
ip -4 rule show | grep >/dev/null 'lookup 29025'
test "$(ow uci get network.wan.disabled)" = 1
test "$(ow uci get firewall.trusted.network)" = lan
local_fdb

# A netifd restart may itself flush preexisting rules, so test that separately.
check BACKUP switch
check MASTER switch
kill -KILL "$netifd_pid"
wait "$netifd_pid" 2>/dev/null || :
chroot "$r" /sbin/netifd -S -h /bin/true &
netifd_pid=$!
sleep .6
check MASTER repair
shared
local_fdb
if wan; then exit 1; fi
check BACKUP switch
kill -TERM "$netifd_pid"
wait "$netifd_pid" || :
sleep .3
chroot "$r" /sbin/netifd -S -h /bin/true &
sleep .7
check BACKUP repair
backup
dns
check BACKUP cleanup
absent

# An unrelated route with the reserved metric must not be replaced.
ip -4 route add default via 192.0.2.23 dev br0.1 metric 29025
check BACKUP switch reserved
absent
ip -4 route del default via 192.0.2.23 dev br0.1 metric 29025
# A foreign dynamic alias must also survive attempted activation.
ow ubus call network add_dynamic '{"name":"ha_backup","device":"@lan","proto":"none"}'
sleep .2
check BACKUP repair reserved
check MASTER switch reserved
shared
wan
ow ubus call network.interface.ha_backup status | grep '"proto": "none"'
ow ubus call network.interface.ha_backup remove
sleep .2
check BACKUP cleanup
absent

# A missing ULA must not rebuild healthy IPv4 or suppress DHCPv4 reload.
cat > "$r/tmp/service.uc" <<'UC'
import * as uloop from 'uloop';
import * as ubus from 'ubus';
uloop.init();
let bus = ubus.connect();
let service = bus.publish('service', {
	list: { args: { name: '' }, call: req => {
		req.reply({ dnsmasq: { instances: { test: { running: true } } } });
	} }
});
uloop.run();
UC
cat > "$r/etc/init.d/dnsmasq" <<'SH'
#!/bin/sh
echo "$1" >> /tmp/dhcp-actions
SH
chmod 755 "$r/etc/init.d/dnsmasq"
ow ucode /tmp/service.uc &
ow ubus -t 3 wait_for service
if test -e /proc/sys/net/ipv6/conf/default/disable_ipv6 && test "$(cat /proc/sys/net/ipv6/conf/default/disable_ipv6)" = 0; then
	check MASTER switch ipv6
	ip -6 address del fd42::1/64 dev ha-lan
else
	check MASTER switch missing6
fi
shared
idx=$(cat "$r/sys/class/net/ha-lan/ifindex")
: > "$r/tmp/dhcp-actions"
check MASTER repair missing6
check MASTER switch missing6
shared
test "$idx" = "$(cat "$r/sys/class/net/ha-lan/ifindex")"
test "$(cat "$r/tmp/dhcp-actions")" = reload
check BACKUP switch pending-dhcp-setup
ow uci set dhcp.lan.start=123
: > "$r/tmp/dhcp-actions"
check MASTER switch pending-dhcp
shared
test "$(cat "$r/tmp/dhcp-actions")" = reload
ow uci changes dhcp | grep -q 'dhcp.lan.start'
ow uci revert dhcp.lan.start
check BACKUP switch
check BACKUP cleanup

# Exercise asynchronous disappearance of the dynamic ubus object.
ip link set upstream up
for cycle in {1..5}; do
	check BACKUP switch
	backup
	dns
	check MASTER switch
	absent
done
check BACKUP cleanup
absent

# A service lost after joining the election cannot veto the failover.
cat >> "$r/etc/config/routerha" <<'CFG'
config service
	option name 'sample'
	option master 'start'
	option backup 'none'
CFG
printf '#!/bin/sh\nexit 0\n' > "$r/etc/init.d/sample"
chmod 755 "$r/etc/init.d/sample"
ow uci set routerha.main.enabled=1
ow uci set routerha.main.cluster_id=0123456789abcdef
ow uci set routerha.main.services=1
ow uci set routerha.main.interfaces=1
ow uci add_list routerha.managed.network=wan
ow uci commit routerha
chroot "$r" /usr/bin/ucode /usr/share/routerha/main.uc &
daemon=$!
ow ubus -t 3 wait_for routerha
ow ubus call routerha status | grep -q '"role": "BACKUP"'
mv "$r/etc/init.d/sample" "$r/tmp/offline"
ow ubus call routerha check | grep -q sample
for n in {1..100}; do
	wan && break
	sleep .1
done
wan
ow ubus call routerha status | grep -q '"role": "MASTER"'
kill -TERM "$daemon"
wait "$daemon"
if wan; then exit 1; fi
echo 'ok: a missing service did not block election or WAN activation'
NS
