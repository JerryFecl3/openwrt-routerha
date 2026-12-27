// One running operation, a cooldown and a single replaceable role request.
// The caller drives advance() from the monotonic election timer.
export function queue(start, now) {
	let current, pending, repair, until, running = false, stopping = false;
	let result, applied;

	function advance() {
		if (running || (until && now() < until))
			return;
		until = current = null;
		if (!pending && !repair)
			return;

		let mode = pending ? 'switch' : 'repair';
		let role = pending || repair;
		if (pending)
			current = role;
		pending = repair = null;
		running = true;
		function complete(errors) {
			running = false;
			if (mode == 'switch') {
				result = role + (length(errors) ? ' — ' + join(' / ', errors) : ' OK');
				applied = role;
				until = now() + 3000;
			}
			advance();
		}
		start(role, mode, complete);
	}

	function request(role) {
		if (stopping)
			return;
		pending = role == (current || applied) ? null : role;
		repair = null;
		advance();
	}

	function stop() {
		stopping = true;
		repair = null;
		pending = current == 'BACKUP' ? null : 'BACKUP';
		advance();
	}

	function maintain(role) {
		if (!stopping && !pending && (current || applied) == role) {
			repair = role;
			advance();
		}
	}

	function status() {
		return {
			current: running ? (current || 'REPAIR') : null, pending, last_result: result,
			protection_remaining_ms: until ? max(0, until - now()) : null
		};
	}
	return { request, maintain, advance, status, stop, drained: () => !running && !until && !pending };
}

export function plan(cfg, role, mode) {
	const network = { name: 'network', seconds: 30, args: [
		'/usr/bin/ucode', '/usr/share/routerha/worker.uc', mode, role
	] };
	if (mode == 'cleanup')
		return [network];
	if (mode != 'switch')
		return cfg.gateway ? [network] : [];

	let steps = [];
	if (cfg.modules.scripts) {
		let file = role == 'MASTER' ? 'master.sh' : 'backup.sh';
		push(steps, { name: file, hook: true, seconds: 15, args: ['/bin/sh', '/etc/routerha/' + file, role] });
	}
	for (let svc in cfg.services) {
		let action = role == 'MASTER' ? svc.master : svc.backup;
		if (action == 'none')
			continue;
		for (let verb in split(action, '_')) {
			let starting = verb == 'start' || verb == 'restart';
			let seconds = starting ? (svc.start_timeout ?? 10) : 10;
			push(steps, { name: svc.name + ' ' + verb, seconds, args: ['/etc/init.d/' + svc.name, verb] });
		}
	}
	if (!cfg.gateway && !length(cfg.networks))
		return steps;
	if (role == 'MASTER')
		unshift(steps, network);
	else
		push(steps, network);
	return steps;
}
