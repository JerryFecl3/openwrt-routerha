import * as fs from 'fs';
import { cursor } from 'uci';
import { validate } from '../package/routerha/files/usr/share/routerha/config.uc';

const dir = fs.mkdtemp('/tmp/routerha-config.XXXXXX');
assert(dir && fs.mkdir(dir + '/delta', 0700));
const files = ['network','firewall','dhcp','routerha'];
for (let name in files)
	assert(fs.writefile(dir + '/' + name, name == 'routerha' ?
		fs.readfile('package/routerha/files/etc/config/routerha') : '\n'));

let c = cursor(dir, dir + '/delta', '');
let live = { lan: { up:true, l3_device:'eth0', metric:100, macaddr:'02:00:00:00:02:01',
	'ipv4-address': [ { address:'192.0.2.9', mask:24 } ] } };
function check() {
	return validate(c, live, true, 'router', () => true);
}
assert(!check().cfg.enabled);
for (let key in ['gateway','interfaces','services','scripts']) {
	assert(check().cfg.modules[key] === false);
	c.set('routerha','main',key,'1');
}
assert(length(check().errors));
c.set('network','lan','interface');
c.set('network','lan','device','eth0');
c.set('network','wan','interface');
c.set('firewall','trusted','zone');
c.set('firewall','trusted','network',['lan']);
c.set('dhcp','lan','dhcp');
c.set('dhcp','lan','interface','lan');
c.set('dhcp','lan','ignore','1');
c.set('routerha','main','enabled','1');
c.set('routerha','main','cluster_id','f123456789abcd00');
c.set('routerha','gateway','ipaddr','192.0.2.1/24');
c.set('routerha','gateway','macaddr','02:00:00:00:01:01');
c.set('routerha','gateway','ip6addr','fd42::1/64');
c.set('routerha','managed','network',['wan']);
let result = check();
assert(!length(result.errors), sprintf('%J',result));
assert(result.cfg.subnet == '192.0.2.0/24' && result.cfg.zone == 'trusted');
assert(!length(result.warnings));
for (let value in ['1', '0']) {
	c.set('network','wan','auto',value);
	let report = check();
	assert(!length(report.errors) && !length(report.warnings), sprintf('%J', report));
}
c.delete('network','wan','auto');
assert(length(validate(c, live, false, 'router', () => true).errors));

// Prefer the active management metric, even when it is zero. An equal
// metric is also advisory. Only check enabled gateways with a live base.
function metricWarnings() {
	let report = check();
	assert(!length(report.errors), sprintf('%J', report));
	return filter(report.warnings, w => index(w, 'Metric') >= 0);
}
c.set('network','lan','metric','100');
live.lan.metric = 0;
let advice = metricWarnings();
assert(length(advice) == 1 && index(advice[0], '管理接口 lan 的 Metric 为 0') >= 0 &&
	index(advice[0], 'lan_share 为 10') >= 0 && index(advice[0], '如 100') >= 0);
assert(c.get('network','lan','metric') == '100');
c.set('routerha','main','gateway','0');
assert(!length(metricWarnings()));
c.set('routerha','main','gateway','1');
live.lan.metric = 10;
assert(length(metricWarnings()) == 1);
live.lan.metric = 11;
assert(!length(metricWarnings()));
delete live.lan.metric;
assert(!length(metricWarnings()));
c.delete('network','lan','metric');
assert(length(metricWarnings()) == 1);
live.lan.up = false;
assert(!length(filter(check().warnings, w => index(w, 'Metric') >= 0)));
live.lan.up = true;
live.lan.metric = 100;
c.set('routerha','gateway','metric','150');
advice = metricWarnings();
assert(length(advice) == 1 && index(advice[0], '大于 150') >= 0 && index(advice[0], '如 100') < 0);
c.set('routerha','gateway','metric','10');

