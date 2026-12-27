// Runtime objects are identified by both a private creation record and exact
// kernel attributes. Never flush a table, replace a route, or adopt an entry.
import * as fs from 'fs';

const PROTO = '245';
const METRIC = 29025;

function query(command) {
	// Only constant, read-only commands are passed to popen.
	let p = fs.popen(command);
	if (!p)
		die('无法读取内核网络状态');
	let data = p.read('all');
	if (p.close() != 0)
		die('网络状态读取失败 ' + command);
	let result = json(data);
	if (type(result) != 'array')
		die('无法识别的网络状态 ' + command);
	return result;
}

function run(args) {
	if (system(args, 2500) !== 0)
		die('网络命令失败 ' + join(' ', args));
}

function route(op, spec) {
	run([ 'ip', '-4', 'route', op, spec.subnet, 'table', '' + spec.id, 'dev', spec.device,
		'src', spec.ip, 'proto', PROTO ]);
}

function rule(op, spec) {
	run([ 'ip', '-4', 'rule', op, 'priority', '' + spec.id, 'from', spec.ip + '/32',
		'to', spec.subnet, 'lookup', '' + spec.id, 'protocol', PROTO ]);
}

function defaultRoute(op, spec) {
	run([ 'ip', '-4', 'route', op, 'default', 'via', spec.via, 'dev', spec.device,
		'metric', '' + METRIC, 'proto', PROTO ]);
}

function syncDefault(cfg, routes, state, save) {
	let old = state.backup;
	if (old) {
		let found = filter(routes, r => r.dst == 'default' && (r.table == null || r.table == 254) &&
			r.gateway == old.via && r.dev == old.device && r.metric == METRIC && r.protocol == PROTO);
		if (length(found)) {
			if (cfg && old.device == cfg.device && old.via == split(cfg.gateway.ipaddr, '/')[0])
				return;
			defaultRoute('del', old);
		}
		delete state.backup;
		save();
	}

	if (cfg) {
		let next = { device: cfg.device, via: split(cfg.gateway.ipaddr, '/')[0] };
		defaultRoute('add', next);
		state.backup = next;
		save();
	}
}

export function routes(cfg, backup, state, save) {
	if (!cfg && !state.backup && !state.policy)
		return;

	let entries = query('ip -4 -j -N route show table all');
	let rules = query('ip -4 -j -N rule show');

	// Release the backup next hop before the shared IP becomes local.
	if (!backup)
		syncDefault(null, entries, state, save);

	let old = state.policy;
	if (old) {
		let table = filter(entries, r => r.table == old.id);
		let refs = filter(rules, r => r.table == old.id || r.priority == old.id);
		let haveRoute = length(filter(table, r => r.protocol == PROTO && r.prefsrc == old.ip &&
			r.dev == old.device && r.dst == old.subnet));
		let haveRule = length(filter(refs, r => r.protocol == PROTO && r.src == old.ip &&
			r.priority == old.id && r.table == old.id && (r.dst + '/' + r.dstlen) == old.subnet));

		if (!cfg || old.device != cfg.device || old.ip != cfg.ip || old.subnet != cfg.subnet ||
		    length(table) != haveRoute || length(refs) != haveRule || !haveRoute || !haveRule) {
			if (haveRule)
				rule('del', old);
			if (haveRoute)
				route('del', old);
			delete state.policy;
			save();
		}
	}

	if (cfg && !state.policy) {
		let used = {};
		for (let r in entries)
			used[r.table] = true;
		for (let r in rules) {
			used[r.table] = true;
			used[r.priority] = true;
		}

		let id = 29025;
		while (id < 29125 && used[id])
			id++;
		if (id >= 29125)
			die('找不到可用的管理回程路由表和规则优先级');

		let next = { id, ip: cfg.ip, device: cfg.device, subnet: cfg.subnet };
		route('add', next);
		state.policy = next;
		save();
		rule('add', next);
	}

	if (backup)
		syncDefault(cfg, entries, state, save);
}

function fdb(op, spec) {
	let args = [ 'bridge', 'fdb', op, spec.mac, 'dev', spec.bridge, 'self', 'local' ];
	if (spec.vlan != null)
		push(args, 'vlan', '' + spec.vlan);
	run(args);
}

export function links() {
	let byName = {};
	for (let dev in query('ip -j -d link show'))
		byName[dev.ifname] = dev;
	return byName;
}

