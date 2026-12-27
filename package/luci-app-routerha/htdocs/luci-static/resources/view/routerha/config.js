'use strict';
'require view';
'require form';
'require uci';
'require rpc';
'require ui';
'require fs';
'require routerha.dhcp as dhcp';

const check = rpc.declare({ object: 'routerha', method: 'check', reject: true });
const listServices = rpc.declare({ object: 'rc', method: 'list', expect: { '': {} } });
const protectedServices = new Set([ 'routerha', 'network', 'firewall', 'dnsmasq', 'odhcpd', 'rpcd', 'ubus' ]);

function selectable(name) {
	return typeof name === 'string' && /^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$/.test(name) && !protectedServices.has(name);
}

function scriptEditor(settings, enabled, role) {
	const hookPath = '/etc/routerha/' + role.toLowerCase() + '.sh';
	const field = settings.taboption('scripts', form.DummyValue, '_' + role, role,
		_('Runs as root before service actions for this role. Saving this file takes effect at the next transition.'));
	field.depends('scripts', '1');
	field.parse = async () => {};
	field.load = () => L.hasViewPermission() ? L.resolveDefault(fs.read(hookPath), null) : null;
	let editor, original;
	const content = () => editor.getValue().replace(/\r\n?/g, '\n');
	field.dirty = () => editor && content() !== original;
	field.renderWidget = (sid, index, script) => {
		editor = null;
		if (script == null)
			return E('p', {}, [ _('Could not read the script') ]);
		original = script.replace(/\r\n?/g, '\n');
		editor = new ui.Textarea(original, { monospace: true, rows: 16, wrap: false });
		const status = E('span', { 'role': 'status' });
		const button = E('button', {
			'type': 'button', 'class': 'btn cbi-button-action',
			click: ui.createHandlerFn(null, async () => {
				if (!enabled() || !field.dirty())
					return;
				const value = content();
				try {
					await fs.write(hookPath, value, 0o700);
					original = value;
					status.textContent = field.dirty() ? '' : _('Script saved');
				}
				catch (err) {
					ui.addNotification(null, E('p', {}, [ _('Could not save the script'), ' · ', err.message ]));
				}
			})
		}, [ _('Save script') ]);
		return E('div', { input: () => { status.textContent = ''; } }, [
			E('code', {}, [ hookPath ]), editor.render(), button, ' ', status
		]);
	};
	return field;
}

function interfaceList(section, base, networks, protection) {
	const field = section.option(form.DummyValue, 'network', _('Managed interfaces'),
		_('Enabled on MASTER and disabled on BACKUP. The auto setting is preserved.'));
	const saved = () => L.toArray(uci.get('routerha', 'managed', 'network'));
	let rows;
	const reason = (name, link) => {
		if (!networks.includes(name))
			return _('Unavailable');
		if (name === link)
			return _('Management and heartbeat interface');
		if (!protection?.[link])
			return _('RouterHA check unavailable');
		return protection[link][name] ? _('Protected dependency or shared device') : '';
	};
	function refresh(link) {
		for (const row of rows || []) {
			const why = reason(row.name, link);
			row.box.disabled = !!why || !L.hasViewPermission();
			row.note.textContent = why;
			row.label.style.opacity = row.box.disabled ? '0.6' : '';
			row.clear.hidden = !(why && row.box.checked && L.hasViewPermission());
		}
	}
	base.onchange = (ev, sid, value) => refresh(value);
	field.renderWidget = () => {
		const selected = saved();
		rows = [];
		for (const name of new Set([...networks, ...selected])) {
			const box = E('input', { type: 'checkbox', value: name });
			box.checked = selected.includes(name);
			const note = E('small', {});
			const label = E('label', { style: 'display:flex;align-items:center;gap:.6em' }, [ box, name, note ]);
			const clear = E('button', { type: 'button', 'class': 'btn', click: () => {
				box.checked = false;
				clear.hidden = true;
			} }, [ _('Deselect') ]);
			rows.push({ name, box, label, note, clear });
		}
		refresh(uci.get('routerha', 'main', 'interface'));
		return E('div', { style: 'display:grid;gap:.6em' }, rows.map(row =>
			E('div', { style: 'display:flex;align-items:center;gap:1em' }, [ row.label, row.clear ])));
	};
	field.formvalue = () => rows ? rows.filter(r => r.box.checked).map(r => r.name) : saved();
	field.checkSelection = link => {
		for (const name of field.formvalue()) {
			const why = reason(name, link);
			if (why)
				throw new TypeError(_('Deselect the protected or unavailable interface') + ' ' + name + ' · ' + why);
		}
	};
	field.parse = async sid => {
		const before = saved(), after = field.formvalue();
		if (before.length === after.length && before.every(name => after.includes(name)))
			return;
		if (after.length)
			uci.set('routerha', sid, 'network', after);
		else
			uci.unset('routerha', sid, 'network');
	};
	return field;
}

