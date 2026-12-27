import { create, matchesCluster, PORT, MAX_PACKET } from '../package/routerha/files/usr/share/routerha/election.uc';

const cluster = '0123456789abcdef';
function ip(id) {
	return '192.0.2.' + id;
}

function node(id, priority, preempt, delay) {
	return create({
		ip: ip(id), priority, cluster_id: cluster, hostname: 'Router',
		preempt: !!preempt, preempt_delay: delay ?? 10
	}, 0);
}

function packet(priority, role, preempt) {
	return {
		version: 1, type: 'heartbeat', cluster, hostname: 'Router',
		priority, role, seq: 1, preempt: !!preempt
	};
}

function hear(me, at, id, priority, role, preempt) {
	assert(me.receive(ip(id), PORT, sprintf('%J', packet(priority, role, preempt)), at));
	return me.tick(at, true);
}

// Even an identical cluster ID cannot mix normal (including v0.1) and simulated voters.
let fixture = { mode:'election', cluster_id:cluster, ip:ip(1), priority:200, preempt:false, hostname:'lab' };
let production = { ...fixture, mode:'normal', ip:ip(2), priority:10 };
let lab = create(fixture, 0), real = create(production, 0), sibling = create({ ...fixture, ip:ip(3) }, 0);
assert(lab.tick(3000, true) == 'MASTER');
let simulated = lab.heartbeat(), normal = real.heartbeat();
assert(json(simulated).type === 'election-heartbeat' && json(normal).type === 'heartbeat');
assert(matchesCluster(simulated, fixture) && !matchesCluster(simulated, production));
assert(!matchesCluster(normal, fixture) && matchesCluster(normal, production));
assert(!real.receive(ip(1), PORT, simulated, 3001) && real.tick(3001,true) == 'MASTER');
assert(!lab.receive(ip(2), PORT, real.heartbeat(), 3002));
assert(!length(real.status(3002).peers) && !length(lab.status(3002).peers));
assert(sibling.receive(ip(1), PORT, simulated, 3002) && sibling.tick(3002,true) == 'BACKUP');

// T13: initial holdoff and a higher-ranked node joining just before expiry.
let a = node(10, 100);
let first = json(a.heartbeat());
assert(first.role == 'BACKUP' && first.cluster == cluster && first.preempt === false);
assert(json(a.heartbeat()).seq == first.seq + 1);
assert(a.tick(2999, true) == 'BACKUP' && a.status(2999).startup_remaining_ms == 1);
assert(a.tick(3000, true) == 'MASTER' && a.status(3000).master_ip == ip(10));
assert(json(a.heartbeat()).role == 'MASTER');
let b = node(9, 99);
assert(hear(b, 2900, 10, 100, 'BACKUP') == 'BACKUP');
assert(b.tick(3000, true) == 'BACKUP');
assert(hear(b, 3001, 10, 100, 'MASTER') == 'BACKUP');

// T14: bad packets do not extend a member's lifetime.
let sample = packet(100, 'MASTER');
for (let k, v in {
	version:2, type:'bye', cluster:'0123456789abcde0', priority:255,
	role:'INIT', preempt:1, hostname:42, seq:4294967296
}) {
	let msg = { ...sample, [k]: v };
	assert(!b.receive(ip(10), PORT, sprintf('%J', msg), 6000), k);
	delete msg[k];
	assert(!b.receive(ip(10), PORT, sprintf('%J', msg), 6000), k);
}
for (let bad in ['null', '0', '[]', '{', '{}', '}{', sprintf('%J', { ...sample, seq: -1 }),
                 sprintf('%J', { ...sample, priority: '100' }), sprintf('%J', { ...sample, priority: 0 })])
	assert(!b.receive(ip(10), PORT, bad, 6000));
let raw = sprintf('%J', sample);
assert(!b.receive(ip(9), PORT, raw, 6000));
assert(!b.receive(ip(10), PORT + 1, raw, 6000));
assert(!b.receive('::1', PORT, raw, 6000));
assert(!b.receive('bad', PORT, raw, 6000));
assert(!b.receive('0.0.0.0', PORT, raw, 6000));
assert(!b.receive('255.255.255.255', PORT, raw, 6000));
let full = raw;
while (length(full) < MAX_PACKET) full += " ";
assert(length(full) == MAX_PACKET && !b.receive(ip(10), PORT, full + ' ', 6000));
assert(b.tick(6000, true) == 'BACKUP' && b.status(6000).peers[0].last_seen_ms == 2999);
assert(b.tick(6001, true) == 'MASTER' && !length(b.status(6001).peers));
assert(b.receive(ip(10), PORT, full, 6002));
assert(b.tick(6002, true) == 'BACKUP');
for (let seq in [0xffffffff, 0, 0, 9, 3])
	assert(b.receive(ip(10), PORT, sprintf('%J', { ...sample, seq }), 6010));
assert(b.status(6010).peers[0].seq == 3);

// T02: strict ordering, no fallback when the highest backup is blocked.
let nodes = [];
for (let id = 0; id < 4; id++)
	push(nodes, node(id + 1, 100 - id));
