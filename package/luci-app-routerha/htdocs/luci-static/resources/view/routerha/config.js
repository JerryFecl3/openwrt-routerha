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

const layout = `
	#cbi-routerha .cbi-value-field { min-width: 0 }
	@media (max-width: 600px) {
		#cbi-routerha .cbi-tabmenu > li > a { padding-inline: .25em }
		#cbi-routerha .cbi-value:not(.hidden) { display: block }
		#cbi-routerha .cbi-value > .cbi-value-title { padding-top: 0; text-align: left }
		#cbi-routerha .cbi-value > .cbi-value-field { margin-left: 0 }
		#cbi-routerha .cbi-value[data-widget="CBI.FlagValue"]:not(.hidden) {
			display: grid; grid-template-columns: 1fr auto; align-items: center; column-gap: .5em
		}
		#cbi-routerha [data-widget="CBI.FlagValue"] > .cbi-value-field { display: contents }
		#cbi-routerha [data-widget="CBI.FlagValue"] .cbi-value-description { grid-column: 1 / -1 }
	}
	@media (max-width: 350px) {
		#cbi-routerha .cbi-tabmenu > li > a { font-size: 12px; padding-inline: 2px }
	}
`;

function selectable(name) {
	return typeof name === 'string' && /^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$/.test(name) && !protectedServices.has(name);
}

