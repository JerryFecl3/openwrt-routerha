// Run with an offline OpenWrt root and jsdom. LuCI owns the form, UCI cache
// and widgets. All device RPCs, file access and configuration applies are fake.
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const { JSDOM } = require('jsdom');
const assert = require('node:assert/strict');

const luci = (root, name) => readFileSync(join(root, 'luci-static/resources', name + '.js'), 'utf8');
const source = (name) => luci(join(process.argv[2], 'www'), name);
const plugin = (name) => luci(process.argv[3] || 'package/luci-app-routerha/htdocs', name);
const { window: w } = new JSDOM('<main id="maincontent"><div id="view"></div></main>', {
	url: 'http://localhost/',
	runScripts: 'outside-only',
	pretendToBeVisual: true
});
const d = w.document;

async function main() {
	w.eval(source('luci'));
	const L = (w.L = Object.create(w.LuCI.prototype));
	L.env = { requestpath: ['admin', 'services', 'routerha'], sessionid: 'lab' };
	L.require = async (name) => L[name];
	L.hasViewPermission = () => true;
	L.url = L.resource = (...a) => a.join('/');
	w.eval(source('cbi'));
	const db = { routerha: {}, network: {}, luci: {} };
	function add(pkg, sid, type, options = {}) {
		db[pkg][sid] = { '.name': sid, '.type': type, '.index': Object.keys(db[pkg]).length, ...options };
	}
	for (const name of ['loopback', 'lan', 'wan', 'guest', 'lan_share']) add('network', name, 'interface');
	add('routerha', 'main', 'global', {
		interface: 'lan',
		enabled: '0',
		priority: '100',
		preempt: '0',
		preempt_delay: '10',
		gateway: '0',
		services: '0',
		scripts: '0',
		interfaces: '0'
	});
	add('routerha', 'gateway', 'gateway', { metric: '10', ipv6: '0' });
	add('routerha', 'ipv4', 'dhcp', { enabled: '0', start: '100', limit: '150' });
	add('routerha', 'ipv6', 'dhcp', { ra: 'server', dhcpv6: 'server' });
	add('routerha', 'managed', 'interface', { network: ['wan'] });
	add('routerha', 'first', 'service', { name: 'svc1', master: 'none', backup: 'stop' });
	add('routerha', 'second', 'service', { name: 'svc2', master: 'start', backup: 'none' });

	const writes = [],
		applied = [],
		notices = [],
		calls = [];
	const files = { '/etc/routerha/master.sh': 'exit 0\n', '/etc/routerha/backup.sh': 'exit 1\n' };
	let fail = '',
		pending = {};
	const rpc = {
		declare:
			({ object, method }) =>
			async (...args) => {
				if (object === 'session') return true;
				if (object === 'uci' && method === 'changes') return pending;
				if (object === 'rc') return { svc1: {}, svc2: {}, svc3: {}, svc4: {}, network: {} };
				if (object === 'routerha') return { protection: { lan: { lan: 'self' }, wan: { wan: 'self' } } };
				assert.equal(object, 'uci');
				const [pkg, id, data, opts] = args;
				if (method === 'get') return structuredClone(db[pkg]);
				assert.equal(pkg, 'routerha');
				calls.push(method);
				switch (method) {
					case 'set':
						Object.assign(db[pkg][id], data);
						break;
					case 'add': {
						const sid = 'cfg' + calls.length;
						add(pkg, sid, id, opts);
						return sid;
					}
					case 'delete':
						if (data) for (const key of data) delete db[pkg][id][key];
						else delete db[pkg][id];
						break;
					case 'order':
						id.forEach((sid, i) => (db[pkg][sid]['.index'] = i));
						break;
					default:
						throw new Error('unexpected ' + method);
				}
			}
	};
	const deps = {
		dom: L.dom,
		baseclass: L.Class,
		rpc,
		request: {},
		poll: {},
		session: { getLocalData() {}, setLocalData() {} },
		fs: {
			read: async (path) => files[path],
			write: async (path, value) => {
				if (path === fail) throw Error('disk full');
				writes.push(path);
				files[path] = value;
			}
		}
	};
	const load = (code) => {
		const m = new w.Function(...Object.keys(deps), code).call(L, ...Object.values(deps));
		return typeof m === 'function' ? new m() : m;
	};
	for (const n of ['uci', 'validation', 'ui', 'form']) deps[n] = L[n] = load(source(n));
	deps.ui.changes.apply = (checked) => applied.push(checked);
	deps.ui.addNotification = (_, body) => notices.push(body.textContent);
	deps.ui.showModal = () => {};
	deps.dhcp = load(plugin('routerha/dhcp'));
	deps.view = { extend: (obj) => Object.assign(Object.create(L.view.prototype), obj) };
	const view = load(plugin('view/routerha/config'));
	d.querySelector('#view').appendChild(await view.render(await view.load()));
	const get = (name, sel = 'input[type=text]') =>
		d.querySelector('[data-field="cbid.routerha.' + name + '"] ' + sel);
	const set = (el, value) => {
		el.value = value;
		el.dispatchEvent(new w.Event('change', { bubbles: true }));
	};
	const select = (key) => get(key, 'select');
	const toggle = (key) => get(key, 'input[type=checkbox]').click();
	const hook = (role) => get('main._' + role, 'textarea');
	const master = '/etc/routerha/master.sh',
		backup = '/etc/routerha/backup.sh';
	const form = d.querySelector('#cbi-routerha');
	const click = async (sel) => {
		form.querySelector(sel).click();
		await new Promise((r) => setImmediate(r));
	};
	const rows = () => Array.from(form.querySelectorAll('tr[data-sid]'), (r) => r.dataset.sid);
	// A first attempt changed the priority, but the user reverted it after a write failure.
	set(hook('MASTER'), 'echo new\n');
	set(get('main.priority'), '150');
	fail = master;
	await assert.rejects(view.handleSave(), /disk full/);
	set(get('main.priority'), '100');
	fail = '';
	await view.handleSave();
	assert.equal(db.routerha.main.priority, '100');
	assert.equal(calls.length, 0);
	console.log('reverted priority not staged after a failed save OK');
	await view.handleSave();
	assert.equal(writes.length, 1);
	assert.equal(calls.length, 0);
	assert.equal(get('main._MASTER', 'button'), null);
	assert.equal(get('first.start_timeout').placeholder, '10');
	set(get('first.start_timeout'), '61');
	await assert.rejects(view.handleSave(), /Start timeout/);
	assert.equal(calls.length, 0);
	set(get('first.start_timeout'), '45');
	set(hook('BACKUP'), 'echo waiting\n');
	set(select('first.master'), 'restart');
	await click('button.cbi-button-add');
	const added = rows().at(-1);
	assert.match(added, /^new/);
	assert.equal(select(added + '.name').value, '');
	await assert.rejects(view.handleSave(), /empty row/);
	set(select(added + '.name'), 'svc3');
	set(select(added + '.master'), 'enable_start');
	assert.equal(select('first.master').value, 'restart');
	await click('tr[data-sid="second"] .cbi-button-remove');
	assert.equal(select(added + '.master').value, 'enable_start');
	assert.equal(get('first.start_timeout').value, '45');
	assert.equal(hook('BACKUP').value, 'echo waiting\n');
	assert.equal(calls.length, 0);
	assert.equal(writes.length, 1);
	await view.handleReset();
	assert.deepEqual(rows(), ['first', 'second']);
	assert.equal(select('first.master').value, 'none');
	assert.equal(get('first.start_timeout').value, '');
	assert.equal(hook('BACKUP').value, files[backup]);
	console.log('native add, delete and reset OK');
	set(hook('MASTER'), 'echo master\n');
	set(hook('BACKUP'), 'echo backup\n');
	set(get('main.priority'), '1.5');
	await assert.rejects(view.handleSave(), /Priority/);
	assert.equal(writes.length, 1);
	set(get('main.priority'), '120');
	files[backup] = 'outside\n';
	await assert.rejects(view.handleSave(), /BACKUP.*changed/);
	assert.equal(writes.length, 1);
	files[backup] = 'exit 1\n';
	fail = backup;
	await assert.rejects(view.handleSaveApply(null, '0'), /BACKUP.*disk full/);
	assert.deepEqual(applied, []);
	assert.match(notices.at(-1), /MASTER/);
	assert.equal(hook('BACKUP').value, 'echo backup\n');
	fail = '';
	await view.handleSave();
	assert.deepEqual(writes, [master, master, backup]);
	assert.equal(db.routerha.main.priority, '120');
	assert.equal(hook('MASTER').value, files[master]);
	assert.equal(hook('BACKUP').value, files[backup]);
	console.log('native form errors, partial write, retry OK');
	const switchTo = (key, on) => {
		if (get(key, 'input[type=checkbox]').checked !== on) toggle(key);
	};
	for (const on of [true, false]) {
		for (const flag of ['enabled', 'gateway', 'scripts', 'services', 'interfaces']) switchTo('main.' + flag, on);
		for (let i = 0; i < 8; i++) {
			switchTo('main.preempt', !!(i & 1));
			switchTo('ipv4.enabled', !!(i & 2));
			switchTo('ipv6.ipv6', !!(i & 4));
			const visible = (n) => !d.querySelector('[data-field="cbid.routerha.' + n + '"]').closest('.hidden');
			for (const key of [
				'main.interface',
				'ipv4.ipaddr',
				'gateway.metric',
				'gateway.macaddr',
				'managed.network',
				'main._MASTER',
				'main._BACKUP',
				'first.master'
			])
				assert.equal(visible(key), true, key);
			assert.equal(visible('main.preempt_delay'), !!(i & 1));
			assert.equal(visible('ipv4._ipv4'), !!(i & 2));
			assert.equal(visible('ipv6._ipv6'), !!(i & 4));
			assert.equal(visible('ipv6.ip6addr'), !!(i & 4));
		}
	}
	set(get('ipv4.ipaddr'), '192.0.2.1/24');
	set(get('gateway.macaddr'), '02:00:00:00:03:04');
	set(get('ipv6.ip6addr'), 'fd42:100::1/64');
	set(get('ipv4._ipv4', 'textarea'), 'option start 20');
	set(get('ipv6._ipv6', 'textarea'), 'option ra disabled');
	set(get('main.preempt_delay'), '22');
	await view.handleSave();
	assert.equal(db.routerha.gateway.ipaddr, '192.0.2.1/24');
	assert.equal(db.routerha.gateway.ip6addr, 'fd42:100::1/64');
	assert.equal(db.routerha.main.gateway, '0');
	assert.equal(db.routerha.ipv4.start, '20');
	assert.equal(db.routerha.ipv4.limit, undefined);
	assert.equal(db.routerha.ipv6.ra, 'disabled');
	set(get('ipv4._ipv4', 'textarea'), 'invalid');
	set(get('ipv6._ipv6', 'textarea'), 'invalid');
	set(get('ipv6.ip6addr'), 'invalid');
	set(get('main.preempt_delay'), 'invalid');
	for (const n of ['main.preempt', 'ipv4.enabled', 'ipv6.ipv6']) toggle(n);
	await view.handleSave();
	assert.equal(db.routerha.ipv4.start, '20');
	assert.equal(db.routerha.ipv6.ra, 'disabled');
	assert.equal(db.routerha.main.preempt_delay, '22');
	assert.equal(db.routerha.gateway.ip6addr, 'fd42:100::1/64');
	console.log('all 16 combinations, address and DHCP bindings, retain hidden settings OK');
	await click('button.cbi-button-add');
	const third = rows().at(-1);
	set(select(third + '.name'), 'svc3');
	set(select(third + '.backup'), 'restart');
	set(get(third + '.start_timeout'), '45');
	await view.handleSave();
	assert.equal(select(rows().at(-1) + '.backup').value, 'restart');
	await click('tr[data-sid="first"] .cbi-button-remove');
	const last = rows().at(-1);
	const tab = L.dom.findClassInstance(form.querySelector('.cbi-tblsection'));
	tab.map.data.move('routerha', last, 'second', false);
	const row = (id) => form.querySelector('tr[data-sid="' + id + '"]');
	row('second').before(row(last));
	assert.equal(select(rows()[0] + '.name').value, 'svc3');
	await view.handleSave();
	assert.equal(select(rows()[0] + '.name').value, 'svc3');
	assert.equal(get(rows()[0] + '.start_timeout').value, '45');
	set(get(rows()[0] + '.start_timeout'), '');
	await view.handleSave();
	assert.equal(db.routerha[rows()[0]].start_timeout, undefined);
	console.log('reorder after deletion OK');
	set(hook('MASTER'), 'echo alone');
	await view.handleSaveApply(null, '0');
	assert.deepEqual(applied, []);
	assert.equal(files[master], 'echo alone');
	pending = { network: [['set', 'lan', 'metric', '12']] };
	set(hook('BACKUP'), 'echo staged');
	await view.handleSaveApply(null, '0');
	assert.deepEqual(applied, [true]);
	assert.equal(files[backup], 'echo staged');
	await view.handleSaveApply(null, '1');
	assert.deepEqual(applied, [true, false]);
	await view.handleSaveApply();
	assert.deepEqual(applied, [true, false, true]);
	console.log('script-only save and native checked/unchecked apply OK');
}
main()
	.catch((err) => {
		console.error(err.stack);
		process.exitCode = 1;
	})
	.finally(() => w.close());
