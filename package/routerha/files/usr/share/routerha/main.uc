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

let active, role, vote, udp, jobs, draining, retiring, quitting = false;
let report, transitionErrors = [], repairErrors = [], socketError, lastAlert;
let nextCheck = 0, retry = 15000, reload = false;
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
		state, modules: cfg.modules, alerts: state == 'disabled' ? [] : alerts(),
		resources: report.resources || [], execution: jobs?.status()
	};
	if (cfg.gateway)
		data.gateway = { ipaddr: cfg.gateway.ipaddr, up: report.up };
	return vote ? { ...data, ...vote.status(at) } : data;
}

function probe(includeProtection) {
	try {
		report = config.read(net, includeProtection);
		if (!length(report.errors) && (report.cfg.gateway || length(report.cfg.networks)))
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
	return active.interface == cfg.interface && active.device == cfg.device &&
		active.ip == cfg.ip && active.cluster_id == cfg.cluster_id;
}

function sameActions(cfg) {
	for (let key in ['modules','networks','services'])
		if (sprintf('%J', cfg[key]) != sprintf('%J', active[key]))
			return false;
	return true;
}

function decide() {
	let target = vote.tick(now());
	if (target != role) {
		role = target;
		send();
		warn('选举角色 ' + role + '\n');
		jobs?.request(role);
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

function drain(protected) {
	if (!active || draining)
		return;
	// When changing management interfaces, exclude the new path before
	// queuing the final BACKUP with the previous configuration.
	if (protected)
		active.networks = filter(active.networks, name => !protected[name]);
	draining = true;
	udp?.close();
	udp = null;
	jobs?.stop();
}

// Disabling the gateway also retires its standby route and owned UCI
// sections. Only run after the old queue drained, never alongside a switch.
function retireGateway() {
	retiring = true;
	run({}, 'BACKUP', 'cleanup', errors => {
		retiring = false;
		repairErrors = errors;
		nextCheck = length(errors) ? now() + retry : 0;
		record();
	});
}

function inspectNow(allowReload, includeProtection) {
	nextCheck = now() + retry;
	let valid = probe(includeProtection || (allowReload && active && length(active.networks))), cfg = report.cfg;
	if (draining || retiring || quitting)
		return;
	let protected = report.protection?.[cfg.interface];
	if (active && allowReload && cfg.enabled === false && cfg.interface) {
		drain(protected);
		return;
	}
	if (!active && report.gatewayOff && fs.lstat('/etc/routerha/network-owner')) {
		retireGateway();
		return;
	}
	if (!valid || !cfg.enabled)
		return;
	if (active) {
		if (!sameNode(cfg) || !sameActions(cfg)) {
			if (allowReload)
				drain(protected);
			else {
				push(report.errors, '集群或受控业务已变化，请核对后重新加载 RouterHA');
				record();
			}
			return;
		}
		active.hostname = cfg.hostname;
		if (cfg.gateway)
			for (let k in ['zone','subnet','prefix','gateway','dhcp'])
				active[k] = cfg[k];
		if (allowReload)
			for (let k in ['priority','preempt','preempt_delay'])
				active[k] = cfg[k];
		connect(active);
		if (cfg.gateway)
			jobs.maintain(role);
		return;
	}
	if (!connect(cfg))
		return;
	active = cfg;
	vote = election.create(active, now());
	role = 'BACKUP';
	if (cfg.gateway || length(cfg.networks) || length(cfg.services) || cfg.modules.scripts)
		jobs = queue(dispatch, now);
	warn('启动进入 BACKUP\n');
	send();
	jobs?.request(role);
}

function tick() {
	jobs?.advance();
	if (draining && (!jobs || jobs.drained())) {
		active = jobs = role = vote = null;
		transitionErrors = repairErrors = [];
		socketError = null;
		sent = [];
		duplicateUntil = 0;
		draining = false;
		nextCheck = 0;
	}
	if (quitting && !active && !retiring) {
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
		req.reply({ modules:report.cfg.modules, protection:report.protection, errors:report.errors, warnings:report.warnings });
	} }
});
if (!object)
	die('Cannot register routerha: ' + ubus.error());
tick();
const timer = uloop.interval(200, tick);
const beat = uloop.interval(1000, send);
uloop.run();
uloop.done();
