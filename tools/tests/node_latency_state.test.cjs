/*
 * Node latency test: staged-config guard + client-side queue.
 *
 * Two behaviours are pinned here because neither is visible in a diff and both
 * produce misleading UI:
 *
 *   1. `isNodeLatencyStateDirty` / `handleNodeLatencyTest` — the rpcd probe
 *      only sees committed UCI (rpcd's session delta lives in process memory),
 *      so a freshly imported / edited node would come back invalid_node
 *      ("无效节点") or, worse, be tested at its OLD address. Clicking Test on
 *      such a node must not call the RPC at all; it must show the "save &
 *      apply first" error.
 *   2. The Test button fires one RPC per click. rpcd's ICMP probe blocks the
 *      whole process (`system()`), so concurrently clicked rows queue up on
 *      the server and the later ones run past rpc.js's 20 s timeout and turn
 *      into a bogus invalid_response ("无效响应"). The handler now serializes
 *      the RPCs on the client; the second call must not start until the first
 *      has settled.
 *
 * node.js is a LuCI view module and cannot be require'd here, so the two
 * handlers are sliced out verbatim and evaluated with fakes for `data`, `uci`,
 * `L` and `callNodeLatencyTest`.
 *
 * Run: node tools/tests/node_latency_state.test.cjs
 */

'use strict';

const fs = require('fs');
const path = require('path');

const NODE_JS = path.resolve(__dirname, '..', '..', 'luci-app-homeproxy',
	'htdocs', 'luci-static', 'resources', 'view', 'homeproxy', 'node.js');

const src = fs.readFileSync(NODE_JS, 'utf8');

function sliceFunction(signature) {
	const start = src.indexOf(signature);

	if (start < 0) {
		console.error('FAIL node_latency_state: cannot locate `' + signature + '` in '
			+ 'node.js (renamed or inlined again)');
		process.exit(1);
	}

	let depth = 0, end = -1;
	let i = src.indexOf('{', start);

	while (i < src.length) {
		const ch = src[i];

		if (ch === "'" || ch === '"' || ch === '`') {
			const quote = ch;
			i++;
			while (i < src.length && src[i] !== quote) {
				if (src[i] === '\\') i++;
				i++;
			}
			i++;
			continue;
		}

		if (ch === '/' && src[i + 1] === '*') {
			const close = src.indexOf('*/', i + 2);
			i = close < 0 ? src.length : close + 2;
			continue;
		}

		if (ch === '/' && src[i + 1] === '/') {
			const nl = src.indexOf('\n', i + 2);
			i = nl < 0 ? src.length : nl + 1;
			continue;
		}

		if (ch === '{') {
			depth++;
		}
		else if (ch === '}') {
			depth--;
			if (depth === 0) { end = i + 1; break; }
		}

		i++;
	}

	if (end < 0) {
		console.error('FAIL node_latency_state: unbalanced braces after ' + signature);
		process.exit(1);
	}

	return src.slice(start, end);
}

const blocks = [
	sliceFunction('function remapLegacyNodeLatencyTestMode(mode) {'),
	sliceFunction('function normalizeNodeLatencyTestMode(mode) {'),
	sliceFunction('s.isNodeLatencyStateDirty = function(section_id) {'),
	sliceFunction('s.handleNodeLatencyTest = function(section_id) {')
].join('\n');

const STATES = {
	UNTESTED: 'untested',
	TESTING: 'testing',
	SUCCESS: 'success',
	TIMEOUT: 'timeout',
	ERROR: 'error'
};

let failed = 0;
let passed = 0;

function check(desc, got, want) {
	const g = JSON.stringify(got);
	const w = JSON.stringify(want);

	if (g === w) {
		passed++;
		console.log('  ok   ' + desc);
	}
	else {
		failed++;
		console.log('  FAIL ' + desc);
		console.log('         got  ' + g);
		console.log('         want ' + w);
	}
}

