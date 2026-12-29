/* 订阅地址改了之后，节点段的 grouphash 与各出站的 subscription_groups 必须
 * 跟着换（否则节点能导入、面板上那个机场恒为 0/0）。
 *
 * 这段逻辑跑在浏览器里，node --check 只能证明语法合法 —— 0.2.9 就是吃了这个
 * 亏：`'subinfo_' + substr(from, 0, 16)` 里 substr 是 ucode 的内置函数，浏览器
 * 里根本没有，write() 一抛 ReferenceError，点「保存当前设置」就永远转圈，
 * 而且一个字都不报。所以这里把函数真跑一遍：给它一份 uci 的桩，断言改写结果，
 * 并单独验证「迁移内部抛异常也不能影响保存」（write() 必须照常往下走）。
 *
 * 用法：node js_migrate_hash.js <node.js 路径>
 * 退出码：0 通过 / 1 断言失败 / 2 找不到待测函数
 */
'use strict';

const fs = require('fs');

const file = process.argv[2];
if (!file) {
	console.error('usage: node js_migrate_hash.js <node.js>');
	process.exit(2);
}

const src = fs.readFileSync(file, 'utf8');
const start = src.indexOf('function migrateSubscriptionHash(');
const end = src.indexOf('const SubscriptionList', start);
if (start < 0 || end < 0) {
	console.error('cannot locate migrateSubscriptionHash() in ' + file);
	process.exit(2);
}

/* 只取这两个函数（wrapper + 实现），其余依赖用桩顶替。 */
const lib = src.slice(start, end);

let failures = 0;
function check(label, cond) {
	if (cond) {
		console.log('  ok   ' + label);
	} else {
		console.log('  FAIL ' + label);
		failures++;
	}
}

const md5 = (s) => {
	/* 假 md5：只要长度是 32 个十六进制字符、且不同输入结果完全不同即可 ——
	   真 md5 在这里没有意义，但「前 16 位会不会相同」必须被真实区分开。 */
	let h = 0x811c9dc5;
	for (const ch of s)
		h = ((h ^ ch.codePointAt(0)) * 16777619) >>> 0;
	let out = '';
	for (let i = 0; i < 4; i++)
		out += (((h ^ (i * 0x9e3779b9)) >>> 0).toString(16).padStart(8, '0'));
	return out;
};
const OLD = md5('https://old.example/sub');
const NEW = md5('https://old.example/sub?flag=singbox');

function makeUci(opts) {
	const sets = [];
	const unsets = [];
	const removes = [];
	const removed = new Set();
	const store = Object.assign({}, opts.store);
	const sections = opts.sections;

	return {
		calls: { sets, unsets, removes },
		get(conf, sid, opt) {
			if (opts.throwOn && opts.throwOn(sid, opt))
				throw new Error('boom');
			if (opt === 'subscription_url')
				return opts.urls || [ 'https://old.example/sub' ];
			if (opt === 'subscription_name')
				return opts.names || [ 'NB' ];
			return store[sid + '.' + opt] ?? null;
		},
		set(conf, sid, opt, value) {
			sets.push([ sid, opt, value ]);
			store[sid + '.' + opt] = value;
		},
		unset(conf, sid, opt) {
			unsets.push([ sid, opt ]);
			delete store[sid + '.' + opt];
		},
		remove(conf, sid) {
			removes.push(sid);
			removed.add(sid);
		},
		sections(conf, type, cb) {
			for (const s of (sections[type] || []))
				if (!removed.has(s['.name']))
					cb(Object.assign({}, s));
		}
	};
}

function build(uci) {
	/* eslint-disable no-new-func */
	return new Function('uci', 'hp', 'normalizeList',
		lib + '; return { migrate: migrateSubscriptionHash, cleanup: cleanupRemovedSubscriptions };')(
		uci,
		{ calcStringMD5: md5 },
		(v) => Array.isArray(v) ? v : (v ? [ v ] : [])
	);
}

/* ── 用例 1：正常改地址，三处都要跟着换 ─────────────────────────────── */
const uci1 = makeUci({
	store: {
		['subscription.subinfo_' + OLD.slice(0, 16)]: '{"total":123}',
		['subscription.ua_' + OLD]: 'sing-box/1.14.4'
	},
	sections: {
		node: [
			{ '.name': 'n_old', grouphash: OLD },
			{ '.name': 'n_other', grouphash: 'someone-else' }
		],
		routing_node: [
			{ '.name': 'g_all', subscription_groups: [ 'self-built', 'someone-else', OLD ] },
			{ '.name': 'g_none', subscription_groups: [ 'someone-else' ] }
		]
	}
});

let threw = null;
try {
	build(uci1).migrate('subscription', { urls: [ 'https://old.example/sub?flag=singbox' ], names: [ 'NB' ] });
} catch (e) {
	threw = e;
}

check('migration does not throw on a normal URL change', threw === null);

const setOf = (calls, sid, opt) => calls.filter((c) => c[0] === sid && c[1] === opt).pop()?.[2];

