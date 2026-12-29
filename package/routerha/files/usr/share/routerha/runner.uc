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
	if (!length(steps)) {
		finish([]);
		return;
	}
	let errors = [], dir;
	// Only the network worker consumes a snapshot. Capture it before the grace period.
	if (steps[0].name == 'network') {
		dir = fs.mkdtemp(root + 'job.XXXXXX');
		let job = sprintf('%J', {
			interface: cfg.interface, device: cfg.device, ip: cfg.ip, subnet: cfg.subnet,
			networks: cfg.networks, gateway: cfg.gateway, dhcp: cfg.dhcp, zone: cfg.zone
		});
		if (dir && fs.writefile(dir + '/job.json', job) === length(job))
			push(steps[0].args, dir);
		else {
			push(errors, '无法保存网络执行参数');
			shift(steps);
		}
	}
	function next() {
		while (length(steps)) {
			let step = shift(steps);
			let limit = step.seconds;
			let child = uloop.process('/bin/sh', [
				'-c', supervise, 'routerha', '' + limit, ...step.args
			], null, (rc) => {
				if (rc != 0) {
					let detail = null;
					if (step.name == 'network') {
						try { detail = json(fs.readfile(dir + '/errors.json')); }
						catch (e) {}
					}
					if (type(detail) == 'array' && length(detail))
						push(errors, ...detail);
					else
						push(errors, step.name + (rc == 137 ? ' 超时或被终止（限时 ' + limit + ' 秒）' : ' 失败: ' + rc));
				}
				next();
			});
			if (child)
				return;
			push(errors, step.name + ' 无法创建进程');
		}
		if (dir) {
			fs.unlink(dir + '/job.json');
			fs.unlink(dir + '/errors.json');
			fs.rmdir(dir);
		}
		finish(errors);
	}
	// The queue owns this switch throughout the grace period. Keep heartbeats live.
	if (mode == 'switch' && role == 'MASTER') {
		if (uloop.timer(1000, next))
			return;
		push(errors, '无法启动切主等待定时器，立即执行');
	}
	next();
}
