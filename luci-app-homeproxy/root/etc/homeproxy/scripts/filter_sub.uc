#!/usr/bin/ucode
/*
 * SPDX-License-Identifier: GPL-2.0-only
 *
 * 方案 B helper：把订阅正文（base64 链接列表）解码 → 逐条按「导入同一套」
 * 关键词过滤节点名（URL 解码后匹配，中文关键词必须 urldecode 才能对上）
 * → 重新 base64 编码输出。
 *
 * 用法：ucode -S filter_sub.uc <body_file> <mode> <keywords_file>
 *   body_file      : curl 拉到的订阅正文（单行 base64 或明文链接列表）
 *   mode           : blacklist / whitelist / disabled
 *   keywords_file  : 每行一个关键词（来自 UCI subscription.filter_keywords，
 *                    条目本身可能是 官网|剩余|… 的管道串，shell 侧已拆行）
 * stdout: 过滤后的 base64 单行（无 userinfo 头；由 shell 侧拼回）
 *
 * 必须从此脚本所在目录运行（ucode 靠 cwd 解析 `import 'homeproxy'`），
 * shell 调用方会 cd 到 scripts 目录。
 */

'use strict';

import { readfile } from 'fs';
import { urldecode } from 'luci.http';
import { decodeBase64Str } from 'homeproxy';

const body_file = ARGV[0],
      mode = ARGV[1] || 'blacklist',
      kw_file = ARGV[2];

if (!body_file || !kw_file)
	exit(2);

let body = readfile(body_file);
if (!body)
	exit(3);

/* ── 完整 sing-box 配置的规范化（2026-12-05 现场） ───────────────────────────
 * 有的机场对某些 UA 直接返回**一整份 sing-box 配置**（顶层 dns/inbounds/
 * outbounds/route/experimental），而不是节点列表。这种正文若原样交给内核
 * provider，节点会带着 `"domain_resolver":"local"` —— 而本机 DNS 里没有叫
 * 'local' 的服务器，内核启动即 FATAL（`domain resolver not found: local`），
 * 整个服务起不来，连带综合评分拿不到 /proxies（面板表现为「一直不评分」）。
 * 处理：识别到这种 JSON 后，只保留 outbounds 里真正的节点，逐个剥掉
 * domain_resolver（以及 tls.domain_resolver），输出 {outbounds:[...]} 纯列表。
 * 这样下游（过滤/写镜像）拿到的永远是可安全加载的节点 JSON。
 * 注意 userinfo 首行（upload=...）要原样保留，它是面板流量/到期的来源。 */
let info_line = "";
{
	const nl = index(body, '\n');
	if (nl > 0 && substr(body, 0, 5) == 'uploa') {
		info_line = substr(body, 0, nl);
		body = substr(body, nl + 1);
	}
}

/* ── 关键词表：必须**在** JSON 分支之前准备好 ───────────────────────────────
 * 2026-12-18 现场（238）：原来这段在文件末尾，只服务「base64 链接列表」分支；
 * 而 sing-box JSON 格式的订阅（如 NB 机场）走上面的 JSON 分支，那个分支
 * 压根没做关键词过滤 —— 于是「❗如果只显示此节点|0.1x」「🇭🇰香港HKT05|v6入口」
 * 这类本该被拉黑的节点全部漏进节点表（238 实测：21 个节点里 7 个该被过滤，
 * 一个都没过滤掉）。所以把关键词解析提到前面，两个分支共用。 */
let keywords = [];
{
	const kw_raw = readfile(kw_file) || '';
	for (let line in split(replace(kw_raw, /\r/g, ''), '\n')) {
		line = trim(line);
		if (!line)
			continue;
		for (let k in split(line, '|')) {
			k = trim(k);
			if (k)
				push(keywords, k);
		}
	}
}

/* 编译一条关键词：优先按**大小写不敏感**正则解释。
   为什么需要不敏感（2026-12-19 238 现场）：用户关键词里有 `EXPIRE`，而机场
   的公告节点叫 `Expire: 2027-01-04` —— 区分大小写的正则匹配不到，这个到期
   提示节点就一路漏到面板上（实测：`EXPIRE` 不命中、裸 `Expire` 才命中）。
   用户不该为了过滤同一个词去猜大小写。
   兼容性：ucode 的 regexp() 第二个参数（flags）并非所有版本都支持，所以
   先用 `regexp(kw, 'i')`，抛异常就退回 `regexp(kw)`（老版本按原样编译），
   再失败才交给调用方走子串兜底。 */
