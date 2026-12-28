// Mutations stay in the caller's private UCI cursor until explicitly committed.
const sections = [
	[ 'network', 'ha_lan', 'device' ],
	[ 'network', 'lan_share', 'interface' ],
	[ 'dhcp', 'lan_share', 'dhcp' ]
];

function members(value) {
	if (type(value) == 'array')
		return value;
	return value ? split(trim(value), /[ \t]+/) : [];
}

// Traverse from the management device to its lower devices only. Two
// independent VLANs sharing a physical parent must not protect each other.
export function protection(c, live) {
	let edges = {}, owners = {};
	function edge(from, to) {
		if (to)
			push(edges[from] ??= [], to);
	}

	c.foreach('network', 'interface', s => {
		let name = s['.name'], runtime = live?.[name];
		for (let dev in [...members(s.device), ...members(s.ifname), runtime?.device, runtime?.l3_device]) {
			if (!dev)
				continue;
			edge('@' + name, dev);
			push(owners[dev] ??= [], name);
		}
	});
	c.foreach('network', 'device', s => {
		if (s.name)
			for (let dev in [...members(s.ifname), ...members(s.ports)])
				edge(s.name, dev);
	});
	c.foreach('network', 'bridge-vlan', s => {
		if (s.device)
			for (let port in members(s.ports))
				edge(s.device, split(port, ':')[0]);
	});

	return function(base, device) {
		let blocked = {}, seen = {}, pending = ['@' + base, device];
		while (length(pending)) {
			let ref = pop(pending);
			if (!ref || seen[ref])
				continue;
			seen[ref] = true;
			if (substr(ref, 0, 1) == '@')
				blocked[substr(ref, 1)] = 'dependency';
			for (let next in edges[ref])
				push(pending, next);
			let vlan = match(ref, /^(.+)\.[0-9]+$/);
			if (vlan)
				push(pending, vlan[1]);
		}
		// An alias of a protected interface is also unsafe. Do not follow
		// the other devices of an alias back into unrelated networks.
		let refs = [...keys(seen), 'lo', '@lo', '@loopback', 'ha-lan', '@lan_share', '@ha_backup'];
		for (let i = 0; i < length(refs); i++)
			for (let name in owners[refs[i]]) {
				if (!blocked[name]) {
					blocked[name] = 'dependency';
					push(refs, '@' + name);
				}
			}
		for (let name in ['lo', 'loopback', 'lan_share', 'ha_backup'])
			blocked[name] = 'reserved';
		blocked[base] = 'management';
		return blocked;
	};
}

// Check again against the current UCI contents, even if the daemon already
// validated this snapshot before waiting for its turn in the execution queue.
export function applicable(c, cfg, errors, live) {
	let zone;
	if (cfg.gateway) {
		let zones = [];
		c.foreach('firewall', 'zone', s => {
			if (index(members(s.network), cfg.interface) >= 0)
				push(zones, s['.name']);
		});
		zone = length(zones) == 1 ? zones[0] : null;
		if (!zone)
			push(errors, '基础接口所属防火墙区域不存在或不唯一');
	}

	let networks = [];
	let guard = protection(c, live);
	let blocked = guard(cfg.interface, cfg.device);
	// A reload can still be draining the old queue after the user picked
	// a new management interface. Both paths must survive that demotion.
	let next = c.get('routerha', 'main', 'interface');
	if (next && next != cfg.interface)
		blocked = { ...blocked, ...guard(next) };
	for (let name in cfg.networks) {
		let iface = c.get_all('network', name);
		if (blocked[name] || iface?.['.type'] != 'interface')
			push(errors, '不允许操作或找不到接口 ' + name);
		else
			push(networks, name);
	}
	return { ...cfg, zone, networks };
}

