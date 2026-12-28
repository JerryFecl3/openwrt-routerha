// Build an immutable snapshot for a whole transition, never evaluate UCI as shell.
import * as uci from 'uci';
import * as fs from 'fs';
import { protection } from './netconfig.uc';

const actions = ['none', 'start', 'stop', 'restart', 'enable_start', 'enable_restart', 'disable_stop'];
const protected = ['routerha', 'network', 'firewall', 'dnsmasq', 'odhcpd', 'rpcd', 'ubus'];
const reserved = ['enabled', 'interface', 'routerha_managed', 'ignore', 'dhcpv4', 'name', 'instance'];

function list(value) {
	return type(value) == 'array' ? value : value ? split(trim(value), /[ \t]+/) : [];
}

function number(value, low, high) {
	return type(value) == 'string' && match(value, /^(0|[1-9][0-9]*)$/) &&
		int(value, 10) >= low && int(value, 10) <= high;
}

function on(value) {
	return index(['1','yes','true','on'], value) >= 0;
}

function subnet(addr, bits) {
	let bytes = iptoarr(addr);
	if (length(bytes) != 4 || !bytes[0] || bytes[0] == 127 || bytes[0] >= 224)
		return null;
	for (let i = 0; i < 4; i++)
		bytes[i] &= (0xff << min(8, max(0, (i + 1) * 8 - bits))) & 0xff;
	return arrtoip(bytes) + '/' + bits;
}

function dhcp(raw, v6, errors) {
	let out = {}, v4 = on(raw.ipv4?.enabled);
	for (let id in ['ipv4', 'ipv6']) {
		if (!(id == 'ipv4' ? v4 : v6))
			continue;
		for (let key, val in raw[id]) {
			if (substr(key, 0, 1) == '.' || (id == 'ipv4' && key == 'enabled'))
				continue;
			if (index(reserved, key) >= 0 || exists(out, key) ||
			    (id == 'ipv4' && match(key, /^(ra(_.*)?|dhcpv6|ndp)$/)) ||
			    length(filter(type(val) == 'array' ? val : [val], v => !v || match(v, /[\r\n]/)))) {
				push(errors, id + ' DHCP 选项无效、保留或重复: ' + key);
				continue;
			}
			out[key] = val;
		}
	}
	for (let key in ['ra','dhcpv6','ndp']) {
		out[key] ??= 'disabled';
		if (index(['disabled', 'server', 'relay', 'hybrid'], out[key]) < 0)
			push(errors, 'IPv6 选项无效: ' + key);
	}
	out.dhcpv4 = v4 ? 'server' : 'disabled';
	if (!v4 && !v6)
		out.ignore = '1';
	return out;
}

function hostPart(ip, bits) {
	let value = 0;
	for (let byte in iptoarr(ip))
		value = (value << 8) + byte;
	return value & ((1 << (32 - bits)) - 1);
}