function compile_keyword(kw) {
	try { return regexp(kw, 'i'); } catch (e) {}
	try { return regexp(kw); } catch (e) {}
	return null;
}

/* 把关键词转义成「字面量」正则源码（用于坏正则时的子串兜底）。
   不能直接用 lc() 把两边转小写再比：项目 lint（tools/tests/run.sh 的
   ucode 方言检查）把 lc/uc 列为禁用全局，虽然本机 ucode 支持，但不该
   为了一处兜底去破坏统一约束。转义后配合 'i' 标志即可实现不敏感子串。 */
function escape_regex_literal(s) {
	let out = '';
	for (let i = 0; i < length(s); i++) {
		const c = substr(s, i, 1);
		if (index('\\^$.|?*+()[]{}', c) >= 0)
			out += '\\';
		out += c;
	}
	return out;
}

/* 不区分大小写的子串匹配（关键词本身不是合法正则时用）。 */
function substr_matches(hay, needle) {
	if (!length(needle) || !length(hay))
		return false;
	const re = compile_keyword(escape_regex_literal(needle));
	if (re == null)
		return index(hay, needle) >= 0;
	let m = null;
	try { m = match(hay, re); } catch (e) { m = null; }
	return m != null && length(m) > 0;
}

/* 判断一个节点名是否命中关键词（blacklist 语义：命中=该丢弃）。
   与 update_subscriptions.uc 的 filter_check() 保持同一口径：
     · 关键词按「正则」解释（历史行为，用户可能写 Expire\.Date 之类），
       且**大小写不敏感**；
     · 正则编译失败就退回子串匹配（同样不敏感），绝不因为一条坏关键词让
       整轮过滤失效；
     · 节点名先 urldecode 再比（订阅里的中文名常是百分号编码）。 */
function name_matches(name) {
	if (name == null)
		return false;

	const decoded = urldecode(sprintf('%s', name)) ?? sprintf('%s', name);
	const raw = sprintf('%s', name);

	for (let kw in keywords) {
		const re = compile_keyword(kw);

		if (re != null) {
			let m = null;
			try { m = match(decoded, re); } catch (e) { m = null; }
			if (length(m) > 0)
				return true;
			try { m = match(raw, re); } catch (e) { m = null; }
			if (length(m) > 0)
				return true;
		} else {
			/* 坏正则：退回子串（同样不敏感），保证「这条关键词」仍然起作用 */
			if (substr_matches(decoded, kw) || substr_matches(raw, kw))
				return true;
		}
	}

	return false;
}

/* 尝试把正文解析成 JSON 对象：命中「完整配置」（同时有 outbounds 和 dns）
   就规范化并输出，随后结束（不再走 base64 链接过滤那段）。

   ⚠️ 2026-12-18 现场（238）：这里原来只看 `substr(trim(body), 0, 1) == '{'`，
   可机场常常把 sing-box JSON **base64 包装**后再返回（NB 就是：正文首字符是
   'e'，解码后才是 `{ "outbounds": [...` ）。于是：
     · JSON 分支不执行（head 不是 '{'）；
     · 落到下面的链接列表分支，解码后是 JSON、不含 '://'，`text` 又被退回
       base64 原文；
     · 关键词在 base64 文本里匹配不到任何东西 → **黑名单对这类订阅完全失效**
       （238 实测：NB 的 21 个节点里 7 个该被过滤，一个都没过滤掉）。
   修法：先判断「明文是不是 JSON」，不是就**再试一次 base64 解码后的内容**。 */
{
	let j = null;

	/* ① 明文 JSON（机场直接返回） */
	if (substr(trim(body), 0, 1) == '{') {
		try { j = json(trim(body)); } catch (e) { j = null; }
	}

	/* ② base64 包装的 JSON（机场常见做法） */
	if (j == null) {
		let dec = null;
		try { dec = decodeBase64Str(body); } catch (e) { dec = null; }
		if (dec != null && substr(trim(dec), 0, 1) == '{') {
			try { j = json(trim(dec)); } catch (e) { j = null; }
		}
	}

	/* 判据放宽为「有 outbounds 数组」：完整配置（含 dns）与纯节点列表
	   （{outbounds:[...]}，NB 就是这种）都要走这条路，否则后者会被当成
	   「一行一个链接」处理，关键词永远匹配不上。 */
	if (type(j) == 'object' && type(j.outbounds) == 'array') {
		const STRATEGY = { selector: true, urltest: true, direct: true, block: true, dns: true };
		let kept_nodes = [];
		let dropped = 0;
		for (let ob in j.outbounds) {
			if (type(ob) != 'object' || !ob.type)
				continue;
			if (STRATEGY[ob.type])          /* 丢弃策略组/内建出站，只留真节点 */
				continue;
			/* ⚠️ 关键词过滤（2026-12-18 新增）：以前这里只剥 domain_resolver，
			   完全不看节点名，于是黑名单对 sing-box 格式的订阅形同虚设。
			   只对 blacklist 生效；whitelist 语义下「命中才保留」。 */
			if (mode === 'blacklist' && name_matches(ob.tag)) {
				dropped++;
				continue;
			}
			if (mode === 'whitelist' && !name_matches(ob.tag))
				continue;
			delete ob.domain_resolver;      /* 剥掉引用不存在 resolver 的字段 */
			if (type(ob.tls) == 'object')
				delete ob.tls.domain_resolver;
			push(kept_nodes, ob);
		}

		if (length(kept_nodes) > 0) {
			const norm = sprintf('%J', { outbounds: kept_nodes });
			/* 与其它分支一致：输出 base64（shell 侧统一按 base64 落盘；内核
			   provider 读到的会经 decodeContent 解析——实际下游用的是这里的
			   明文 JSON 经 b64enc 包装，保持与既有链路同格式）。 */
			const plain = info_line != '' ? (info_line + '\n' + norm) : norm;
			print(b64enc(plain));
			exit(0);
		}

		/* 节点全被关键词过滤掉 → 与链接列表分支一致，打哨兵让调用方
		   「保留上一次的有效镜像」，而不是让内核拿到 0 节点的 provider。 */
		if (dropped > 0) {
			print('__HP_FILTER_EMPTY__');
			exit(0);
		}
	}
}

