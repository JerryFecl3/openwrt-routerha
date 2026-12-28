import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

const read = path => readFileSync(new URL('../package/luci-app-routerha/' + path, import.meta.url), 'utf8');
const module = (path, env) => new Function(...Object.keys(env), read('htdocs/luci-static/resources/' + path + '.js'))(...Object.values(env));
const baseclass = { extend: obj => obj };
const dhcp = module('routerha/dhcp', { baseclass, _: s => s });

test('native DHCP option/list fragments round trip without internal metadata', () => {
	const items = { start: '10', dhcp_option: [ '3,192.0.2.1', '15,lab.example' ], domain: "client's lab" };
	const fragment = dhcp.format({ '.type': 'dhcp', '.index': 1, enabled: '1', ...items });
	assert.deepEqual({ ...dhcp.parse(fragment, 'IPv4') }, items);
	assert.deepEqual({ ...dhcp.parse('option ra "server" # comment\nlist dns fd42::1', 'IPv6') },
		{ ra: 'server', dns: ['fd42::1'] });
	for (const line of ['config dhcp x', 'option interface lan', 'option __proto__ a', 'option enabled 0',
		'list routerha_managed 0', 'option ra server', 'list a 1\noption a 2', 'option a 1\noption a 2',
		"option a 'unterminated", 'option dhcpv4 disabled', 'option ignore 0', 'option instance dnsmasq'])
		assert.throws(() => dhcp.parse(line, 'IPv4'), /Invalid or reserved/);
});

test('configuration allows writing only RouterHA UCI and two fixed script paths', () => {
	const menu = JSON.parse(read('root/usr/share/luci/menu.d/luci-app-routerha.json'));
	const acls = JSON.parse(read('root/usr/share/rpcd/acl.d/luci-app-routerha.json'));
	const entry = menu['admin/services/routerha'];
	assert.equal(entry.action.path, 'routerha/config');
	const acl = acls[entry.depends.acl[0]];
	assert.equal(acl.read.file, undefined);
	assert.deepEqual(acl.write, {
		uci: ['routerha'], file: { '/etc/routerha/master.sh': ['read', 'write'], '/etc/routerha/backup.sh': ['read', 'write'] },
		ubus: { file: ['read', 'write'], routerha: ['check'] }
	});
});

