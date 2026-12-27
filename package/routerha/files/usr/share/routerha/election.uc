// Pure election state. All times are monotonic milliseconds supplied by the caller.
export const PORT = 29025;
export const MAX_PACKET = 512;
const EXPIRE = 3000;

function rank(a, b) {
	if (a.priority != b.priority)
		return b.priority - a.priority;

	let x = iptoarr(a.ip), y = iptoarr(b.ip);
	for (let i = 0; i < 4; i++)
		if (x[i] != y[i])
			return y[i] - x[i];

	return 0;
}

// Older normal-mode peers also reject unknown message types. An optional mode
// field alone would let a simulated MASTER displace a working gateway.
function packetType(cfg) {
	return cfg.mode === 'election' ? 'election-heartbeat' : 'heartbeat';
}

function valid(msg, cfg) {
	return type(msg) == 'object' && msg.version === 1 && msg.type === packetType(cfg) &&
		msg.cluster === cfg.cluster_id && type(msg.hostname) == 'string' &&
		type(msg.priority) == 'int' && msg.priority >= 1 && msg.priority <= 254 &&
		type(msg.preempt) == 'bool' && (msg.role === 'MASTER' || msg.role === 'BACKUP') &&
		type(msg.seq) == 'int' && msg.seq >= 0 && msg.seq <= 0xffffffff;
}

// Diagnostics only. A peer reusing our source address never gets a vote.
export function matchesCluster(raw, cfg) {
	try { return valid(json(raw), cfg); }
	catch (e) { return false; }
}

export function create(cfg, now) {
	const ready = now + EXPIRE;
	const peers = {};
	let role = 'BACKUP', seq = 0, target = null, due = null;

	function local() {
		return {
			ip: cfg.ip, hostname: cfg.hostname, priority: cfg.priority,
			preempt: cfg.preempt, role
		};
	}

	function heartbeat() {
		let raw = sprintf('%J', {
			version: 1, type: packetType(cfg), cluster: cfg.cluster_id,
			hostname: cfg.hostname, priority: cfg.priority, preempt: cfg.preempt, role, seq
		});
		seq = (seq + 1) % 4294967296;
		return raw;
	}

	function cancel() {
		target = due = null;
	}

	function receive(ip, port, raw, at) {
		if (ip == cfg.ip || port !== PORT || type(raw) != 'string' || length(raw) > MAX_PACKET)
			return false;
		let addr = type(ip) == 'string' ? iptoarr(ip) : null;
		if (length(addr) != 4 || !addr[0] || addr[0] == 127 || addr[0] >= 224)
			return false;

		let msg;
		try { msg = json(raw); }
		catch (e) { return false; }
		if (!valid(msg, cfg))
			return false;

		// A returning master may already have expired between timer ticks.
		if (target == ip && at - peers[ip].seen >= EXPIRE)
			cancel();

		peers[ip] = {
			ip, hostname: msg.hostname, priority: msg.priority,
			preempt: msg.preempt, role: msg.role, seq: msg.seq, seen: at
		};
		return true;
	}

	function live(at, expire) {
		let nodes = [];
		for (let ip, peer in peers) {
			if (at - peer.seen < EXPIRE)
				push(nodes, peer);
			else if (expire) {
				if (target == ip)
					cancel();
				delete peers[ip];
			}
		}
		return sort(nodes, rank);
	}

	// Only perform the final preflight when a promotion would actually happen.
	function promote(check) {
		if (type(check) == 'function' ? check() : check) {
			cancel();
			role = 'MASTER';
		}
	}

	function tick(at, canPromote) {
		let others = live(at, true);
		let masters = filter(others, n => n.role == 'MASTER');
		let me = local();

		if (role == 'MASTER') {
			if (length(masters) && rank(masters[0], me) < 0)
				role = 'BACKUP';
			return role;
		}

		if (at < ready || length(masters) > 1) {
			cancel();
			return role;
		}

		if (!length(masters)) {
			// A higher ranked live backup blocks us even if it cannot take over.
			cancel();
			if (!length(others) || rank(me, others[0]) < 0)
				promote(canPromote);
			return role;
		}

		let master = masters[0];
		if (!me.preempt || me.priority <= master.priority ||
		    length(filter(others, n => n.role == 'BACKUP' && n.preempt && rank(n, me) < 0))) {
			cancel();
			return role;
		}

		if (target != master.ip) {
			target = master.ip;
			due = at + cfg.preempt_delay * 1000;
		}

		if (at >= due)
			promote(canPromote);
		return role;
	}

	function status(at) {
		let others = live(at, false);
		let leader = role == 'MASTER' ? local() : null;
		let visible = [];
		for (let n in others) {
			if (n.role == 'MASTER' && (!leader || rank(n, leader) < 0))
				leader = n;
			push(visible, {
				ip: n.ip, hostname: n.hostname, priority: n.priority, preempt: n.preempt,
				role: n.role, seq: n.seq, last_seen_ms: at - n.seen
			});
		}
		return {
			local: local(), peers: visible, master_ip: leader?.ip,
			startup_remaining_ms: at < ready ? ready - at : null,
			preempt_remaining_ms: due != null && target == leader?.ip ? max(due - at, 0) : null
		};
	}

	return { receive, tick, heartbeat, status };
}
