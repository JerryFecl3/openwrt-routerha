'use strict';
'require view';
'require form';
'require uci';
'require rpc';
'require ui';
'require fs';
'require routerha.dhcp as dhcp';

const check = rpc.declare({ object: 'routerha', method: 'check', reject: true });
const listServices = rpc.declare({ object: 'rc', method: 'list', reject: true, expect: { '': {} } });
const protectedServices = new Set([ 'routerha', 'network', 'firewall', 'dnsmasq', 'odhcpd', 'rpcd', 'ubus' ]);

const layout = `
	#cbi-routerha .cbi-value-field { min-width: 0 }
	#cbi-routerha [data-name="start_timeout"] input { width: 5em; min-width: 0 }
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

function validName(name) {
	return typeof name === 'string' && /^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$/.test(name);
}

function selectable(name) {
	return validName(name) && !protectedServices.has(name);
}

function scriptEditor(settings, role, description) {
	const path = '/etc/routerha/' + role.toLowerCase() + '.sh';
	const field = settings.taboption('scripts', form.TextValue, '_' + role, role);
	field.monospace = true;
	field.wrap = false;
	// File contents must never enter UCI or be saved by a section's parse().
	field.parse = async () => {};
	field.load = async () => {
		if (!L.hasViewPermission() || settings.map.readonly)
			return { readonly: true };
		try {
			return await fs.read(path);
		}
		catch (err) {
			return { denied: err?.name === 'PermissionError' };
		}
	};
	const render = field.renderWidget.bind(field);
	field.renderWidget = (sid, index, script) => {
		if (typeof script !== 'string') {
			const message = script?.readonly ? _('Script contents are only available to administrators with write access.')
				: script?.denied ? _('Script access denied. If you just upgraded, sign out of LuCI and sign in again.')
				: _('Could not read the script');
			return E('p', {}, [ E('code', {}, [ path ]), ' · ', message ]);
		}
		field.rows = Math.min(16, Math.max(6, script.split('\n').length));
		return E('div', { style: 'display:grid;gap:.5em;min-width:0' }, [
			E('div', {}, [ description ]), render(sid, index, script),
			E('code', { style: 'justify-self:start' }, [ path ])
		]);
	};
	return () => {
		const original = field.cfgvalue('main');
		const input = field.formvalue('main');
		if (typeof original !== 'string' || typeof input !== 'string')
			return null;
		const value = input.replace(/\r\n?/g, '\n');
		if (value === original.replace(/\r\n?/g, '\n'))
			return null;
		return { role, path, original, value, field };
	};
}

// LuCI skips reordering a package when the same save includes a deletion.
// After the first save, use the real UCI IDs of any newly created rows.
async function saveConfig(table, service) {
	const order = table.cfgsections().map(sid => service.formvalue(sid));
	await uci.save();
	if (order.length < 2 || new Set(order).size !== order.length)
		return;
	const rows = uci.sections('routerha', 'service');
	if (rows.length === order.length && rows.every((row, i) => row.name === order[i]))
		return;
	const ids = new Map(rows.map(row => [row.name, row['.name']]));
	if (rows.length !== order.length || order.some(name => !ids.has(name)))
		throw new Error(_('The service list changed. Reset the form and check the selected services.'));
	for (const name of order)
		uci.move('routerha', ids.get(name), null);
	await uci.save();
}

async function writeScripts(map, editors, saved) {
	// Check both originals before overwriting either file.
	const changes = editors.map(read => read()).filter(Boolean);
	if (changes.length && (!L.hasViewPermission() || map.readonly))
		throw new Error(_('Script access denied. If you just upgraded, sign out of LuCI and sign in again.'));
	for (const { role, path, original } of changes) {
		const current = await fs.read(path).catch(err => {
			throw new Error(role + ' · ' + _('Could not read the script') + ' · ' + err.message);
		});
		if (current !== original)
			throw new Error(role + ' · ' + _('The script has changed on the device. Copy your edits and reset the form to reload it.'));
	}
	for (const { role, path, value, field } of changes) {
		try {
			await fs.write(path, value, 0o700);
		}
		catch (err) {
			throw new Error(role + ' · ' + _('Could not save the script') + ' · ' + err.message);
		}
		field.cfgvalue('main', value);
		saved.push(role);
	}
}

function bindActions(view, map, editors, table, service) {
	// LuCI also calls map.save() for some table operations. Only a footer
	// action may write root scripts. Save & Apply delegates to handleSave.
	view.handleSave = async () => {
		const saved = [], edits = [];
		const page = map.root.closest('#view');
		// Native parse() stages values before all fields have passed validation.
		// Defer those mutations on this map only so a failed save cannot leak
		// old values into a retry, especially if the user reverts a field.
		map.data = Object.create(uci);
		map.data.set = (pkg, sid, key, value) => {
			if (uci.get(pkg, sid, key) !== value)
				edits.push(() => uci.set(pkg, sid, key, value));
		};
		map.data.unset = (...args) => { edits.push(() => uci.unset(...args)); };
		map.data.save = () => saveConfig(table, service);
		page.inert = true;
		try {
			await map.save(async () => {
				await writeScripts(map, editors, saved);
				for (const commit of edits)
					commit();
			});
			if (saved.length)
				ui.addNotification(null, E('p', {}, [ _('Saved scripts'), ' · ', saved.join(', ') ]), 'info');
			return saved.length;
		}
		catch (err) {
			if (saved.length)
				ui.addNotification(null, E('p', {}, [ _('These scripts were already written to disk'), ' · ', saved.join(', ') ]));
			throw err;
		}
		finally {
			map.data = uci;
			page.inert = false;
		}
	};
	view.handleSaveApply = async (ev, mode) => {
		const wroteScripts = await view.handleSave();
		// Avoid LuCI's "no changes" dialog for a file-only save. Pending
		// changes anywhere in LuCI still use its normal apply/rollback flow.
		if (wroteScripts && !Object.keys(await uci.changes()).length)
			return;
		// Only the explicit "Apply unchecked" entry may bypass confirmation.
		return ui.changes.apply(String(mode) !== '1');
	};
	// Discard local row additions, removals, ordering and any UCI edits
	// left by a failed validation. Keep changes previously saved in LuCI.
	map.reset = async () => {
		uci.unload('routerha');
		return map.render();
	};
}

// TableSection normally saves the entire map when adding/removing a row.
// Only redraw the service list and retain the live widgets for existing rows.
function editServices(table) {
	const redraw = async ev => {
		const section = ev.currentTarget.closest('.cbi-tblsection');
		const next = await table.render();
		for (const row of section.querySelectorAll('tr[data-sid]')) {
			const replacement = next.querySelector('#' + row.id);
			replacement?.replaceWith(row);
		}
		section.replaceWith(next);
		table.map.checkDepends();
	};
	table.handleAdd = async ev => {
		const sid = uci.add('routerha', 'service');
		await redraw(ev);
		table.map.findElement('id', 'cbi-routerha-' + sid)?.querySelector('select, input')?.focus();
	};
	table.handleRemove = (sid, ev) => {
		uci.remove('routerha', sid);
		return redraw(ev);
	};
}

function interfaceList(section, base, networks, protection) {
	const field = section.option(form.DummyValue, 'network', _('Managed interfaces'),
		_('Enabled on MASTER and disabled on BACKUP. The auto setting is preserved. After a power failure, interfaces set to start automatically may come up before the election and conflict with the current MASTER.'));
	const saved = () => L.toArray(uci.get('routerha', 'managed', 'network'));
	let rows;
	const reason = (name, link) => {
		if (!networks.includes(name))
			return _('Unavailable');
		if (name === link)
			return _('Management and heartbeat interface');
		if (!protection?.[link])
			return L.hasViewPermission() ? _('RouterHA check unavailable') : '';
		return protection[link][name] ? _('Protected dependency or shared device') : '';
	};
	function refresh(link) {
		for (const row of rows || []) {
			const why = reason(row.name, link);
			// An old selection may have become protected. Allow removing it once.
			row.box.disabled = !!section.map.readonly || !L.hasViewPermission() || !protection?.[link] || (!!why && !row.box.checked);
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
			section.map.data.set('routerha', sid, 'network', after);
		else
			section.map.data.unset('routerha', sid, 'network');
	};
	return field;
}

function diagnostics(report) {
	const lines = [];
	for (const error of report?.errors || [])
		lines.push(E('p', { 'class': 'alert-message error' }, [ error ]));
	for (const warning of report?.warnings || [])
		lines.push(E('p', { 'class': 'alert-message warning' }, [ warning ]));
	return E('div', {}, lines.length ? [ E('strong', {}, [ _('Checks for the applied configuration') ]), ...lines ] : []);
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

// LuCI's range() also accepts decimals. The daemon requires canonical integers.
function integer(field, initial, min, max) {
	field.default = initial;
	field.datatype = 'range(' + min + ',' + max + ')';
	field.validate = (sid, value) => /^(0|[1-9]\d*)$/.test(value) || _('Enter a whole number without leading zeros.');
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
			L.resolveDefault(listServices(), null),
			uci.load('routerha'),
			uci.load('network')
		]);
		return { report, services: services && Object.keys(services).length ? services : null };
	},

	async render({ report, services }) {
		const checks = diagnostics(report);
		const title = E('span', { style: 'display:flex;align-items:center;justify-content:space-between;gap:.5em;flex-wrap:wrap' }, [
			'RouterHA', E('a', { 'class': 'btn', href: L.url('admin', 'status', 'routerha') }, [ _('View RouterHA status') ])
		]);
		const map = new form.Map('routerha', title, checks);
		const networks = uci.sections('network', 'interface')
			.filter(s => s.device !== 'lo' && ![ 'lo', 'loopback', 'lan_share', 'ha_backup' ].includes(s['.name']))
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
			return group;
		}

		function content(key, id, ...args) {
			return settings.taboption(key, form.SectionValue, '_' + id, ...args).subsection;
		}

		const main = tab('cluster', _('Cluster settings'), 'enabled', _('Enable RouterHA'),
			_('This node starts as BACKUP and can be elected MASTER even if all other modules are off.'));
		const base = required(main, form.ListValue, 'interface', _('Management and heartbeat interface'),
			_('Use a unique IPv4 address on each node in the same broadcast domain.'));
		addNetworks(base, uci.get('routerha', 'main', 'interface'));

		const cluster = main.option(form.Value, 'cluster_id', _('Cluster ID'),
			_('Use the same 16 lowercase hexadecimal digits on all nodes. Generate a separate ID for testing.'));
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
		const priority = required(main, form.Value, 'priority', _('Priority'), _('Use 1 to 254. Higher values win, with the higher management IPv4 address breaking ties.'));
		integer(priority, '100', 1, 254);
		required(main, form.Flag, 'preempt', _('Preemption'),
			_('Take over from a lower-priority master. Failover still works when preemption is off.'));
		const delay = required(main, form.Value, 'preempt_delay', _('Preemption delay (seconds)'));
		integer(delay, '10', 0, 3600);
		detail(delay, 'preempt');

		tab('gateway', _('Shared gateway'), 'gateway', _('Enable shared gateway'),
			_('Disable DHCPv4, DHCPv6, RA and NDP proxy on the management interface first.'));
		const gateway = content('gateway', 'gateway', form.NamedSection, 'gateway', 'gateway');
		const mac = gateway.option(form.Value, 'macaddr', _('Shared MAC address'),
			_('Use the same unicast MAC on all nodes, distinct from their management MAC addresses.'));
		mac.placeholder = '02:00:00:00:01:01';
		mac.datatype = 'macaddr';
		mac.validate = (sid, v) => !v || (!(parseInt(v, 16) & 1) && v !== '00:00:00:00:00:00') || _('Enter a unicast MAC address');
		const metric = required(gateway, form.Value, 'metric', _('Route metric'),
			_('Use a lower metric here than on the management interface, e.g. 10 here and 100 on the management interface. RouterHA leaves the management metric unchanged.'));
		integer(metric, '10', 0, 65535);

		// Group controls by protocol while keeping the addresses in the gateway UCI section.
		const section4 = content('gateway', 'ipv4', form.NamedSection, 'ipv4', 'dhcp', 'IPv4');
		const ip = section4.option(form.Value, 'ipaddr', _('Shared IPv4 address / prefix'),
			_('Use the same gateway on every node, in the management subnet with the same prefix length.'));
		ip.ucisection = 'gateway';
		ip.placeholder = '192.0.2.1/24';
		ip.datatype = 'cidr4';
		ip.validate = sid => {
			const value = ip.formvalue(sid);
			if (!value)
				return true;
			const [addr, bits] = value.split('/');
			const bytes = addr.split('.').map(Number);
			const size = 2 ** (32 - Number(bits));
			const host = bytes.reduce((n, b) => n * 256 + b, 0) % size;
			return (/^([1-9]|[12]\d|30)$/.test(bits) && bytes[0] > 0 && bytes[0] !== 127 &&
				bytes[0] < 224 && host > 0 && host < size - 1) || _('Enter a usable IPv4 host address with a prefix length of 1 to 30.');
		};
		const ipv4 = required(section4, form.Flag, 'enabled', _('Enable DHCPv4 on the shared gateway'));
		const v4 = fragment(section4, 'ipv4', _('DHCPv4 options'));
		detail(v4, 'enabled');

		const section6 = content('gateway', 'ipv6', form.NamedSection, 'ipv6', 'dhcp', 'IPv6');
		const ipv6 = required(section6, form.Flag, 'ipv6', _('Enable shared IPv6'));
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

		tab('services', _('Service control'), 'services', _('Enable service control'),
			_('Set 1–60 seconds for start and restart, or leave blank for 10. Commands with timeouts above 10 seconds share 90 seconds per transition. Other commands share 45 seconds.'));
		const table = content('services', 'services', form.TableSection, 'service', null,
			_('Actions run from top to bottom. Drag to reorder. Unlisted services are left alone.'));
		table.anonymous = table.addremove = true;
		table.sortable = !!L.hasViewPermission();
		table.addbtntitle = _('Add service');
		table.renderSectionPlaceholder = () => E('em', {}, [ _('No services selected.') ]);
		editServices(table);
		// Never default a new row or a removed package to the first installed service.
		const service = required(table, services ? form.ListValue : form.Value, 'name', _('Service'));
		if (services) {
			service.value('', _('Select a service'));
			for (const name of Object.keys(services).filter(selectable).sort())
				service.value(name);
			const saved = new Set(table.cfgsections().map(sid => uci.get('routerha', sid, 'name')));
			for (const name of saved)
				if (validName(name) && (!selectable(name) || !Object.hasOwn(services, name)))
					service.value(name, name + ' (' + _('Unavailable') + ')');
		}
		else
			table.description = _('The service list is unavailable. Enter the exact service name or reload the page.');
		const available = name => selectable(name) && (!services || Object.hasOwn(services, name));
		service.validate = (sid, value) => available(value) || _('Service unavailable or protected');
		validateOnUse(service, () => enabled('services'));
		for (const key of [ 'master', 'backup' ]) {
			const action = required(table, form.ListValue, key, key === 'master' ? _('On MASTER') : _('On BACKUP'));
			action.default = 'none';
			action.value('none', _('No action'));
			action.value('start', _('Start'));
			action.value('stop', _('Stop'));
			action.value('restart', _('Restart'));
			action.value('enable_start', _('Enable and start'));
			action.value('enable_restart', _('Enable and restart'));
			action.value('disable_stop', _('Disable and stop'));
		}
		const timeout = table.option(form.Value, 'start_timeout', _('Start timeout (s)'));
		timeout.placeholder = '10';
		timeout.datatype = 'range(1,60)';
		timeout.validate = (sid, value) => !value || /^([1-9]|[1-5][0-9]|60)$/.test(value)
			|| _('Enter a whole number from 1 to 60, or leave blank for 10 seconds.');
		validateOnUse(timeout, () => enabled('services'));

		tab('scripts', _('Advanced scripts'), 'scripts', _('Enable role scripts'),
			_('Each script runs as root for up to 15 seconds, independently of service control. Saving writes the files immediately without running them. UCI rollback does not restore scripts.'));
		const scripts = [
			scriptEditor(settings, 'MASTER',
				_('On promotion, RouterHA waits 1 second before starting work. This script runs after gateway and interface actions and before MASTER service actions.')),
			scriptEditor(settings, 'BACKUP',
				_('On demotion, this script runs after network teardown and before BACKUP service actions. Startup and normal shutdown use the same sequence.'))
		];

		bindActions(this, map, scripts, table, service);
		const parse = map.parse.bind(map);
		map.parse = async () => {
			if (enabled('cluster') && !cluster.formvalue('main'))
				throw new TypeError(_('Set the cluster ID before enabling RouterHA.'));
			if (enabled('cluster') && !networks.includes(base.formvalue('main')))
				throw new TypeError(_('Choose an existing management and heartbeat interface.'));
			if (enabled('interfaces') || interfaces.changed())
				interfaces.checkSelection(base.formvalue('main'));
			const serviceIds = table.cfgsections();
			if (enabled('services') || serviceIds.some(sid => !service.cfgvalue(sid) || changed(service, sid))) {
				const names = serviceIds.map(sid => service.formvalue(sid));
				if (names.some(name => !name))
					throw new TypeError(_('Choose a service or delete the empty row.'));
				if (!names.every(available))
					throw new TypeError(_('Service unavailable or protected'));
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
			if (enabled('gateway'))
				dhcp.check(options4, options6, ip.formvalue('ipv4'));

			await parse();
			if (options4)
				dhcp.update(map.data, 'ipv4', options4);
			if (options6)
				dhcp.update(map.data, 'ipv6', options6);
		};

		return E('div', {}, [ E('style', {}, [ layout ]), await map.render() ]);
	}
});
