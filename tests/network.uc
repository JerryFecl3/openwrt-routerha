// This test writes UCI only in a new, private directory. No ubus, network or service operations.
import * as fs from 'fs';
import { cursor } from 'uci';
import { protection, conflicts, stage } from '../package/routerha/files/usr/share/routerha/netconfig.uc';
import { fdbAction } from '../package/routerha/files/usr/share/routerha/netpath.uc';

// Typical bridge -j output: DSA may also report a separate hardware filter.
const spec = { bridge: 'br0', vlan: 1, mac: '02:00:00:00:01:01' };
const learned = { master: 'br0', ifname: 'uplink', mac: spec.mac, vlan: 1, flags: [], state: '' };
const local = { ...learned, ifname: 'br0', state: 'permanent' };
const other = [
	{ mac: spec.mac, ifname: 'br0', flags: [ 'self' ], state: 'permanent' },
	{ ...learned, master: 'br1' }, { ...learned, mac: '02:00:00:00:01:02' },
	{ ...learned, vlan: 2, state: 'static' }
];
assert(fdbAction(other, spec) == 'add');
assert(fdbAction([ ...other, local ], spec) == 'reuse');
assert(fdbAction([ ...other, learned ], spec) == 'replace');
assert(fdbAction([ ...other, { ...learned, flags: [ 'offload' ] } ], spec) == 'replace');
for (let state in [ 'static', 'permanent', 'unknown', null ])
	assert(fdbAction([ { ...learned, state } ], spec) == 'conflict');
for (let flags in [ [ 'extern_learn' ], [ 'sticky' ], [ 'offload', 'locked' ], null ])
	assert(fdbAction([ { ...learned, flags } ], spec) == 'conflict');
let untagged = { ...spec, vlan: null };
let plain = { ...learned };
delete plain.vlan;
assert(fdbAction([ plain ], untagged) == 'replace');
assert(fdbAction([ plain, ...other ], untagged) == 'conflict');

let dir = '/tmp/routerha-uci-' + clock(true)[1];
assert(fs.mkdir(dir, 0700));
assert(fs.mkdir(dir + '/delta', 0700));
function fresh() { return cursor(dir, dir + '/delta', ''); }
function save(c) {
	for (let pkg in c.changes())
		assert(c.commit(pkg));
	return fresh();
}

const cfg = {
	interface: 'lan', device: 'br-lan', zone: 'trusted', networks: [ 'wan' ],
	gateway: { ipaddr: '192.0.2.1/24', macaddr: '02:00:00:00:01:01', metric: '10' },
	dhcp: { dhcpv4: 'disabled', ra: 'disabled', dhcpv6: 'disabled' }
};
for (let name in [ 'network', 'firewall', 'dhcp' ])
	assert(fs.writefile(dir + '/' + name, '\n'));
let c = fresh();
c.set('network', 'lan', 'interface');
c.set('network', 'lan', 'device', 'br-lan');
c.set('network', 'wan', 'interface');
c.set('network', 'wan', 'auto', '1');
c.set('network', 'wan', 'proto', 'pppoe');
c.set('firewall', 'trusted', 'zone');
c.set('firewall', 'trusted', 'network', [ 'lan', 'vpn' ]);
c.set('firewall', 'guest', 'zone');
c.set('firewall', 'guest', 'network', 'guest vpn2');
c.set('dhcp', 'lan', 'dhcp');
c.set('dhcp', 'lan', 'ignore', '1');
c = save(c);
// Directional dependencies, runtime names, aliases, VLANs and management migration.
let topology = fresh();
function bind(name, device) {
	topology.set('network', name, 'interface');
	topology.set('network', name, 'device', device);
}
bind('management', '@lan');
bind('backup', '@management');
bind('alias', '@backup');
bind('standby', '@ha_backup');
bind('port', 'eth0');
bind('sibling', 'eth0.20');
bind('other', 'br-lan.20');
bind('same', 'br-lan');
bind('wan6', '@wan');
bind('lo_user', 'lo');
bind('cycle1', '@cycle2');
bind('cycle2', '@cycle1');
topology.set('network','bridge','device');
topology.set('network','bridge','name','br-lan');
topology.set('network','bridge','ports',['eth0.10','eth1']);
let guard = protection(topology, { runtime: { device:'eth1' } });
let blocked = guard('management');
for (let n in ['management','lan','backup','alias','port','same','lo_user','lan_share','ha_backup','standby','loopback'])
	assert(blocked[n], 'missing protection for ' + n);
for (let n in ['wan','wan6','sibling','other','cycle1'])
	assert(!blocked[n], 'overprotection of ' + n);