for (let v4 in ['0','1']) {
	for (let v6 in ['0','1']) {
		c.set('routerha','ipv4','enabled',v4);
		c.set('routerha','gateway','ipv6',v6);
		let data = check();
		assert(!length(data.errors),sprintf('%J',data));
		assert(data.cfg.dhcp.dhcpv4 == (v4 == '1' ? 'server' : 'disabled'));
		assert(data.cfg.dhcp.ra == (v6 == '1' ? 'server' : 'disabled'));
		assert(!!data.cfg.gateway.ip6addr == (v6 == '1'));
		assert(!!data.cfg.dhcp.ignore == (v4 == '0' && v6 == '0'));
	}
}
function reject(pkg, section, option, value) {
	let old = c.get(pkg,section,option);
	c.set(pkg,section,option,value);
	assert(length(check().errors), option + ' should be rejected');
	if (old == null) c.delete(pkg,section,option);
	else c.set(pkg,section,option,old);
}
for (let addr in ['192.0.2.9/24','198.51.100.1/24','192.0.2.1/23','192.0.2.255/24','192.0.2.0/24','bad'])
	reject('routerha','gateway','ipaddr',addr);
reject('dhcp','lan','ignore','0');
reject('dhcp','lan','ra','server');
reject('routerha','gateway','macaddr',live.lan.macaddr);
reject('routerha','gateway','macaddr','01:00:00:00:01:01');
reject('routerha','gateway','ip6addr','2001:db8::1/64');
reject('routerha','managed','network',['lan']);
reject('network','wan','device','@lan');
reject('network','wan','device','eth0');
live.wan = { device:'eth0', l3_device:'pppoe-wan' };
assert(length(check().errors));
delete live.wan;
c.set('network','wan','device','eth0.20');
assert(!length(check().errors));
c.delete('network','wan','device');
reject('routerha','main','priority','255');
reject('routerha','ipv4','interface','lan');
reject('routerha','ipv6','start','1');
let id = c.add('routerha','service');
c.set('routerha',id,'name','test');
reject('routerha',id,'name','../sh');
reject('routerha',id,'master','custom');
reject('routerha',id,'name','routerha');
assert(!length(check().errors));
assert(check().cfg.services[0].start_timeout === 10);
for (let bad in ['0','-1','01','1.5','61','45s',['12']])
	reject('routerha',id,'start_timeout',bad);
for (let n in [1,10,45,60]) {
	c.set('routerha',id,'start_timeout',''+n);
	assert(check().cfg.services[0].start_timeout === n);
}
c.delete('routerha',id,'start_timeout');

// All four independent modules can be combined, without granting authority
// over any disabled module or checking its saved settings.
for (let mask = 0; mask < 16; mask++) {
	for (let i, key in ['gateway','interfaces','services','scripts'])
		c.set('routerha','main',key, (mask & (1 << i)) ? '1' : '0');
	let data = validate(c, live, !!(mask & 1), 'router', () => !!(mask & 4));
	assert(!length(data.errors), sprintf('%J', data));
	assert(!!data.cfg.gateway == !!(mask & 1));
	assert(!!length(data.cfg.networks) == !!(mask & 2));
	assert(!!length(data.cfg.services) == !!(mask & 4));
	assert(data.cfg.modules.scripts == !!(mask & 8));
}
for (let key in ['gateway','interfaces','services','scripts'])
	c.set('routerha','main',key,'0');
c.set('dhcp','lan','ignore','0');
c.set('dhcp','lan','ra','server');
c.delete('firewall','trusted');
c.set('routerha','managed','network',['lan']);
c.set('routerha',id,'name','network');
c.set('routerha','gateway','ipaddr','invalid');
function clusterOnly() {
	let data = validate(c, live, false, 'router', () => die('queried a business service'));
	assert(!length(data.errors) && !length(data.warnings), sprintf('%J', data));
	assert(!exists(data.cfg,'mode') && data.cfg.ip == '192.0.2.9');
	assert(!length(data.cfg.networks) && !length(data.cfg.services));
	for (let key in ['gateway','dhcp','zone'])
		assert(!exists(data.cfg,key));
}
clusterOnly();
for (let key in ['gateway','interfaces','services'])
	reject('routerha','main',key,'1');
reject('routerha','main','scripts','typo');
c.delete('routerha','main','gateway');
assert(length(check().errors));
c.set('routerha','main','gateway','0');
for (let sid in ['managed','gateway','ipv4','ipv6',id])
	c.delete('routerha',sid);
clusterOnly();
reject('routerha','main','interface','wan');
reject('routerha','main','cluster_id','abc');
reject('routerha','main','priority','0');
reject('routerha','main','preempt_delay','3601');
for (let name in files)
	fs.unlink(dir + '/' + name);
fs.rmdir(dir + '/delta');
fs.rmdir(dir);
print("configuration checks passed\n");
