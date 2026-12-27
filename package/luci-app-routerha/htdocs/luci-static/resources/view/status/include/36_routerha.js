'use strict';
'require baseclass';
'require rpc';
'require routerha.status as ha';

const canRead = rpc.declare({
	object: 'session',
	method: 'access',
	params: [ 'scope', 'object', 'function' ],
	expect: { access: false }
});

return baseclass.extend({
	title: 'RouterHA',

	async load() {
		// The surrounding overview also polls. Reuse our panel on those passes
		// instead of scheduling a second status request or another timer.
		if (this.panel)
			return this.panel;
		try {
			if (await canRead('ubus', 'routerha', 'status'))
				this.panel = ha.live(await ha.read(), ha.overview, () => this.hide);
		}
		catch (err) {
			return null;
		}
		return this.panel ?? null;
	},

	render(panel) {
		return panel;
	}
});
