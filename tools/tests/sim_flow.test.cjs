/*
 * 「模拟流量」查询（luci.homeproxy 的 sim_flow RPC）辅助函数测试。
 *
 * sim_* / push_outbound_chain 都在 rpcd 的 ucode 文件里，不能 require；
 * 按拓扑测试的老办法把它们原样切出来，用 JS 求值。
 *
 * Run: node tools/tests/sim_flow.test.cjs
 */

'use strict';

const fs = require('fs');
const path = require('path');

const RPC = path.resolve(__dirname, '..', '..', 'luci-app-homeproxy',
	'root', 'usr', 'share', 'rpcd', 'ucode', 'luci.homeproxy');
const src = fs.readFileSync(RPC, 'utf8');

function sliceBlock(startSign, endSign) {
	const a = src.indexOf(startSign);
	if (a < 0) throw new Error('cannot find ' + startSign);
	const b = src.indexOf(endSign, a);
	if (b < 0) throw new Error('cannot find end ' + endSign);
	return src.slice(a, b);
}

let passed = 0, failed = 0;
function ok(cond, msg) {
	if (cond) { passed++; console.log('  ok   ' + msg); }
	else { failed++; console.error('  FAIL ' + msg); }
}
function eq(actual, expected, msg) {
	ok(Object.is(actual, expected), msg + ' (got ' + JSON.stringify(actual) + ')');
}

/* 切出 sim_* 块（到 dns_url_suffix 之前）和 push_outbound_chain */
const simBlock = sliceBlock('function sim_ip_in_cidr(', '\n/* Clash API 请求统一走这两个包装');
const topoArrayBlock = sliceBlock('function topo_array(v) {', '\nfunction topo_condition_parts(');

/* 在 JS 里翻译一点点 ucode 的写法：
   - `for (let x in arr)` → JS 数组的 for..of 需要改写 → 我们直接把 ucode for-in 当索引遍历
   - `length(x)` → x.length
   - `substr(s, i, n)` → String(s).substr(i, n)
   - `index(s, sub)` → String(s).indexOf(sub)
   - `match(s, re)` → re.test(String(s))（并返回匹配数组或 null → 这里用布尔）
   - `topo_array` 直接用切出来的那份
   由于这些函数只在测试里调用，直接用 Function 构造，参数名把 ucode 全局名遮蔽。
*/

function ucodeLength(x) {
	if (x == null) return 0;
	if (Array.isArray(x)) return x.length;
	if (typeof x === 'object') return Object.keys(x).length;
	return String(x).length;
}

function ucodeSubstr(s, start, len) {
	const str = String(s);
	return len == null ? str.substring(start) : str.substr(start, len);
}

function ucodeIndex(s, needle) {
	if (Array.isArray(s)) return s.indexOf(needle);
	return String(s).indexOf(needle);
}

function ucodeMatch(s, re) {
	return re.test(String(s)) ? [ String(s) ] : null;
}

function ucodeSplit(s, sep) {
	return String(s).split(sep);
}

function ucodeInt(v) {
	const n = parseInt(v, 10);
	return isNaN(n) ? 0 : n;
}

function ucodeSprintf(fmt) {
	const args = Array.prototype.slice.call(arguments, 1);
	let i = 0;
	return String(fmt).replace(/%[sd]/g, () => String(args[i++]));
}

/* ucode 的 type(): 'object' / 'array' / 'string' / 'int' / 'bool' … */
function ucodeType(v) {
	if (v === null || v === undefined) return 'null';
	if (Array.isArray(v)) return 'array';
	if (typeof v === 'object') return 'object';
	if (typeof v === 'number') return 'int';
	if (typeof v === 'boolean') return 'bool';
	return typeof v;
}

function ucodeTopoArray(v) {
	if (Array.isArray(v)) return v;
	if (v == null || v === '') return [];
	return [ v ];
}

/* ── sim_ip_in_cidr / sim_is_private_ip ──────────────────────────────── */
const codeIp = simBlock.slice(0,
	simBlock.indexOf('/* 调 sing-box rule-set match'));

const evalIp = new Function('length', 'index', 'substr', 'split', 'int', 'sprintf',
	codeIp + '\nreturn { sim_ip_in_cidr, sim_is_private_ip };')(
	ucodeLength, ucodeIndex, ucodeSubstr, ucodeSplit, ucodeInt, ucodeSprintf);