check('the node section moves to the new hash',
	setOf(uci1.calls.sets, 'n_old', 'grouphash') === NEW);
check('unrelated node groups are left alone',
	setOf(uci1.calls.sets, 'n_other', 'grouphash') === undefined);
check('a group that had the old hash is rewritten',
	JSON.stringify(setOf(uci1.calls.sets, 'g_all', 'subscription_groups')) === JSON.stringify([ 'self-built', 'someone-else', NEW ]));
check('a group without the old hash is not touched',
	setOf(uci1.calls.sets, 'g_none', 'subscription_groups') === undefined);
check('the userinfo key follows the hash',
	uci1.calls.sets.some((c) => c[0] === 'subscription' && c[1] === 'subinfo_' + NEW.slice(0, 16) && c[2] === '{"total":123}'));
check('the stale userinfo key is removed',
	uci1.calls.unsets.some((c) => c[0] === 'subscription' && c[1] === 'subinfo_' + OLD.slice(0, 16)));
check('the remembered UA follows the hash',
	uci1.calls.sets.some((c) => c[0] === 'subscription' && c[1] === 'ua_' + NEW && c[2] === 'sing-box/1.14.4'));
check('the stale UA key is removed',
	uci1.calls.unsets.some((c) => c[0] === 'subscription' && c[1] === 'ua_' + OLD));

/* ── 用例 2：名字没变、地址也没变 → 什么都不该写 ────────────────────── */
const uci2 = makeUci({ sections: { node: [], routing_node: [] } });
build(uci2).migrate('subscription', { urls: [ 'https://old.example/sub' ], names: [ 'NB' ] });
check('re-saving the same URL writes nothing', uci2.calls.sets.length === 0 && uci2.calls.unsets.length === 0);

/* ── 用例 3：迁移内部抛异常，也不能把保存带崩 ───────────────────────── */
const uci3 = makeUci({
	sections: { node: [ { '.name': 'n_old', grouphash: OLD } ], routing_node: [] },
	throwOn: (sid, opt) => opt !== 'subscription_url' && opt !== 'subscription_name'
});
let threw3 = null;
const warn = console.warn;
console.warn = () => {};
try {
	build(uci3).migrate('subscription', { urls: [ 'https://old.example/sub?flag=singbox' ], names: [ 'NB' ] });
} catch (e) {
	threw3 = e;
}
finally {
	console.warn = warn;
}
check('an exception inside the migration is swallowed (saving must not hang)', threw3 === null);

/* ── 用例 4：删除一个机场，节点/分组/UA/流量/哈希表/主节点都要清 ────── */
const LY = md5('https://ly.example/sub');
const KEEP = md5('https://keep.example/sub');
const uci4 = makeUci({
	store: {
		['subscription.ua_' + OLD]: 'sing-box/1.14.4',
		['subscription.ua_' + LY]: 'clash/1.18.0',
		['subscription.subinfo_' + OLD.slice(0, 16)]: '{"total":1}',
		['subscription.subinfo_' + LY.slice(0, 16)]: '{"total":2}',
		'subscription.subscription_hash_map': JSON.stringify({ NB: OLD, LY, KEEP }),
		'config.main_node': 'n_ly',
		'config.main_udp_node': 'same',
		'config.main_urltest_nodes': [ 'n_ly', 'n_keep' ],
		'config.main_udp_urltest_nodes': [ 'n_ly' ]
	},
	urls: [ 'https://old.example/sub', 'https://ly.example/sub' ],
	names: [ 'NB', 'LY' ],
	sections: {
		node: [
			{ '.name': 'n_old', grouphash: OLD },
			{ '.name': 'n_ly', grouphash: LY },
			{ '.name': 'n_keep', grouphash: KEEP }
		],
		routing_node: [
			{ '.name': 'g_all', subscription_groups: [ 'self-built', OLD, LY, KEEP ], subscription_nodes: [ 'n_ly', 'n_keep' ], selected_nodes: [ 'n_ly' ], urltest_nodes: [ 'n_ly', 'n_old' ] },
			{ '.name': 'g_keep', subscription_groups: [ KEEP ] }
		]
	}
});

build(uci4).cleanup('subscription', { urls: [ 'https://old.example/sub' ], names: [ 'NB' ] });

check('deleting an airport removes its nodes only',
	uci4.calls.removes.length === 1 && uci4.calls.removes[0] === 'n_ly');
check('group airport selections drop the deleted hash',
	JSON.stringify(setOf(uci4.calls.sets, 'g_all', 'subscription_groups')) === JSON.stringify([ 'self-built', OLD, KEEP ]));
check('the self-built pseudo-airport survives airport deletion',
	(setOf(uci4.calls.sets, 'g_all', 'subscription_groups') || []).includes('self-built'));
check('group node selections drop the deleted nodes',
	JSON.stringify(setOf(uci4.calls.sets, 'g_all', 'subscription_nodes')) === JSON.stringify([ 'n_keep' ]));
