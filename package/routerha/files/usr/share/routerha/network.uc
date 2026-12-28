import * as fs from 'fs';
import * as ubus from 'ubus';
import { cursor } from 'uci';
import { applicable, conflicts, stage } from './netconfig.uc';
import { BACKUP_METRIC, backupDefaults, retireDefault, routes, links, ownedLink, addressState, forwarding, announce } from './netpath.uc';

const OWNER = '/etc/routerha/network-owner';
const JOURNAL = '/var/run/routerha/network.json';
const DELTAS = '/var/run/routerha/uci';
const PACKAGES = [ 'network', 'dhcp', 'firewall' ];

function atomic(path, contents) {
	if (fs.writefile(path + '.new', contents) !== length(contents) || !fs.rename(path + '.new', path))
		die('无法保存 RouterHA 网络归属记录 ' + path);
}

function readConfig(pending, gateway) {
	// A role transition must not commit unrelated edits staged by a CLI user.
	let c = cursor('/etc/config', DELTAS, '');
	for (let name in (gateway ? PACKAGES : ['network'])) {
		if (!c.load(name))
			die('无法读取 /etc/config/' + name);
		if (length(c.changes(name)?.[name] ?? []))
			push(pending, name + ' 有尚未提交的 UCI 改动');
	}
	return c;
}

function ownsNetwork() {
	if (!fs.lstat(OWNER))
		return false;
	if (fs.readfile(OWNER) !== 'routerha-v1\n')
		die('RouterHA 网络归属记录无效');
	return true;
}

function check(c, owned) {
	let errors = conflicts(c, owned);
	if (!owned && fs.stat('/sys/class/net/ha-lan'))
		push(errors, '系统已有未受管的 ha-lan');
	return errors;
}

export function inspect(cfg) {
	try {
		let errors = [], c = readConfig(errors, cfg.gateway);
		if (cfg.gateway)
			push(errors, ...check(c, ownsNetwork()));
		applicable(c, cfg, errors);
		return errors;
	}
	catch (err) {
		return [ err.message ];
	}
}

function call(bus, name, method, optional, args) {
	let result = bus.call(name, method, args ?? {});
	let code = ubus.error(true);
	if (code && !(optional && code == ubus.STATUS_NOT_FOUND))
		die(name + ' ' + method + ' 失败 ' + code);
	return result;
}

function status(bus, name) {
	return call(bus, 'network.interface.' + name, 'status', true);
}

// Query the permanent object. A direct status call can race removal
// between ubus name lookup and invocation, returning STATUS_TIMEOUT.
function backupStatus(bus) {
	let dump = call(bus, 'network.interface', 'dump');
	if (type(dump?.interface) != 'array')
		die('无法核实 ha_backup 状态');
	for (let info in dump.interface)
		if (info.interface == 'ha_backup')
			return info;
	return null;
}

function backupReady(info, spec) {
	return info?.up && info.dynamic && info.proto == 'rhabackup' &&
		info.l3_device == spec.device && info.metric == BACKUP_METRIC &&
		info['dns-server']?.[0] == spec.via && info.route?.[0]?.nexthop == spec.via &&
		info.route[0].target == '0.0.0.0' && info.route[0].mask == 0 &&
		length(filter(backupDefaults(), r => r.dev == spec.device && r.gateway == spec.via && r.protocol == 4));
}