assert(guard('cycle1').cycle2);
assert(!guard('port').sibling);
// When WAN becomes the management interface, exclude it from the old snapshot.
assert(protection(topology, {})('wan').wan == 'management');
assert(!length(conflicts(c, false)));
c.set('network', 'ha_backup', 'interface');
assert(length(conflicts(c, false)));
c = fresh();
c.set('network', 'lan_share', 'interface');
assert(length(conflicts(c, false)));
c.set('network', 'lan_share', 'routerha_managed', '1');
assert(length(conflicts(c, false)));
c = fresh();
stage(c, cfg, 'BACKUP', 'switch', {}, [], false);
c = save(c);
assert(c.get('network', 'wan', 'disabled') == '1');
assert(c.get('network', 'wan', 'auto') == '1');
assert(c.get('network', 'lan_share', 'auto') == '0');
assert(c.get('network', 'lan_share', 'disabled') == '1');
assert(c.get('network', 'ha_lan', 'mode') == 'bridge');
assert(join(' ', c.get('firewall', 'trusted', 'network')) == 'lan vpn lan_share');
assert(!length(conflicts(c, true)));
stage(c, cfg, 'BACKUP', 'repair', {}, [], true);
assert(!length(keys(c.changes())));
c.set('network', 'lan_share', 'auto', '1');
c.set('network', 'ha_lan', 'mode', 'vepa');
c.set('network', 'ha_lan', 'bogus', 'rogue');
c.set('firewall', 'guest', 'network', 'guest vpn2 lan_share');
c.set('network', 'wan', 'disabled', '0');
c = save(c);
stage(c, cfg, 'BACKUP', 'repair', {}, [], true);
c = save(c);
assert(c.get('network', 'wan', 'disabled') == '0');
assert(c.get('network', 'lan_share', 'auto') == '1');
assert(c.get('network', 'ha_lan', 'bogus') == null);
assert(c.get('network', 'ha_lan', 'mode') == 'bridge');
assert(c.get('firewall', 'guest', 'network') == 'guest vpn2');

for (let v4 in [ true, false ]) {
	for (let v6 in [ true, false ]) {
		cfg.gateway.ip6addr = v6 ? 'fd42:100::1/64' : null;
		cfg.dhcp = {
			dhcpv4: v4 ? 'server' : 'disabled', ra: v6 ? 'server' : 'disabled',
			dhcpv6: v6 ? 'server' : 'disabled'
		};
		if (v6)
			cfg.dhcp.dns = [ 'fd42:100::1', 'fd42:100::2' ];
		stage(c, cfg, 'MASTER', 'switch', {}, [], true);
		c = save(c);
		assert(c.get('network', 'wan', 'disabled') == null);
		assert(c.get('network', 'wan', 'auto') == '1');
		assert(c.get('network', 'lan_share', 'disabled') == null);
		assert(c.get('network', 'lan_share', 'ip6addr') == cfg.gateway.ip6addr);
		assert(c.get('dhcp', 'lan_share', 'dhcpv4') == cfg.dhcp.dhcpv4);
		assert(c.get('dhcp', 'lan_share', 'ra') == cfg.dhcp.ra);
		assert(length(c.get('dhcp', 'lan_share', 'dns') ?? []) == (v6 ? 2 : 0));
		stage(c, cfg, 'MASTER', 'repair', {}, [], true);
		assert(!length(keys(c.changes())));
	}
}
let stale = fresh();
stale.delete('network', 'wan');
stale.delete('firewall', 'trusted');
let errors = [];
stage(stale, cfg, 'BACKUP', 'switch', {}, errors, true);
assert(length(errors) == 2);
assert(stale.get('network', 'lan_share', 'disabled') == '1');
assert(stale.get('network', 'wan') == null);
assert(stale.get('firewall', 'guest', 'network') == 'guest vpn2');
// A moved or ambiguous base zone cannot authorize moving the gateway back.
for (let old in ['vpn', 'lan vpn']) {
	let moved = fresh(), warnings = [];
	moved.set('firewall', 'trusted', 'network', old);
	moved.set('firewall', 'guest', 'network', 'lan lan_share');
	stage(moved, cfg, 'BACKUP', 'switch', {}, warnings, true);
	assert(length(warnings) == 1 && moved.get('network', 'wan', 'disabled') == '1');
	assert(moved.get('firewall', 'guest', 'network') == 'lan lan_share');
	assert(moved.get('firewall', 'trusted', 'network') == old);
}
let foreign = fresh(), warnings = [];
foreign.delete('dhcp', 'lan_share', 'routerha_managed');
stage(foreign, cfg, 'BACKUP', 'switch', {}, warnings, true);
assert(length(warnings) == 1 && foreign.get('network', 'wan', 'disabled') == '1');
assert(!foreign.get('dhcp', 'lan_share', 'routerha_managed'));
c.delete('network', 'ha_lan', 'routerha_managed');
assert(length(conflicts(c, true)));
stage(c, {}, 'BACKUP', 'cleanup');
c = save(c);
assert(c.get('network', 'ha_lan') == 'device');
assert(c.get('network', 'lan_share') == null);
assert(c.get('dhcp', 'lan_share') == null);
assert(c.get('network', 'wan', 'proto') == 'pppoe');
assert(c.get('dhcp', 'lan', 'ignore') == '1');
assert(join(' ', c.get('firewall', 'trusted', 'network')) == 'lan vpn');
stage(c, {}, 'BACKUP', 'cleanup');
assert(!length(keys(c.changes())));
for (let name in [ 'network', 'firewall', 'dhcp' ]) {
	fs.unlink(dir + '/' + name);
	fs.unlink(dir + '/delta/' + name);
}
assert(fs.rmdir(dir + '/delta') && fs.rmdir(dir));
print('Network UCI tests passed\n');
