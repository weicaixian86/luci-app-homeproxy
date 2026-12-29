/*
 * "Self-built nodes" must be selectable as a pseudo-airport in a policy
 * group's "Subscription airports" multi-select: selecting it pulls in every
 * node section without a grouphash (i.e. every custom node), exactly like
 * selecting a real airport pulls in all nodes of that subscription.
 *
 * The frontend collection function is sliced out of client.js and executed;
 * the ucode side is checked statically (no ucode runtime in CI).
 *
 * Run: node tools/tests/self_built_group.test.cjs
 */

'use strict';

const fs = require('fs');
const path = require('path');

const VIEW = path.resolve(__dirname, '..', '..', 'luci-app-homeproxy',
	'htdocs', 'luci-static', 'resources', 'view', 'homeproxy');
const SCRIPTS = path.resolve(__dirname, '..', '..', 'luci-app-homeproxy',
	'root', 'etc', 'homeproxy', 'scripts');

const client = fs.readFileSync(path.join(VIEW, 'client.js'), 'utf8');
const gen = fs.readFileSync(path.join(SCRIPTS, 'generate_client.uc'), 'utf8');
const usub = fs.readFileSync(path.join(SCRIPTS, 'update_subscriptions.uc'), 'utf8');
const po = fs.readFileSync(path.resolve(__dirname, '..', '..', 'luci-app-homeproxy',
	'po', 'zh_Hans', 'homeproxy.po'), 'utf8');
const rpcd = fs.readFileSync(path.resolve(__dirname, '..', '..', 'luci-app-homeproxy',
	'root', 'usr', 'share', 'rpcd', 'ucode', 'luci.homeproxy'), 'utf8');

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

function sliceBlock(src, signature, label) {
	const start = src.indexOf(signature);

	if (start < 0) {
		console.error('FAIL self_built_group: cannot locate `' + signature + '` in ' + label);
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
		console.error('FAIL self_built_group: unbalanced braces after ' + signature);
		process.exit(1);
	}

	return src.slice(start, end);
}

/* ── sentinel value agrees across frontend and both ucode scripts ─────── */
const sentinelMatch = /const SELF_BUILT_GROUP = '([^']+)';/.exec(client);
const sentinel = sentinelMatch ? sentinelMatch[1] : null;

check('client.js defines the self-built pseudo-airport sentinel',
	sentinel, 'self-built');
check('generate_client.uc uses the same sentinel literal',
	gen.includes("const self_built_group = '" + sentinel + "';"), true);
check('update_subscriptions.uc keeps the same sentinel literal',
	usub.includes("valid_group_hashes['" + sentinel + "'] = true;"), true);

/* ── the airport dropdown gets the pseudo-airport ─────────────────────── */
const mapStart = client.indexOf('let subscriptionUrls = normalizeFormList(');
const mapEndMarker = "subscription_groups[SELF_BUILT_GROUP] = _('Self-built nodes');";
const mapEndMarkerAt = client.indexOf(mapEndMarker);

check('client.js registers "Self-built nodes" in the airport map',
	mapStart >= 0 && mapEndMarkerAt > mapStart, true);

if (mapStart >= 0 && mapEndMarkerAt > mapStart) {
	const mapBlock = client.slice(mapStart, client.indexOf('\n', mapEndMarkerAt));

	const groups = new Function('uci', 'hp', '_', 'normalizeFormList', 'data',
		'SELF_BUILT_GROUP', 'subscription_groups',
		mapBlock + '\nreturn subscription_groups;')(
		{
			get: function(conf, sid, opt) {
				if (opt === 'subscription_url')
					return [ 'https://nb.example/sub', 'https://ly.example/sub#frag' ];
				if (opt === 'subscription_name')
					return [ 'NB', 'LY' ];
				return null;
			}
		},
		{ calcStringMD5: (s) => 'md5:' + s },
		(s) => s,
		(v) => Array.isArray(v) ? v : (v ? [ v ] : []),
		[ 'homeproxy' ],
		sentinel,
		{});

	check('real subscriptions still map hash → airport name',
		[groups['md5:https://nb.example/sub'], groups['md5:https://ly.example/sub']],
		[ 'NB', 'LY' ]);
	check('the pseudo-airport maps to the translated label',
		groups[sentinel], 'Self-built nodes');
	check('the pseudo-airport is an extra entry, not a replacement',
		Object.keys(groups).length, 3);
}

check('the airport multi-select iterates the whole map',
	/for \(let hash in subscription_groups\)\s*\n\s*this\.value\(hash, subscription_groups\[hash\]\);/.test(client), true);

const poEntry = new RegExp('msgid "Self-built nodes"\\s*\\nmsgstr "([^"]*)"').exec(po);
check('"Self-built nodes" already has a Chinese label', poEntry ? poEntry[1] : null, '自建节点');