// Native view with an in-memory UCI, permission checks and simulated input widgets.
// No network calls, host service access, script execution or filesystem writes.
async function setup(admin = true, offline = false) {
	const config = {
		main: { interface: 'lan', enabled: '1', gateway: '1', interfaces: '1', services: '1', scripts: '1', cluster_id: 'aabbccddeeff0011' },
		gateway: { ipaddr: '192.0.2.1/24', macaddr: '02:00:00:00:01:01', ipv6: '0', ip6addr: 'fd42::1/64' },
		ipv4: { enabled: '1', start: '20' }, ipv6: { ra: 'server' },
		managed: { network: ['wan'] }, s1: { name: 'uhttpd' }, s2: { name: 'ddns' }
	};
	const fields = {}, tabs = {}, calls = [], writes = [], parsed = [], validated = [], notices = [];
	const files = { '/etc/routerha/master.sh': 'exit 0\n', '/etc/routerha/backup.sh': 'exit 0\n' };
	const uci = {
		load() {},
		unload(pkg) { calls.push('unload ' + pkg); },
		sections: () => ['lo', 'loopback', 'lan', 'lan_share', 'wan', 'backup', 'guest'].map(n => ({ '.name': n })),
		get: (pkg, sid, key) => key ? config[sid]?.[key] : config[sid],
		set: (...args) => writes.push(args),
		unset: (...args) => writes.push(args)
	};
	let map;
	class FormMap {
		data = uci;
		root = { closest() { return {}; } };
		constructor(name, title, description) { map = this; this.header = [title, description]; }
		async render() { return this.header; }
		async save(callback) {
			await this.parse();
			await callback?.();
			calls.push('uci.save');
		}
		async parse() {
			parsed.push('main');
			for (const field of Object.values(fields))
				if (field.subsection)
					await field.parse('main');
		}
		section(type, sid) {
			return {
				map,
				tab(key) { tabs[key] = []; },
				taboption(tab, kind, key, ...args) {
					tabs[tab].push(key);
					const field = this.option(kind, key, ...args);
					if (kind === 'SectionValue') {
						field.subsection = map.section(...args);
						// LuCI delegates parse to each nested section.
						field.parse = async () => { parsed.push(tab); };
					}
					return field;
				},
				cfgsections: () => ['s1', 's2'],
				option(type, key, title, description) {
					return fields[sid + '.' + key] = {
						title, description,
						values: [], value(v) { this.values.push(v); }, depends(...args) { this.dependency = args; },
						cfgvalue(id, value) {
							if (arguments.length === 2)
								this.initial = value;
							if (key === '_MASTER' || key === '_BACKUP')
								return this.initial;
							return this.load ? this.load() : config[this.ucisection ?? id]?.[key];
						},
						formvalue(id) { return this.input ?? this.cfgvalue(id) ?? this.default; },
						async parse(id) { validated.push(id + '.' + key); },
						renderWidget() { return { tag:'input' }; },
						getUIElement() { return { setValue: v => { this.input = v; } }; }, triggerValidation() {}
					};
				}
			};
		}
	}
	const env = {
		uci, dhcp, form: { Map: FormMap, SectionValue: 'SectionValue' }, view: baseclass, _: s => s,
		L: { resolveDefault: (p, fallback) => p.catch(() => fallback), url: (...args) => args.join('/'),
			hasViewPermission: () => admin, toArray: v => v == null ? [] : [].concat(v) },
		E: (tag, attrs, children) => ({tag, attrs, children, style: {}}),
		rpc: { declare: ({ object, method }) => async () => {
			calls.push(object + '.' + method);
			if (offline && method === 'check') throw new Error('offline');
			return method === 'check' ? { protection: { lan: { lan: 'management', backup: 'dependency' }, wan: { wan: 'management' } }, warnings: ['<check>'] } : { routerha: {}, ddns: {}, uhttpd: {}, network: {} };
		} },
		ui: { addNotification: (_, message) => notices.push(message.children.join('')) },
		fs: { read: async path => {
			calls.push(path);
			if (offline === 'denied')
				throw Object.assign(new Error('denied'), { name: 'PermissionError' });
			if (offline)
				throw new Error('offline');
			return files[path];
		}, write: async (...args) => {
			files[args[0]] = args[1];
			writes.push(args);
		} }
	};
	const view = module('view/routerha/config', env);
	const output = await view.render(await view.load());
	async function openHook(role = 'MASTER') {
		const field = fields['main._' + role];
		field.cfgvalue('main', await field.load());
		delete field.input;
		return field.renderWidget('main', 0, field.cfgvalue('main'));
	}
	return { config, fields, tabs, calls, writes, parsed, validated, map, output, openHook,
		files, fs: env.fs, notices, save: () => view.handleSave() };
}

test('tab switches never hide their settings, only dependent fields collapse and retain saved values', async () => {
	const { config, fields, tabs, writes, parsed, map } = await setup();
	assert.deepEqual(Object.keys(tabs), ['cluster', 'gateway', 'interfaces', 'services', 'scripts']);
	assert.deepEqual(tabs.gateway, ['gateway', '_gateway', '_ipv4', '_ipv6']);
	assert.deepEqual(tabs.interfaces, ['interfaces', '_managed']);
	assert.deepEqual(tabs.services, ['services', '_services']);
	assert.deepEqual(tabs.scripts, ['scripts', '_MASTER', '_BACKUP']);
	assert.equal(fields['main.mode'], undefined);
	for (const controls of Object.values(tabs)) {
		const flag = fields['main.' + controls[0]];
		assert.equal(flag.default, '0');
	}
	const conditional = {
		'main.preempt_delay': 'preempt', 'ipv4._ipv4': 'enabled',
		'ipv6.ip6addr': 'ipv6', 'ipv6._ipv6': 'ipv6'
	};
	for (const [name, field] of Object.entries(fields))
		if (!(name in conditional))
			assert.equal(field.dependency, undefined, name);
	for (const [name, key] of Object.entries(conditional)) {
		assert.deepEqual(fields[name].dependency, [key, '1'], name);
		assert.equal(fields[name].retain, true, name);
	}
	await map.parse();
	assert.deepEqual(parsed.splice(0), ['main', 'gateway', 'gateway', 'gateway', 'interfaces', 'services']);
	for (const key of ['gateway', 'interfaces', 'services', 'scripts'])
		config.main[key] = '0';
	config.gateway = { ipv6: '1', metric: 'invalid' };
	config.s1.name = 'network';
	config.managed.network = ['lan', 'missing'];
	const before = structuredClone(config);
	await map.parse();
	assert.deepEqual(parsed, ['main', 'gateway', 'gateway', 'gateway', 'interfaces', 'services']);
	assert.deepEqual(writes, []);
	assert.deepEqual(config, before);
	config.main.gateway = '1';
	await assert.rejects(map.parse(), /shared IPv4/);
	config.main.gateway = '0';
	config.main.services = '1';
	await assert.rejects(map.parse(), /unavailable or protected/);
	config.main.services = '0';
	config.main.interfaces = '1';
	await assert.rejects(map.parse(), /Deselect/);
});