// netifd owns both the route and DNS. Its remove operation is asynchronous.
function backupInterface(bus, cfg, state, save) {
	retireDefault(state, save);
	let old = state.alias, info = backupStatus(bus);
	let next = cfg ? { base: cfg.interface, device: cfg.device, via: split(cfg.gateway.ipaddr, '/')[0] } : null;
	if (info) {
		if (!old || !info.dynamic || info.proto != 'rhabackup')
			die('无法确认 ha_backup 归属，已保留原接口');
		if (next && old.base == next.base && old.device == next.device && old.via == next.via &&
		    backupReady(info, next))
			return;
		call(bus, 'network.interface.ha_backup', 'remove');
		for (let n = 0; n < 40 && backupStatus(bus); n++)
			sleep(50);
		if (backupStatus(bus))
			die('等待 ha_backup 释放超时');
	}
	if (old) {
		delete state.alias;
		save();
	}
	if (!next)
		return;
	if (!call(bus, 'network', 'get_proto_handlers')?.rhabackup)
		die('netifd 未加载 rhabackup 协议');
	if (length(backupDefaults()))
		die('默认路由 Metric ' + BACKUP_METRIC + ' 已被占用，未创建 ha_backup');
	state.alias = next;
	save();
	call(bus, 'network', 'add_dynamic', false, {
		name: 'ha_backup', proto: 'rhabackup', device: '@' + next.base,
		next_hop: next.via, metric: BACKUP_METRIC, delegate: false
	});
	for (let n = 0; n < 40; n++) {
		if (backupReady(backupStatus(bus), next))
			return;
		sleep(50);
	}
	die('ha_backup 的默认路由或 DNS 未就绪');
}

function activate(bus, name) {
	// netifd rebuilds ubus objects asynchronously following network reload.
	let info;
	for (let i = 0; i < 20; i++) {
		info = status(bus, name);
		if (info)
			break;
		sleep(50);
	}
	if (!info)
		die('找不到网络接口 ' + name);
	if (info.up || info.pending)
		return false;
	call(bus, 'network.interface.' + name, 'up');
	return true;
}

function deactivate(bus, name) {
	let info = status(bus, name);
	if (info && (info.up || info.pending || info.autostart))
		call(bus, 'network.interface.' + name, 'down');
}

function attempt(errors, fn) {
	try {
		return fn();
	}
	catch (err) {
		push(errors, err.message);
	}
}

function verifyLink(cfg, previous) {
	if (!fs.stat('/sys/class/net/ha-lan'))
		return;
	let link = links()['ha-lan'];
	if (!ownedLink(link, previous?.ifname, previous?.macaddr, previous?.mode) &&
	    !ownedLink(link, cfg?.device, cfg?.gateway?.macaddr))
		die('运行中的 ha-lan 类型、模式、父设备或地址无法确认，保留该设备');
	return !ownedLink(link, cfg?.device, cfg?.gateway?.macaddr);
}

function release(bus, previous) {
	deactivate(bus, 'lan_share');
	for (let i = 0; i < 10 && fs.stat('/sys/class/net/ha-lan'); i++)
		sleep(50);
	if (!fs.stat('/sys/class/net/ha-lan'))
		return;
	let info = status(bus, 'lan_share');
	let link = links()['ha-lan'];
	// A netifd crash may leave an orphan. Never delete a bare same-name link.
	if (info?.up || info?.pending || !ownedLink(link, previous?.ifname, previous?.macaddr, previous?.mode) ||
	    system([ 'ip', 'link', 'del', 'dev', 'ha-lan' ], 2000) !== 0)
		die('无法安全释放残留的 ha-lan');
}

function enableShared(bus, cfg, force) {
	let info = status(bus, 'lan_share');
	let present = fs.stat('/sys/class/net/ha-lan');
	if (info && !info.pending && (info.up || present)) {
		// netifd may still report "up" after the link or its address disappeared.
		let active = info.up && present && addressState(cfg.gateway);
		if (!active || !active.ipv4 || (!active.ipv6 && !active.tentative)) {
			release(bus, { ifname: cfg.device, macaddr: cfg.gateway.macaddr });
			call(bus, 'network', 'reload');
		}
	}
	let started = activate(bus, 'lan_share');
	let addr = split(cfg.gateway.ipaddr, '/')[0];
	for (let i = 0; i < 30; i++) {
		info = status(bus, 'lan_share');
		if (info?.up && info.l3_device == 'ha-lan' &&
		    length(filter(info['ipv4-address'] ?? [], a => a.address == addr))) {
			if (!ownedLink(links()['ha-lan'], cfg.device, cfg.gateway.macaddr))
				die('ha-lan 运行参数与配置不一致');
			let active = addressState(cfg.gateway);
			if (!active.ipv4)
				die('共享 IPv4 地址未生效');
			if (started || force)
				announce(cfg);
			for (let j = 0; j < 20 && !active.ipv6; j++) {
				sleep(100);
				active = addressState(cfg.gateway);
			}
			if (!active.ipv6)
				die('共享 ULA 地址尚未就绪');
			return !!(started || force);
		}
		sleep(50);
	}
	die('共享 IPv4 网关未就绪');
}