function makeHarness(opts) {
	const calls = [];
	const row_events = [];
	const pending = [];

	const s = {
		node_latency_test_queue: undefined,
		getNodeLatencyTestMode: () => opts.mode || 'icmp',
		syncNodeLatencyTestMode: (mode) => Promise.resolve(mode),
		setNodeLatencyRowState: (sid, state, result) => {
			row_events.push([sid, state, result?.error?.code ?? null]);
		},
		setNodeLatencyRowStateFromProbeResult: (sid, result, mode) => {
			row_events.push([sid, 'probe', result?.state ?? null, mode]);
		},
		refreshNodeLatencyRow: () => {}
	};

	const callNodeLatencyTest = (sid, mode) => {
		calls.push([sid, mode]);

		return new Promise((resolve) => { pending.push(resolve); });
	};

	new Function('data', 'uci', 's', 'NODE_LATENCY_ROW_STATES',
		'NODE_LATENCY_TEST_MODES', 'L', 'callNodeLatencyTest', '_',
		blocks + '\nreturn s;')(
		['homeproxy'],
		{ state: opts.state },
		s,
		STATES,
		['icmp', 'rp'],
		{ resolveDefault: (p, d) => Promise.resolve(p).catch(() => d) },
		callNodeLatencyTest,
		(label) => label);

	return { s, calls, row_events, pending };
}

const flush = async () => {
	for (let i = 0; i < 10; i++)
		await Promise.resolve();
};

const committed = (subscription, nodes) => ({
	values: {
		homeproxy: Object.assign({
			subscription: subscription || { latency_test_mode: 'icmp' }
		}, nodes || {})
	},
	creates: {},
	changes: {}
});

/* ── dirty detection ────────────────────────────────────────────────────── */
{
	const h = makeHarness({ mode: 'icmp', state: committed(null, { n1: { type: 'vless' } }) });
	check('saved node with no pending edit is not dirty',
		h.s.isNodeLatencyStateDirty('n1'), false);
}
{
	const state = committed({}, { n1: { type: 'vless' } });
	const h = makeHarness({ mode: 'rp', state });
	check('missing configured latency_test_mode defaults to rp',
		h.s.isNodeLatencyStateDirty('n1'), false);
}
{
	const state = committed(null, { n1: { type: 'vless' } });
	state.creates = { homeproxy: { n_new: { type: 'vless' } } };

	const h = makeHarness({ mode: 'icmp', state });
	check('a freshly imported (staged) node is dirty',
		h.s.isNodeLatencyStateDirty('n_new'), true);
}
{
	const state = committed(null, { n1: { type: 'vless', address: '1.1.1.1' } });
	state.changes = { homeproxy: { n1: { address: '2.2.2.2' } } };

	const h = makeHarness({ mode: 'icmp', state });
	check('an edited, not yet applied node is dirty',
		h.s.isNodeLatencyStateDirty('n1'), true);
}
{
	const state = committed({ latency_test_mode: 'icmp' }, { n1: { type: 'vless' } });
	state.changes = { homeproxy: { subscription: { latency_test_mode: 'rp' } } };

	const h = makeHarness({ mode: 'rp', state });
	check('a pending latency_test_mode change is dirty for saved nodes',
		h.s.isNodeLatencyStateDirty('n1'), true);
}

/* ── the click path: dirty node must not reach the RPC ──────────────────── */
(async () => {
	{
		const state = committed(null, { n1: { type: 'vless' } });
		state.creates = { homeproxy: { n_new: { type: 'vless' } } };

		const h = makeHarness({ mode: 'icmp', state });
		await h.s.handleNodeLatencyTest('n_new');
		await flush();

		check('dirty node: no RPC is issued', h.calls.length, 0);
		check('dirty node: row shows the save-&-apply error',
			h.row_events.some(e => e[1] === 'error' && e[2] === 'unsaved_node'), true);
	}

	/* ── clean nodes: tests are serialized on the client ──────────────────── */
	{
		const state = committed(null, { n1: { type: 'vless' }, n2: { type: 'vless' } });
		const h = makeHarness({ mode: 'icmp', state });

		const p1 = h.s.handleNodeLatencyTest('n1');
		const p2 = h.s.handleNodeLatencyTest('n2');
		await flush();

		check('two quick clicks: only the first RPC is in flight',
			h.calls, [['n1', 'icmp']]);

		h.pending[0]({ node: 'n1', state: 'success', icmp_latency_ms: 272 });
		await flush();

		check('second RPC starts only after the first settled',
			h.calls, [['n1', 'icmp'], ['n2', 'icmp']]);

		h.pending[1]({ node: 'n2', state: 'success', icmp_latency_ms: 29 });
		await Promise.all([p1, p2]);

		check('both rows end up with their own probe result',
			h.row_events.filter(e => e[1] === 'probe').map(e => e[0]), ['n1', 'n2']);
	}

	console.log('node_latency_state: ' + passed + ' passed, ' + failed + ' failed');
	process.exit(failed ? 1 : 0);
})();
