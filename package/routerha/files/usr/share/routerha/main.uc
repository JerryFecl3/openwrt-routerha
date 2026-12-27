import * as uloop from 'uloop';
import * as ubus from 'ubus';
import * as fs from 'fs';
import * as config from './config.uc';
import * as election from './election.uc';
import * as transport from './transport.uc';
import { queue } from './executor.uc';
import { inspect } from './network.uc';
import { now, run } from './runner.uc';

uloop.init();
const bus = ubus.connect(), net = ubus.connect(null, 1);
if (!bus || !net)
	die('ubus unavailable');

let active, role, vote, udp, jobs, draining, quitting = false;
let report, transitionErrors = [], repairErrors = [], socketError, lastAlert;
let nextCheck = 0, nextPromotion = 0, retry = 15000, reload = false;
let boundIndex, sent = [], duplicateUntil = 0;

function alerts() {
	return uniq([...report.errors, ...transitionErrors, ...repairErrors,
		...(socketError ? [socketError] : []),
		...(now() < duplicateUntil ? ['疑似重复的管理 IPv4，收到与本机不同的同源心跳'] : []),
		...report.warnings]);
}

function record() {
	let text = join(' / ', alerts());
	if (text != lastAlert && (text || lastAlert))
		warn((text || '检查已恢复正常') + '\n');
	lastAlert = text;
}

function status() {
	let at = now();
	let state = active ? 'running' : report.cfg.enabled === false ? 'disabled' : 'blocked';
	let cfg = active || report.cfg;
	let data = {
		state, mode: cfg.mode, alerts: state == 'disabled' ? [] : alerts(),
		resources: [], execution: jobs?.status()
	};
	if (cfg.mode === 'normal') {
		data.gateway = { ipaddr: cfg.gateway?.ipaddr, up: report.up };
		data.resources = report.resources || [];
	}
	return vote ? { ...data, ...vote.status(at) } : data;
}

function probe(includeProtection) {
	try {
		report = config.read(net, includeProtection);
		if (report.cfg.mode === 'normal' && !length(report.errors))
			report.errors = inspect(report.cfg);
	}
	catch (err) {
		report = { cfg: {}, errors: ['配置检查失败: ' + err.message], warnings: [] };
	}
	if (active || report.cfg.enabled)
		record();
	return !length(report.errors);
}

function dispatch(target, mode, done) {
	let cfg = active;
	run(cfg, target, mode, (errors) => {
		if (mode == 'switch') {
			transitionErrors = errors;
			repairErrors = [];
		}
		else
			repairErrors = errors;
		retry = length(errors) ? min(300000, retry * 2) : 15000;
		nextCheck = now() + retry;
		if (!draining)
			probe();
		done(errors);
	});
}

function send() {
	if (!udp)
		return;
	let packet = vote.heartbeat();
	push(sent, packet);
	if (length(sent) > 8)
		shift(sent);
	socketError = udp.send(packet) ? null : '心跳发送失败';
	record();
}

function sameNode(cfg) {
	return active.mode === cfg.mode && active.interface == cfg.interface && active.device == cfg.device &&
		active.ip == cfg.ip && active.cluster_id == cfg.cluster_id;
}

function permit() {
	if (now() < nextPromotion || socketError || !udp)
		return false;
	if (!probe() || !sameNode(report.cfg) || !report.cfg.enabled) {
		nextPromotion = now() + 3000;
		return false;
	}
	return true;
}

function decide() {
	let target = vote.tick(now(), permit);
	if (target != role) {
		role = target;
		send();
		warn('选举角色 ' + role + '\n');
		jobs.request(role);
	}
}

