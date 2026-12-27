'use strict';
'require baseclass';
'require rpc';
'require dom';
'require poll';

const callStatus = rpc.declare({ object: 'routerha', method: 'status', reject: true });

function duration(ms) {
	return Number.isFinite(ms) && ms >= 0 ? (ms / 1000).toFixed(1) + ' s' : '—';
}

function table(headings, rows) {
	// Always use child arrays. Peer names and diagnostics must remain text.
	return E('table', { 'class': 'table', style: 'overflow-wrap:anywhere' }, [
		...(headings.length ? [ E('tr', { 'class': 'tr table-titles' },
			headings.map(h => E('th', { 'class': 'th' }, [ h ]))) ] : []),
		...rows.map(row => E('tr', { 'class': 'tr' }, row.map((value, i) =>
			E('td', { 'class': 'td', 'data-title': headings[i] || '' }, [ value ?? '—' ]))))
	]);
}

function roleLabel(role) {
	return E('span', { 'class': role === 'MASTER' ? 'label success' : 'label notice' }, [ role ]);
}

function notice(message) {
	return E('p', { 'class': 'alert-message warning' }, [ message ]);
}

function section(title, body) {
	return E('div', { 'class': 'cbi-section' }, [ E('h3', {}, [ title ]), body ]);
}

function members(data) {
	return table([
		_('Hostname'), _('Management IPv4'), _('Role'), _('Priority'), _('Preemption'), _('Last heartbeat')
	], [data.local, ...data.peers].map((n, i) => [
		i === 0 ? [n.hostname, _('Local node')].filter(Boolean).join(' · ') : n.hostname || '—',
		n.ip, roleLabel(n.role), n.priority,
		n.preempt === true ? _('Enabled') : n.preempt === false ? _('Disabled') : null,
		i === 0 ? null : duration(n.last_seen_ms) + (Number.isInteger(n.seq) ? ' · #' + n.seq : '')
	]));
}

function progress(exec) {
	const rows = [];
	if (exec.current)
		rows.push([ _('Action in progress'), exec.current === 'REPAIR' ? _('Repairing network configuration') : exec.current ]);
	if (exec.protection_remaining_ms > 0)
		rows.push([ _('Protection time remaining'), duration(exec.protection_remaining_ms) ]);
	if (exec.pending)
		rows.push([ _('Pending action'), exec.pending ]);
	rows.push([ _('Last result'), exec.last_result || _('No completed transitions yet') ]);
	return table([], rows);
}

function resourceState(state) {
	switch (state) {
	case 'UP': return _('Up');
	case 'DOWN': return _('Down');
	case 'PENDING': return _('Starting');
	case 'DISABLED': return _('Disabled');
	default: return _('Unknown');
	}
}

function summary(data, compact) {
	if (!data)
		return notice(_('RouterHA status unavailable'));

	const items = [];
	if (data.state === 'running') {
		const nodes = [ data.local, ...data.peers ];
		const masters = nodes.filter(n => n.role === 'MASTER');
		if (compact)
			items.push(members(data));
		else {
			const gateway = data.gateway;
			const labels = { gateway: _('Shared gateway'), interfaces: _('Interface control'),
				services: _('Service control'), scripts: _('Advanced scripts') };
			const actions = Object.keys(labels).filter(k => data.modules?.[k]).map(k => labels[k]);
			const rows = [
				[ _('Local role'), roleLabel(data.local.role) ],
				[ masters.length > 1 ? _('Highest-ranked master') : _('Current master'),
					masters.find(n => n.ip === data.master_ip)?.ip || masters.map(n => n.ip).join(', ') || _('None') ],
				[ _('Visible nodes'), nodes.length ],
				[ _('Enabled modules'), actions.join(' · ') || _('None') ]
			];

			if (Number.isFinite(data.preempt_remaining_ms))
				rows.push([ _('Preemption delay remaining'), duration(data.preempt_remaining_ms) ]);
			if (gateway)
				rows.push([ _('Shared gateway on this node'), gateway?.ipaddr ?
					gateway.ipaddr + ' · ' + (gateway.up === true ? _('Up') : gateway.up === false ? _('Down') : _('Unknown')) : null ]);
			items.push(table([], rows));
		}

		if (masters.length > 1)
			items.push(notice(_('Multiple masters visible')));
		else if (data.startup_remaining_ms > 0)
			items.push(E('p', {}, [ _('Startup delay'), ' · ', duration(data.startup_remaining_ms) ]));
		else if (!masters.length)
			items.push(notice(_('No master visible')));
	}
	else {
		items.push(E('p', {}, [ data.state === 'disabled' ? _('RouterHA is disabled') : _('Startup blocked') ]));
	}

	if (compact && data.alerts.length)
		items.push(notice(data.alerts[0] + (data.alerts.length > 1 ? ' (+' + (data.alerts.length - 1) + ')' : '')));

	return E('div', {}, items);
}

return baseclass.extend({
	async read() {
		// A failed request must not break the whole LuCI overview or retain a stale role.
		try {
			const data = await callStatus();
			if (!['running', 'disabled', 'blocked'].includes(data?.state) ||
			    !Array.isArray(data.alerts) || !data.alerts.every(a => typeof a === 'string'))
				return false;

			if (data.state === 'running' && (!Array.isArray(data.peers) ||
			    ![data.local, ...data.peers].every(n => typeof n?.ip === 'string' &&
			        ['MASTER', 'BACKUP'].includes(n.role))))
				return false;

			return data;
		}
		catch (err) {
			return false;
		}
	},

	overview(data) {
		return summary(data, true);
	},

	live(data, render, hidden) {
		const panel = E('div', {}, [ render(data) ]);
		poll.add(async () => {
			if (hidden?.())
				return;
			const next = await this.read();
			if (!hidden?.())
				dom.content(panel, render(next));
		}, 5);
		return panel;
	},

	details(data) {
		const blocks = [ section(_('Overview'), summary(data, false)) ];
		if (data?.state === 'running') {
			blocks.push(section(_('Cluster members'), members(data)));

			if (data.execution)
				blocks.push(section(_('Local transitions'), progress(data.execution)));
		}

		if (Array.isArray(data?.resources) && data.resources.length)
			blocks.push(section(_('Local resources'), table([ _('Resource'), _('Observed state') ],
				data.resources.map(r => [ r?.name, resourceState(r?.state) ]))));

		if (data?.alerts?.length)
			blocks.push(section(_('Diagnostics'), E('ul', {}, data.alerts.map(a => E('li', {}, [ a ])))));

		return E('div', {}, blocks);
	}
});
