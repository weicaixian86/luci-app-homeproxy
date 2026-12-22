/*
 * Traffic-topology rule-map helper test for luci-app-homeproxy.
 *
 * The map is only accurate if it shows the real rule conditions and the real
 * selection chain, and if DNS exits are derived from the generated config
 * instead of being guessed. topology.js cannot be require'd (it is a LuCI
 * view), so the pure helpers are sliced out verbatim and evaluated with stubs
 * for `_` and `E`.
 *
 * Run: node tools/tests/topology_view.test.cjs
 */

'use strict';

const fs = require('fs');
const path = require('path');

const VIEW = path.resolve(__dirname, '..', '..', 'luci-app-homeproxy',
	'htdocs', 'luci-static', 'resources', 'view', 'homeproxy', 'topology.js');
const src = fs.readFileSync(VIEW, 'utf8');

const start = src.indexOf('function arrayOf');
const end = src.indexOf('return view.extend({');

if (start < 0 || end <= start) {
	console.error('FAIL topology_view: cannot locate the helper block in topology.js');
	process.exit(1);
}

const code = src.slice(start, end) + `
return {
	arrayOf, sortRuleRows, clock, resolveChain, groupTypeLabel, leafDisplay,
	dnsResolverName, dnsResolverMeta, ruleMapRows, proxyGroupKey, makeDnsExit, dnsMapRows
};`;

function E(tag, attrs, children) {
	return {
		tag: tag,
		attrs: attrs || {},
		children: children || [],
		appendChild(child) { this.children.push(child); }
	};
}

let helpers;
String.prototype.format = String.prototype.format || function() {
	const args = Array.prototype.slice.call(arguments);
	let i = 0;
	return this.replace(/%[sd]/g, () => String(args[i++]));
};
try {
	helpers = new Function('_', 'E', code)((s) => s, E);
} catch (e) {
	console.error('FAIL topology_view: helper block did not evaluate: ' + e.message);
	process.exit(1);
}

let passed = 0, failed = 0;

function ok(condition, message) {
	if (condition) {
		passed++;
		console.log('  ok   ' + message);
	} else {
		failed++;
		console.error('  FAIL ' + message);
	}
}

function eq(actual, expected, message) {
	ok(Object.is(actual, expected), message + ' (got ' + JSON.stringify(actual) + ')');
}

const groups = {
	'H': { type: 'Selector', now: 'G' },
	'G': { type: 'Selector', now: '[NB] 香港HKT03' },
	'默认代理': { type: 'Selector', now: '全球自动' },
	'全球自动': { type: 'Selector', now: 'SG' }
};
const nodes = {
	'[NB] 香港HKT03': { type: 'anytls', delay: 123 },
	'[iKuuu] 🇺🇲 美国A01 | IEPL | x1.5': { type: 'Shadowsocks', delay: 180 }
};

eq(helpers.resolveChain(groups, 'H').join('>'), 'H>G>[NB] 香港HKT03',
	'group resolution follows the selector chain in order');
eq(helpers.resolveChain({ A: { now: 'B' }, B: { now: 'A' } }, 'A').join('>'), 'A>B',
	'group resolution stops on a cycle');
eq(helpers.groupTypeLabel('Selector'), 'Selector', 'Selector maps to the selector type');
eq(helpers.groupTypeLabel(''), 'Proxy group', 'missing group type falls back to proxy group');

const leaf = helpers.leafDisplay('[NB] 香港HKT03', nodes);
eq(leaf.provider, '[NB]', 'provider prefix is split from the API node tag');
eq(leaf.name, '香港HKT03', 'node name is shown without the provider prefix');
eq(leaf.meta, 'anytls · 123 ms', 'node protocol and delay come from the API snapshot');
const piped = helpers.leafDisplay('[iKuuu] 🇺🇲 美国A01 | IEPL | x1.5', nodes);
eq(piped.provider, '[iKuuu]', 'piped node keeps its provider prefix');
eq(piped.name, '🇺🇲 美国A01', 'piped node name stops before the metadata separator');
eq(piped.meta, 'IEPL · x1.5 · Shadowsocks · 180 ms',
	'node name metadata is merged with protocol and delay');
const cnPipe = helpers.leafDisplay('[PKM] 🇺🇸【北美洲】美国01原生丨直连【2x】', {});
eq(cnPipe.name, '🇺🇸【北美洲】美国01原生', 'Chinese vertical bar also separates node metadata');
eq(cnPipe.meta, '直连【2x】', 'metadata after the Chinese vertical bar is kept separately');
const direct = helpers.leafDisplay('direct-out', nodes);
eq(direct.name, 'Direct', 'direct-out is displayed as direct');
eq(helpers.leafDisplay('[IKuuu] 美国A01', {}).meta, 'Current selection',
	'node meta falls back to the current selection label');