export function conflicts(c, owned) {
	let errors = [];
	if (c.get_all('network', 'ha_backup'))
		push(errors, 'network.ha_backup 已存在，请为 RouterHA 保留该动态接口名');
	for (let row in sections) {
		let s = c.get_all(row[0], row[1]);
		if (s && (!owned || s.routerha_managed !== '1' || s['.type'] != row[2]))
			push(errors, row[0] + '.' + row[1] + ' 已存在且无法确认归属');
	}

	c.foreach('network', 'device', s => {
		if (s.name == 'ha-lan' && s['.name'] != 'ha_lan')
			push(errors, '其他设备配置已占用 ha-lan');
	});
	c.foreach('network', 'interface', s => {
		if (s['.name'] != 'lan_share' && (s.device == 'ha-lan' || s.device == '@lan_share'))
			push(errors, '其他接口已使用 ha-lan 或 @lan_share');
	});
	c.foreach('dhcp', 'dhcp', s => {
		if (s.interface == 'lan_share' && s['.name'] != 'lan_share')
			push(errors, '其他 DHCP 配置已引用 lan_share');
	});

	c.foreach('firewall', 'zone', s => {
		let names = members(s.network);
		if (!owned && index(names, 'lan_share') >= 0)
			push(errors, '已有防火墙区域引用 lan_share');
	});

	return errors;
}

function same(a, b) {
	return a === b || (type(a) == 'array' && type(b) == 'array' && sprintf('%J', a) == sprintf('%J', b));
}

function put(c, pkg, id, key, value) {
	let old = c.get(pkg, id, key);
	if (same(old, value))
		return;
	if (!(value == null ? c.delete(pkg, id, key) : c.set(pkg, id, key, value)))
		die('无法更新 ' + pkg + '.' + id + '.' + key);
}

function replaceSection(c, row, values) {
	let pkg = row[0], id = row[1], s = c.get_all(pkg, id);
	if (!s && !c.set(pkg, id, row[2]))
		die('无法创建 ' + pkg + '.' + id);

	values.routerha_managed = '1';
	for (let key in s)
		if (substr(key, 0, 1) != '.' && !exists(values, key))
			put(c, pkg, id, key, null);

	for (let key, value in values)
		put(c, pkg, id, key, value);
}

function membership(c, target) {
	// Preserve order and type of all unrelated firewall entries.
	let zones = c.get_all('firewall');
	for (let id, zone in zones) {
		if (zone['.type'] != 'zone')
			continue;
		let names = members(zone.network);
		let next = filter(names, n => n != 'lan_share');
		let count = length(names) - length(next);
		if (id == target) {
			if (count == 1)
				continue;
			push(next, 'lan_share');
		}
		else if (!count) {
			continue;
		}
		if (type(zone.network) == 'string')
			next = join(' ', next);
		put(c, 'firewall', id, 'network', length(next) ? next : null);
	}
}

export function stage(c, cfg, role, mode) {
	if (mode == 'cleanup') {
		membership(c, null);
		for (let row in sections) {
			let s = c.get_all(row[0], row[1]);
			if (s?.routerha_managed === '1' && s['.type'] == row[2] && !c.delete(row[0], row[1]))
				die('无法删除 ' + row[0] + '.' + row[1]);
		}
		return;
	}

	let disabled = role == 'BACKUP' ? '1' : null;
	if (mode == 'switch')
		for (let name in cfg.networks)
			put(c, 'network', name, 'disabled', disabled);

	if (!cfg.gateway)
		return;
	let gw = cfg.gateway;
	let current = c.get_all('network', 'lan_share');
	replaceSection(c, sections[0], {
		name: 'ha-lan', type: 'macvlan', ifname: cfg.device, mode: 'bridge', macaddr: gw.macaddr
	});
	replaceSection(c, sections[1], {
		device: 'ha-lan', proto: 'static', ipaddr: gw.ipaddr, ip6addr: gw.ip6addr ?? null,
		delegate: '0', metric: gw.metric, auto: current ? (current.auto ?? null) : '0', disabled
	});
	replaceSection(c, sections[2], { ...cfg.dhcp, interface: 'lan_share' });
	if (cfg.zone)
		membership(c, cfg.zone);
}