/* ── selecting the pseudo-airport collects all custom nodes ───────────── */
const collectBlock = sliceBlock(client,
	'let collectSelectedRoutingNodes = function(groups, subscription_nodes, selected_nodes, policy_nodes, section_id, filter_mode, filter_keywords) {',
	'client.js');

const nodes = [
	{ '.name': 'n_nb1', grouphash: 'hash-nb' },
	{ '.name': 'n_nb2', grouphash: 'hash-nb' },
	{ '.name': 'n_ly1', grouphash: 'hash-ly' },
	{ '.name': 'n_custom1' },
	{ '.name': 'n_custom2' }
];
const proxy_nodes = {};
for (const n of nodes)
	proxy_nodes[n['.name']] = n['.name'];
const routing_groups = { g_policy: 'Policy group' };

const collectSelectedRoutingNodes = new Function('uci', 'data',
	'SELF_BUILT_GROUP', 'proxy_nodes', 'routing_groups', 'matchNodeFilter',
	'normalizeFormList',
	collectBlock + '\nreturn collectSelectedRoutingNodes;')(
	{
		sections: function(conf, type, cb) {
			if (type === 'node')
				nodes.forEach((n) => cb(n));
		}
	},
	[ 'homeproxy' ],
	sentinel,
	proxy_nodes,
	routing_groups,
	() => true,
	(v) => Array.isArray(v) ? v : (v ? [ v ] : []));

const collect = (groups, subNodes = [], selected = [], policies = []) =>
	collectSelectedRoutingNodes(groups, subNodes, selected, policies, 'g1', null, []);

check('a real airport hash selects only that airport\'s nodes',
	collect([ 'hash-nb' ]), [ 'n_nb1', 'n_nb2' ]);
check('the self-built pseudo-airport selects every custom node',
	collect([ sentinel ]), [ 'n_custom1', 'n_custom2' ]);
check('mixing a real airport and the pseudo-airport selects both',
	collect([ 'hash-ly', sentinel ]), [ 'n_ly1', 'n_custom1', 'n_custom2' ]);
check('the pseudo-airport does not pull in subscription nodes',
	collect([ sentinel ]).includes('n_nb1'), false);
check('custom nodes already picked individually are not duplicated',
	collect([ sentinel ], [], [ 'n_custom1' ]), [ 'n_custom1', 'n_custom2' ]);
check('policy group members are still appended after the nodes',
	collect([ sentinel ], [], [], [ 'g_policy' ]), [ 'n_custom1', 'n_custom2', 'g_policy' ]);
check('no group selected still yields no nodes', collect([]), []);

/* ── ucode side: generator collects grouphash-less nodes ──────────────── */
const collectGroupBlock = sliceBlock(gen,
	'function collect_group_nodes(groups, subscription_nodes, nodes, legacy_nodes, filter_mode, filter_keywords) {',
	'generate_client.uc');

check('generate_client.uc recognises the self-built sentinel in a group',
	collectGroupBlock.includes('group === self_built_group'), true);
check('the sentinel branch collects nodes without a grouphash',
	/if \(isEmpty\(cfg\.grouphash\) && !~index\(result, cfg\['\.name'\]\)\)/.test(collectGroupBlock), true);
check('real airports still match by exact grouphash',
	collectGroupBlock.includes('if (cfg.grouphash === group && !~index(result, cfg[\'.name\']))'), true);

/* ── the pseudo-airport is also exposed as a native proxy provider ────── */
const providerBlock = sliceBlock(gen,
	'function build_native_providers(config) {',
	'generate_client.uc');
check('native providers collect the same self-built node set',
	providerBlock.includes('const self_built_nodes = collect_group_nodes([ self_built_group ], null, null, null, null, null)'), true);
check('self-built nodes become an inline provider named [自建]',
	providerBlock.includes("type: 'inline'") && providerBlock.includes("unique_provider_name(sprintf('[%s]', self_built_airport), used_names)"), true);
check('subscription providers also carry the [airport] prefix',
	providerBlock.includes("unique_provider_name(sprintf('[%s]', subscription_provider_name(subscription_name)), used_names)"), true);
check('the self-built airport label is 自建',
	gen.includes("const self_built_airport = '自建';"), true);
check('self-built provider members drop the airport prefix',
	providerBlock.includes('self_built_provider.outbounds = map(self_built_outbounds, self_built_provider_member)')
	&& providerBlock.includes('self_built_provider.endpoints = map(self_built_endpoints, self_built_provider_member)'), true);

const providerMemberBlock = sliceBlock(gen,
	'function self_built_provider_member(item) {',
	'generate_client.uc');
const providerMember = new Function(
	'self_built_airport', 'substr', 'length',
	providerMemberBlock + '\nreturn self_built_provider_member;'
)('自建', (s, start, len) => String(s).substr(start, len), (s) => String(s).length);
const selfBuiltOutbound = { tag: '[自建] end-gfw-sg3-VLESS', type: 'vless' };
const selfBuiltProviderMember = providerMember(selfBuiltOutbound);
check('provider member tags strip one airport prefix',
	selfBuiltProviderMember.tag, 'end-gfw-sg3-VLESS');
