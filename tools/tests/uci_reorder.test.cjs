/*
 * LuCI UCI reorder regression test for luci-app-homeproxy.
 *
 * Upstream uci.reorderSections() skips a whole config whenever any option
 * delete is queued for it. A normal first save removes hidden options, so the
 * drag-sorted section order is silently dropped until a second save. The
 * plugin overrides reorderSections() to skip only whole deleted sections.
 *
 * Run: node tools/tests/uci_reorder.test.cjs
 */

'use strict';

const fs = require('fs');
const path = require('path');

const HP = path.resolve(__dirname, '..', '..', 'luci-app-homeproxy',
	'htdocs', 'luci-static', 'resources', 'homeproxy.js');
const src = fs.readFileSync(HP, 'utf8');

const start = src.indexOf('function installUciReorderFix');
const end = src.indexOf('installUciReorderFix(uci);', start);

if (start < 0 || end < 0) {
	console.error('FAIL uci_reorder: cannot locate installUciReorderFix in homeproxy.js');
	process.exit(1);
}

const code = src.slice(start, end + 'installUciReorderFix(uci);'.length);
const install = new Function('uci', code);

class FakeUci {
	constructor(state) {
		this.state = state;
		this.ordered = [];
	}

	sections(conf) {
		const v = this.state.values[conf] || {};
		const n = this.state.creates[conf] || {};
		const d = this.state.deletes[conf] || {};
		const sa = [];

		for (const sid in v)
			if (d[sid] !== true)
				sa.push(Object.assign({}, v[sid]));

		for (const sid in n)
			sa.push(Object.assign({}, n[sid]));

		sa.sort((a, b) => a['.index'] - b['.index']);

		for (let i = 0; i < sa.length; i++)
			sa[i]['.index'] = i;

		return sa;
	}

	callOrder(conf, sids) {
		this.ordered.push({ conf: conf, sids: sids });
		return Promise.resolve();
	}

	reorderSections() {
		return Promise.resolve();
	}
}

let passed = 0, failed = 0;

function ok(condition, message) {
	if (condition) {
		passed++;
		console.log('  ok   ' + message);
	}
	else {
		failed++;
		console.error('  FAIL ' + message);
	}
}

(async () => {
	const state = {
		values: {
			homeproxy: {
				config: { '.name': 'config', '.type': 'config', '.index': 0 },
				sec_a: { '.name': 'sec_a', '.type': 'routing_rule', '.index': 1 },
				sec_b: { '.name': 'sec_b', '.type': 'routing_rule', '.index': 2 },
				deleted: { '.name': 'deleted', '.type': 'routing_rule', '.index': 3 }
			}
		},
		creates: {
			homeproxy: {
				created: { '.name': 'created', '.type': 'routing_rule', '.index': 1000 }
			}
		},
		deletes: {
			homeproxy: {
				config: { main_node: true, main_udp_node: true },
				deleted: true
			}
		},
		reorder: { homeproxy: true }
	};
	const uci = new FakeUci(state);

	install(uci);

	ok(uci.__homeproxyReorderFix === true, 'the reorder fix is installed once');
	ok(typeof uci.reorderSections === 'function', 'uci.reorderSections is replaced');

	await uci.reorderSections();

	ok(uci.ordered.length === 1, 'one uci.order call is emitted despite option deletes');
	ok(uci.ordered[0].conf === 'homeproxy', 'the reordered config is homeproxy');
	ok(uci.ordered[0].sids.join(',') === 'config,sec_a,sec_b,created',
		'option deletes keep their section, whole deleted sections are dropped, creates are included');
	ok(Object.keys(state.reorder).length === 0,
		'the reorder queue is cleared after callOrder is scheduled');

	await uci.reorderSections();
	ok(uci.ordered.length === 1, 'a second call with no pending reorder emits nothing');

	const secondState = {
		values: {
			homeproxy: {
				sec_a: { '.name': 'sec_a', '.type': 'routing_rule', '.index': 0 },
				sec_b: { '.name': 'sec_b', '.type': 'routing_rule', '.index': 1 }
			}
		},
		creates: {},
		deletes: {},
		reorder: { homeproxy: true }
	};
	const second = new FakeUci(secondState);

	install(second);
	await second.reorderSections();
	ok(second.ordered.length === 1 && second.ordered[0].sids.join(',') === 'sec_a,sec_b',
		'normal reorder without deletes still sends the full section order');

	if (failed) {
		console.error('\nuci_reorder: ' + failed + ' failed, ' + passed + ' passed');
		process.exit(1);
	}

	console.log('\nuci_reorder: all ' + passed + ' assertions passed');
})().catch((err) => {
	console.error('FAIL uci_reorder: ' + (err && err.stack || err));
	process.exit(1);
});