test('inactive scripts can be saved with the form without enabling any module', async () => {
	const { config, fields, writes, parsed, map, openHook, save } = await setup();
	await openHook();
	fields['main._MASTER'].input = 'echo "$1"\r\n';
	for (const key of ['gateway', 'interfaces', 'services', 'scripts'])
		config.main[key] = '0';
	for (const sid of ['gateway', 'ipv4', 'ipv6', 'managed'])
		delete config[sid];
	assert.equal(fields['ipv6._ipv6'].load(), '');
	await map.parse();
	assert.deepEqual(writes, []);
	await save();
	assert.deepEqual(writes, [['/etc/routerha/master.sh', 'echo "$1"\n', 0o700]]);
	await map.parse();
	assert.ok(parsed.includes('main'));
	config.main.interface = 'missing';
	await assert.rejects(map.parse(), /heartbeat interface/);
	config.main.cluster_id = '';
	await assert.rejects(map.parse(), /cluster ID/);
});

test('editor exposes admin checks, stable switches, protected choices and ordered service actions', async () => {
	const { fields, calls, output } = await setup();
	assert.deepEqual(calls, ['routerha.check', 'rc.list']);
	assert.ok(JSON.stringify(output).includes('<check>'));
	assert.deepEqual((await setup(false)).calls, ['rc.list']);
	assert.deepEqual(fields['main.interface'].values, ['lan', 'wan', 'backup', 'guest']);
	assert.deepEqual(fields['service.name'].values, ['', 'ddns', 'uhttpd']);
	assert.equal(fields['main.enabled'].rmempty, false);
	assert.equal(fields['main.preempt'].rmempty, false);
	assert.equal(fields['main.preempt_delay'].default, '10');
	assert.deepEqual(fields['service.master'].values,
		['none', 'start', 'stop', 'restart', 'enable_start', 'enable_restart', 'disable_stop']);
	assert.deepEqual(fields['service.master'].values, fields['service.backup'].values);
	const timeout = fields['service.start_timeout'];
	assert.equal(timeout.placeholder, '10');
	for (const value of ['', '1', '10', '45', '60'])
		assert.equal(timeout.validate('s1', value), true);
	for (const value of ['0', '01', '61', '2.2', '-4', 'junk'])
		assert.notEqual(timeout.validate('s1', value), true);
	fields['main.cluster_id'].renderWidget().children[1].attrs.click();
	assert.match(fields['main.cluster_id'].input, /^[0-9a-f]{16}$/);
});