function connect(cfg) {
	try {
		let idx = fs.readfile('/sys/class/net/' + cfg.device + '/ifindex');
		if (udp && idx == boundIndex && !socketError)
			return true;
		udp?.close();
		udp = null;
		udp = transport.open(cfg.device, cfg.ip, (addr, port, raw) => {
			if (addr == cfg.ip && port == election.PORT && index(sent, raw) < 0 &&
			    election.matchesCluster(raw, cfg))
				duplicateUntil = now() + 10000;
			if (!draining && vote.receive(addr, port, raw, now()))
				decide();
		});
		boundIndex = idx;
		socketError = null;
		return true;
	}
	catch (e) {
		socketError = '无法绑定心跳接口: ' + e.message;
		record();
		return false;
	}
}

function drain() {
	if (!active || draining)
		return;
	draining = true;
	udp?.close();
	udp = null;
	jobs.stop();
}

function inspectNow(allowReload, includeProtection) {
	nextCheck = now() + retry;
	let valid = probe(includeProtection), cfg = report.cfg;
	if (draining)
		return;
	// Finish the old queue under its original authority. A simulated MASTER
	// cannot become a real one without a fresh startup and full preflight.
	if (active && allowReload && ((cfg.enabled === false && cfg.interface) ||
	    (active.mode !== cfg.mode && (cfg.mode === 'normal' || cfg.mode === 'election')))) {
		drain();
		return;
	}
	if (!valid || !cfg.enabled)
		return;
	if (active) {
		if (!sameNode(cfg) || (allowReload && cfg.mode === 'normal' && (
		    sprintf('%J', cfg.networks) != sprintf('%J', active.networks) ||
		    sprintf('%J', cfg.services) != sprintf('%J', active.services)))) {
			if (allowReload)
				drain();
			else {
				push(report.errors, '运行模式、基础接口、地址或集群已变化，请核对后重新加载 RouterHA');
				record();
			}
			return;
		}
		// Existing services and interfaces change authority only on explicit reload.
		active.hostname = cfg.hostname;
		if (cfg.mode === 'normal')
			for (let k in ['zone','subnet','prefix','gateway','dhcp'])
				active[k] = cfg[k];
		if (allowReload)
			for (let k in ['priority','preempt','preempt_delay'])
				active[k] = cfg[k];
		connect(active);
		if (cfg.mode === 'normal')
			jobs.maintain(role);
		return;
	}
	if (!connect(cfg))
		return;
	active = cfg;
	vote = election.create(active, now());
	role = 'BACKUP';
	jobs = queue(cfg.mode === 'normal' ? dispatch : null, now);
	warn((cfg.mode === 'election' ? '仅选举模式，模拟执行。' : '') + '启动进入 BACKUP\n');
	send();
	jobs.request(role);
}

function tick() {
	jobs?.advance();
	if (draining && jobs.drained()) {
		active = jobs = role = vote = null;
		transitionErrors = repairErrors = [];
		socketError = null;
		sent = [];
		duplicateUntil = 0;
		draining = false;
		nextCheck = nextPromotion = 0;
	}
	if (quitting && !active) {
		uloop.end();
		return;
	}
	if (draining)
		return;
	if (reload || now() >= nextCheck) {
		inspectNow(reload);
		reload = false;
	}
	if (active && !draining)
		decide();
}

function stop() {
	quitting = true;
	drain();
}

const signals = [
	uloop.signal('SIGTERM', stop), uloop.signal('SIGINT', stop),
	uloop.signal('SIGHUP', () => { reload = true; })
];
// The LuCI RPC bridge adds this string after checking ACLs. Direct ubus
// callers omit it. Never read, log or echo the session identifier.
const rpcArgs = { ubus_rpc_session: '' };
const object = bus.publish('routerha', {
	status: { args: rpcArgs, call: req => { req.reply(status()); } },
	check: { args: rpcArgs, call: req => {
		inspectNow(false, true);
		req.reply({ mode:report.cfg.mode, protection:report.protection, errors:report.errors, warnings:report.warnings });
	} }
});
if (!object)
	die('Cannot register routerha: ' + ubus.error());
tick();
const timer = uloop.interval(200, tick);
const beat = uloop.interval(1000, send);
uloop.run();
uloop.done();
