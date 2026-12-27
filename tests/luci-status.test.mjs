import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

const read = path => readFileSync(new URL('../package/luci-app-routerha/' + path, import.meta.url), 'utf8');
const json = path => JSON.parse(read('root/usr/share/' + path + '/luci-app-routerha.json'));
const local = { ip: '192.0.2.9', hostname: 'Local', priority: 98, role: 'BACKUP', preempt: true };
const peer = { ...local, hostname: '<img src=x>', ip: '192.0.2.10', role: 'MASTER', last_seen_ms: 700, seq: 41 };
const snapshot = { state: 'running', local, peers: [peer], alerts: [] };

// Exercise the LuCI modules with an in-memory RPC endpoint and text-only DOM.
function setup(allowed = true) {
	const ctx = { data: snapshot, reads: 0, polls: [] };
	const baseclass = { extend: obj => obj };
	const bindings = {
		baseclass, view: baseclass, _: s => s, L: { url: (...args) => '/' + args.join('/') },
		poll: { add: (fn, interval) => { assert.equal(interval, 5); ctx.polls.push(fn); } },
		dom: { content: (node, value) => { node.children = [value]; } },
		E(tag, attrs, children) {
			assert.ok(Array.isArray(children), 'Render dynamic content as text children');
			return { tag, attrs, children };
		},
		rpc: { declare({ object, method }) {
			if (object === 'session' && method === 'access')
				return async (...args) => allowed && args.join('.') === 'ubus.routerha.status';
			assert.equal(object + '.' + method, 'routerha.status');
			return async () => {
				ctx.reads++;
				if (ctx.data instanceof Error) throw ctx.data;
				return ctx.data;
			};
		} }
	};
	function load(path) {
		return new Function(...Object.keys(bindings), read('htdocs/luci-static/resources/' + path + '.js'))(...Object.values(bindings));
	}
	bindings.ha = load('routerha/status');
	ctx.home = load('view/status/include/36_routerha');
	ctx.page = load('view/status/routerha');
	ctx.summary = async () => {
		if (ctx.home.panel)
			await ctx.polls.at(-1)();
		return JSON.stringify(ctx.home.render(await ctx.home.load()));
	};
	return ctx;
}

test('menu and overview require read access only', async () => {
	const entry = json('luci/menu.d')['admin/status/routerha'];
	assert.equal(entry.action.path, 'status/routerha');
	const acl = json('rpcd/acl.d')[entry.depends.acl[0]];
	assert.deepEqual(acl.read, { ubus: { routerha: ['status'] } });
	assert.equal(acl.write, undefined);
	const ctx = setup(false);
	assert.equal(await ctx.summary(), 'null');
	assert.equal(ctx.reads, 0);
});

test('overview shows the member table without the summary or a link', async () => {
	const ctx = setup();
	ctx.data = { ...snapshot, execution: { current: 'MASTER', pending: 'BACKUP' },
		gateway: { ipaddr: '192.0.2.1/24', up: true }, alerts: ['switch in progress'] };
	const brief = await ctx.summary();
	for (const item of ['Hostname', local.ip, 'BACKUP', peer.ip, peer.hostname, 'MASTER', '#41', 'switch in progress'])
		assert.ok(brief.includes(item));
	assert.doesNotMatch(brief, /href|Visible nodes|Shared gateway|Local role/);
	const detail = JSON.stringify(ctx.page.render(await ctx.page.load()));
	for (const item of [peer.hostname, '0.7 s', 'Pending action', 'Last result'])
		assert.ok(detail.includes(item));
	assert.equal(ctx.page.handleSaveApply, null);
});

test('startup, no master, multiple masters and blocked startup are distinct', async () => {
	const ctx = setup();
	ctx.data = { ...snapshot, peers: [], startup_remaining_ms: 2500 };
	assert.match(await ctx.summary(), /Startup delay/);
	ctx.data = { ...snapshot, peers: [] };
	assert.match(await ctx.summary(), /No master visible/);
	ctx.data = { ...snapshot, local: { ...local, role: 'MASTER' }, master_ip: peer.ip };
	assert.match(await ctx.summary(), /Multiple masters visible/);
	ctx.data = { state: 'blocked', alerts: ['DHCP conflict'] };
	assert.match(await ctx.summary(), /DHCP conflict/);
	ctx.data = { state: 'disabled', alerts: [] };
	assert.match(await ctx.summary(), /RouterHA is disabled/);
});

test('failed reads clear stale roles, polling recovers without reloading', async () => {
	const ctx = setup();
	const view = ctx.page.render(await ctx.page.load());
	for (const failure of [new Error('RPC unavailable'), {}, { ...snapshot, peers: [null] }]) {
		ctx.data = failure;
		await ctx.polls[0]();
		assert.doesNotMatch(JSON.stringify(view), /BACKUP|MASTER/);
		assert.match(await ctx.summary(), /status unavailable/);
	}
	ctx.data = snapshot;
	await ctx.polls[0]();
	assert.match(JSON.stringify(view), /BACKUP/);
});

