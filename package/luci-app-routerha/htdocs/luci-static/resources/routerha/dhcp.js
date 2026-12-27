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
