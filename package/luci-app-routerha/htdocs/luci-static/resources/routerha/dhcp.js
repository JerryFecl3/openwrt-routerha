'use strict';
'require baseclass';

const reserved = new Set([ 'enabled', 'interface', 'routerha_managed', 'ignore', 'dhcpv4', 'name', 'instance' ]);
const directive = /^(option|list)\s+([a-zA-Z0-9_]+)\s+(?:'((?:[^']|'\\'')*)'|"((?:[^"\\]|\\["\\])*)"|([^\s'"#\\]+))(?:\s+#.*)?$/;

// This editor supports a single UCI option/list fragment, never shell syntax or new sections.
function parse(source, family) {
	const result = Object.create(null);
	for (const [index, raw] of source.split('\n').entries()) {
		const line = raw.trim();
		if (!line || line.startsWith('#'))
			continue;

		const error = new TypeError(family + ' · ' + _('Invalid or reserved DHCP option on line') + ' ' + (index + 1));
		const match = line.match(directive);
		if (!match)
			throw error;

		const [, kind, key, single, double, bare] = match;
		const value = single?.replace(/'\\''/g, "'") ?? double?.replace(/\\(["\\])/g, '$1') ?? bare;
		if (!value || value.includes('\0') || reserved.has(key) || key in Object.prototype ||
		    (family === 'IPv4' && /^(ra(_.*)?|dhcpv6|ndp)$/.test(key)))
			throw error;

		if (['ra', 'dhcpv6', 'ndp'].includes(key) &&
		    (kind !== 'option' || !['disabled', 'server', 'relay', 'hybrid'].includes(value)))
			throw new TypeError(family + ' · ' + key + ' · ' + _('Use option with disabled, server, relay or hybrid.'));
		if (['start', 'limit'].includes(key) &&
		    (kind !== 'option' || !/^[1-9]\d*$/.test(value) || Number(value) > 2147483647))
			throw new TypeError(family + ' · ' + key + ' · ' + _('Use option with a positive integer.'));

		if (kind === 'option' && !(key in result))
			result[key] = value;
		else if (kind === 'list' && (!(key in result) || Array.isArray(result[key])))
			(result[key] ??= []).push(value);
		else
			throw error;
	}
	return result;
}

function options(data) {
	return Object.keys(data).filter(key => !key.startsWith('.') && key !== 'enabled');
}

return baseclass.extend({
	parse,

	check(ipv4, ipv6, address) {
		if (ipv4 && ipv6) {
			const duplicate = Object.keys(ipv4).find(key => key in ipv6);
			if (duplicate)
				throw new TypeError(_('An option cannot be set in both DHCP editors at once.') + ' · ' + duplicate);
		}
		if (ipv4) {
			const bits = Number(address.split('/')[1]);
			const start = Number(ipv4.start ?? ipv6?.start ?? 100);
			const limit = Number(ipv4.limit ?? ipv6?.limit ?? 150);
			if (bits >= 1 && bits <= 30 && start + limit >= 2 ** (32 - bits))
				throw new TypeError(_('The DHCPv4 pool exceeds the subnet. Check start and limit.'));
		}
	},

	format(data) {
		const lines = [];
		for (const key of options(data)) {
			const value = data[key];
			const kind = Array.isArray(value) ? 'list' : 'option';
			for (const item of [].concat(value))
				lines.push(kind + ' ' + key + " '" + item.replace(/'/g, "'\\''") + "'");
		}
		return lines.join('\n');
	},

	update(uci, section, next) {
		const previous = uci.get('routerha', section);
		for (const key of options(previous))
			if (!(key in next))
				uci.unset('routerha', section, key);
		for (const key of Object.keys(next))
			if (JSON.stringify(previous[key]) !== JSON.stringify(next[key]))
				uci.set('routerha', section, key, next[key]);
	}
});
