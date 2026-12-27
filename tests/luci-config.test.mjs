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

test('configuration allows writing only RouterHA UCI and its fixed script path', () => {
	const menu = JSON.parse(read('root/usr/share/luci/menu.d/luci-app-routerha.json'));
	const acls = JSON.parse(read('root/usr/share/rpcd/acl.d/luci-app-routerha.json'));
	const entry = menu['admin/services/routerha'];
	assert.equal(entry.action.path, 'routerha/config');
	const acl = acls[entry.depends.acl[0]];
	assert.equal(acl.read.file, undefined);
	assert.deepEqual(acl.write, {
		uci: ['routerha'], file: { '/etc/routerha/custom.sh': ['read', 'write'] },
		ubus: { file: ['read', 'write'], routerha: ['check'] }
	});
});

// Native view with an in-memory UCI, permission checks and simulated input widgets.
// No network calls, host service access, script execution or filesystem writes.
async function setup(admin = true, offline = false) {
	const config = {
		main: { interface: 'lan', enabled: '1', cluster_id: 'aabbccddeeff0011' },
		gateway: { ipaddr: '192.0.2.1/24', macaddr: '02:00:00:00:01:01', ipv6: '0', ip6addr: 'fd42::1/64' },
		ipv4: { enabled: '1', start: '20' }, ipv6: { ra: 'server' },
		managed: { network: ['wan'] }, s1: { name: 'uhttpd' }, s2: { name: 'ddns' }
	};
	const fields = {}, calls = [], writes = [], parsed = [];
	const uci = {
		load() {},
		sections: () => ['lo', 'loopback', 'lan', 'lan_share', 'wan', 'backup', 'guest'].map(n => ({ '.name': n })),
		get: (pkg, sid, key) => key ? config[sid]?.[key] : config[sid],
		set: (...args) => writes.push(args),
		unset: (...args) => writes.push(args)
	};
	let map;
	class FormMap {
		constructor() { map = this; }
		async render() {}
		async parse() {
			parsed.push('main');
			for (const field of Object.values(fields))
				if (field.subsection)
					await field.parse('main');
		}
		section(type, sid) {
			return {
				tab() {},
				taboption(tab, kind, key, ...args) {
					const field = this.option(kind, key);
					if (kind === 'SectionValue') {
						field.subsection = map.section(...args);
						// LuCI delegates parse to each nested section even when the tab is hidden.
						field.parse = async () => { parsed.push(tab); };
					}
					return field;
				},
				cfgsections: () => ['s1', 's2'],
				option(type, key) {
					return fields[sid + '.' + key] = {
						values: [], value(v) { this.values.push(v); }, depends(...args) { this.dependency = args; },
						formvalue(id) { return this.input ?? (this.load ? this.load() : config[id]?.[key] ?? this.default); },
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
			return method === 'check' ? { mode: 'normal', protection: { lan: { lan: 'management', backup: 'dependency' }, wan: { wan: 'management' } }, warnings: ['<check>'] } : { routerha: {}, ddns: {}, uhttpd: {}, network: {} };
		} },
		ui: { Textarea: class {
			render() { return this; }
			getValue() { return 'echo "$1"\r\n'; }
		}, createHandlerFn: (_, fn) => fn },
		fs: { read: async path => { calls.push(path); if (offline) throw new Error('offline'); return ''; }, write: async (...args) => writes.push(args) }
	};
	const view = module('view/routerha/config', env);
	const output = await view.render(await view.load());
	let widget;
	async function openHook() {
		const field = fields['managed._script'];
		widget = field.renderWidget('managed', 0, await field.load());
		return widget;
	}
	return { config, fields, calls, writes, parsed, map, output, openHook, saveHook: () => widget.children[2].attrs.click() };
}

test('election mode hides all business tabs, skips their native parsing and preserves existing values', async () => {
	const { config, fields, writes, parsed, map, output } = await setup();
	const mode = fields['main.mode'];
	assert.deepEqual(mode.values, ['normal', 'election']);
	assert.equal(mode.formvalue('main'), 'normal');
	const tabs = ['gateway', 'dhcp', 'managed', 'services'];
	for (const tab of tabs)
		assert.deepEqual(fields['main._' + tab].dependency, ['mode', 'normal']);
	await map.parse();
	assert.deepEqual(parsed.splice(0), ['main', ...tabs]);

	mode.input = 'election';
	mode.onchange(null, 'main', mode.input);
	assert.equal(output.children[1].hidden, true);
	config.gateway = { ipv6: '1', metric: 'invalid' };
	config.s1.name = 'network';
	config.managed.network = ['lan', 'missing'];
	fields['ipv4._ipv4'].input = 'not a directive';
	const before = structuredClone(config);
	await map.parse();
	assert.deepEqual(parsed, ['main']);
	assert.deepEqual(writes, []);
	assert.deepEqual(config, before);

	mode.input = 'normal';
	mode.onchange(null, 'main', mode.input);
	assert.equal(output.children[1].hidden, false);
	await assert.rejects(map.parse(), /shared IPv4/);
});

test('election mode requires cluster and management link but no business sections or script', async () => {
	const { config, fields, calls, writes, parsed, map, openHook, saveHook } = await setup();
	await openHook();
	config.main.mode = 'election';
	for (const sid of ['gateway', 'ipv4', 'ipv6', 'managed'])
		delete config[sid];
	assert.equal(fields['ipv4._ipv6'].load(), '');
	await map.parse();
	assert.deepEqual(parsed, ['main']);
	await saveHook(); // An already-open editor may not write after a mode change.
	calls.length = 0;
	await saveHook();
	assert.deepEqual(calls, []);
	assert.deepEqual(writes, []);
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
	assert.deepEqual(fields['service.name'].values, ['ddns', 'uhttpd']);
	assert.equal(fields['main.enabled'].rmempty, false);
	assert.equal(fields['main.preempt'].rmempty, false);
	assert.equal(fields['main.preempt_delay'].retain, true);
	assert.deepEqual(fields['service.master'].values,
		['none', 'start', 'stop', 'restart', 'enable_start', 'enable_restart', 'disable_stop']);
	assert.deepEqual(fields['service.master'].values, fields['service.backup'].values);
	fields['main._generate'].onclick();
	assert.match(fields['main.cluster_id'].input, /^[0-9a-f]{16}$/);
});

test('DHCP edits are validated together and only the intended section changes', async () => {
	const { map, config, fields, writes } = await setup();
	await map.parse();
	assert.deepEqual(writes, []);
	config.gateway.ipv6 = '1';
	fields['ipv4._ipv4'].input = 'option limit 30\nlist dns 192.0.2.1';
	fields['ipv4._ipv6'].input = 'list dns fd42::1';
	await assert.rejects(map.parse(), /both DHCP/);
	assert.deepEqual(writes, []);
	config.ipv4.enabled = '0';
	await map.parse();
	assert.deepEqual(writes, [
		['routerha', 'ipv4', 'start'], ['routerha', 'ipv4', 'limit', '30'],
		['routerha', 'ipv4', 'dns', ['192.0.2.1']], ['routerha', 'ipv6', 'ra'],
		['routerha', 'ipv6', 'dns', ['fd42::1']]
	]);
});

test('invalid management and service selections are rejected before writing anything', async () => {
	const { config, map, writes } = await setup();
	for (const name of ['lan', 'loopback', 'lan_share', 'missing']) {
		config.managed.network = [name];
		await assert.rejects(map.parse(), /interface/);
	}
	config.managed.network = [];
	for (const name of ['routerha', 'dnsmasq', '../wan', 'ddns']) {
		config.s1.name = name;
		await assert.rejects(map.parse(), /service/);
	}
	assert.deepEqual(writes, []);
});

test('the root hook editor saves explicitly, separate from UCI parsing', async () => {
	const { map, fields, calls, writes, openHook, saveHook } = await setup();
	await map.parse();
	assert.equal(calls.length, 2);
	assert.equal((await openHook()).children[0].children[0], '/etc/routerha/custom.sh');
	await assert.rejects(map.parse(), /Save the script/);
	assert.equal(calls.at(-1), '/etc/routerha/custom.sh');
	assert.deepEqual(writes, []);
	await saveHook();
	assert.deepEqual(writes, [['/etc/routerha/custom.sh', 'echo "$1"\n', 0o700]]);
});

test('inline checklist protects dependencies and exposes a way to resolve a newly protected selection', async () => {
	const { map, fields, writes } = await setup();
	const list = fields['managed.network'];
	const rows = list.renderWidget().children;
	const boxes = rows.map(row => row.children[0].children[0]);
	assert.deepEqual(boxes.map(box => box.attrs.value), ['lan', 'wan', 'backup', 'guest']);
	assert.deepEqual(boxes.map(box => box.disabled), [true, false, true, false]);
	assert.equal(boxes[1].checked, true);
	const base = fields['main.interface'];
	base.input = 'wan';
	base.onchange(null, 'main', 'wan');
	assert.equal(boxes[1].disabled, true);
	assert.equal(boxes[0].disabled, false);
	await assert.rejects(map.parse(), /Deselect.*wan/);
	const clear = rows[1].children[1];
	assert.equal(clear.hidden, false);
	clear.attrs.click();
	boxes[3].checked = true;
	await map.parse();
	await list.parse('managed');
	assert.deepEqual(writes, [['routerha', 'managed', 'network', ['guest']]]);
});

test('read-only views cannot fetch the script or enable protected choices', async () => {
	const { fields, calls, openHook } = await setup(false);
	assert.equal((await openHook()).tag, 'p');
	assert.deepEqual(calls, ['rc.list']);
	assert.ok(fields['managed.network'].renderWidget().children.every(row => row.children[0].children[0].disabled));
});

test('unavailable checks and file reads cannot enable interfaces or overwrite the script', async () => {
	const { fields, writes, map, openHook } = await setup(true, true);
	assert.equal((await openHook()).tag, 'p');
	const rows = fields['managed.network'].renderWidget().children;
	assert.ok(rows.every(row => row.children[0].children[0].disabled));
	await assert.rejects(map.parse(), /check unavailable/);
	assert.deepEqual(writes, []);
});
