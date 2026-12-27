'use strict';
'require view';
'require routerha.status as ha';

return view.extend({
	load() {
		return ha.read();
	},

	render(data) {
		return E('div', {}, [ E('h2', {}, [ 'RouterHA' ]), ha.live(data, ha.details) ]);
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