/* 解码：先试 base64（订阅一般是 base64 链接列表），失败则当明文 */
let text = null;
try {
	text = decodeBase64Str(body);
} catch (e) {
	text = null;
}
/* base64 解出来不像链接列表（没有 ://）→ 退回明文正文 */
if (!text || index(text, '://') < 0)
	text = body;

/* ── Clash/mihomo YAML：按「proxy 条目块」过滤（2026-12-19 237 现场） ───────
 * 以前这里原样输出（只重新 base64），理由是「按行删关键词会拆坏 YAML」。
 * 但面板 provider 读的就是这份镜像/种子：uci 节点已经过滤干净（39 个），
 * provider 却仍是 46 个，被拉黑的「免费-日本1..7」照样出现在 zashboard 上。
 * 现在按条目块处理：proxies 下每个 `- {...}` / `- name: ...` 整块保留或删除
 * （多行条目如 ws-opts 必须整块处理，不能只删一行）；再删掉 proxy-groups
 * 里对这些节点的引用，避免留下悬空名字导致内核解析失败。
 * 认不出的结构（找不到 proxies 段 / 行内 flow 列表）原样透传 —— 宁可不过滤，
 * 也不能把订阅改成内核解析不了的坏 YAML。 */
function yaml_indent(line) {
	let n = 0;
	while (n < length(line) && substr(line, n, 1) == ' ')
		n++;
	return n;
}

function yaml_unquote(s) {
	s = trim(s);
	const l = length(s);
	if (l >= 2) {
		const a = substr(s, 0, 1), b = substr(s, l - 1, 1);
		if ((a == '"' && b == '"') || (a == "'" && b == "'"))
			s = substr(s, 1, l - 2);
	}
	return s;
}

/* 取 `name:` 之后的值：带引号时读到配对的引号，未加引号时截到 , 或 } */
function yaml_name_value(s) {
	s = trim(s);
	const first = substr(s, 0, 1);
	if (first == '"' || first == "'") {
		let v = '';
		for (let i = 1; i < length(s); i++) {
			const c = substr(s, i, 1);
			if (first == '"' && c == '\\') {
				v += substr(s, i + 1, 1);
				i++;
				continue;
			}
			if (c == first)
				return v;
			v += c;
		}
		return v;
	}
	let e = length(s);
	for (let i = 0; i < length(s); i++) {
		const c = substr(s, i, 1);
		if (c == ',' || c == '}') {
			e = i;
			break;
		}
	}
	return trim(substr(s, 0, e));
}

/* 从一个条目的若干行里找 name：只在条目行（entry_indent）或它的直接子行
   （entry_indent + 2）上找，更深的 name: 是 headers 之类的字段，不能当节点名。 */
