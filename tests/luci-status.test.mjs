import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

const read = path => readFileSync(new URL('../package/luci-app-routerha/' + path, import.meta.url), 'utf8');
const json = path => JSON.parse(read('root/usr/share/' + path + '/luci-app-routerha.json'));
const local = { ip: '192.0.2.9', hostname: 'Local', priority: 98, role: 'BACKUP', preempt: true };
const peer = { ...local, hostname: '<img src=x>', ip: '192.0.2.10', role: 'MASTER', last_seen_ms: 700 };
const snapshot = { state: 'running', local, peers: [peer], alerts: [] };

// Exercise the LuCI modules with an in-memory RPC endpoint and text-only DOM.
function setup(allowed = true) {
	const ctx = { data: snapshot, reads: 0 };
	const baseclass = { extend: obj => obj };
	const bindings = {
		baseclass, view: baseclass, _: s => s, L: { url: (...args) => '/' + args.join('/') },
		poll: { add: fn => { ctx.refresh = fn; } },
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
	ctx.summary = async () => JSON.stringify(ctx.home.render(await ctx.home.load()));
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

test('overview links to detail, keeps election and execution separate', async () => {
	const ctx = setup();
	ctx.data = { ...snapshot, execution: { current: 'MASTER', pending: 'BACKUP' },
		gateway: { ipaddr: '192.0.2.1/24', up: true }, alerts: ['switch in progress'] };
	const brief = await ctx.summary();
	for (const item of ['/admin/status/routerha', 'BACKUP', peer.ip, '192.0.2.1/24', 'switch in progress'])
		assert.ok(brief.includes(item));
	assert.ok(!brief.includes(peer.hostname));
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
		await ctx.refresh();
		assert.doesNotMatch(JSON.stringify(view), /BACKUP|MASTER/);
		assert.match(await ctx.summary(), /status unavailable/);
	}
	ctx.data = snapshot;
	await ctx.refresh();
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

test('election-only overview and details identify simulation and hide actual resources', async () => {
	const ctx = setup();
	ctx.data = { ...snapshot, mode: 'election', resources: [], execution: {
		current: 'BACKUP', pending: 'MASTER', protection_remaining_ms: 1700, last_result: 'BACKUP SIMULATED'
	} };
	const page = ctx.page.render(await ctx.page.load());
	const brief = await ctx.summary();
	const detail = JSON.stringify(page);
	for (const display of [brief, detail]) {
		assert.match(display, /Election only · Simulated actions/);
		assert.match(display, /Elected master/);
		assert.doesNotMatch(display, /Shared gateway|Local resources/);
	}
	assert.match(brief, /Simulated action/);
	for (const item of ['Simulated transitions', '1.7 s', 'BACKUP SIMULATED', peer.hostname])
		assert.ok(detail.includes(item));

	ctx.data.gateway = { ipaddr: '192.0.2.1/24', up: true };
	ctx.data.resources = [{ name: 'lan_share', state: 'up' }];
	await ctx.refresh();
	assert.doesNotMatch(JSON.stringify(page), /lan_share|192\.0\.2\.1\//);
	ctx.data.mode = 'normal';
	await ctx.refresh();
	assert.match(JSON.stringify(page), /Shared gateway on this node/);
	assert.doesNotMatch(JSON.stringify(page), /Election only/);
});