function scriptEditor(settings, role, description) {
	const hookPath = '/etc/routerha/' + role.toLowerCase() + '.sh';
	const field = settings.taboption('scripts', form.DummyValue, '_' + role, role);
	field.parse = async () => {};
	field.load = async () => {
		if (!L.hasViewPermission())
			return null;
		try {
			return await fs.read(hookPath);
		}
		catch (err) {
			return err?.name === 'PermissionError' ? { denied: true } : null;
		}
	};
	let editor, original;
	const content = () => editor.getValue().replace(/\r\n?/g, '\n');
	field.dirty = () => editor && content() !== original;
	field.renderWidget = (sid, index, script) => {
		editor = null;
		if (typeof script !== 'string')
			return E('p', {}, [ E('code', {}, [ hookPath ]), ' · ', script?.denied
				? _('Script access denied. If you just upgraded, sign out of LuCI and sign in again.')
				: _('Could not read the script') ]);
		original = script.replace(/\r\n?/g, '\n');
		const rows = Math.min(16, Math.max(6, original.split('\n').length));
		editor = new ui.Textarea(original, { monospace: true, rows, wrap: false });
		const status = E('span', { 'role': 'status' });
		const button = E('button', {
			'type': 'button', 'class': 'btn cbi-button-action',
			click: ui.createHandlerFn(null, async () => {
				if (!L.hasViewPermission() || !field.dirty())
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
		return E('div', { style: 'display:grid;gap:.5em', input: () => { status.textContent = ''; } }, [
			E('div', {}, [ description ]), editor.render(),
			E('div', { style: 'display:flex;align-items:center;flex-wrap:wrap;gap:.5em' }, [
				E('code', { style: 'margin-right:auto' }, [ hookPath ]), status, button
			])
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
			// An old selection may have become protected. Allow removing it once.
			row.box.disabled = !L.hasViewPermission() || !protection?.[link] || (!!why && !row.box.checked);
			row.note.textContent = why && !row.box.disabled ? why + ' · ' + _('Uncheck to remove') : why;
			row.label.style.opacity = why || row.box.disabled ? '0.6' : '';
		}
	}
	base.onchange = (ev, sid, value) => refresh(value);
	field.renderWidget = () => {
		const selected = saved();
		rows = [];
		for (const name of new Set([...networks, ...selected])) {
			const box = E('input', {
				type: 'checkbox', value: name,
				change: () => refresh(base.formvalue('main'))
			});
			box.checked = selected.includes(name);
			const note = E('small', {});
			const label = E('label', { style: 'display:flex;align-items:center;gap:.6em' }, [ box, name, note ]);
			rows.push({ name, box, label, note });
		}
		refresh(uci.get('routerha', 'main', 'interface'));
		return E('div', { style: 'display:grid;gap:.6em' }, rows.map(row => row.label));
	};
	field.formvalue = () => rows ? rows.filter(r => r.box.checked).map(r => r.name) : saved();
	field.changed = () => {
		const before = saved(), after = field.formvalue();
		return before.length !== after.length || !before.every(name => after.includes(name));
	};
	field.checkSelection = link => {
		for (const name of field.formvalue()) {
			const why = reason(name, link);
			if (why)
				throw new TypeError(_('Deselect the protected or unavailable interface') + ' ' + name + ' · ' + why);
		}
	};
	field.parse = async sid => {
		if (!field.changed())
			return;
		const after = field.formvalue();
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
	const field = section.option(form.TextValue, '_' + id, title,
		_('Enter one UCI option or list per line. Do not include a config section.'));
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

function detail(field, flag) {
	field.depends(flag, '1');
	field.retain = true;
}

// An inactive feature can be configured in advance. Don't revalidate stale
// inputs while saving a different tab unless the user edited them.
function changed(field, sid) {
	return (field.formvalue(sid) ?? '') !== (field.cfgvalue(sid) ?? field.default ?? '');
}

function validateOnUse(field, active) {
	const parse = field.parse.bind(field);
	field.parse = sid => active() || changed(field, sid) ? parse(sid) : Promise.resolve();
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
		const checks = diagnostics(report);
		const title = E('span', { style: 'display:flex;align-items:center;justify-content:space-between;gap:.5em;flex-wrap:wrap' }, [
			'RouterHA', E('a', { 'class': 'btn', href: L.url('admin', 'status', 'routerha') }, [ _('View RouterHA status') ])
		]);
		const map = new form.Map('routerha', title, checks);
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
			return settings.taboption(key, form.SectionValue, '_' + id, ...args).subsection;
		}

		const main = tab('cluster', _('Cluster settings'), 'enabled', _('Enable RouterHA'),
			_('Nodes with the same cluster ID elect one master, even when no actions are enabled. Use a separate cluster ID for tests.'));
		const base = required(main, form.ListValue, 'interface', _('Management and heartbeat interface'),
			_('Use a unique management IPv4 address on each node. Enabled modules apply their BACKUP actions at startup.'));
		addNetworks(base, uci.get('routerha', 'main', 'interface'));

		const cluster = main.option(form.Value, 'cluster_id', _('Cluster ID'),
			_('Copy the same 16 lowercase hexadecimal digits to every node.'));
		cluster.validate = (sid, value) => !value || /^[0-9a-f]{16}$/.test(value) || _('Invalid cluster ID');
		const generate = () => {
			const bytes = crypto.getRandomValues(new Uint8Array(8));
			cluster.getUIElement('main').setValue(Array.from(bytes, b => b.toString(16).padStart(2, '0')).join(''));
			cluster.triggerValidation('main');
		};
		const renderId = cluster.renderWidget.bind(cluster);
		cluster.renderWidget = (...args) => E('div', { style: 'display:flex;align-items:center;gap:.5em;flex-wrap:wrap' }, [
			renderId(...args),
			E('button', { type: 'button', 'class': 'btn', disabled: map.readonly || null, click: generate },
				[ _('Generate a new cluster ID') ])
		]);
		const priority = required(main, form.Value, 'priority', _('Priority'), _('Higher values take precedence.'));
		priority.datatype = 'range(1,254)';
		priority.default = '100';
		required(main, form.Flag, 'preempt', _('Preemption'));
		const delay = required(main, form.Value, 'preempt_delay', _('Preemption delay (seconds)'));
		delay.default = '10';
		delay.datatype = 'range(0,3600)';
		detail(delay, 'preempt');

		tab('gateway', _('Shared gateway'), 'gateway', _('Enable shared gateway'),
			_('Disable DHCP and RA on the management interface before enabling the shared gateway.'));
		const gateway = content('gateway', 'gateway', form.NamedSection, 'gateway', 'gateway');
		const mac = gateway.option(form.Value, 'macaddr', _('Shared MAC address'),
			_('Use the same shared MAC and gateway addresses on every node.'));
		mac.placeholder = '02:00:00:00:01:01';
		mac.datatype = 'macaddr';
		mac.validate = (sid, v) => !v || (!(parseInt(v, 16) & 1) && v !== '00:00:00:00:00:00') || _('Enter a unicast MAC address');
		const metric = required(gateway, form.Value, 'metric', _('Route metric'));
		metric.default = '10';
		metric.datatype = 'range(0,65535)';

		// Group controls by protocol while keeping the addresses in the gateway UCI section.
		const section4 = content('gateway', 'ipv4', form.NamedSection, 'ipv4', 'dhcp', 'IPv4');
		const ip = section4.option(form.Value, 'ipaddr', _('Shared IPv4 address / prefix'),
			_('Use an address in the management subnet with the same prefix length.'));
		ip.ucisection = 'gateway';
		ip.placeholder = '192.0.2.1/24';
		ip.datatype = 'cidr4';
		const ipv4 = required(section4, form.Flag, 'enabled', _('Enable DHCPv4 on the shared gateway'));
		const v4 = fragment(section4, 'ipv4', _('DHCPv4 options'));
		detail(v4, 'enabled');

		const section6 = content('gateway', 'ipv6', form.NamedSection, 'ipv6', 'dhcp', 'IPv6');
		const ipv6 = required(section6, form.Flag, 'ipv6', _('Enable shared IPv6 and RA settings'));
		ipv6.ucisection = 'gateway';
		const ip6 = section6.option(form.Value, 'ip6addr', _('Static IPv6 ULA / prefix'));
		ip6.ucisection = 'gateway';
		ip6.placeholder = 'fd42:100::1/64';
		// LuCI's cidr6 validator passes the prefix length to chained validators.
		// Check the ULA range against the original input instead.
		ip6.datatype = 'cidr6';
		ip6.validate = sid => {
			const value = ip6.formvalue(sid);
			return !value || /^f[cd][\da-f]{2}:.*\/[1-9]\d{0,2}$/i.test(value) ||
				_('A static ULA with prefix is required for shared IPv6.');
		};
		const v6 = fragment(section6, 'ipv6', _('IPv6, RA and DHCPv6 options'));
		for (const field of [ip6, v6])
			detail(field, 'ipv6');
		for (const field of [ip, mac, metric, ip6])
			validateOnUse(field, () => enabled('gateway'));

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
		validateOnUse(service, () => enabled('services'));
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

		tab('scripts', _('Advanced scripts'), 'scripts', _('Enable role scripts'),
			_('Scripts run as root with a 15-second timeout, even if service control is off. Saving a script or running a health check does not execute it.'));
		const scripts = [
			scriptEditor(settings, 'MASTER',
				_('On promotion, RouterHA handles the shared gateway and managed interfaces, runs this script, then performs the MASTER service actions.')),
			scriptEditor(settings, 'BACKUP',
				_('On demotion, RouterHA runs this script first, then performs the BACKUP service actions and releases the managed interfaces and shared gateway. Startup and normal shutdown also follow this sequence.'))
		];

		const parse = map.parse.bind(map);
		map.parse = async () => {
			if (enabled('cluster') && !cluster.formvalue('main'))
				throw new TypeError(_('Set the cluster ID before enabling RouterHA.'));
			if (enabled('cluster') && !networks.includes(base.formvalue('main')))
				throw new TypeError(_('Choose an existing management and heartbeat interface.'));
			if (enabled('interfaces') || interfaces.changed())
				interfaces.checkSelection(base.formvalue('main'));
			if (scripts.some(field => field.dirty()))
				throw new TypeError(_('Save the script separately before saving the configuration.'));
			const serviceIds = table.cfgsections();
			if (enabled('services') || serviceIds.some(sid => changed(service, sid))) {
				const names = serviceIds.map(sid => service.formvalue(sid)).filter(Boolean);
				if (!names.every(selectable))
					throw new TypeError(_('Invalid or protected service'));
				if (new Set(names).size !== names.length)
					throw new TypeError(_('Select each service only once.'));
			}

			const use4 = ipv4.formvalue('ipv4') === '1';
			const use6 = ipv6.formvalue('ipv6') === '1';
			if (enabled('gateway') && (!ip.formvalue('ipv4') || !mac.formvalue('gateway')))
				throw new TypeError(_('Set the shared IPv4 address and shared MAC before enabling the shared gateway.'));
			if (enabled('gateway') && use6 && !ip6.formvalue('ipv6'))
				throw new TypeError(_('A static ULA with prefix is required for shared IPv6.'));
			const options4 = use4 && (enabled('gateway') || changed(v4, 'ipv4')) ? dhcp.parse(v4.formvalue('ipv4'), 'IPv4') : null;
			const options6 = use6 && (enabled('gateway') || changed(v6, 'ipv6')) ? dhcp.parse(v6.formvalue('ipv6'), 'IPv6') : null;
			if (enabled('gateway') && use4 && use6 && Object.keys(options4).some(key => key in options6))
				throw new TypeError(_('An option cannot be set in both DHCP editors at once.'));

			await parse();
			if (options4)
				dhcp.update(uci, 'ipv4', options4);
			if (options6)
				dhcp.update(uci, 'ipv6', options6);
		};

		return E('div', {}, [ E('style', {}, [ layout ]), await map.render() ]);
	}
});