function yaml_entry_name(block, entry_indent) {
	for (let line in block) {
		const ind = yaml_indent(line);
		if (ind != entry_indent && ind != entry_indent + 2)
			continue;
		const t = trim(line);
		let pos = -1;
		for (let i = 0; i < length(t); i++) {
			if (substr(t, i, 5) != 'name:')
				continue;
			const prev = i > 0 ? substr(t, i - 1, 1) : '';
			if (i == 0 || prev == '{' || prev == ',' || prev == ' ' || prev == '\t') {
				pos = i;
				break;
			}
		}
		if (pos < 0)
			continue;
		const v = yaml_name_value(substr(t, pos + 5));
		if (v != '')
			return v;
	}
	return null;
}

/* 列表项 `- 名字` 的名字（去掉引号与行尾注释），不是列表项返回 null。 */
function yaml_list_item_value(line) {
	const t = trim(line);
	if (!match(t, /^-\s/))
		return null;
	let v = replace(t, /^-\s+/, '');
	const first = substr(v, 0, 1);
	if (first == '"' || first == "'")
		return yaml_unquote(v);
	const ci = index(v, ' #');
	if (ci >= 0)
		v = substr(v, 0, ci);
	return trim(v);
}

function filter_yaml_proxies(text) {
	if (mode == 'disabled')
		return { text: text, kept: -1, dropped: 0 };

	const lines = split(replace(text, /\r/g, ''), '\n');
	let start = -1;
	for (let i = 0; i < length(lines); i++) {
		if (match(lines[i], /^proxies\s*:/)) {
			start = i;
			break;
		}
	}
	if (start < 0)
		return { text: text, kept: -1, dropped: 0 };

	let out = [];
	for (let i = 0; i <= start; i++)
		push(out, lines[i]);

	/* 收集 proxies 段里的条目：以同缩进的 `- ` 开头，直到下一个顶层键。 */
	let entries = [], entry = null, entry_indent = -1, i = start + 1;
	for (; i < length(lines); i++) {
		const line = lines[i], ind = yaml_indent(line);
		if (ind == 0 && match(line, /^[A-Za-z0-9_-]+\s*:/))
			break;
		if (match(line, /^\s*-\s/) && (entry_indent < 0 || ind == entry_indent)) {
			if (entry_indent < 0)
				entry_indent = ind;
			if (entry)
				push(entries, entry);
			entry = [ line ];
			continue;
		}
		if (entry)
			push(entry, line);
		else
			push(out, line);
	}
	if (entry)
		push(entries, entry);

	let dropped_names = {}, dropped = 0, kept = 0;
	for (let e in entries) {
		const name = yaml_entry_name(e, entry_indent);
		const hit = name != null && name_matches(name);
		let keep = true;
		if (mode == 'whitelist')
			keep = hit;
		else if (mode == 'blacklist')
			keep = !hit;
		if (keep) {
			for (let l in e)
				push(out, l);
			kept++;
		} else {
			dropped++;
			if (name != null)
				dropped_names[name] = true;
		}
	}

	for (; i < length(lines); i++)
		push(out, lines[i]);

	/* 删掉 proxy-groups（以及其它位置）对已删节点的引用，避免悬空名字。 */
	if (dropped > 0) {
		let cleaned = [];
		for (let line in out) {
			const ref = yaml_list_item_value(line);
			if (ref != null && dropped_names[ref] === true)
				continue;
			push(cleaned, line);
		}
		out = cleaned;
	}

	return { text: join('\n', out), kept: kept, dropped: dropped };
}

let is_yaml = false;
for (let line in split(replace(text, /\r/g, ''), '\n')) {
	const t = trim(line);
	if (match(t, /^(proxies|proxy-groups)\s*:/)) {
		is_yaml = true;
		break;
	}
}
if (is_yaml) {
	const filtered = filter_yaml_proxies(text);
	if (filtered.dropped > 0 && filtered.kept == 0) {
		print('__HP_FILTER_EMPTY__');
		exit(0);
	}
	print(b64enc(filtered.text));
	exit(0);
}

/* 关键词已在文件开头解析（keywords 数组），JSON 与链接列表两个分支共用。 */

/* 逐行过滤：节点名有三个来源，必须全部参与匹配，否则会漏过滤——
   ① URL 的 #fragment（vless/trojan/ss/hysteria2/anytls 等）；
   ② vmess:// 的**内部 base64-JSON 的 ps 字段**：vmess 分享链接把节点名
      编码在链接体内（没有 #），机场的「❗如果只显示此节点|0.1x」等提示
      节点就是这么藏的。只解 # 会全部漏掉（237 实测 4 个漏网节点）；
   ③ 原始行本身（兜底，覆盖未编码的明文名）。 */