const rules = [
	{ index: 1, label: '油管视频', action: 'route', outbound: 'H', conditions: ['rule_set(geosite-youtube)'] },
	{ index: 2, action: 'route', outbound: 'direct-out', conditions: ['domain_suffix(cn)'] },
	{ index: 3, action: 'route', outbound: 'main-out', conditions: ['inbound(main-udp)'] },
	{ index: 4, label: '兜底规则', action: 'route', outbound: 'H', conditions: ['未命中以上规则'], final: true },
	{ index: 5, action: 'reject', outbound: '' }
];
const rows = helpers.ruleMapRows(rules, groups, true);
eq(rows.length, 3, 'direct and proxy-group route rules are drawn');
eq(rows[0].direct, true, 'direct rules are marked as direct');
eq(rows[0].conditions[0], 'domain_suffix(cn)', 'direct rules are placed before proxy rules');
eq(rows[0].chain.join('>'), 'Direct', 'direct target is rendered as direct');
eq(rows[0].leaf, null, 'direct rules do not have a leaf node');
eq(rows[0].strategy, 'No proxy', 'direct target is labelled as not using a proxy');
eq(rows[1].conditions[0], 'rule_set(geosite-youtube)', 'rule conditions are kept verbatim');
eq(rows[1].chain.join('>'), 'H>G', 'group chain excludes the leaf node');
eq(rows[1].leaf, '[NB] 香港HKT03', 'leaf keeps the API node tag');
eq(rows[1].strategy, 'Selector', 'strategy is read from the final group in the chain');
eq(rows[2].conditions[0], '未命中以上规则', 'fallback rule is included when it targets a group');
eq(helpers.proxyGroupKey(rows[1]), helpers.proxyGroupKey(rows[2]),
	'rules that resolve to the same group chain share one proxy-group node');
ok(helpers.proxyGroupKey(rows[1]) !== helpers.proxyGroupKey({ chain: [ 'H' ], strategy: 'Selector' }),
	'proxy-group deduplication still separates different chains');
const offline = helpers.ruleMapRows(rules, groups, false);
eq(offline.length, 4, 'API-offline mode keeps direct and non-group route targets for the config fallback');
const nodeTarget = offline.filter((r) => r.conditions[0] === 'inbound(main-udp)')[0];
eq(nodeTarget.chain.join('>'), 'main-out', 'offline node target stays in the group column');
eq(nodeTarget.leaf, null, 'offline node target is not duplicated as a leaf');

const dns = {
	servers: [
		{ tag: 'system-dns', label: '系统 DNS', type: 'local' },
		{ tag: 'cfg-dns_server_alidns-dns', label: 'alidns', type: 'https', server: '223.5.5.5', server_port: 443, detour: '' },
		{ tag: 'cfg-dns_server_cloudflare-dns', label: 'cloudflare', type: 'https', server: '1.1.1.1', server_port: 443, detour: '默认代理' },
		{ tag: 'cfg-direct', label: 'direct', type: 'udp', server: '10.0.0.1', server_port: 5353, detour: 'direct-out' }
	],
	rules: [
		{ label: '局域网', conditions: ['domain_suffix(lan)'], server: 'system-dns' },
		{ label: '国内域名', conditions: ['rule_set(geosite-private)', 'rule_set(geosite-cn)'], server: 'cfg-dns_server_alidns-dns' },
		{ label: '测试直连', conditions: ['domain_suffix(test)'], server: 'cfg-direct' },
		{ label: '兜底规则', conditions: ['未命中以上 DNS 规则'], server: 'cfg-dns_server_cloudflare-dns', final: true }
	],
	default_outbound: '默认代理'
};
const dnsRows = helpers.dnsMapRows(dns, groups);
eq(dnsRows.length, 4, 'all route DNS rules and the final DNS rule are mapped');
eq(dnsRows[0].label, '局域网', 'built-in LAN DNS rule keeps its configured name');
eq(dnsRows[1].label, '国内域名', 'built-in domestic DNS rule keeps its configured name');
eq(dnsRows[2].label, '测试直连', 'user DNS rule keeps its UCI label');
eq(dnsRows[3].label, '兜底规则', 'final DNS fallback is labelled');
eq(dnsRows[0].resolver.name, 'System DNS', 'system-dns is shown as the system resolver');
eq(dnsRows[0].resolver.type, 'LOCAL', 'local resolver gets the LOCAL badge');
eq(dnsRows[0].resolver.meta, 'dnsmasq · local resolution', 'local resolver meta names dnsmasq');
eq(dnsRows[0].exit.kind, 'system', 'system-dns exits locally');
eq(dnsRows[1].conditions.length, 2, 'each rule_set gets its own condition');
eq(dnsRows[1].resolver.name, 'Alidns DoH', 'HTTPS resolver label gets its protocol suffix');
eq(dnsRows[1].resolver.meta, '223.5.5.5 · HTTPS', 'default HTTPS port is hidden');
eq(dnsRows[1].exit.kind, 'proxy', 'resolver without detour uses the default outbound');
eq(dnsRows[1].exit.chain.join('>'), '默认代理>全球自动>SG',
	'alidns follows the real default outbound chain, not a guessed direct path');