function broadcast(from, at) {
	let raw = nodes[from].heartbeat();
	for (let i = 0; i < 4; i++)
		if (i != from)
			assert(nodes[i].receive(ip(from + 1), PORT, raw, at));
}
for (let i = 0; i < 4; i++)
	broadcast(i, 2000);
for (let i = 0; i < 4; i++)
	assert(nodes[i].tick(3000, true) == (i == 0 ? 'MASTER' : 'BACKUP'));
broadcast(0, 3000);
for (let t = 4000; t <= 16000; t += 1000) {
	for (let i = 1; i < 4; i++)
		broadcast(i, t);
	for (let i = 1; i < 4; i++)
		assert(nodes[i].tick(t, i != 1) == 'BACKUP');
}
broadcast(2, 18000);
assert(nodes[2].tick(19000, true) == 'MASTER');
assert(nodes[3].tick(19000, true) == 'BACKUP');

// T12/T15: IP order is numeric, used for elections and split brain only.
let lo = node(9, 100, true, 0), hi = node(10, 100, true, 0);
assert(hear(lo, 3000, 10, 100, 'BACKUP') == 'BACKUP');
assert(hear(hi, 3000, 9, 100, 'BACKUP') == 'MASTER');
assert(hear(hi, 3100, 9, 100, 'MASTER') == 'MASTER');
assert(hear(lo, 3100, 10, 100, 'MASTER') == 'BACKUP');
assert(lo.tick(6100, true) == 'MASTER');
assert(hear(lo, 6200, 10, 100, 'MASTER') == 'BACKUP');
let same = node(10, 100, true, 0);
assert(hear(same, 3000, 9, 100, 'MASTER') == 'BACKUP');
assert(same.status(3000).preempt_remaining_ms == null);

// T16: higher backups opting out cannot block preemption. Never extend a
// countdown on each heartbeat and never add another three seconds at expiry.
let p = node(10, 100, true, 10);
for (let t = 0; t <= 12000; t += 1000) {
	assert(hear(p, t, 9, 90, 'MASTER') == 'BACKUP');
	assert(hear(p, t, 11, 110, 'BACKUP', false) == 'BACKUP');
	assert(p.status(t).preempt_remaining_ms === (t < 3000 ? null : 13000 - t));
}
assert(p.tick(13000, true) == 'MASTER');
assert(p.status(13000).preempt_remaining_ms == null);
let instant = node(10, 100, true, 0);
assert(hear(instant, 3000, 9, 90, 'MASTER') == 'MASTER');
let outage = node(10, 100, true, 10);
assert(hear(outage, 3000, 9, 90, 'MASTER') == 'BACKUP');
assert(outage.tick(6000, true) == 'MASTER');

// T17: another candidate, multiple masters and a changed master reset delay.
let q = node(10, 100, true, 2);
assert(hear(q, 3000, 9, 90, 'MASTER') == 'BACKUP');
assert(hear(q, 3500, 11, 110, 'BACKUP', true) == 'BACKUP');
assert(q.status(3500).preempt_remaining_ms == null);
assert(hear(q, 4000, 11, 110, 'BACKUP', false) == 'BACKUP');
assert(q.status(4000).preempt_remaining_ms == 2000);
assert(hear(q, 4200, 12, 95, 'MASTER') == 'BACKUP');
assert(q.status(4200).master_ip == ip(12) && q.status(4200).preempt_remaining_ms == null);
assert(hear(q, 4500, 9, 90, 'BACKUP') == 'BACKUP');
assert(q.status(4500).preempt_remaining_ms == 2000);
assert(hear(q, 5000, 12, 105, 'MASTER') == 'BACKUP');
assert(q.status(5000).preempt_remaining_ms == null);
assert(hear(q, 5200, 12, 95, 'MASTER') == 'BACKUP');
assert(hear(q, 8200, 12, 95, 'MASTER') == 'BACKUP');
assert(q.status(8200).preempt_remaining_ms == 2000);
assert(q.tick(10200, false) == 'BACKUP');
assert(q.tick(10201, true) == 'MASTER');
assert(q.tick(10202, false) == 'MASTER');

// Preflight is evaluated only at the promotion boundary, never on an active master.
let checked = 0;
function check() { return ++checked >= 2; }
let gated = node(10, 100, true, 1);
assert(gated.tick(2999, check) == 'BACKUP' && !checked);
assert(gated.receive(ip(9), PORT, sprintf('%J', packet(90, 'MASTER')), 3000));
assert(gated.tick(3000, check) == 'BACKUP' && !checked);
assert(gated.tick(4000, check) == 'BACKUP' && checked == 1);
assert(gated.tick(4200, check) == 'MASTER' && checked == 2);
assert(gated.tick(4300, check) == 'MASTER' && checked == 2);
let sole = node(1, 100);
assert(sole.tick(3000, check) == 'MASTER' && checked == 3);
print("ok: startup, validation, expiry, four nodes, split brain, preemption and blocking\n");