let kept = [];
for (let raw in split(replace(text, /\r/g, ''), '\n')) {
	raw = trim(raw);
	/* ⚠️ 空行必须**直接跳过**，不能 push 进 kept（2026-12-18 现场，238）：
	   以前这里是 `push(kept, raw); continue;`，于是订阅正文末尾那个换行
	   会在 kept 里留下一个空串 —— `length(kept)` 变成 1（永不为 0），
	   下面「过滤后全空 → 打印哨兵」的分支永远进不去，最终走
	   `print(b64enc(join('\n', [''])))` 输出**空字符串**。
	   调用方（update_provider_mirror.sh）看到空输出，又误判成「助手挂了」
	   而把未过滤的原文透传回镜像 —— 被拉黑的伪节点就是这样回到面板上的。
	   实测（238）：LX 的正文 split 出 3 行（2 个伪节点 + 1 个空行），
	   kept=1 / out_len=0，正是这个原因。 */
	if (!raw)
		continue;

	/* 收集所有候选名称片段 */
	let names = [ raw ];

	/* ① #fragment */
	const hash_i = index(raw, '#');
	if (hash_i >= 0)
		push(names, urldecode(substr(raw, hash_i + 1)));

	/* ② vmess:// 内部 base64-JSON 的 ps / remarks / name */
	if (index(raw, 'vmess://') === 0) {
		let inner = null;
		try { inner = decodeBase64Str(substr(raw, 8)); } catch (e) { inner = null; }
		if (inner) {
			let j = null;
			try { j = json(inner); } catch (e) { j = null; }
			if (j) {
				if (j.ps) push(names, j.ps);
				if (j.remarks) push(names, j.remarks);
				if (j.name) push(names, j.name);
			} else {
				/* 不是 JSON 也把解出来的明文纳入匹配 */
				push(names, inner);
			}
		}
	}

	/* 三条来源统一走 name_matches()，与 JSON / YAML 两个分支**同一口径**。
	   ⚠️ 这里原来是自己写的子串比较（2026-12-19 修）：
	   于是「大小写不敏感」只在 JSON/YAML 分支生效，URI 列表分支仍然区分
	   大小写 —— 238 现场同一个 `EXPIRE` 关键词，JSON 订阅能过滤、URI 订阅
	   漏掉，表现成「同一个词有时管用有时不管用」，极难排查。 */
	let hit = false;
	for (let nm in names) {
		if (name_matches(nm)) {
			hit = true;
			break;
		}
	}

	if (mode === 'whitelist') {
		if (hit)
			push(kept, raw);
	} else if (mode === 'blacklist') {
		if (!hit)
			push(kept, raw);
	} else {
		push(kept, raw);
	}
}

/* 重新编码为单行 base64 */
const out = join('\n', kept);

/* ⚠️ 「过滤后一条不剩」必须与「助手出错/无输出」区分开（2026-12-18 现场）：
 * 以前两者都表现为 stdout 为空，于是 update_provider_mirror.sh 的
 *   if [ -z "$b64" ]; then ... 原样透传不过滤 ... fi
 * 把「黑名单把节点全过滤掉了」误判成「助手挂了」，**把未过滤的原始正文
 * 原样写回镜像** —— 结果被拉黑的伪节点（如「订阅已过期，需要续费」）
 * 反而出现在面板上（238 现场 LX 的 2 个伪节点就是这么来的）。
 *
 * 现在：真的全被过滤掉时打印这个哨兵串，让调用方能明确区分：
 *   · stdout == 哨兵        → 过滤生效，一条不剩（调用方按「保留旧内容」处理）
 *   · stdout 为空           → 助手确实没产出（调用方按「透传不过滤」兜底）
 *   · stdout 是 base64      → 正常结果
 * 哨兵取一个绝不可能与 base64 撞车的形态（含尖括号）。
 *
 * ⚠️ 判据用 `out === ''` 而不是 `length(kept) === 0`：kept 里可能残留空串
 * （历史上空行被 push 进来过），那时 length(kept) 非 0 但 join 出来是空的，
 * 只看 length 会漏判 —— 这正是本 bug 最初藏身的地方。 */
if (out === '')
	print('__HP_FILTER_EMPTY__');
else
	print(b64enc(out));