function reloadService(bus, name, serving) {
	// Keep manually stopped services stopped.
	if (!fs.access('/etc/init.d/' + name, 'x'))
		return;
	if (name != 'firewall') {
		let svc = bus.call('service', 'list', { name });
		if (!svc)
			die('无法读取服务状态 ' + name);
		if (!length(filter(values(svc[name]?.instances ?? {}), i => i.running)))
			return;
	}
	else if (!fs.stat('/var/run/fw4.state')) {
		return;
	}
	// A successful init script can return while procd is still restarting
	// dnsmasq. Wait only for an instance that already advertised ubus.
	let watch = serving && name == 'dnsmasq' && length(bus.list('dnsmasq'));
	if (system([ '/etc/init.d/' + name, 'reload' ], 5000) !== 0)
		die(name + ' 重载失败');
	if (watch) {
		sleep(200);
		if (system([ 'ubus', '-t', '7', 'wait_for', 'dnsmasq' ], 8000) !== 0)
			die('等待 dnsmasq 重载超时');
	}
}

function reconcile(cfg, role, mode, errors) {
	let cleanup = mode == 'cleanup', master = !cleanup && role == 'MASTER';
	let gateway = cleanup || !!cfg.gateway;
	if (!gateway && (mode != 'switch' || !length(cfg.networks)))
		return;
	let owned = gateway && ownsNetwork();
	if (cleanup && !owned)
		return;

	if (!fs.stat(DELTAS) && !fs.mkdir(DELTAS, 0700))
		die('无法创建 UCI 工作目录');
	let pending = [], c = readConfig(pending, gateway);
	if (length(pending)) {
		// Never merge another process's UCI deltas. On a demotion, still
		// surrender an independently verified live gateway to the new MASTER.
		push(errors, ...pending);
		if (owned && mode == 'switch' && !master &&
		    c.get('network', 'lan_share', 'routerha_managed') === '1' &&
		    c.get('network', 'ha_lan', 'routerha_managed') === '1' &&
		    ownedLink(links()['ha-lan'], cfg.device, cfg.gateway.macaddr)) {
			let bus = ubus.connect(null, 2);
			if (bus && status(bus, 'lan_share')?.l3_device == 'ha-lan') {
				release(bus, { ifname: cfg.device, macaddr: cfg.gateway.macaddr });
				push(errors, '仅释放了运行中的共享网关，未持久化切换或操作其他接口');
				if (fs.stat(JOURNAL)) {
					let state = json(fs.readfile(JOURNAL));
					forwarding(null, state, () => atomic(JOURNAL, sprintf('%J', state)));
				}
			}
		}
		return;
	}
	let bus = ubus.connect(null, 2);
	if (!bus)
		die('无法连接 ubus');
	if (!cleanup) {
		let blockers = gateway ? check(c, owned) : [];
		// A removed WAN or a missing zone must not trap the old MASTER
		// on the shared IP. Skip only those targets during a demotion.
		let live = {};
		if (mode == 'switch' && length(cfg.networks)) {
			let dump = call(bus, 'network.interface', 'dump');
			if (!dump?.interface)
				die('无法核实管理接口依赖');
			for (let entry in dump.interface)
				live[entry.interface] = entry;
		}
		cfg = applicable(c, cfg, !master && (owned || !gateway) ? errors : blockers, live);
		if (length(blockers))
			die(join(' / ', blockers));
	}

	// Interface control alone owns no gateway resources or routing journal.
	if (!gateway) {
		stage(c, cfg, role, mode);
		if (!master)
			for (let name in cfg.networks)
				attempt(errors, () => deactivate(bus, name));
		if (c.changes()?.network) {
			if (!c.commit('network'))
				die('无法提交 network');
			call(bus, 'network', 'reload');
		}
		if (master)
			for (let name in cfg.networks)
				attempt(errors, () => activate(bus, name));
		return;
	}

	let previous = c.get_all('network', 'ha_lan');
	let share = c.get_all('network', 'lan_share');
	if (cleanup && ((previous && previous.routerha_managed !== '1') ||
	               (share && share.routerha_managed !== '1')))
		die('共享网络归属发生变化，停止卸载清理');
	let rebuild = verifyLink(cleanup ? null : cfg, previous);
	let state = fs.stat(JOURNAL) ? json(fs.readfile(JOURNAL)) : {};
	function save() { atomic(JOURNAL, sprintf('%J', state)); }

	// Prepare the entire transaction before any interface change.
	stage(c, cfg, role, mode);
	let changed = c.changes();
	if (!owned)
		atomic(OWNER, 'routerha-v1\n');

	if (master) {
		if (rebuild)
			release(bus, previous);
		backupInterface(bus, null, state, save);
		attempt(errors, () => routes(cfg, state, save));
	}
	else {
		if (mode == 'switch')
			for (let name in cfg.networks)
				attempt(errors, () => deactivate(bus, name));
		if (owned)
			attempt(errors, () => release(bus, previous));
		attempt(errors, () => forwarding(null, state, save));
	}

	// Remember reloads across worker errors, without writing Flash on retries.
	if (length(keys(changed))) {
		for (let name in changed)
			state[name] = true;
		// A new disabled interface has no device for dnsmasq to bind yet.
		if (!owned && !master)
			delete state.dhcp;
		save();
		for (let name in PACKAGES)
			if (changed[name] && !c.commit(name))
				die('无法提交 ' + name);
	}
	let refresh = state.network;
	if (refresh) {
		call(bus, 'network', 'reload');
		delete state.network;
		save();
	}

	let ready = true;
	if (master) {
		attempt(errors, () => forwarding(cfg, state, save));
		// dnsmasq builds its address pools from live netifd devices. On
		// promotion the UCI DHCP section may be unchanged since BACKUP.
		let activated = attempt(errors, () => enableShared(bus, cfg, mode == 'switch' || refresh));
		ready = activated != null;
		if ((activated || !ready) && cfg.dhcp.ignore != '1') {
			state.dhcp = true;
			save();
		}
		if (mode == 'switch')
			for (let name in cfg.networks)
				attempt(errors, () => activate(bus, name));
	}
	else {
		attempt(errors, () => routes(cleanup ? null : cfg, state, save));
		attempt(errors, () => backupInterface(bus, cleanup ? null : cfg, state, save));
	}

	for (let name in [ 'firewall', 'dhcp' ]) {
		if (!state[name] || (name == 'dhcp' && !ready))
			continue;
		let count = length(errors);
		for (let svc in (name == 'dhcp' ? [ 'dnsmasq', 'odhcpd' ] : [ 'firewall' ]))
			attempt(errors, () => reloadService(bus, svc, master && cfg.dhcp.dhcpv4 == 'server'));
		if (length(errors) == count) {
			delete state[name];
			save();
		}
	}

	if (cleanup && !length(errors)) {
		fs.unlink(JOURNAL);
		fs.unlink(OWNER);
	}
}

export function apply(cfg, role, mode) {
	let errors = [];
	if (index([ 'switch', 'repair', 'cleanup' ], mode) < 0 ||
	    index([ 'MASTER', 'BACKUP' ], role) < 0)
		return [ '无效网络操作' ];
	attempt(errors, () => reconcile(cfg, role, mode, errors));
	return errors;
}