const { sim_ip_in_cidr, sim_is_private_ip } = evalIp;

eq(sim_ip_in_cidr('223.5.5.5', '223.5.5.0/24'), true, 'IPv4 CIDR hit');
eq(sim_ip_in_cidr('114.114.114.114', '223.5.5.0/24'), false, 'IPv4 CIDR miss');
eq(sim_ip_in_cidr('192.168.1.5', '192.168.0.0/16'), true, 'IPv4 /16 hit');
eq(sim_ip_in_cidr('8.8.8.8', '8.8.8.8/32'), true, 'IPv4 /32 hit');
eq(sim_is_private_ip('192.168.1.1'), true, '192.168.0.0/16 is private');
eq(sim_is_private_ip('10.0.0.5'), true, '10.0.0.0/8 is private');
eq(sim_is_private_ip('8.8.8.8'), false, '8.8.8.8 is public');
eq(sim_is_private_ip('127.0.0.1'), true, 'loopback is private');
eq(sim_is_private_ip('::1'), true, 'IPv6 loopback is private');

/* ── sim_rule_matches（先 stub 掉 sim_rule_set_match） ────────────────── */
const matchCode = simBlock.slice(simBlock.indexOf('function sim_rule_matches('))
	/* ucode 的 `for (let x in arr)` 遍历的是值，JS 的 for..in 是下标。
	   把所有 for-in（此处都是数组遍历）换成 for-of 才能等价求值。 */
	.replace(/for \(let (\w+) in /g, 'for (let $1 of ');

const evalMatch = new Function(
	'topo_array', 'sim_rule_set_match', 'sim_ip_in_cidr', 'sim_is_private_ip',
	'length', 'index', 'substr', 'match', 'type', 'regexp',
	matchCode + '\nreturn sim_rule_matches;'
)(
	ucodeTopoArray,
	(tag, value) => {
		/* 简化：tag 为 geosite-cn 时，域名后缀 cn 命中 */
		if (tag === 'geosite-cn') return /\.cn$/.test(value) || value === 'baidu.com';
		if (tag === 'geosite-google') return /google/.test(value);
		if (tag === 'geoip-google') return /^142\./.test(value);
		return false;
	},
	sim_ip_in_cidr, sim_is_private_ip, ucodeLength, ucodeIndex, ucodeSubstr, ucodeMatch,
	ucodeType, (s) => new RegExp(s));

/* domain / domain_suffix / domain_keyword / domain_regex */
eq(evalMatch({ domain: [ 'example.com' ] }, 'example.com', '').hit, true, 'domain exact hit');
eq(evalMatch({ domain: [ 'example.com' ] }, 'other.com', '').hit, false, 'domain exact miss');
eq(evalMatch({ domain_suffix: [ 'google.com' ] }, 'www.google.com', '').hit, true,
	'domain_suffix matches subdomain');
eq(evalMatch({ domain_suffix: [ 'google.com' ] }, 'google.com', '').hit, true,
	'domain_suffix matches the apex domain (bare suffix)');
eq(evalMatch({ domain_suffix: [ '.google.com' ] }, 'google.com', '').hit, false,
	'dot-prefixed suffix only matches subdomains');
eq(evalMatch({ domain_suffix: [ '.google.com' ] }, 'www.google.com', '').hit, true,
	'dot-prefixed suffix matches subdomains');
eq(evalMatch({ domain_suffix: [ 'google.com' ] }, 'notgoogle.com', '').hit, false,
	'domain_suffix does not match a partial label');
eq(evalMatch({ domain_keyword: [ 'google' ] }, 'www.google.com', '').hit, true, 'domain_keyword hit');
eq(evalMatch({ domain_keyword: [ 'google' ] }, 'www.baidu.com', '').hit, false, 'domain_keyword miss');
eq(evalMatch({ domain_regex: [ '^www\\.' ] }, 'www.google.com', '').hit, true, 'domain_regex hit');
eq(evalMatch({ domain_regex: [ '^www\\.' ] }, 'mail.google.com', '').hit, false, 'domain_regex miss');

/* rule_set */
eq(evalMatch({ rule_set: 'geosite-google' }, 'www.google.com', '').hit, true,
	'rule_set hit returns hit true');
eq(evalMatch({ rule_set: 'geosite-google' }, 'www.baidu.com', '').hit, false,
	'rule_set miss returns hit false');
eq(evalMatch({ rule_set: 'geosite-google' }, 'www.google.com', '').matched_set, 'geosite-google',
	'rule_set hit reports the matched set name');

/* 域名查询带解析 IP 时：先按域名匹配 geosite-*，域名不命中再按解析 IP 匹配 geoip-* */
eq(evalMatch({ rule_set: [ 'geosite-google', 'geoip-google' ] }, 'www.google.com', '142.251.152.119').matched_set,
	'geosite-google', 'domain match wins over the resolved-IP match (geosite-google shown)');
eq(evalMatch({ rule_set: [ 'geoip-google' ] }, 'www.google.com', '142.251.152.119').hit, true,
	'geoip rule_set matches the resolved IP for a domain query');
eq(evalMatch({ rule_set: [ 'geoip-google' ] }, 'www.google.com', '').hit, false,
	'geoip rule_set does not match without a resolved IP');

/* invert + logical */
eq(evalMatch({ domain_suffix: [ 'baidu.com' ], invert: true }, 'www.google.com', '').hit, true,
	'invert flips a miss into a hit');
eq(evalMatch({ domain_suffix: [ 'baidu.com' ], invert: true }, 'www.baidu.com', '').hit, false,
	'invert flips a hit into a miss');

const logical = {
	type: 'logical', mode: 'or',
	rules: [ { domain_suffix: [ 'baidu.com' ] }, { domain_suffix: [ 'google.com' ] } ]
};
eq(evalMatch(logical, 'www.google.com', '').hit, true, 'logical(or) matches via one branch');
eq(evalMatch(logical, 'www.apple.com', '').hit, false, 'logical(or) misses');

const logicalAnd = {
	type: 'logical', mode: 'and',
	rules: [ { domain_suffix: [ 'google.com' ] }, { domain_keyword: [ 'www' ] } ]
};
eq(evalMatch(logicalAnd, 'www.google.com', '').hit, true, 'logical(and) needs both branches');
eq(evalMatch(logicalAnd, 'mail.google.com', '').hit, false, 'logical(and) misses one branch');

/* ip_cidr / ip_is_private */
eq(evalMatch({ ip_cidr: [ '223.5.5.0/24' ] }, '', '223.5.5.5').hit, true, 'ip_cidr hit on IP query');
eq(evalMatch({ ip_cidr: [ '223.5.5.0/24' ] }, '', '8.8.8.8').hit, false, 'ip_cidr miss');
eq(evalMatch({ ip_is_private: true }, '', '192.168.1.1').hit, true, 'ip_is_private hit');
eq(evalMatch({ ip_is_private: true }, '', '8.8.8.8').hit, false, 'ip_is_private miss');

/* 与查询无关的条件一律不命中（跳过） */
eq(evalMatch({ port: 443, domain_suffix: [ 'google.com' ] }, 'www.google.com', '').hit, false,
	'a port condition is unrelated to an IP/domain query and cannot match');
eq(evalMatch({ network: 'udp', domain_suffix: [ 'google.com' ] }, 'www.google.com', '').hit, false,
	'a network condition cannot match an IP/domain query');
eq(evalMatch({ protocol: 'quic' }, 'www.google.com', '').hit, false,
	'a protocol condition cannot match without protocol info');
eq(evalMatch({ inbound: 'dns-in' }, 'www.google.com', '').hit, false,
	'an inbound condition cannot match an IP/domain query');
eq(evalMatch({ clash_mode: 'global' }, 'www.google.com', '').hit, false,
	'a clash_mode condition cannot match an IP/domain query');

/* 空规则 / 非对象 */
eq(evalMatch({}, 'www.google.com', '').hit, false, 'an empty rule never matches');

/* ── push_outbound_chain ──────────────────────────────────────────────── */
const chainCode = sliceBlock('function push_outbound_chain(', '\n/* Clash API 请求统一走这两个包装')
	.replace(/for \(let (\w+) in /g, 'for (let $1 of ');

const evalChain = new Function('topo_array', 'length', 'type', 'push',
	chainCode + '\nreturn push_outbound_chain;')(ucodeTopoArray, ucodeLength, ucodeType,
	(arr, v) => arr.push(v));

const cfg = {
	outbounds: [
		{ type: 'selector', tag: '谷歌服务', outbounds: [ '全球自动', '香港节点' ], default: '全球自动' },
		{ type: 'selector', tag: '全球自动', outbounds: [ '香港节点', '香港01' ] },
		{ type: 'selector', tag: '香港节点', outbounds: [ '香港01' ] },
		{ type: 'direct', tag: 'direct-out' },
		{ type: 'vless', tag: '香港01' }
	]
};

let steps = [];
evalChain(steps, '谷歌服务', cfg);
eq(steps.map(s => s.label + ':' + s.value).join(' > '),
	'策略组:谷歌服务 > 策略组:全球自动 > 策略组:香港节点 > 出口节点:香港01',
	'push_outbound_chain walks the selector chain to a leaf node');

steps = [];
evalChain(steps, 'direct-out', cfg);
eq(steps.length, 1, 'direct-out is a single step');
eq(steps[0].value, 'direct（直连）', 'direct-out renders as direct（直连）');

steps = [];
evalChain(steps, 'block-out', cfg);
eq(steps.length, 1, 'block-out is a single step');
ok(/block/.test(steps[0].value), 'block-out renders as blocked');

steps = [];
evalChain(steps, '香港01', cfg);
eq(steps[0].label, '出口节点', 'a non-group outbound is an exit node');
eq(steps[0].value, '香港01', 'the leaf node keeps its tag');

/* ── dns_url_suffix ──────────────────────────────────────────────────── */
const dnsCode = sliceBlock('function dns_url_suffix(', '\n/* 把 outbound（一个 tag 或策略组名）展开')
	.replace(/for \(let (\w+) in /g, 'for (let $1 of ');
const evalDns = new Function('topo_array', 'length', 'type', 'index',
	dnsCode + '\nreturn dns_url_suffix;')(ucodeTopoArray, ucodeLength, ucodeType, ucodeIndex);

const dnsCfg = {
	servers: [
		{ tag: 'china-dns', type: 'https', server: '223.5.5.5' },
		{ tag: 'default-dns', type: 'udp', server: '223.5.5.5' }
	]
};
eq(evalDns(dnsCfg, 'china-dns'), '（https://223.5.5.5/dns-query）', 'HTTPS DNS server shows a URL in brackets');
eq(evalDns(dnsCfg, 'default-dns'), '（udp://223.5.5.5）', 'UDP DNS server shows udp:// in brackets');
eq(evalDns(dnsCfg, 'nonexistent'), '', 'unknown DNS server has no suffix');

/* ── sim_resolve_ip（解析 IP 步骤的取值） ────────────────────────────── */
const resolveCode = sliceBlock('function sim_resolve_ip(', '\n/* 把 outbound（一个 tag 或策略组名）展开')
	.replace(/for \(let (\w+) in /g, 'for (let $1 of ');

function makeResolve(nslookupOut) {
	let lastCmd = null;
	const fn = new Function('popen', 'shellquote', 'sprintf', 'trim', 'substr', 'index',
		'match', 'split', 'length', 'int',
		resolveCode + '\nreturn sim_resolve_ip;')(
		(cmd) => { lastCmd = cmd; return { read: () => nslookupOut, close: () => {} }; },
		(s) => "'" + s + "'",
		(fmt, ...a) => { let i = 0; return String(fmt).replace(/%d|%s/g, () => String(a[i++])); },
		(s) => String(s).trim(),
		(s, a, l) => String(s).substr(a, l),
		(s, n) => String(s).indexOf(n),
		(s, re) => re.test(String(s)) ? [s] : null,
		(s, d) => String(s).split(d),
		(s) => s == null ? 0 : (Array.isArray(s) ? s.length : String(s).length),
		(v) => { const n = parseInt(v, 10); return isNaN(n) ? 0 : n; });
	return { fn, cmd: () => lastCmd };
}

const nslookupOut = [
	'Server:\t\t127.0.0.1',
	'Address:\t127.0.0.1:53',
	'',
	'Non-authoritative answer:',
	'www.baidu.com\tcanonical name = www.a.shifen.com',
	'Name:\twww.a.shifen.com',
	'Address: 111.45.11.5',
	'Name:\twww.a.shifen.com',
	'Address: 183.240.99.224'
].join('\n');

const r1 = makeResolve(nslookupOut);
eq(r1.fn('www.baidu.com', 5333), '111.45.11.5', 'sim_resolve_ip returns the first Address: value from nslookup');
eq(r1.fn(''), '', 'sim_resolve_ip rejects an empty domain');
eq(r1.fn('bad domain!', 5333), '', 'sim_resolve_ip rejects a domain with unsafe chars');
eq(r1.fn('www.baidu.com', 0), '', 'sim_resolve_ip needs a dns-in port');
ok(r1.cmd().includes('127.0.0.1:5333'), 'sim_resolve_ip queries the sing-box dns-in port (not system dnsmasq)');
const r2 = makeResolve('** server can\'t find nx.example: NXDOMAIN\n');
eq(r2.fn('nx.example', 5333), '', 'sim_resolve_ip returns empty on NXDOMAIN');

/* ── 静态断言：RPC 与 client.js 的接线 ─────────────────────────────── ── */
ok(src.includes('sim_flow: {'), 'luci.homeproxy exposes a sim_flow rpc');
ok(src.includes("args: { query: 'string' }"), 'sim_flow takes a query argument');
ok(src.includes("label: 'DNS 规则'"), 'sim_flow emits a DNS 规则 step');
ok(src.includes("label: 'DNS 服务器'"), 'sim_flow emits a DNS 服务器 step');
ok(src.includes("label: '解析 IP'"), 'sim_flow emits a 解析 IP step');
ok(src.includes('sim_resolve_ip('), 'sim_flow resolves the domain to an IP for the 解析 IP step');
ok(src.includes('is_ip ? ip : (resolved_ip'), 'route matching also uses the resolved IP for a domain query');
ok(src.includes("if (domain !== '' && sim_rule_set_match(tag, domain))"),
	'rule_set matching tries the domain first, then the resolved IP');
ok(src.includes("label: '路由规则'"), 'sim_flow emits a 路由规则 step');
ok(src.includes("label: '策略组'"), 'sim_flow emits 策略组 steps');
ok(src.includes("label: '出口节点'"), 'sim_flow emits a 出口节点 step');
ok(src.includes("label: '兜底规则'"), 'sim_flow emits a 兜底规则 step for misses');
ok(src.includes('sim_rule_set_match('), 'sim_flow matches rule_set via sing-box rule-set match');
ok(src.includes('/usr/bin/sing-box rule-set match'), 'sing-box rule-set match is used as the ruleset oracle');
/* sing-box rule-set match 命中时输出在 stderr（rc 恒 0）—— 必须 2>&1 并看输出文本 */
ok(src.includes('match --format %s %s %s 2>&1'), 'rule-set match captures stderr (hit text is on stderr)');
ok(src.includes("index(out, 'match ') >= 0"), 'rule-set match judges by the match text, not by exit code');
/* ucode 字符串不支持 [i] 索引 / .indexOf 方法（真机报 left-hand side expression is not an array or object） */
ok(!/\[0\]\s*===\s*'\.'/.test(src), 'sim code avoids ucode string indexing (substr instead)');
ok(!/\.indexOf\(/.test(src.slice(0, src.length)), 'sim code avoids JS String.indexOf (uses ucode index())');
/* 策略组链用 Clash API 的 now 展开（而不是仅靠 default / 第一个成员） */
ok(src.includes('now_map'), 'push_outbound_chain uses the Clash API now map when available');

const clientJs = fs.readFileSync(path.resolve(__dirname, '..', '..', 'luci-app-homeproxy',
	'htdocs', 'luci-static', 'resources', 'view', 'homeproxy', 'client.js'), 'utf8');
ok(clientJs.includes("s.tab('simflow'"), 'client.js adds a simflow tab');
ok(clientJs.includes("callSimFlow"), 'client.js calls the sim_flow rpc');
ok(clientJs.includes("'simflow'"), 'client.js wires the query UI to the simflow tab');
ok(clientJs.indexOf("s.tab('simflow'") > clientJs.indexOf("s.tab('ruleset'"),
	'模拟流量 tab is placed after 规则集');
ok(clientJs.indexOf("s.tab('simflow'") < clientJs.indexOf("s.tab('control'"),
	'模拟流量 tab is placed before 访问控制');

console.log('sim_flow: ' + passed + ' passed, ' + failed + ' failed');
process.exit(failed ? 1 : 0);