check('group custom-node selections drop the deleted nodes',
	setOf(uci4.calls.sets, 'g_all', 'selected_nodes') === undefined
		&& uci4.calls.unsets.some((c) => c[0] === 'g_all' && c[1] === 'selected_nodes'));
check('legacy URLTest node lists drop the deleted nodes',
	JSON.stringify(setOf(uci4.calls.sets, 'g_all', 'urltest_nodes')) === JSON.stringify([ 'n_old' ]));
check('a group that never referenced the airport is untouched',
	setOf(uci4.calls.sets, 'g_keep', 'subscription_groups') === undefined);
check('the main node falls back to the first remaining node',
	setOf(uci4.calls.sets, 'config', 'main_node') === 'n_old');
check('the main UDP node "same" is left alone',
	setOf(uci4.calls.sets, 'config', 'main_udp_node') === undefined);
check('the URLTest list drops the deleted node',
	JSON.stringify(setOf(uci4.calls.sets, 'config', 'main_urltest_nodes')) === JSON.stringify([ 'n_keep' ]));
check('the UDP URLTest list is removed when empty',
	uci4.calls.unsets.some((c) => c[0] === 'config' && c[1] === 'main_udp_urltest_nodes'));
check('the deleted airport UA memory is dropped',
	uci4.calls.unsets.some((c) => c[0] === 'subscription' && c[1] === 'ua_' + LY)
		&& !uci4.calls.unsets.some((c) => c[0] === 'subscription' && c[1] === 'ua_' + OLD));
check('the deleted airport traffic info is dropped',
	uci4.calls.unsets.some((c) => c[0] === 'subscription' && c[1] === 'subinfo_' + LY.slice(0, 16))
		&& !uci4.calls.unsets.some((c) => c[0] === 'subscription' && c[1] === 'subinfo_' + OLD.slice(0, 16)));

const map4 = JSON.parse(setOf(uci4.calls.sets, 'subscription', 'subscription_hash_map'));
check('the deleted airport leaves the name→hash map',
	!('LY' in map4) && map4.NB === OLD && map4.KEEP === KEEP);

/* ── 用例 5：改地址（名字不变）不能当成删除 ─────────────────────────── */
const uci5 = makeUci({
	urls: [ 'https://old.example/sub' ],
	names: [ 'NB' ],
	sections: { node: [ { '.name': 'n_old', grouphash: OLD } ], routing_node: [] }
});

build(uci5).cleanup('subscription', { urls: [ 'https://old.example/sub?flag=singbox' ], names: [ 'NB' ] });

check('editing a URL does not delete the airport nodes', uci5.calls.removes.length === 0);
check('editing a URL does not delete the UA memory', uci5.calls.unsets.length === 0);

/* ── 用例 5b：URL 清空、只留下名字，仍算删除（名字不能单独算机场）───── */
const uci5b = makeUci({
	urls: [ 'https://ly.example/sub' ],
	names: [ 'LY' ],
	sections: { node: [ { '.name': 'n_ly', grouphash: LY } ], routing_node: [] },
	store: { 'config.main_node': 'n_ly' }
});

build(uci5b).cleanup('subscription', { urls: [ '' ], names: [ 'LY' ] });

check('clearing the URL removes the airport even if its name is left',
	uci5b.calls.removes.length === 1 && uci5b.calls.removes[0] === 'n_ly');
check('clearing the only URL leaves main_node nil',
	setOf(uci5b.calls.sets, 'config', 'main_node') === 'nil');

/* ── 用例 5c：同一行换成另一个机场，不能把旧节点改标签继续用 ─────────── */
const uci5c = makeUci({
	urls: [ 'https://old.example/sub' ],
	names: [ 'NB' ],
	sections: { node: [ { '.name': 'n_old', grouphash: OLD } ], routing_node: [] }
});

build(uci5c).migrate('subscription', { urls: [ 'https://new.example/sub' ], names: [ 'OTHER' ] });
check('replacing an airport at the same row does not relabel its old nodes',
	setOf(uci5c.calls.sets, 'n_old', 'grouphash') === undefined);

build(uci5c).cleanup('subscription', { urls: [ 'https://new.example/sub' ], names: [ 'OTHER' ] });
check('replacing an airport removes the old airport nodes', uci5c.calls.removes[0] === 'n_old');

/* ── 用例 6：清理内部抛异常，也不能把保存带崩 ───────────────────────── */
const uci6 = makeUci({
	urls: [ 'https://old.example/sub' ],
	names: [ 'NB' ],
	sections: { node: [], routing_node: [] },
	throwOn: (sid, opt) => opt === 'subscription_hash_map'
});
let threw6 = null;
console.warn = () => {};
try {
	build(uci6).cleanup('subscription', { urls: [], names: [] });
} catch (e) {
	threw6 = e;
}
finally {
	console.warn = warn;
}
check('an exception inside the cleanup is swallowed (saving must not hang)', threw6 === null);

process.exit(failures ? 1 : 0);