function diagnostics(report) {
	const lines = [];
	for (const error of report?.errors || [])
		lines.push(E('p', { 'class': 'alert-message error' }, [ error ]));
	for (const warning of report?.warnings || [])
		lines.push(E('p', { 'class': 'alert-message warning' }, [ warning ]));
	return E('div', {}, lines);
}

function fragment(section, id, title) {
	const field = section.option(form.TextValue, '_' + id, title);
	field.rows = 6;
	field.monospace = true;
	field.load = () => dhcp.format(uci.get('routerha', id) || {});
	// Both editors are validated together before updating their native UCI options.
	field.write = field.remove = () => {};
	return field;
}

function required(section, type, key, label, description) {
	const option = section.option(type, key, label, description);
	option.rmempty = false;
	return option;
}

return view.extend({
	async load() {
		const [report, services] = await Promise.all([
			L.hasViewPermission() ? L.resolveDefault(check(), { warnings: [ _('RouterHA check unavailable') ] }) : null,
			L.resolveDefault(listServices(), {}),
			uci.load('routerha'),
			uci.load('network')
		]);
		return { report, services };
	},

	async render({ report, services }) {
		const map = new form.Map('routerha', 'RouterHA');
		const networks = uci.sections('network', 'interface')
			.filter(s => s.device !== 'lo' && ![ 'lo', 'loopback', 'lan_share' ].includes(s['.name']))
			.map(s => s['.name']);
		// Keep missing interfaces visible. A save must never silently reassign the management link.
		const addNetworks = (option, saved) => {
			for (const name of networks)
				option.value(name);
			for (const name of L.toArray(saved))
				if (!networks.includes(name) && /^[a-zA-Z0-9_]+$/.test(name))
					option.value(name, name + ' (' + _('Unavailable') + ')');
		};

		const settings = map.section(form.NamedSection, 'main', 'global');
		const checks = diagnostics(report);
		const toggles = {};
		const enabled = key => toggles[key].formvalue('main') === '1';

		function tab(key, title, option, label, description) {
			settings.tab(key, title);
			const group = { option: (...args) => settings.taboption(key, ...args) };
			const flag = required(group, form.Flag, option, label, description);
			flag.default = '0';
			toggles[key] = flag;
			flag.onchange = () => { checks.hidden = true; };
			return group;
		}

		function content(key, id, ...args) {
			const field = settings.taboption(key, form.SectionValue, '_' + id, ...args);
			field.depends(key, '1');
			// SectionValue delegates even when hidden. Preserve all inactive UCI values.
			const parse = field.parse.bind(field);
			field.parse = sid => enabled(key) ? parse(sid) : Promise.resolve();
			return field.subsection;
		}

		const main = tab('cluster', _('Cluster settings'), 'enabled', _('Enable RouterHA'),
			_('Nodes with the same cluster ID elect one master, even when no actions are enabled. Use a separate cluster ID for tests.'));
		const base = required(main, form.ListValue, 'interface', _('Management and heartbeat interface'),
			_('Use a unique management IPv4 address on each node. Enabled modules apply their BACKUP actions at startup.'));
		addNetworks(base, uci.get('routerha', 'main', 'interface'));

		const cluster = main.option(form.Value, 'cluster_id', _('Cluster ID'),
			_('Copy the same 16 lowercase hexadecimal digits to every node.'));
		cluster.validate = (sid, value) => !value || /^[0-9a-f]{16}$/.test(value) || _('Invalid cluster ID');
		const generate = main.option(form.Button, '_generate', _('Generate a new cluster ID'));
		generate.onclick = () => {
			const bytes = crypto.getRandomValues(new Uint8Array(8));
			cluster.getUIElement('main').setValue(Array.from(bytes, b => b.toString(16).padStart(2, '0')).join(''));
			cluster.triggerValidation('main');
		};
		const priority = required(main, form.Value, 'priority', _('Priority'), _('Higher values take precedence.'));
		priority.datatype = 'range(1,254)';
		priority.default = '100';
		required(main, form.Flag, 'preempt', _('Preemption'));
		const delay = required(main, form.Value, 'preempt_delay', _('Preemption delay (seconds)'));
		delay.default = '10';
		delay.datatype = 'range(0,3600)';
		delay.depends('preempt', '1');
		delay.retain = true;

		tab('gateway', _('Shared gateway'), 'gateway', _('Enable shared gateway'),
			_('Disable DHCP and RA on the management interface before enabling the shared gateway.'));
		const gateway = content('gateway', 'gateway', form.NamedSection, 'gateway', 'gateway', null,
			_('Use the same gateway addresses and MAC on all nodes. The shared IPv4 address must be in the management subnet.'));
		const ip = gateway.option(form.Value, 'ipaddr', _('Shared IPv4 address / prefix'));
		ip.placeholder = '192.0.2.1/24';
		ip.datatype = 'cidr4';
		const mac = gateway.option(form.Value, 'macaddr', _('Shared MAC address'));
		mac.placeholder = '02:00:00:00:01:01';
		mac.datatype = 'macaddr';
		mac.validate = (sid, v) => !v || (!(parseInt(v, 16) & 1) && v !== '00:00:00:00:00:00') || _('Enter a unicast MAC address');
		const metric = required(gateway, form.Value, 'metric', _('Route metric'));
		metric.default = '10';
		metric.datatype = 'range(0,65535)';
		const server = content('gateway', 'dhcp', form.NamedSection, 'ipv4', 'dhcp', _('DHCPv4'),
			_('Enter one UCI option or list per line. Settings are retained when disabled. The shared interface and service switches are managed automatically.'));
		const ipv4 = required(server, form.Flag, 'enabled', _('Enable DHCPv4 on the shared gateway'));
		const v4 = fragment(server, 'ipv4', _('DHCPv4 options'));
		v4.depends('enabled', '1');
		v4.retain = true;

		const ipv6 = required(gateway, form.Flag, 'ipv6', _('Enable shared IPv6 and RA settings'));
		const ip6 = gateway.option(form.Value, 'ip6addr', _('Static IPv6 ULA / prefix'));
		ip6.placeholder = 'fd42:100::1/64';
		ip6.datatype = 'and(cidr6,ip6ula)';
		ip6.depends('ipv6', '1');
		ip6.retain = true;
		const v6 = fragment(gateway, 'ipv6', _('IPv6, RA and DHCPv6 options'));
		v6.depends('ipv6', '1');
		v6.retain = true;

		tab('interfaces', _('Interface control'), 'interfaces', _('Enable interface control'));
		const managed = content('interfaces', 'managed', form.NamedSection, 'managed', 'interface');
		const interfaces = interfaceList(managed, base, networks, report?.protection);

		tab('services', _('Service control'), 'services', _('Enable service control'));
		const table = content('services', 'services', form.TableSection, 'service', null,
			_('Services run in the order shown. Unlisted services are left alone.'));
		table.anonymous = table.addremove = table.sortable = true;
		const service = required(table, form.Value, 'name', _('Service'));
		for (const name of Object.keys(services).filter(selectable).sort())
			service.value(name);
		service.validate = (sid, value) => selectable(value) || _('Invalid or protected service');
		for (const key of [ 'master', 'backup' ]) {
			const action = required(table, form.ListValue, key, key.toUpperCase());
			action.default = 'none';
			action.value('none', _('No action'));
			action.value('start', _('Start'));
			action.value('stop', _('Stop'));
			action.value('restart', _('Restart'));
			action.value('enable_start', _('Enable and start'));
			action.value('enable_restart', _('Enable and restart'));
			action.value('disable_stop', _('Disable and stop'));
		}

		tab('scripts', _('Advanced scripts'), 'scripts', _('Enable role scripts'));
		const scripts = ['MASTER', 'BACKUP'].map(role => scriptEditor(settings, () => enabled('scripts'), role));

		const parse = map.parse.bind(map);
		map.parse = async () => {
			if (enabled('cluster') && !cluster.formvalue('main'))
				throw new TypeError(_('Set the cluster ID before enabling RouterHA.'));
			if (enabled('cluster') && !networks.includes(base.formvalue('main')))
				throw new TypeError(_('Choose an existing management and heartbeat interface.'));
			if (enabled('interfaces'))
				interfaces.checkSelection(base.formvalue('main'));
			if (enabled('scripts') && scripts.some(field => field.dirty()))
				throw new TypeError(_('Save the script separately before saving the configuration.'));
			if (enabled('services')) {
				const names = table.cfgsections().map(sid => service.formvalue(sid)).filter(Boolean);
				if (!names.every(selectable))
					throw new TypeError(_('Invalid or protected service'));
				if (new Set(names).size !== names.length)
					throw new TypeError(_('Select each service only once.'));
			}

			let a, b;
			if (enabled('gateway')) {
				if (!ip.formvalue('gateway') || !mac.formvalue('gateway'))
					throw new TypeError(_('Set the shared IPv4 address and shared MAC before enabling the shared gateway.'));
				if (ipv4.formvalue('ipv4') === '1')
					a = dhcp.parse(v4.formvalue('ipv4'), 'IPv4');
				if (ipv6.formvalue('gateway') === '1') {
					if (!ip6.formvalue('gateway'))
						throw new TypeError(_('A static ULA with prefix is required for shared IPv6.'));
					b = dhcp.parse(v6.formvalue('gateway'), 'IPv6');
				}
				if (a && b && Object.keys(a).some(key => key in b))
					throw new TypeError(_('An option cannot be set in both DHCP editors at once.'));
			}

			await parse();
			if (a)
				dhcp.update(uci, 'ipv4', a);
			if (b)
				dhcp.update(uci, 'ipv6', b);
		};

		return E('div', {}, [
			E('a', { href: L.url('admin', 'status', 'routerha') }, [ _('View RouterHA status') ]),
			checks,
			await map.render()
		]);
	}
});
