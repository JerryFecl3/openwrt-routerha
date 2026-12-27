'use strict';
'require view';
'require dom';
'require poll';
'require routerha.status as ha';

return view.extend({
	load() {
		return ha.read();
	},

	render(data) {
		const content = E('div', {}, [ ha.details(data) ]);
		poll.add(async () => {
			dom.content(content, ha.details(await ha.read()));
		});

		return E('div', {}, [ E('h2', {}, [ 'RouterHA' ]), content ]);
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