test('gateway groups keep their UCI bindings and validate ULA against the full input', async () => {
	const { fields } = await setup();
	const grouped = Object.keys(fields).filter(k => /^(gateway|ipv4|ipv6)\./.test(k));
	assert.deepEqual(grouped, [
		'gateway.macaddr', 'gateway.metric', 'ipv4.ipaddr', 'ipv4.enabled', 'ipv4._ipv4',
		'ipv6.ipv6', 'ipv6.ip6addr', 'ipv6._ipv6'
	]);
	for (const key of ['ipv4.ipaddr', 'ipv6.ipv6', 'ipv6.ip6addr'])
		assert.equal(fields[key].ucisection, 'gateway');
	const address = fields['ipv6.ip6addr'];
	assert.equal(address.datatype, 'cidr6');
	for (const value of ['fd42:100::1/64', 'FC00::1/128']) {
		address.input = value;
		assert.equal(address.validate('ipv6', value.split('/')[1]), true);
	}
	for (const value of ['fe80::1/64', '2001:db8::1/64', 'fd42::1/0']) {
		address.input = value;
		assert.match(address.validate('ipv6', '64'), /static ULA/);
	}
});

test('hidden DHCP editors do not block saving or replace existing settings', async () => {
	const { fields, config, map, writes } = await setup();
	config.ipv4.enabled = config.gateway.ipv6 = '0';
	fields['ipv4._ipv4'].input = fields['ipv6._ipv6'].input = 'invalid';
	await map.parse();
	assert.deepEqual(writes, []);
	config.gateway.ipv6 = '1';
	await assert.rejects(map.parse(), /IPv6.*Invalid/);
	config.gateway.ipv6 = '0';
	config.ipv4.enabled = '1';
	await assert.rejects(map.parse(), /IPv4.*Invalid/);
	assert.deepEqual(writes, []);
});

test('DHCP edits are validated together and only the intended section changes', async () => {
	const { map, config, fields, writes } = await setup();
	await map.parse();
	assert.deepEqual(writes, []);
	config.gateway.ipv6 = '1';
	fields['ipv4._ipv4'].input = 'option limit 30\nlist dns 192.0.2.1';
	fields['ipv6._ipv6'].input = 'list dns fd42::1';
	await assert.rejects(map.parse(), /both DHCP/);
	assert.deepEqual(writes, []);
	config.ipv4.enabled = '0';
	await map.parse();
	assert.deepEqual(writes, [
		['routerha', 'ipv6', 'ra'],
		['routerha', 'ipv6', 'dns', ['fd42::1']]
	]);
});

test('inactive fields can be prepared without validating unchanged values or enabling the module', async () => {
	const { map, config, fields, validated, writes } = await setup();
	for (const key of ['enabled', 'gateway', 'preempt', 'services', 'interfaces'])
		config.main[key] = '0';
	config.ipv4.enabled = '1';
	config.gateway.ipv6 = '1';
	config.gateway.metric = 'invalid';
	config.s1.name = 'network';
	for (const [name, sid, value] of [['gateway.metric', 'gateway', '12'], ['ipv6.ip6addr', 'ipv6', 'fd42::5/64'],
		['service.name', 's1', 'uhttpd']]) {
		await fields[name].parse(sid);
		fields[name].input = value;
		await fields[name].parse(sid);
		delete fields[name].input;
	}
	assert.deepEqual(validated, ['gateway.metric', 'ipv6.ip6addr', 's1.name']);
	fields['ipv4._ipv4'].input = 'not a directive';
	await assert.rejects(map.parse(), /Invalid or reserved/);
	assert.deepEqual(writes, []);
	fields['ipv4._ipv4'].input = 'option start 55';
	fields['ipv6._ipv6'].input = 'option ra disabled';
	await map.parse();
	assert.deepEqual(writes, [
		['routerha', 'ipv4', 'start', '55'],
		['routerha', 'ipv6', 'ra', 'disabled']
	]);
});

test('invalid management and service selections are rejected before writing anything', async () => {
	const { config, map, writes } = await setup();
	for (const name of ['lan', 'loopback', 'lan_share', 'missing']) {
		config.managed.network = [name];
		await assert.rejects(map.parse(), /interface/);
	}
	config.managed.network = [];
	for (const name of ['routerha', 'dnsmasq', '../wan', 'ddns', 'unknown', '']) {
		config.s1.name = name;
		await assert.rejects(map.parse(), /service/i);
	}
	assert.deepEqual(writes, []);
});