eq(dnsRows[1].exit.chainGroups.join('>'), '默认代理>全球自动',
	'DNS exit keeps the group chain separate from the leaf');
eq(dnsRows[1].exit.leafTag, 'SG', 'DNS exit identifies the selected leaf');
eq(dnsRows[1].exit.leaf.name, 'SG', 'DNS exit exposes the selected leaf display');
eq(dnsRows[2].exit.kind, 'direct', 'explicit direct-out detour is direct');
eq(dnsRows[2].resolver.meta, '10.0.0.1:5353 · UDP', 'nonstandard DNS port is shown');
eq(dnsRows[3].final, true, 'final DNS rule is marked final');
eq(dnsRows[3].exit.chain.join('>'), '默认代理>全球自动>SG', 'fallback DNS follows the detour chain');
const nodeExit = helpers.makeDnsExit({ type: 'https' }, {
	'默认代理': { type: 'Selector', now: '[iKuuu] 🇺🇲 美国A01 | IEPL | x1.5' }
}, '默认代理', nodes);
eq(nodeExit.chain.join('>'), '默认代理>[iKuuu] 🇺🇲 美国A01',
	'DNS exit chain shows the node name without its metadata suffix');
eq(nodeExit.chainGroups.join('>'), '默认代理', 'DNS node exit keeps the parent group');
eq(nodeExit.leafTag, '[iKuuu] 🇺🇲 美国A01 | IEPL | x1.5', 'DNS node exit keeps the leaf tag');
eq(helpers.makeDnsExit({ type: 'udp' }, groups, '').kind, 'direct',
	'DNS without a detour or final outbound falls back to direct');
eq(helpers.dnsResolverName(null), 'DNS resolver', 'missing resolver has a neutral label');
eq(helpers.dnsResolverMeta({ type: 'local' }), 'dnsmasq · local resolution',
	'local resolver meta is stable');

const directBand = src.slice(src.indexOf('function buildDirectBand'), src.indexOf('function buildScene'));
ok(directBand.includes('rule.dataset.paths = row.id'),
	'direct rules stay individually selectable');
ok(directBand.includes('hp-map-direct-target is-static')
	&& src.includes("closest('[data-paths]:not(.is-static)')"),
	'the shared direct exit stays highlighted but is not a select-all control');

const anchoredRules = [
	{ index: 1, label: '普通规则', action: 'route', outbound: 'H', conditions: [ 'domain_suffix(x)' ] },
	{ index: 2, label: 'Clash 全局模式', action: 'route', outbound: 'H',
		conditions: [ 'clash_mode(global)' ], clash_global: true },
	{ index: 3, label: '兜底规则', action: 'route', outbound: 'H',
		conditions: [ '未命中以上规则' ], final: true }
];
const anchoredRows = helpers.ruleMapRows(anchoredRules, groups, true);
eq(anchoredRows.map((row) => row.label).join(','), '普通规则,Clash 全局模式,兜底规则',
	'ruleMapRows keeps the generated rule order');
eq(anchoredRows[1].clashGlobal, true, 'the Clash global rule is marked');
eq(anchoredRows[2].final, true, 'the fallback rule is marked final');
eq(helpers.sortRuleRows(anchoredRows).map((row) => row.label).join(','),
	'Clash 全局模式,普通规则,兜底规则',
	'Clash global stays first and the fallback stays last');
eq(helpers.sortRuleRows([ { id: 'a' }, { id: 'b' }, { id: 'c' } ]).map((row) => row.id).join(','),
	'a,b,c', 'rows without anchors keep the original order');
ok(src.includes('sortRuleRows(ruleMapRows(data ? data.rules : [], groups, !!apiAvailable))')
	&& src.includes('clashGlobal: !!rule.clash_global')
	&& src.includes('final: !!rule.final'),
	'the map sorts routing rules with the clash-global and final anchors');

ok(/^\d{2}:\d{2}:\d{2}$/.test(helpers.clock(0)), 'clock formats a Unix timestamp as HH:MM:SS');
ok(Array.isArray(helpers.arrayOf(null)) && helpers.arrayOf('x').length === 1,
	'arrayOf wraps scalars and normalizes null');

if (failed) {
	console.error('\ntopology_view: ' + failed + ' failed, ' + passed + ' passed');
	process.exit(1);
}

console.log('\ntopology_view: all ' + passed + ' assertions passed');