function checkGateway(c, raw, cfg, live, macvlan, errors, warnings) {
	let name = cfg.interface, runtime = live[name] || {}, base = c.get_all('network', name || 'lan');
	for (let id, kind in { gateway:'gateway', ipv4:'dhcp', ipv6:'dhcp' })
		if (raw[id]?.['.type'] !== kind)
			push(errors, '缺少或无效的配置段 routerha.' + id);
	let gw = raw.gateway || {};
	cfg.gateway = { ipaddr: gw.ipaddr, macaddr: lc(gw.macaddr || ''), metric: gw.metric ?? '10',
		ip6addr: on(gw.ipv6) ? gw.ip6addr : null };
	if (!macvlan)
		push(errors, '未加载 macvlan，请检查 kmod-macvlan');
	let managementMetric = int(runtime.metric ?? base?.metric ?? 0);
	if (!number(cfg.gateway.metric, 0, 65535))
		push(errors, '网关 Metric 应为 0～65535');
	else if (runtime.up && managementMetric <= int(cfg.gateway.metric)) {
		let sharedMetric = int(cfg.gateway.metric);
		push(warnings, sprintf('管理接口 %s 的 Metric 为 %d，共享接口 lan_share 为 %d。' +
			'切主后，同网段流量可能经管理接口发出。建议在「网络 → 接口 → %s → 高级设置」' +
			'将 Metric 设为大于 %d 的值%s。', name, managementMetric, sharedMetric, name,
			sharedMetric, sharedMetric < 100 ? '（如 100）' : ''));
	}

	let parts = split(gw.ipaddr || '', '/'), address = parts[0];
	cfg.subnet = cfg.ip ? subnet(cfg.ip, cfg.prefix) : null;
	if (length(parts) != 2 || !number(parts[1], 1, 30) || !cfg.subnet ||
	    int(parts[1]) != cfg.prefix || subnet(address, cfg.prefix) != cfg.subnet || address == cfg.ip ||
	    address == split(cfg.subnet, '/')[0] || hostPart(address, cfg.prefix) == (1 << (32 - cfg.prefix)) - 1)
		push(errors, '共享 IPv4 须为管理地址同一网段内不同的可用主机地址，前缀长度须相同');
	let mac = cfg.gateway.macaddr;
	if (!match(mac, /^[a-f0-9][02468ace](:[a-f0-9]{2}){5}$/) || mac == '00:00:00:00:00:00' ||
	    mac == lc(runtime.macaddr || '') || mac == lc(base?.macaddr || ''))
		push(errors, '请设置与基础设备不同的有效单播 MAC');
	for (let id, info in live)
		if (id != 'lan_share' && length(filter(info['ipv4-address'] ?? [], a => a.address == address)))
			push(errors, '共享 IPv4 已被本机接口占用: ' + id);
	if (on(gw.ipv6)) {
		let ip6 = split(gw.ip6addr || '', '/'), bytes = iptoarr(ip6[0]);
		if (length(ip6) != 2 || length(bytes) != 16 || (bytes[0] & 254) != 252 || !number(ip6[1], 1, 128))
			push(errors, '共享 IPv6 需要静态 ULA 地址及前缀长度');
	}
	cfg.dhcp = dhcp(raw, on(gw.ipv6), errors);
	if (cfg.dhcp.dhcpv4 == 'server') {
		let start = cfg.dhcp.start ?? '100', limit = cfg.dhcp.limit ?? '150';
		if (!number(start, 1, 2147483647) || !number(limit, 1, 2147483647) ||
		    (cfg.prefix && int(start) + int(limit) >= (1 << (32 - cfg.prefix))))
			push(errors, 'DHCP 地址池起点或长度无效');
		else if (cfg.subnet && length(iptoarr(address)) == 4)
			for (let ip in [cfg.ip, address]) {
				let offset = hostPart(ip, cfg.prefix);
				if (offset >= int(start) && offset < int(start) + int(limit))
					push(warnings, 'DHCP 地址池覆盖 ' + ip);
			}
	}
	c.foreach('dhcp', 'dhcp', s => {
		if (s.interface != name)
			return;
		if (!on(s.ignore) && s.dhcpv4 != 'disabled')
			push(errors, '请先关闭基础接口的 DHCPv4');
		for (let key in ['ra', 'dhcpv6', 'ndp'])
			if (s[key] && s[key] != 'disabled')
				push(errors, '请先关闭基础接口的 ' + key);
	});
	let zones = [];
	c.foreach('firewall', 'zone', s => {
		if (index(list(s.network), name) >= 0)
			push(zones, s['.name']);
	});
	if (length(zones) != 1)
		push(errors, '基础接口必须属于唯一的防火墙区域');
	cfg.zone = zones[0];
}

function checkInterfaces(c, raw, cfg, live, errors, warnings) {
	if (raw.managed?.['.type'] !== 'interface')
		push(errors, '缺少或无效的配置段 routerha.managed');
	cfg.networks = list(raw.managed?.network);
	let blocked = protection(c, live)(cfg.interface, cfg.device);
	for (let n in cfg.networks) {
		let iface = c.get_all('network', n);
		if (!match(n, /^[a-zA-Z0-9_]+$/) || blocked[n] || iface?.['.type'] != 'interface')
			push(errors, '禁止接管或找不到接口 ' + n);
		else if (on(iface.auto ?? '1'))
			push(warnings, n + ' 建议设置 auto=0，降低启动时业务冲突风险');
	}
	if (length(uniq(cfg.networks)) != length(cfg.networks))
		push(errors, '受控接口重复');
}

function checkServices(c, cfg, serviceExists, errors) {
	c.foreach('routerha', 'service', s => {
		if (!match(s.name || '', /^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$/) ||
		    index(protected, s.name) >= 0 || !serviceExists(s.name) ||
		    length(filter(cfg.services, x => x.name == s.name)) ||
		    index(actions, s.master ?? 'none') < 0 || index(actions, s.backup ?? 'none') < 0)
			push(errors, '服务不存在、受保护、重复或动作无效: ' + (s.name || '?'));
		else if (!number(s.start_timeout ?? '10', 1, 60))
			push(errors, s.name + ' 启动超时须为 1～60 秒的整数');
		else
			push(cfg.services, { name:s.name, master:s.master || 'none', backup:s.backup || 'none',
				start_timeout:int(s.start_timeout ?? '10', 10) });
	});
}