test('only footer saves write changed scripts, including clearing a file, without storing script content in UCI', async () => {
	const { map, fields, files, writes, calls, openHook, save } = await setup();
	assert.match(fields['main.scripts'].description, /15 seconds.*UCI rollback/);
	const master = await openHook('MASTER'), backup = await openHook('BACKUP');
	assert.match(master.children[0].children[0], /waits 1 second.*after gateway.*before MASTER service/);
	assert.match(backup.children[0].children[0], /after network teardown.*before BACKUP service.*Startup.*shutdown/);
	assert.equal(master.children[2].children[0], '/etc/routerha/master.sh');
	assert.equal(backup.children[2].children[0], '/etc/routerha/backup.sh');
	assert.doesNotMatch(JSON.stringify([master, backup]), /button/i);
	fields['main._MASTER'].input = 'echo "$1"\r\n';
	fields['main._BACKUP'].input = 'exit 0\r\n';
	await map.parse();
	await map.save(null);
	assert.deepEqual(writes, []);
	await save();
	await save();
	assert.deepEqual(writes, [['/etc/routerha/master.sh', 'echo "$1"\n', 0o700]]);
	fields['main._BACKUP'].input = '';
	await save();
	assert.equal(files['/etc/routerha/backup.sh'], '');
	assert.equal(writes.length, 2);
	await map.reset();
	assert.equal(calls.at(-1), 'unload routerha');
	assert.equal(writes.length, 2);
});

test('invalid configuration or a conflict on the second file prevents both script writes and UCI save', async () => {
	const { map, config, files, fields, writes, calls, openHook, save } = await setup();
	for (const role of ['MASTER', 'BACKUP']) {
		await openHook(role);
		fields['main._' + role].input = 'echo ' + role;
	}
	config.main.cluster_id = '';
	await assert.rejects(save(), /cluster ID/);
	config.main.cluster_id = '0123456789abcdef';
	const parse = map.parse;
	map.parse = async () => { throw new Error('Invalid address'); };
	await assert.rejects(save(), /Invalid address/);
	map.parse = parse;
	files['/etc/routerha/backup.sh'] = 'external edit';
	await assert.rejects(save(), /BACKUP.*changed/);
	assert.deepEqual(writes, []);
	assert.equal(calls.includes('uci.save'), false);
	assert.equal(fields['main._BACKUP'].input, 'echo BACKUP');
});

test('a partial file write blocks apply, reports the completed file, and retries the failed one only', async () => {
	const { fs, fields, writes, calls, openHook, save, notices } = await setup();
	for (const role of ['MASTER', 'BACKUP']) {
		await openHook(role);
		fields['main._' + role].input = 'echo ' + role;
	}
	const write = fs.write;
	fs.write = async (...args) => {
		if (args[0].endsWith('backup.sh'))
			throw new Error('disk full');
		return write(...args);
	};
	await assert.rejects(save(), /BACKUP.*disk full/);
	assert.equal(calls.includes('uci.save'), false);
	assert.match(notices[0], /MASTER/);
	fs.write = write;
	await save();
	assert.deepEqual(writes, [['/etc/routerha/master.sh', 'echo MASTER', 0o700], ['/etc/routerha/backup.sh', 'echo BACKUP', 0o700]]);
	assert.equal(calls.at(-1), 'uci.save');
});

test('read-only or unreadable files never become a blank write, even when saving another tab', async () => {
	for (const [admin, offline] of [[false, false], [true, 'denied']]) {
		const { config, fields, writes, calls, openHook, save } = await setup(admin, offline);
		config.main.interfaces = '0';
		const message = await openHook();
		assert.match(message.children[2], admin ? /sign out/ : /write access/);
		fields['main._MASTER'].input = '';
		await save();
		assert.deepEqual(writes, []);
		if (!admin)
			assert.ok(!calls.some(call => call.endsWith('.sh')));
	}
});

