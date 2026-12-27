'use strict';
'require baseclass';
'require rpc';
'require routerha.status as ha';

// Overview includes are loaded independently of the status menu ACL.
const canRead = rpc.declare({
	object: 'session',
	method: 'access',
	params: [ 'scope', 'object', 'function' ],
	expect: { access: false }
});

return baseclass.extend({
	title: 'RouterHA',

	async load() {
		try {
			if (this.allowed == null)
				this.allowed = await canRead('ubus', 'routerha', 'status');

			return this.allowed ? await ha.read() : null;
		}
		catch (err) {
			return null;
		}
	},

	render(data) {
		if (data === null)
			return null;

		return E('div', {}, [
			ha.summary(data),
			E('a', { href: L.url('admin', 'status', 'routerha') }, [ _('View RouterHA status') ])
		]);
	}
});