export function validate(c, live, macvlan, hostname, serviceExists) {
	let errors = [], warnings = [];
	let raw = c.get_all('routerha') || {};
	let main = raw.main || {};
	if (main['.type'] !== 'global')
		push(errors, '缺少或无效的配置段 routerha.main');
	let name = main.interface, base = c.get_all('network', name || 'lan');
	let cfg = {
		modules: { gateway:on(main.gateway), interfaces:on(main.interfaces),
			services:on(main.services), scripts:on(main.scripts) },
		networks: [], services: [],
		enabled: on(main.enabled), interface: name, cluster_id: main.cluster_id,
		hostname: hostname, priority: int(main.priority ?? '100', 10),
		preempt: on(main.preempt), preempt_delay: int(main.preempt_delay ?? '10', 10)
	};
	let runtime = live[name] || {}, addresses = runtime['ipv4-address'] || [];
	cfg.device = runtime.l3_device || runtime.device;
	cfg.ip = addresses[0]?.address;
	cfg.prefix = addresses[0]?.mask;
	for (let key in cfg.modules)
		if (index(['0','1'], main[key]) < 0)
			push(errors, '模块开关须为 0 或 1: ' + key);
	if ((cfg.enabled || main.cluster_id) && !match(main.cluster_id || '', /^[0-9a-f]{16}$/))
		push(errors, '集群标识应为 16 位小写十六进制字符');
	if (!number(main.priority ?? '100', 1, 254) || !number(main.preempt_delay ?? '10', 0, 3600))
		push(errors, '优先级应为 1～254，抢占延迟应为 0～3600 秒');
	if (!match(name || '', /^[A-Za-z0-9_]+$/) || index(['lo','loopback','lan_share','ha_backup'], name) >= 0 ||
	    base?.['.type'] != 'interface' || !runtime.up || !match(cfg.device || '', /^[a-zA-Z0-9_.-]{1,15}$/) ||
	    index(['lo','ha-lan'], cfg.device) >= 0 || !cfg.ip || cfg.prefix < 1 || cfg.prefix > 30)
		push(errors, '基础接口须常驻，具有有效的管理 IPv4 地址和设备');
	if (length(addresses) > 1)
		push(warnings, '基础接口有多个地址，心跳使用第一个 IPv4 地址 ' + cfg.ip);

	// Disabled modules retain their UCI data but grant no execution authority.
	if (cfg.modules.gateway)
		checkGateway(c, raw, cfg, live, macvlan, errors, warnings);
	if (cfg.modules.interfaces)
		checkInterfaces(c, raw, cfg, live, errors, warnings);
	if (cfg.modules.services)
		checkServices(c, cfg, serviceExists, errors);
	return { cfg, errors, warnings };
}

export function read(bus, includeProtection) {
	let data = bus.call('network.interface', 'dump', {}), live = {};
	for (let entry in data?.interface) {
		live[entry.interface] = entry;
		if (entry.l3_device && match(entry.l3_device, /^[a-zA-Z0-9_.-]{1,15}$/))
			entry.macaddr = trim(fs.readfile('/sys/class/net/' + entry.l3_device + '/address') || '');
	}
	let c = uci.cursor('/etc/config', '/var/run/routerha/uci', '');
	if (!c.load('routerha') || !c.get('routerha','main') || length(c.changes('routerha')?.routerha ?? []))
		die('RouterHA 配置不可读或有未提交的改动');
	let report = validate(c, live, on(c.get('routerha','main','gateway')) && fs.access('/sys/module/macvlan'),
		trim(fs.readfile('/proc/sys/kernel/hostname') || ''), n => fs.access('/etc/init.d/' + n, 'x'));
	if (report.cfg.gateway) {
		let handlers = bus.call('network', 'get_proto_handlers', {});
		if (!handlers?.rhabackup)
			push(report.errors, 'netifd 未加载 rhabackup 协议。请在维护窗口重启网络或设备，再启用共享网关');
		let alias = live.ha_backup;
		if (alias && (!alias.dynamic || alias.proto != 'rhabackup'))
			push(report.errors, 'ha_backup 已被其他接口占用');
	}
	if (includeProtection && data?.interface) {
		let guard = protection(c, live);
		report.protection = {};
		c.foreach('network', 'interface', s => {
			let id = s['.name'];
			report.protection[id] = guard(id);
		});
	}
	report.gatewayOff = c.get('routerha','main','gateway') === '0';
	report.resources = [];
	let names = [...report.cfg.networks];
	if (report.cfg.gateway)
		unshift(names, 'lan_share');
	for (let name in names) {
		let iface = live[name];
		push(report.resources, { name, state: iface?.up ? 'UP' : iface?.pending ? 'PENDING' :
			iface ? 'DOWN' : on(c.get('network', name, 'disabled')) ? 'DISABLED' : 'UNKNOWN' });
	}
	if (report.cfg.gateway)
		report.up = live.lan_share?.up ?? (on(c.get('network', 'lan_share', 'disabled')) ? false : null);
	return report;
}