check('provider member copies leave the top-level tag prefixed',
	selfBuiltOutbound.tag, '[自建] end-gfw-sg3-VLESS');
check('provider member tags without the prefix stay unchanged',
	providerMember({ tag: 'plain-out' }).tag, 'plain-out');
check('cache_file off still keeps the inline self-built provider',
	/if \(cache_file_enabled === '0'\)\s*\n\s*break;/.test(providerBlock)
	&& providerBlock.slice(0, providerBlock.indexOf('let providers =')).indexOf("if (cache_file_enabled === '0')") < 0
	&& providerBlock.indexOf('const self_built_nodes =') > providerBlock.indexOf("if (cache_file_enabled === '0')"), true);

const registerBlock = sliceBlock(gen,
	'function register_outbound_tag(section_id, display_name) {',
	'generate_client.uc');
const sectionTypes = { n_self: 'node', n_sub: 'node', n_orphan: 'node', g_policy: 'routing_node' };
const groupHashes = { n_sub: 'hash-nb', n_orphan: 'hash-missing' };
const registerOutboundTag = new Function(
	'uci', 'uciconfig', 'ucinode', 'normalize_outbound_tag', 'isEmpty',
	'outbound_tag_map', 'outbound_tag_used', 'reserved_outbound_tags',
	'subscription_group_names', 'system', 'sprintf', 'shellQuote',
	'self_built_airport',
	registerBlock + '\nreturn register_outbound_tag;'
)(
	{
		get_all: function(conf, sid) {
			if (!sectionTypes[sid])
				return null;

			return { '.type': sectionTypes[sid], grouphash: groupHashes[sid] || null };
		}
	},
	'homeproxy', 'node', (v) => String(v || '').trim(),
	(v) => v == null || v === '',
	{}, {}, {},
	{ 'hash-nb': 'NB' },
	() => {}, (fmt) => fmt, (v) => v,
	'自建'
);
check('self-built nodes carry the [自建] airport prefix',
	registerOutboundTag('n_self', 'end-gfw-sg3-VLESS'), '[自建] end-gfw-sg3-VLESS');
check('subscription nodes keep their own airport prefix',
	registerOutboundTag('n_sub', '香港A01'), '[NB] 香港A01');
check('nodes with a subscription grouphash are not treated as self-built',
	registerOutboundTag('n_orphan', '香港A02'), '香港A02');
check('routing groups are not airport-prefixed',
	registerOutboundTag('g_policy', 'Policy'), 'Policy');

/* ── raw is plain TCP, not a sing-box transport ───────────────────────── */
check('generate_client.uc never emits raw/tcp as a transport type',
	/transport: \(!isEmpty\(node\.transport\) && node\.transport !== 'tcp' && node\.transport !== 'raw'\) \? \{/.test(gen), true);
check('node latency probe never emits raw/tcp as a transport type',
	/transport: \(node_cfg\.transport && node_cfg\.transport !== 'tcp' && node_cfg\.transport !== 'raw'\) \? \{/.test(rpcd), true);
check('node latency probe keeps the generator uTLS default for anytls/reality',
	rpcd.includes('const tls_utls_value = node_cfg.tls_utls ? node_cfg.tls_utls') &&
	rpcd.includes("(node_cfg.type === 'anytls' || (node_cfg.tls === '1' && node_cfg.tls_reality === '1')) ? 'chrome' : null") &&
	rpcd.includes('utls: tls_utls_value ?'), true);
check('node latency probe degrades an incomplete reality node like the generator',
	rpcd.includes("const reality_usable = node_cfg.tls_reality === '1' && node_cfg.tls_reality_public_key") &&
	rpcd.includes('reality: reality_usable ?'), true);

const nodeSource = fs.readFileSync(path.join(VIEW, 'node.js'), 'utf8');
check('node.js share-link parsers treat raw as plain TCP',
	(nodeSource.match(/(?:params\.get\('type'\)|uri\.net) !== 'tcp' && (?:params\.get\('type'\)|uri\.net) !== 'raw'/g) || []).length, 3);
check('update_subscriptions.uc parsers treat raw as plain TCP',
	(usub.match(/(?:params\.type|uri\.net) !== 'tcp' && (?:params\.type|uri\.net) !== 'raw'/g) || []).length, 3);

/* ── ucode side: subscription cleanup must not delete the sentinel ────── */
const sentinelKeepAt = usub.indexOf("valid_group_hashes['self-built'] = true;");
const groupCleanAt = usub.indexOf('const kept = filter(groups, (h) => (h in valid_group_hashes));');
check('download/update cleanup treats the sentinel as a valid group reference',
	sentinelKeepAt >= 0 && groupCleanAt > sentinelKeepAt, true);

console.log('self_built_group: ' + passed + ' passed, ' + failed + ' failed');
process.exit(failed ? 1 : 0);
