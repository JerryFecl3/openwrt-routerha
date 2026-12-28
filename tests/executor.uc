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
const cfg = { modules:{ scripts:true }, gateway:{}, services: [
	{ name: 'test', master: 'enable_restart', backup:'disable_stop' },
	{ name: 'other', master: 'none', backup:'start' }
] };
function names(role, mode) { return join(',', map(plan(cfg,role,mode), s => s.name)); }
assert(names('MASTER','switch') == 'network,master.sh,test enable,test restart');
assert(names('BACKUP','switch') == 'network,backup.sh,test disable,test stop,other start');
assert(names('MASTER','repair') == 'network');
assert(plan(cfg,'MASTER','switch')[3].seconds == 10);
cfg.services[0].start_timeout = 45;
cfg.services[1].start_timeout = 5;
function limits(role) {
	return join(',', map(plan(cfg,role,'switch'), s => s.seconds));
}
assert(limits('MASTER') == '30,15,10,45');
assert(limits('BACKUP') == '30,15,10,10,5');
cfg.services[0].master = 'enable_start';
assert(limits('MASTER') == '30,15,10,45');
cfg.services[0].master = 'enable_restart';
let tasks = [];
const m = queue((role,mode,done) => { push(tasks,mode); done([]); }, () => t);
m.request('MASTER');
m.maintain('MASTER');
m.maintain('MASTER');
assert(join(',',tasks) == 'switch');
t += 3000;
m.advance();
assert(join(',',tasks) == 'switch,repair');

for (let mask = 0; mask < 16; mask++) {
	let spec = {
		modules:{ scripts:!!(mask & 8) }, gateway:(mask & 1) ? {} : null,
		networks:(mask & 2) ? ['wan'] : [], services:(mask & 4) ? cfg.services : []
	};
	for (let role in ['MASTER', 'BACKUP']) {
		let steps = plan(spec, role, 'switch');
		let names = map(steps, s => s.name);
		assert(index(names,'network') == ((mask & 3) ? 0 : -1));
		assert((index(names,lc(role)+'.sh') >= 0) == !!(mask & 8));
		assert((index(names,'other start') >= 0) == (role == 'BACKUP' && !!(mask & 4)));
		assert(index(names,role == 'MASTER' ? 'backup.sh' : 'master.sh') == -1);
		assert(length(plan(spec,role,'repair')) == (mask & 1));
	}
}
print('executor scenarios passed\n');
