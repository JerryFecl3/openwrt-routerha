import * as fs from 'fs';
import * as uloop from 'uloop';
import { plan } from './executor.uc';

const root = '/var/run/routerha/';
export function now() {
	let t = clock(true);
	return t[0] * 1000 + int(t[1] / 1000000);
}

// GNU timeout owns a separate process group. The shell reaps the monitor and
// converts a signal to an exit status (uloop.process alone loses that signal).
const supervise = 'exec 9>/var/run/routerha/step.lock; flock 9 || exit 125; ' +
	'/usr/libexec/timeout-coreutils -s KILL "$@" 9>&-; rc=$?; exit "$rc"';

export function run(cfg, role, mode, finish) {
	let steps = plan(cfg, role, mode);
	let errors = [], serviceBudget = 45000;
	// A worker orphaned by an unexpected daemon exit keeps its own snapshot.
	let dir = fs.mkdtemp(root + 'job.XXXXXX');
	let job = sprintf('%J', {
		interface: cfg.interface, device: cfg.device, ip: cfg.ip, subnet: cfg.subnet,
		networks: cfg.networks, gateway: cfg.gateway, dhcp: cfg.dhcp, zone: cfg.zone
	});
	if (!dir || fs.writefile(dir + '/job.json', job) !== length(job)) {
		if (dir) {
			fs.unlink(dir + '/job.json');
			fs.rmdir(dir);
		}
		finish(['无法保存执行参数']);
		return;
	}
	function next() {
		while (length(steps)) {
			let step = shift(steps);
			if (step.name == 'custom.sh' && !fs.stat('/etc/routerha/custom.sh'))
				continue;
			if (step.name == 'network')
				push(step.args, dir);
			let service = step.name != 'network' && step.name != 'custom.sh';
			if (service && serviceBudget < 1000) {
				push(errors, step.name + ' 超出整轮服务时限');
				continue;
			}
			let limit = service ? min(step.seconds, int(serviceBudget / 1000)) : step.seconds;
			let started = now();
			let child = uloop.process('/bin/sh', [
				'-c', supervise, 'routerha', '' + limit, ...step.args
			], null, (rc) => {
				if (service)
					serviceBudget -= now() - started;
				if (rc != 0) {
					let detail = null;
					if (step.name == 'network') {
						try { detail = json(fs.readfile(dir + '/errors.json')); }
						catch (e) {}
					}
					if (type(detail) == 'array' && length(detail))
						push(errors, ...detail);
					else
						push(errors, step.name + (rc == 137 ? ' 超时或被终止' : ' 失败: ' + rc));
				}
				next();
			});
			if (child)
				return;
			push(errors, step.name + ' 无法创建进程');
		}
		fs.unlink(dir + '/job.json');
		fs.unlink(dir + '/errors.json');
		fs.rmdir(dir);
		finish(errors);
	}
	next();
}
