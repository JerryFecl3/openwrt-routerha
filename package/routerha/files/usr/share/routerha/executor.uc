// One running operation, a cooldown and a single replaceable role request.
// The caller drives advance() from the monotonic election timer.
export function queue(start, now) {
	// Election-only queues have no handle to the real runner.
	const simulated = start === null;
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
				result = role + (simulated ? ' SIMULATED' :
					length(errors) ? ' — ' + join(' / ', errors) : ' OK');
				applied = role;
				until = now() + 3000;
			}
			advance();
		}
		if (simulated)
			complete([]);
		else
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
		if (!simulated && !stopping && !pending && (current || applied) == role) {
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
	if (mode != 'switch')
		return [network];

	let steps = [{ name: 'custom.sh', seconds: 15, args: ['/bin/sh', '/etc/routerha/custom.sh', role] }];
	for (let svc in cfg.services) {
		let action = role == 'MASTER' ? svc.master : svc.backup;
		if (action == 'none')
			continue;
		for (let verb in split(action, '_'))
			push(steps, { name: svc.name + ' ' + verb, seconds: 10, args: ['/etc/init.d/' + svc.name, verb] });
	}
	if (role == 'MASTER')
		unshift(steps, network);
	else
		push(steps, network);
	return steps;
}