test('gateway and numeric validators agree with the daemon on host prefixes and whole numbers', async () => {
	const { fields } = await setup();
	const ip = fields['ipv4.ipaddr'];
	for (const addr of ['192.0.2.0/24', '192.0.2.255/24', '192.0.2.1/31', '127.1.2.3/24', '192.0.2.1/024']) {
		ip.input = addr;
		assert.match(ip.validate('ipv4'), /host address/);
	}
	for (const addr of ['192.0.2.1/24', '10.0.1.0/23', '10.0.0.2/30']) {
		ip.input = addr;
		assert.equal(ip.validate('ipv4'), true);
	}
	for (const name of ['main.priority', 'main.preempt_delay', 'gateway.metric']) {
		for (const value of ['01', '1.5', '-0', '3e2'])
			assert.notEqual(fields[name].validate('main', value), true);
		assert.equal(fields[name].validate('main', '120'), true);
	}
});

test('invalid DHCP modes and out-of-bounds address pools fail before saving', async () => {
	for (const key of ['ra', 'dhcpv6', 'ndp']) {
		assert.throws(() => dhcp.parse('option ' + key + ' bogus', 'IPv6'), /server, relay/);
		assert.throws(() => dhcp.parse('list ' + key + ' server', 'IPv6'), /server, relay/);
	}
	for (const text of ['list start 100', 'option start 0', 'option limit -1', 'option limit 12.3'])
		assert.throws(() => dhcp.parse(text, 'IPv4'), /positive integer/);
	const { fields, writes, calls, save } = await setup();
	fields['ipv4._ipv4'].input = 'option start 100\noption limit 156';
	await assert.rejects(save(), /exceeds the subnet/);
	assert.equal(calls.includes('uci.save'), false);
	assert.deepEqual(writes, []);
	fields['ipv4._ipv4'].input = 'option start 100\noption limit 155';
	await save();
	assert.equal(calls.at(-1), 'uci.save');
});

test('protected selections can only be unchecked, without a separate button', async () => {
	const { map, fields, writes } = await setup();
	const list = fields['managed.network'];
	const rows = list.renderWidget().children;
	assert.ok(rows.every(row => row.tag === 'label' && !row.children.some(c => c.tag === 'button')));
	const boxes = rows.map(row => row.children[0]);
	assert.deepEqual(boxes.map(box => box.attrs.value), ['lan', 'wan', 'backup', 'guest']);
	assert.deepEqual(boxes.map(box => box.disabled), [true, false, true, false]);
	assert.equal(boxes[1].checked, true);
	const base = fields['main.interface'];
	base.input = 'wan';
	base.onchange(null, 'main', 'wan');
	assert.equal(boxes[1].disabled, false);
	assert.match(rows[1].children[2].textContent, /Uncheck to remove/);
	assert.equal(boxes[0].disabled, false);
	await assert.rejects(map.parse(), /Deselect.*wan/);
	boxes[1].checked = false;
	boxes[1].attrs.change();
	assert.equal(boxes[1].disabled, true);
	assert.doesNotMatch(rows[1].children[2].textContent, /Uncheck to remove/);
	boxes[3].checked = true;
	await map.parse();
	await list.parse('managed');
	assert.deepEqual(writes, [['routerha', 'managed', 'network', ['guest']]]);
});

test('read-only views cannot fetch the script or enable protected choices', async () => {
	const { fields, calls, openHook } = await setup(false);
	assert.equal((await openHook()).tag, 'p');
	assert.deepEqual(calls, ['rc.list']);
	assert.ok(fields['managed.network'].renderWidget().children.every(row => row.children[0].disabled));
});

test('an outdated file ACL offers sign-in guidance without an empty editor or write button', async () => {
	const { openHook, writes } = await setup(true, 'denied');
	for (const role of ['MASTER', 'BACKUP']) {
		const message = await openHook(role);
		assert.equal(message.tag, 'p');
		assert.match(message.children[2], /sign out of LuCI/);
		assert.equal(message.children[0].children[0], '/etc/routerha/' + role.toLowerCase() + '.sh');
	}
	assert.deepEqual(writes, []);
});

test('unavailable checks and file reads cannot enable interfaces or overwrite the script', async () => {
	const { fields, writes, map, openHook } = await setup(true, true);
	assert.equal((await openHook()).tag, 'p');
	const rows = fields['managed.network'].renderWidget().children;
	assert.ok(rows.every(row => row.children[0].disabled));
	await assert.rejects(map.parse(), /check unavailable/);
	assert.deepEqual(writes, []);
});