test('details show observed resources and all alerts, overview stays compact', async () => {
	const ctx = setup();
	ctx.data = { ...snapshot, alerts: ['First warning', 'Second warning'],
		execution: { protection_remaining_ms: 1700, pending: 'BACKUP' },
		resources: [{ name: 'lan_share', state: 'down' }] };
	const brief = await ctx.summary();
	assert.match(brief, /First warning/);
	assert.doesNotMatch(brief, /Second warning|lan_share/);
	const detail = JSON.stringify(ctx.page.render(await ctx.page.load()));
	for (const item of ['First warning', 'Second warning', 'lan_share', '1.7 s'])
		assert.ok(detail.includes(item));
});

test('the status page shows active modules and only available resources and actions', async () => {
	const ctx = setup();
	ctx.data = { ...snapshot, modules: { services: true, scripts: true }, resources: [], execution: {
		current: 'BACKUP', pending: 'MASTER', protection_remaining_ms: 1700, last_result: 'MASTER OK'
	} };
	delete ctx.data.gateway;
	const page = ctx.page.render(await ctx.page.load());
	const brief = await ctx.summary();
	const detail = JSON.stringify(page);
	assert.doesNotMatch(brief, /Enabled modules|Shared gateway|Local resources|href/);
	assert.match(brief, /Hostname/);
	assert.doesNotMatch(detail, /Simulated|Election only|Shared gateway|Local resources/);
	for (const item of ['Service control', 'Advanced scripts', 'Local transitions', '1.7 s', 'MASTER OK', peer.hostname])
		assert.ok(detail.includes(item));
	ctx.data.gateway = { ipaddr: '192.0.2.1/24', up: true };
	ctx.data.resources = [{ name: 'lan_share', state: 'up' }];
	await ctx.polls[0]();
	assert.match(JSON.stringify(page), /Shared gateway on this node/);
	delete ctx.data.gateway;
	ctx.data.execution = null;
	ctx.data.modules = {};
	ctx.data.resources = [];
	await ctx.polls[0]();
	assert.doesNotMatch(JSON.stringify(page), /Local transitions|Shared gateway|Advanced scripts/);
	assert.match(JSON.stringify(page), /Current master/);
});

test('overview reuses its panel, skips collapsed polls and updates all members every five seconds', async () => {
	const ctx = setup();
	const panel = await ctx.home.load();
	assert.equal(await ctx.home.load(), panel);
	assert.equal(ctx.polls.length, 1);
	ctx.home.hide = true;
	await ctx.polls[0]();
	assert.equal(ctx.reads, 1);
	ctx.home.hide = false;
	ctx.data = { ...snapshot, peers: [{ ...peer, seq: 46 }, { ...local, ip: '192.0.2.11', hostname: 'Third' }] };
	await ctx.polls[0]();
	assert.equal(ctx.reads, 2);
	assert.match(JSON.stringify(panel), /Third/);
	assert.match(JSON.stringify(panel), /#46/);
	assert.doesNotMatch(JSON.stringify(panel), /#41/);
	ctx.data = new Error('offline');
	await ctx.polls[0]();
	assert.doesNotMatch(JSON.stringify(panel), /MASTER|BACKUP/);
	ctx.data = snapshot;
	await ctx.polls[0]();
	assert.match(JSON.stringify(panel), /#41/);
});

test('idle transitions omit inactive timers and the local marker belongs to the hostname', async () => {
	const ctx = setup();
	ctx.data = { ...snapshot, execution: { last_result: 'MASTER OK' },
		resources: [{ name: 'wan', state: 'PENDING' }, { name: 'iptv', state: 'DISABLED' }] };
	const panel = ctx.page.render(await ctx.page.load());
	const detail = JSON.stringify(panel);
	assert.match(detail, /Local · Local node/);
	assert.match(detail, /Starting/);
	assert.match(detail, /Disabled/);
	assert.doesNotMatch(detail, /Action in progress|Pending action|Protection time remaining|Preemption delay remaining/);
	ctx.data = { ...snapshot, preempt_remaining_ms: 4500, execution: { current: 'REPAIR' } };
	await ctx.polls[0]();
	assert.match(JSON.stringify(panel), /Repairing network configuration/);
	assert.match(JSON.stringify(panel), /4.5 s/);
	ctx.data = { ...snapshot, local: { ...local, role: 'MASTER' }, master_ip: peer.ip };
	await ctx.polls[0]();
	assert.match(JSON.stringify(panel), /Highest-ranked master/);
	assert.doesNotMatch(JSON.stringify(panel), /4.5 s/);
});
