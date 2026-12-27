import { queue, plan } from '../package/routerha/files/usr/share/routerha/executor.uc';

let t = 0, finish, history = [];
const q = queue((role, mode, done) => {
	assert(!finish, 'overlapping operations');
	push(history, mode + ':' + role);
	finish = done;
}, () => t);
function complete(errors) {
	let done = finish;
	finish = null;
	done(errors || []);
}
q.request('MASTER');
q.request('BACKUP');
assert(q.status().pending == 'BACKUP');
q.request('MASTER');
assert(q.status().pending == null);
t = 101;
complete();
t = 2000;
q.request('BACKUP');
q.maintain('MASTER');
assert(q.status().protection_remaining_ms == 1101);
q.request('MASTER');
q.request('BACKUP');
t = 3100;
q.advance();
assert(!finish);
t++;
q.advance();
assert(q.status().current == 'BACKUP');
complete(['failure']);
assert(index(q.status().last_result,'failure') >= 0);
t += 3000;
q.advance();
q.maintain('BACKUP');
q.request('MASTER');
assert(q.status().pending == 'MASTER');
complete();
q.request('BACKUP');
q.request('MASTER');
q.stop();
q.request('MASTER');
assert(q.status().pending == 'BACKUP');
complete();
assert(!q.drained());
t += 3000;
q.advance();
assert(q.status().current == 'BACKUP');
complete();
t += 3000;
q.advance();
assert(q.drained());
assert(join(',',history) == 'switch:MASTER,switch:BACKUP,repair:BACKUP,switch:MASTER,switch:BACKUP');
const cfg = { services: [
	{ name: 'test', master: 'enable_restart', backup:'disable_stop' },
	{ name: 'other', master: 'none', backup:'start' }
] };
function names(role, mode) { return join(',', map(plan(cfg,role,mode), s => s.name)); }
assert(names('MASTER','switch') == 'network,custom.sh,test enable,test restart');
assert(names('BACKUP','switch') == 'custom.sh,test disable,test stop,other start,network');
assert(names('MASTER','repair') == 'network');
let tasks = [];
const m = queue((role,mode,done) => { push(tasks,mode); done([]); }, () => t);
m.request('MASTER');
m.maintain('MASTER');
m.maintain('MASTER');
assert(join(',',tasks) == 'switch');
t += 3000;
m.advance();
assert(join(',',tasks) == 'switch,repair');

// The simulated queue uses the same cooldown, coalescing and STOP semantics.
const sim = queue(null, () => t);
sim.request('BACKUP');
assert(sim.status().last_result === 'BACKUP SIMULATED');
sim.request('MASTER');
assert(sim.status().pending == 'MASTER');
sim.request('BACKUP');
assert(!sim.status().pending);
sim.request('MASTER');
t += 2999;
sim.advance();
assert(sim.status().pending == 'MASTER' && sim.status().protection_remaining_ms == 1);
t++;
sim.advance();
assert(sim.status().last_result === 'MASTER SIMULATED');
sim.maintain('MASTER');
sim.stop();
assert(!sim.drained() && sim.status().pending == 'BACKUP');
t += 3000;
sim.advance();
assert(sim.status().last_result === 'BACKUP SIMULATED');
t += 3000;
sim.advance();
assert(sim.drained());
print('executor scenarios passed\n');