export function ownedLink(link, parent, mac, mode) {
	return link?.linkinfo?.info_kind == 'macvlan' && link.linkinfo.info_data?.mode == (mode ?? 'bridge') &&
		link.link == parent && type(mac) == 'string' && link.address == lc(mac);
}

export function addressState(gateway) {
	let records = query('ip -j address show dev ha-lan')[0]?.addr_info ?? [];
	let result = { ipv4: false, ipv6: !gateway.ip6addr };
	for (let addr in records) {
		let cidr = addr.local + '/' + addr.prefixlen;
		if (addr.family == 'inet' && cidr == gateway.ipaddr)
			result.ipv4 = true;
		if (addr.family == 'inet6' && gateway.ip6addr) {
			let v6 = split(gateway.ip6addr, '/');
			if (cidr != arrtoip(iptoarr(v6[0])) + '/' + v6[1])
				continue;
			if (addr.dadfailed)
				die('共享 ULA 重复地址检测失败');
			result.tentative = !!addr.tentative;
			result.ipv6 = !result.tentative;
		}
	}
	return result;
}

// Hardware offload does not change ownership. Treat any other flags (e.g.
// sticky or extern_learn) and unknown output formats as protected.
function ordinaryFlags(r) {
	return type(r.flags) == 'array' && !length(filter(r.flags, flag => flag !== 'offload'));
}

// The bridge FDB is keyed by MAC and VID across all member ports. Ignore
// the device's separate "self" filter, including the one macvlan creates.
function localEntry(entries, spec) {
	return length(filter(entries, r => r.master == spec.bridge && r.ifname == spec.bridge &&
		r.mac == spec.mac && r.vlan === spec.vlan && r.state === 'permanent' && ordinaryFlags(r)));
}

export function fdbAction(entries, spec) {
	if (localEntry(entries, spec))
		return 'reuse';

	let op = 'add';
	for (let r in entries) {
		if (r.master != spec.bridge || r.mac != spec.mac)
			continue;
		if (spec.vlan != null && r.vlan !== spec.vlan)
			continue;
		// No VID on the command line can affect every bridge VLAN. Never
		// replace a different VID, static pin or externally managed record.
		if (r.vlan !== spec.vlan || !r.ifname || r.ifname == spec.bridge ||
		    (r.state !== '' && r.state !== 'dynamic') || !ordinaryFlags(r))
			return 'conflict';
		op = 'replace';
	}
	return op;
}

export function forwarding(cfg, state, save) {
	let next;
	if (cfg) {
		let devs = links();
		let dev = devs[cfg.device];
		let vlan;
		if (dev?.linkinfo?.info_kind == 'vlan') {
			vlan = dev.linkinfo.info_data.id;
			dev = devs[dev.link];
		}
		if (dev?.linkinfo?.info_kind == 'bridge')
			next = { bridge: dev.ifname, vlan: vlan ?? null, mac: lc(cfg.gateway.macaddr) };
	}

	let old = state.fdb;
	if (!old && !next)
		return;

	let entries = query('bridge -j fdb show');
	if (old) {
		if (localEntry(entries, old)) {
			if (next && old.bridge == next.bridge && old.vlan == next.vlan && old.mac == next.mac)
				return;
			fdb('del', old);
			if (next)
				entries = query('bridge -j fdb show');
		}
		delete state.fdb;
		save();
	}

	if (!next)
		return;

	// A final data frame from the old MASTER can teach the uplink its MAC
	// between inspection and add. Reclassify once rather than blindly replace.
	let op = fdbAction(entries, next);
	if (op == 'add') {
		try { fdb('add', next); }
		catch (err) {
			op = fdbAction(query('bridge -j fdb show'), next);
			if (op == 'add')
				die(err.message);
		}
	}
	if (op == 'reuse')
		return;
	if (op == 'conflict')
		die('已保留冲突的静态或受保护 FDB 表项 ' + next.bridge + ' ' + next.mac +
			(next.vlan != null ? ' VLAN ' + next.vlan : ''));
	if (op == 'replace')
		fdb('replace', next);
	if (!localEntry(query('bridge -j fdb show'), next))
		die('未确认本地 FDB 表项 ' + next.bridge + ' ' + next.mac);
	state.fdb = next;
	save();
}

export function announce(cfg) {
	run([ 'arping', '-q', '-U', '-c', '1', '-I', 'ha-lan', split(cfg.gateway.ipaddr, '/')[0] ]);
}
