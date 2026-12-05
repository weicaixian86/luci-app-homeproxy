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

/* 尝试把正文解析成 JSON 对象：命中「完整配置」（同时有 outbounds 和 dns）
   就规范化并输出，随后结束（不再走 base64 链接过滤那段）。 */
{
	let j = null;
	const head = substr(trim(body), 0, 1);
	if (head == '{') {
		try { j = json(body); } catch (e) { j = null; }
	}

	if (type(j) == 'object' && type(j.outbounds) == 'array' && ('dns' in j)) {
		const STRATEGY = { selector: true, urltest: true, direct: true, block: true, dns: true };
		let kept_nodes = [];
		for (let ob in j.outbounds) {
			if (type(ob) != 'object' || !ob.type)
				continue;
			if (STRATEGY[ob.type])          /* 丢弃策略组/内建出站，只留真节点 */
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

/* Clash YAML 不是「一行一个链接」：按行删关键词会拆坏 proxies 结构。
   这里原样输出（只重新 base64），宁可不对 YAML 做关键词过滤，也不能把
   订阅改成内核解析不了的坏 YAML。 */
let is_yaml = false;
for (let line in split(replace(text, /\r/g, ''), '\n')) {
	const t = trim(line);
	if (match(t, /^(proxies|proxy-groups)\s*:/)) {
		is_yaml = true;
		break;
	}
}
if (is_yaml) {
	print(b64enc(replace(text, /\r/g, '')));
	exit(0);
}

/* 关键词：按行读，管道串也拆成多个 */
let keywords = [];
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

/* 逐行过滤：节点名有三个来源，必须全部参与匹配，否则会漏过滤——
   ① URL 的 #fragment（vless/trojan/ss/hysteria2/anytls 等）；
   ② vmess:// 的**内部 base64-JSON 的 ps 字段**：vmess 分享链接把节点名
      编码在链接体内（没有 #），机场的「❗如果只显示此节点|0.1x」等提示
      节点就是这么藏的。只解 # 会全部漏掉（237 实测 4 个漏网节点）；
   ③ 原始行本身（兜底，覆盖未编码的明文名）。 */
let kept = [];
for (let raw in split(replace(text, /\r/g, ''), '\n')) {
	raw = trim(raw);
	if (!raw) {
		push(kept, raw);
		continue;
	}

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

	let hit = false;
	for (let kw in keywords) {
		for (let nm in names) {
			if (index(nm, kw) >= 0) {
				hit = true;
				break;
			}
		}
		if (hit)
			break;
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
print(b64enc(out));
