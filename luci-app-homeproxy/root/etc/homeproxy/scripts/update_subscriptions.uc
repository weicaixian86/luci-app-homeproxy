#!/usr/bin/ucode
/*
 * SPDX-License-Identifier: GPL-2.0-only
 *
 * Copyright (C) 2023 ImmortalWrt.org
 */

'use strict';

import { md5 } from 'digest';
import { open, readfile, writefile, lstat } from 'fs';
import { connect } from 'ubus';
import { cursor } from 'uci';

import { urldecode, urlencode } from 'luci.http';
import { init_action } from 'luci.sys';

import {
	wGETResponse, wGETHeaders, decodeBase64Str, getTime, isEmpty, parseURL,
	validation, shellQuote, HP_DIR, RUN_DIR
} from 'homeproxy';

/* UCI config start */
const uci = cursor();

const uciconfig = 'homeproxy';
uci.load(uciconfig);

const ucimain = 'config',
      ucinode = 'node',
      ucisubscription = 'subscription';

const allow_insecure = uci.get(uciconfig, ucisubscription, 'allow_insecure') || '0',
      filter_mode = uci.get(uciconfig, ucisubscription, 'filter_nodes') || 'disabled',
      filter_keywords = uci.get(uciconfig, ucisubscription, 'filter_keywords') || [],
      packet_encoding = uci.get(uciconfig, ucisubscription, 'packet_encoding') || 'xudp',
      all_subscription_urls = uci.get(uciconfig, ucisubscription, 'subscription_url') || [],
	  /* 用户可编辑的 UA 列表（2026-12-06 二次定稿）：`;` 分隔，从左到右顺序
	     探测。旧的「主 UA / 备 UA」两栏已取消，合并进这一个字段。默认值见
	     下面的 DEFAULT_USER_AGENT（与 node.js 的 o.default 必须一致）。 */
	  user_agent = uci.get(uciconfig, ucisubscription, 'user_agent'),
	  /* choose_subscription_body 的「JSON 节点偏少」阈值：主 UA 若是 sing-box，
	   有的机场会直接吐 JSON，但那份可能被裁得极简（比如 1~3 个占位节点）。
	   解析出的节点数低于此值，就补一次 ?flag=singbox 对比，取多的那份。
	   设 5：正常机场最少也有 5 个节点，低于它基本可判定「JSON 不是完整版」。 */
	  SMALL_NODE_HINT = 5,
	  /* 「自动附加 sing-box 参数」开关（界面默认勾选）。缺省按**开启**处理：
	   老配置升级上来时没有这个键，如果按关闭处理，等于这次改动对老用户
	   完全不生效。只有界面明确写入关闭值才算关。 */
	  auto_flag_option = uci.get(uciconfig, ucisubscription, 'auto_flag'),
	  via_proxy = uci.get(uciconfig, ucisubscription, 'update_via_proxy') || '0';

/* 「通过代理更新订阅」(update_via_proxy) 的语义（当前版本）：
 *   - 不勾选（默认，proxy_url = null）：**只走直连**。直连拿不到即失败并保留旧节点。
 *   - 勾选（proxy_url 非空）：**只走代理（默认出站 / 漏网之鱼）**，不再尝试直连。
 * 二者互斥，没有「直连优先 → 失败回退代理」这种混用（该旧行为已按用户要求移除）。
 *
 * 代理这一跳走本地 mixed 入口：`infra.mixed_port`（现场 5330），sing-box 的
 * `mixed-in` inbound 是**无条件创建**的（generate_client.uc:1112），无认证。
 * 走它的额外好处是把域名解析交给 sing-box（只发 CONNECT host:443），不再受
 * dnsmasq → 内核 5333 这条链路的当前状态影响——这正是「直连会撞 DNS 污染、
 * 但代理更新能拿到正确节点」的关键。 */
const proxy_url = (via_proxy === '1')
	? sprintf('http://127.0.0.1:%s', uci.get(uciconfig, 'infra', 'mixed_port') || '5330')
	: null;

const provider_update_id = trim(readfile(RUN_DIR + '/provider-update-id') || '');

/* 触发来源：命令行 `--source` 优先（调用方最清楚自己是谁），其次才沿用标记
 * 文件那套判定（schedule-run / provider-update-id）。ucode 把多余的命令行
 * 参数放进全局 ARGV（见 ucode 文档 "Script arguments"），没有参数时是空数组。
 *
 * 守卫只能用 type()，不能用 exists()：exists 是**编译期**特殊形式，只认当前
 * 作用域里声明过的标识符，对运行期注入的 ARGV 一律返回 false。0.3.9 现场
 * （2026-11-01，237）同一时刻实测：`exists(ARGV)` = false，而 `type(ARGV)` =
 * 'array'、`length(ARGV)` = 2 —— 于是整个分支被跳过、cli_source 恒为空，
 * 面板按钮与 cron 触发的更新在日志里全写成「手动（终端/SSH）」，这个功能
 * 等于从未生效过。type() 对未定义的名字返回 null 而不抛错，既能探测，
 * 某个 ucode 版本真没有这个全局时也不会把订阅更新整个带崩。 */
let cli_source = '';
if (type(ARGV) === 'array') {
	const argv = ARGV || [];
	for (let i = 0; i < length(argv) - 1; i++) {
		if (argv[i] === '--source') {
			cli_source = trim(argv[i + 1] || '');
			break;
		}
	}
}

/* provider-update-id 的两种形态（顺序敏感：调用点在下面，ucode 不做函数提升）。

   面板「更新」按钮走内核 Clash API，004 补丁把 **provider 的 url** 的 md5 写进
   provider-update-id。可 provider 的 url 在「本机镜像已就位」时并不是用户填的
   订阅地址，而是方案 D 的回环镜像
   `http://127.0.0.1:8595/<grouphash>.sub`（见 generate_client.uc 的
   provider_mirror_url）——它的 md5 与 grouphash 根本不等。

   237 现场（0.4.59，2026-12-06 15:03）：面板点 LY 更新，日志
   `Provider 92f3b6ec12b5d814847e53901f80c4c8 does not match any subscription.`，
   而 92f3b6ec… = md5('http://127.0.0.1:8595/d2a7847e….sub')，
   LY 的真实 grouphash 是 d2a7847e… —— 单机场更新因此全部失败（rc=1），
   六个机场点了都一样。所以两种形态都必须认：
     · md5(原始订阅 URL)   —— 内核直连原始 URL、或镜像缺失时的形态；
     · md5(镜像 URL)       —— 镜像就位后的常态（也是 0.4.59 出厂的常态）。 */
const PROVIDER_MIRROR_PORT = 8595;

/* 一个订阅 URL 可能对应的全部 provider 标识。 */
function provider_identity_hashes(clean_url) {
	const hash = md5(clean_url);

	return [hash, md5(sprintf('http://127.0.0.1:%d/%s.sub', PROVIDER_MIRROR_PORT, hash))];
}

/* 该订阅 URL 的任一形态是否等于 identity。 */
function subscription_matches_identity(url, identity) {
	const clean = replace(url, /#.*$/, '');

	if (isEmpty(clean))
		return false;

	const list = provider_identity_hashes(clean);

	for (let i = 0; i < length(list); i++)
		if (list[i] === identity)
			return true;

	return false;
}

let subscription_urls = all_subscription_urls;
/* 「只更新某一个机场」只应在**面板单机场「更新」按钮**这条链路上生效：
   它把 provider 标识写进 provider-update-id，然后由 update_provider.sh 以
   --source "面板单个机场「更新」按钮" 调用本脚本。其它任何触发——定时任务、
   手动「更新全部」、服务启动自愈——都必须更新全部订阅。
   历史 bug：这个文件写进去后**再没人删**，于是只要点过一次单机场更新，
   之后每次 cron 都只更新那一个机场，其余机场永远不更新。238 现场（2026-11-17
   03:00 定时任务）日志「共 1 个订阅」、只更新了 LX，正是残留的
   /var/run/homeproxy/provider-update-id 里存着 LX 的 grouphash 所致。
   修法：按来源判定；非单机场触发时把陈旧标记清掉。 */
const provider_update_trigger = (provider_update_id !== '' &&
	match(cli_source, /面板单个机场/));
if (provider_update_trigger)
	subscription_urls = filter(all_subscription_urls, (url) =>
		subscription_matches_identity(url, provider_update_id));
else if (provider_update_id !== '')
	system('rm -f ' + RUN_DIR + '/provider-update-id');

const routing_mode = uci.get(uciconfig, ucimain, 'routing_mode') || 'bypass_mainland_china';
let main_node, main_udp_node;
if (routing_mode !== 'custom') {
	main_node = uci.get(uciconfig, ucimain, 'main_node') || 'nil';
	main_udp_node = uci.get(uciconfig, ucimain, 'main_udp_node') || 'nil';
}
/* UCI config end */

/* String helper start */
/* 编译一条关键词：优先按**大小写不敏感**正则解释（与 filter_sub.uc 的
   compile_keyword() 同一口径，两处必须保持一致，否则「导入时过滤掉的节点」
   与「provider 镜像里过滤掉的节点」会对不上）。
   regexp() 的 flags 参数并非所有 ucode 版本都支持，故逐级降级。 */
function compile_keyword(kw) {
	try { return regexp(kw, 'i'); } catch (e) {}
	try { return regexp(kw); } catch (e) {}
	return null;
}

/* 关键词转义成字面量正则源码（坏正则时的子串兜底用，见 filter_sub.uc 同名
   函数的说明：不能用 lc()，那是项目 lint 禁用的全局）。 */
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

/* 不区分大小写的子串匹配。 */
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

function filter_check(name) {
	if (isEmpty(name) || filter_mode === 'disabled' || isEmpty(filter_keywords))
		return false;

	/* 订阅里的节点名在 URL #fragment 中是百分号编码的（如「如果」=
	   %E5%A6%82%E6%9E%9C），直接拿中文关键词 regexp 匹配永远对不上——
	   机场的「❗如果只显示此节点|0.1x」等提示节点因此漏过过滤器。
	   先 urldecode 再匹配，中文关键词才能真正生效。 */
	let decoded = urldecode(name) ?? sprintf('%s', name);
	const raw = sprintf('%s', name);

	/* UCI 的 subscription.filter_keywords 历史上是 option（管道串），
	   而分组规则里是 list。for...in 对字符串不迭代，必须先按 | 拆开，
	   否则订阅解析阶段的过滤完全失效（238 现场：v6/垃圾节点漏进节点表）。 */
	let keywords = filter_keywords;
	if (type(keywords) === 'string')
		keywords = split(keywords, '|');

	let ret = false;
	for (let i in keywords) {
		i = trim(i);
		if (isEmpty(i))
			continue;
		const patten = compile_keyword(i);
		if (patten != null) {
			/* 坏正则/坏节点名都可能让 match() 抛异常：这里必须吞掉单条失败，
			   否则一条坏关键词会把整轮订阅更新炸掉（filter_sub.uc 早已如此，
			   本函数此前没有保护，两处口径不一致）。 */
			let hit = false;
			try { hit = (length(match(decoded, patten)) > 0) || (length(match(raw, patten)) > 0); }
			catch (e) { hit = false; }
			if (hit) {
				ret = true;
				break;
			}
		} else {
			/* 坏正则：退回子串（不敏感），保证这条关键词仍然起作用 */
			if (substr_matches(decoded, i) || substr_matches(raw, i)) {
				ret = true;
				break;
			}
		}
	}
	if (filter_mode === 'whitelist')
		ret = !ret;

	return ret;
}
/* String helper end */

/* Common var start */
const node_cache = {},
      node_result = [];

const ubus = connect();
const sing_features = ubus.call('luci.homeproxy', 'singbox_get_features', {}) || {};
/* Common var end */

/* Log */
system(`mkdir -p ${RUN_DIR}`);
function log(...args) {
	const logfile = open(`${RUN_DIR}/homeproxy.log`, 'a');
	logfile.write(`${getTime()} [SUBSCRIBE] ${join(' ', args)}\n`);
	logfile.close();
}

function has_value(value) {
	return value !== null && value !== '' && value !== 'nil';
}

function to_string(value) {
	return has_value(value) ? sprintf('%s', value) : null;
}

function bool_to_uci(value) {
	if (value === true)
		return '1';
	if (value === false)
		return '0';
	return null;
}

function normalize_list(value) {
	if (!has_value(value))
		return null;
	if (type(value) === 'array')
		return value;
	return [to_string(value)];
}

function normalize_alpn(value) {
	if (!has_value(value))
		return null;
	if (type(value) === 'array')
		return value;
	if (type(value) === 'string') {
		let items = map(split(value, ','), (v) => trim(v));
		items = filter(items, (v) => length(v));
		return length(items) ? items : null;
	}
	return [to_string(value)];
}

function normalize_host_list(value) {
	if (!has_value(value))
		return null;
	if (type(value) === 'array')
		return value;
	return split(to_string(value), ',');
}

function normalize_first(value) {
	if (!has_value(value))
		return null;
	if (type(value) === 'array')
		return length(value) ? value[0] : null;
	return to_string(value);
}

function normalize_hysteria_hopping_port(mport) {
	if (!has_value(mport))
		return null;

	let ports = [];
	for (let p in split(to_string(mport), ',')) {
		p = trim(p);
		if (!p)
			continue;
		if (match(p, /^\d+$/))
			p = p + ':' + p;
		else
			p = replace(p, '-', ':');
		push(ports, p);
	}

	return length(ports) ? ports : null;
}

/* 本次订阅里因 pinSHA256 而被迫跳过证书校验的节点数（每个订阅开始前清零）。 */
let pinned_node_count = 0;

/* 本轮因为「内核不支持（或读不到）QUIC」被跳过的节点。
 * 0.2.12 现场：内核文件根本不在 /usr/bin，features 读不到任何 tag，
 * 于是一个机场的 18 个 hysteria2 节点全被丢掉；而日志逐节点写两行
 * （「Skipping unsupported …」+「Please rebuild sing-box with QUIC support!」），
 * 36 行噪音里那句真正有用的「内核不可用」反而被埋掉，用户还以为要重编内核。
 * 这里只记录，由每个订阅的汇总行一次说清。 */
let skipped_quic = [];

function note_skipped_quic(type_name, node_name) {
	push(skipped_quic, sprintf('%s（%s）', node_name ?? '?', type_name ?? '?'));
	return null;
}

/* 节点链接里的 `pinSHA256` 是**证书指纹**（SHA256 of DER），机场用它正是因为
   自己发的是旧式 Common Name 证书（没有 SAN）—— 而 Go 1.15 起直接拒绝这种证书：
   `x509: certificate relies on legacy Common Name field, use SANs instead`。
   sing-box 只有 `certificate_public_key_sha256`（**公钥**指纹），与证书指纹不是
   同一个值，无法等价映射（实测：URI 给 5343bfcb…，服务端公钥指纹是
   L/RgXj8s…/o=，两者不同）。

   后果：不跳过校验，这类节点在 homeproxy 上永远连不上。0.2.9 现场
   `[YU] 香港专线01|BGP|流媒体`、`香港专线02` 全部超时/报错，同一节点在 mihomo
   上 0.2–0.3 秒正常 —— 因为 mihomo 会**验证指纹**，而 sing-box 无此能力。

   所以见到 pinSHA256 就按 insecure 处理，并计数写进日志：这是安全上的降级，
   必须留在日志里，不能悄悄发生。 */
function tls_insecure_param(params) {
	if (params?.insecure === '1' || params?.allowInsecure === '1')
		return '1';

	if (!isEmpty(params?.pinSHA256)) {
		pinned_node_count++;
		return '1';
	}

	return '0';
}

function normalize_mihomo_ports(ports) {
	if (!has_value(ports))
		return null;

	if (type(ports) === 'array')
		return map(ports, (p) => {
			const v = to_string(p);
			if (match(v, /^\d+$/))
				return v + ':' + v;
			return replace(v, '-', ':');
		});

	return normalize_hysteria_hopping_port(to_string(ports));
}

function parse_mihomo_speed(value) {
	if (!has_value(value))
		return null;

	const str = to_string(value);
	const match_val = match(str, /[0-9]+(\.[0-9]+)?/);
	if (!match_val)
		return null;

	const num_str = type(match_val) === 'array' ? match_val[0] : match_val;
	if (!num_str)
		return null;

	const num = int(num_str);
	if (num === null || num != num)
		return null;

	return to_string(num);
}

function get_header_host(headers) {
	if (type(headers) !== 'object')
		return null;

	return headers.Host || headers.host || headers['HOST'];
}

/* sing-box 的 VLESS/VMess 只认三档 UDP 编码：缺省（等同 xudp）、
   'packetaddr'、'none'（空串）。机场写法五花八门，这里归一到表单那三档。
   返回 null = 节点没声明 → 由调用方用全局默认值兜底；返回 '' = 显式关闭。

   ⚠️ 判「没声明」只用 `=== null`，**绝不许写 `undefined`**。
   0.2.03 就是在这里写了 `value === undefined`，真机上的报错是
   `access to undeclared variable undefined` —— ucode 没有 `undefined`
   这个关键字，它只是一个普通标识符；在 **.uc 模块**（有 import、按闭包
   编译）里读它直接抛异常，被 parse_uri 每节点的 try/catch 吞成一行
   `Skipping unparsable node entry`，后果是 **vless + vmess 整批消失**
   （hysteria2 / trojan / anytls 不经过本函数，毫发无损），而日志里就看
   不出原因。2026-10-26 真机实测：PKM 订阅 `Successfully fetched 14 nodes
   of total 31`（31 - 11 个 vless - 6 个公告 vmess = 14），vless 计数为 0。

   ⚠️ 另注：`ucode -e` 探针**不能**用来验证这条——`-e` 在全局作用域跑，
   读 `undefined` 不抛（实测 `o.missing === undefined` 返回 true），会给出
   假阴性。要验就在 .uc 里验，或直接看设备日志。

   大小写差异用显式白名单枚举兜（`in` 对数组是值匹配，-e 与模块内一致）。 */
function normalize_packet_encoding(value) {
	if (value === null)
		return null;

	const raw = trim(sprintf('%s', value));

	if (raw === '')
		return null;

	if (raw in [ 'xudp', 'XUDP', 'xUdp', 'Xudp' ])
		return 'xudp';

	if (raw in [ 'packetaddr', 'PacketAddr', 'packet-addr', 'packet_addr' ])
		return 'packetaddr';

	if (raw in [ 'none', 'None', 'NONE', 'disabled', 'Disabled', 'false', 'False', '0', 'off', 'Off' ])
		/* 显式写了「不要编码」：空串表示，generate_client 原样写进
		   packet_encoding —— 空串在 sing-box 里就是 none 档。 */
		return '';

	/* 认不出的值别写进配置（脏值会让 sing-box check 失败），退回全局默认。 */
	return null;
}

function apply_transport_opts(config, proxy) {
	const network = proxy.network;
	if (!has_value(network) || network === 'tcp')
		return;

	let ws_opts = proxy['ws-opts'] || {};
	let grpc_opts = proxy['grpc-opts'] || {};
	let http_opts = proxy['http-opts'] || proxy['h2-opts'] || {};
	let httpupgrade_opts = proxy['http-upgrade-opts'] || {};

	switch (network) {
	case 'ws':
		config.transport = 'ws';
		config.ws_path = ws_opts.path ? to_string(ws_opts.path) : null;
		config.ws_host = get_header_host(ws_opts.headers);
		config.websocket_early_data = ws_opts['early-data'] ? to_string(ws_opts['early-data']) : null;
		config.websocket_early_data_header = ws_opts['early-data-header-name'] ?
			to_string(ws_opts['early-data-header-name']) : null;
		break;
	case 'grpc':
		config.transport = 'grpc';
		config.grpc_servicename = to_string(grpc_opts['grpc-service-name'] || grpc_opts['service-name']);
		break;
	case 'http':
	case 'h2':
		config.transport = 'http';
		config.http_path = normalize_first(http_opts.path);
		config.http_host = normalize_host_list(get_header_host(http_opts.headers) || http_opts.host);
		break;
	case 'httpupgrade':
		config.transport = 'httpupgrade';
		config.httpupgrade_host = get_header_host(httpupgrade_opts.headers) || httpupgrade_opts.host;
		config.http_path = normalize_first(httpupgrade_opts.path);
		break;
	}
}

function parse_mihomo_proxy(proxy) {
	if (type(proxy) !== 'object')
		return null;

	let config;
	const tls_sni = proxy.servername || proxy.sni;
	const tls_fingerprint = proxy['client-fingerprint'] || proxy.fingerprint;
	/* ⚠️ 不要在这里补 `proxy.fingerprint` 当证书引脚：mihomo 的裸 `fingerprint`
	   在下一行已被当作 **uTLS 指纹**（chrome/firefox/safari）使用，两者同名不同义，
	   拿它判「证书验不过」会把正常节点也标成 insecure。URI 里的 `pinSHA256`
	   才确定是证书指纹（见 tls_insecure_param()）。 */
	const tls_insecure = (proxy['skip-cert-verify'] === true || proxy.insecure === '1' || proxy.allowInsecure === true || proxy.allowInsecure === '1') ? '1'
		: (proxy['skip-cert-verify'] === false || proxy.insecure === '0' || proxy.allowInsecure === false || proxy.allowInsecure === '0') ? '0'
		: null;

	switch (proxy.type) {
	case 'anytls': {
		/* fingerprint 是字符串，`||` 对 null / '' / 缺失 都安全。
		   ⚠️ 别写 `!== undefined`：ucode 里 `undefined` 不是关键字，
		   在 .uc 模块里读它就是 `access to undeclared variable undefined`
		   （0.2.03 在本分支与归一函数里各写了一处，前者让 mihomo 格式
		   订阅的 anytls 也抛，后者让 vless/vmess 整批消失）。 */
		let anytls_fp = proxy['client-fingerprint'] || proxy.fingerprint;
		anytls_fp = to_string(anytls_fp);
		if (anytls_fp === 'none' || anytls_fp === 'disable' || anytls_fp === 'disabled')
			anytls_fp = null;
		else if (!has_value(anytls_fp))
			anytls_fp = 'chrome';
		config = {
			label: proxy.name,
			type: 'anytls',
			address: proxy.server,
			port: to_string(proxy.port),
			password: proxy.password,
			tls: '1',
			tls_sni: tls_sni || proxy.peer,
			tls_alpn: normalize_alpn(proxy.alpn),
			tls_insecure,
			tls_utls: sing_features.with_utls ? anytls_fp : null,
			anytls_idle_session_check_interval: to_string(proxy['idle-session-check-interval']),
			anytls_idle_session_timeout: to_string(proxy['idle-session-timeout']),
			anytls_min_idle_session: to_string(proxy['min-idle-session']),
			tcp_fast_open: (proxy.tfo === true) ? '1' : null
		};
		break;
	}
	case 'vmess':
		config = {
			label: proxy.name,
			type: 'vmess',
			address: proxy.server,
			port: to_string(proxy.port),
			uuid: proxy.uuid,
			vmess_alterid: has_value(proxy.alterId) ? to_string(proxy.alterId) : null,
			vmess_encrypt: proxy.cipher,
			/* 兼容 mihomo 的两种写法，并归一成表单那三档；null = 没声明 */
			packet_encoding: normalize_packet_encoding(proxy['packet-encoding'] || proxy.packetEncoding),
			tls: (proxy.tls === true) ? '1' : '0',
			tls_sni,
			tls_alpn: normalize_alpn(proxy.alpn),
			tls_insecure,
			tls_utls: sing_features.with_utls ? tls_fingerprint : null,
			tcp_fast_open: (proxy.tfo === true) ? '1' : null
		};
		apply_transport_opts(config, proxy);
		break;
	case 'hysteria2':
		if (!sing_features.with_quic)
			return note_skipped_quic(proxy.type, proxy.name || proxy.server);
		config = {
			label: proxy.name,
			type: 'hysteria2',
			address: proxy.server,
			port: to_string(proxy.port),
			password: proxy.password,
			hysteria_hopping_port: normalize_mihomo_ports(proxy.ports),
			hysteria_down_mbps: parse_mihomo_speed(proxy.down),
			hysteria_up_mbps: parse_mihomo_speed(proxy.up),
			hysteria_obfs_type: proxy.obfs,
			hysteria_obfs_password: proxy['obfs-password'],
			tls: '1',
			tls_sni,
			tls_alpn: normalize_alpn(proxy.alpn),
			tls_insecure,
			tcp_fast_open: (proxy.tfo === true) ? '1' : null
		};
		break;
	case 'hysteria':
		if (!sing_features.with_quic)
			return note_skipped_quic(proxy.type, proxy.name || proxy.server);
		config = {
			label: proxy.name,
			type: 'hysteria',
			address: proxy.server,
			port: to_string(proxy.port),
			hysteria_hopping_port: normalize_mihomo_ports(proxy.ports),
			hysteria_protocol: proxy.protocol,
			hysteria_auth_type: proxy['auth-str'] ? 'string' : (proxy.auth ? 'base64' : null),
			hysteria_auth_payload: proxy['auth-str'] || proxy.auth,
			hysteria_obfs_password: proxy.obfs,
			hysteria_down_mbps: parse_mihomo_speed(proxy.down),
			hysteria_up_mbps: parse_mihomo_speed(proxy.up),
			tls: '1',
			tls_sni,
			tls_alpn: normalize_alpn(proxy.alpn),
			tls_insecure,
			tcp_fast_open: (proxy.tfo === true) ? '1' : null
		};
		break;
	case 'vless':
		config = {
			label: proxy.name,
			type: 'vless',
			address: proxy.server,
			port: to_string(proxy.port),
			uuid: proxy.uuid,
			vless_flow: proxy.flow,
			/* 兼容 mihomo 的两种写法，并归一成表单那三档；null = 没声明 */
			packet_encoding: normalize_packet_encoding(proxy['packet-encoding'] || proxy.packetEncoding),
			tls: (proxy.tls === true || proxy['reality-opts']) ? '1' : '0',
			tls_sni,
			tls_alpn: normalize_alpn(proxy.alpn),
			tls_insecure,
			tls_utls: sing_features.with_utls ? tls_fingerprint : null,
			tls_reality: proxy['reality-opts'] ? '1' : '0',
			tls_reality_public_key: proxy['reality-opts'] ? proxy['reality-opts']['public-key'] : null,
			tls_reality_short_id: proxy['reality-opts'] ? proxy['reality-opts']['short-id'] : null,
			tcp_fast_open: (proxy.tfo === true) ? '1' : null
		};
		apply_transport_opts(config, proxy);
		break;
	case 'trojan':
		config = {
			label: proxy.name,
			type: 'trojan',
			address: proxy.server,
			port: to_string(proxy.port),
			password: proxy.password,
			tls: (proxy.tls === false) ? '0' : '1',
			tls_sni,
			tls_alpn: normalize_alpn(proxy.alpn),
			tls_insecure,
			tls_utls: sing_features.with_utls ? tls_fingerprint : null,
			tcp_fast_open: (proxy.tfo === true) ? '1' : null
		};
		apply_transport_opts(config, proxy);
		break;
	case 'ss': {
		let ss_plugin = proxy.plugin;
		if (ss_plugin === 'simple-obfs')
			ss_plugin = 'obfs-local';
		config = {
			label: proxy.name,
			type: 'shadowsocks',
			address: proxy.server,
			port: to_string(proxy.port),
			shadowsocks_encrypt_method: proxy.cipher,
			password: proxy.password,
			shadowsocks_plugin: ss_plugin,
			shadowsocks_plugin_opts: proxy['plugin-opts'],
			udp_over_tcp: bool_to_uci(proxy['udp-over-tcp']),
			udp_over_tcp_version: to_string(proxy['udp-over-tcp-version']),
			tcp_fast_open: (proxy.tfo === true) ? '1' : null
		};
		break;
	}
	case 'ssr':
		log(sprintf('跳过不支持的 ssr 节点：%s。', proxy.name || proxy.server));
		return null;
	case 'shadowtls':
		config = {
			label: proxy.name,
			type: 'shadowtls',
			address: proxy.server,
			port: to_string(proxy.port),
			password: proxy.password,
			shadowtls_version: to_string(proxy.version || proxy['shadow-tls-version'] || 1),
			tls: '1',
			tls_sni,
			tls_alpn: normalize_alpn(proxy.alpn),
			tls_insecure,
			tls_utls: sing_features.with_utls ? tls_fingerprint : null,
			tcp_fast_open: (proxy.tfo === true) ? '1' : null
		};
		break;
	case 'socks5':
	case 'socks':
	case 'socks4':
	case 'socks4a':
		config = {
			label: proxy.name,
			type: 'socks',
			address: proxy.server,
			port: to_string(proxy.port),
			username: proxy.username,
			password: proxy.password,
			socks_version: (proxy.type === 'socks4a') ? '4a' : ((proxy.type === 'socks4') ? '4' : '5'),
			tls: (proxy.tls === true) ? '1' : '0',
			tls_sni,
			tls_insecure,
			tls_utls: sing_features.with_utls ? tls_fingerprint : null,
			tcp_fast_open: (proxy.tfo === true) ? '1' : null
		};
		break;
	case 'http':
		config = {
			label: proxy.name,
			type: 'http',
			address: proxy.server,
			port: to_string(proxy.port),
			username: proxy.username,
			password: proxy.password,
			tls: (proxy.tls === true) ? '1' : '0',
			tls_sni,
			tls_insecure,
			tls_utls: sing_features.with_utls ? tls_fingerprint : null,
			tcp_fast_open: (proxy.tfo === true) ? '1' : null
		};
		break;
	case 'tuic': {
		if (!sing_features.with_quic)
			return note_skipped_quic(proxy.type, proxy.name || proxy.server);
		let tuic_heartbeat = proxy['heartbeat-interval'];
		if (has_value(tuic_heartbeat)) {
			tuic_heartbeat = int(tuic_heartbeat);
			if (tuic_heartbeat >= 1000)
				tuic_heartbeat = int(tuic_heartbeat / 1000);
		}
		config = {
			label: proxy.name,
			type: 'tuic',
			address: proxy.server,
			port: to_string(proxy.port),
			uuid: proxy.uuid,
			password: proxy.password || proxy.token,
			tuic_congestion_control: proxy['congestion-controller'],
			tuic_udp_relay_mode: proxy['udp-relay-mode'],
			tuic_udp_over_stream: bool_to_uci(proxy['udp-over-stream']),
			tuic_enable_zero_rtt: bool_to_uci(proxy['zero-rtt-handshake']),
			tuic_heartbeat: has_value(tuic_heartbeat) ? to_string(tuic_heartbeat) : null,
			tls: '1',
			tls_sni: proxy['disable-sni'] ? null : tls_sni,
			tls_alpn: normalize_alpn(proxy.alpn),
			tls_insecure,
			tcp_fast_open: (proxy.tfo === true) ? '1' : null
		};
		break;
	}
	case 'ssh':
		config = {
			label: proxy.name,
			type: 'ssh',
			address: proxy.server,
			port: to_string(proxy.port),
			username: proxy.username,
			password: proxy.password,
			ssh_client_version: proxy['client-version'],
			ssh_host_key: normalize_list(proxy['host-key']),
			ssh_host_key_algo: normalize_list(proxy['host-key-algorithms']),
			ssh_priv_key: normalize_list(proxy['private-key']),
			ssh_priv_key_pp: proxy['private-key-passphrase'],
			tcp_fast_open: (proxy.tfo === true) ? '1' : null
		};
		break;
	case 'wireguard': {
		let wg_addresses = [];
		if (has_value(proxy.ip))
			push(wg_addresses, to_string(proxy.ip));
		if (has_value(proxy.ipv6))
			push(wg_addresses, to_string(proxy.ipv6));
		config = {
			label: proxy.name,
			type: 'wireguard',
			address: proxy.server,
			port: to_string(proxy.port),
			wireguard_local_address: length(wg_addresses) ? wg_addresses : null,
			wireguard_private_key: proxy['private-key'],
			wireguard_peer_public_key: proxy['public-key'],
			wireguard_pre_shared_key: proxy['pre-shared-key'],
			wireguard_reserved: normalize_list(proxy.reserved),
			wireguard_mtu: to_string(proxy.mtu),
			wireguard_persistent_keepalive_interval: to_string(proxy['persistent-keepalive'] || proxy['persistent-keepalive-interval'] || proxy.keepalive)
		};
		break;
	}
	default:
		return null;
	}

	return config;
}

function parse_subscription_userinfo(headers) {
	let header_value = null;
	for (let line in split(headers || '', '\n')) {
		const matched = match(line, /^\s*subscription-userinfo:\s*(.*)$/i);
		if (matched)
			header_value = trim(matched[1]);
	}

	if (isEmpty(header_value))
		return null;

	let info = {};
	for (let item in split(header_value, ';')) {
		const matched = match(trim(item), /^([a-z]+)\s*=\s*([0-9]+)$/i);
		if (!matched)
			continue;

		const value = int(matched[2]);
		if (value < 0)
			continue;

		if (match(matched[1], /^upload$/i))
			info.upload = value;
		else if (match(matched[1], /^download$/i))
			info.download = value;
		else if (match(matched[1], /^total$/i))
			info.total = value;
		else if (match(matched[1], /^expire$/i))
			info.expire = value;
	}

	return length(info) ? info : null;
}

function subscription_info_option(url) {
	url = replace(url || '', /#.*$/, '');
	return 'subinfo_' + substr(md5(url), 0, 16);
}

/* 显示名缓存：subscription_display_name 原来是「拿一条 URL 就全列表线性
   扫一遍」，主循环、per_sub_result 汇总、孤儿统计里反复调用，机场一多
   就是 O(n²)。URL 列表在单次运行里不变，算一次缓存即可。 */
let _sub_display_cache = null;
function subscription_display_name(url) {
	if (_sub_display_cache === null) {
		_sub_display_cache = {};
		const names = normalize_list(uci.get(uciconfig, ucisubscription, 'subscription_name')) || [];
		let index = 0;
		for (let configured_url in all_subscription_urls) {
			const clean = replace(configured_url, /#.*$/, '');
			const name = trim(names[index] || '');
			_sub_display_cache[clean] = name || substr(md5(clean), 0, 8);
			index++;
		}
	}
	const clean = replace(url, /#.*$/, '');
	return _sub_display_cache[clean] ?? substr(md5(clean), 0, 8);
}

function previous_subscription_info(info_option) {
	const value = uci.get(uciconfig, ucisubscription, info_option);
	if (isEmpty(value))
		return null;

	try {
		const info = json(value);
		if (type(info) === 'object' && (('upload' in info) || ('download' in info) ||
		    ('total' in info) || ('expire' in info)))
			return info;
	} catch (e) {}

	return null;
}

function merge_subscription_info(current, previous) {
	if (!current)
		return previous || null;
	if (!previous)
		return current;

	for (let field in ['upload', 'download', 'total', 'expire'])
		if (!(field in current) && (field in previous))
			current[field] = previous[field];

	return current;
}

function cleanup_subscription_info() {
	let active_options = {};
	for (let url in all_subscription_urls)
		active_options[subscription_info_option(url)] = true;

	const subscription = uci.get_all(uciconfig, ucisubscription) || {};
	/* ucode 的 for-in 直接遍历键名；套 keys() 会抛
	   `Type error: left-hand side is not a function`，让整个清理静默失效
	   （2026-12-06 发现：这里和 UA 清理两处都有这个写法）。 */
	for (let option in subscription)
		if (match(option, /^subinfo_/) && !active_options[option])
			uci.delete(uciconfig, ucisubscription, option);
}

function apply_sing_box_tls(config, outbound) {
	const tls = outbound.tls;
	if (type(tls) !== 'object')
		return;

	config.tls = (tls.enabled === false) ? '0' : '1';
	config.tls_sni = tls.server_name;
	config.tls_insecure = bool_to_uci(tls.insecure);
	config.tls_alpn = normalize_alpn(tls.alpn);
	config.tls_utls = sing_features.with_utls ? tls.utls?.fingerprint : null;
	config.tls_reality = tls.reality ? '1' : '0';
	config.tls_reality_public_key = tls.reality?.public_key;
	config.tls_reality_short_id = tls.reality?.short_id;
}

function apply_sing_box_transport(config, outbound) {
	const transport = outbound.transport;
	if (type(transport) !== 'object')
		return;

	config.transport = transport.type;
	switch (transport.type) {
	case 'ws':
		config.ws_path = transport.path;
		config.ws_host = get_header_host(transport.headers);
		config.websocket_early_data = to_string(transport.max_early_data);
		config.websocket_early_data_header = transport.early_data_header_name;
		break;
	case 'grpc':
		config.grpc_servicename = transport.service_name;
		break;
	case 'http':
		config.http_path = normalize_first(transport.path);
		config.http_host = normalize_host_list(get_header_host(transport.headers) || transport.host);
		config.http_method = transport.method;
		break;
	case 'httpupgrade':
		config.httpupgrade_host = get_header_host(transport.headers) || transport.host;
		config.http_path = normalize_first(transport.path);
		break;
	}
}

function parse_sing_box_outbound(outbound) {
	if (type(outbound) !== 'object')
		return null;

	let config;
	const port = to_string(outbound.server_port || outbound.port);

	switch (outbound.type) {
	case 'anytls':
		config = {
			label: outbound.tag,
			type: 'anytls',
			address: outbound.server,
			port,
			password: outbound.password,
			tls: '1'
		};
		break;
	case 'vmess':
		config = {
			label: outbound.tag,
			type: 'vmess',
			address: outbound.server,
			port,
			uuid: outbound.uuid,
			vmess_alterid: to_string(outbound.alter_id),
			vmess_encrypt: outbound.security,
			packet_encoding: outbound.packet_encoding
		};
		break;
	case 'vless':
		config = {
			label: outbound.tag,
			type: 'vless',
			address: outbound.server,
			port,
			uuid: outbound.uuid,
			vless_flow: outbound.flow,
			packet_encoding: outbound.packet_encoding
		};
		break;
	case 'trojan':
		config = {
			label: outbound.tag,
			type: 'trojan',
			address: outbound.server,
			port,
			password: outbound.password,
			tls: '1'
		};
		break;
	case 'shadowsocks':
		config = {
			label: outbound.tag,
			type: 'shadowsocks',
			address: outbound.server,
			port,
			shadowsocks_encrypt_method: outbound.method,
			password: outbound.password,
			shadowsocks_plugin: outbound.plugin,
			shadowsocks_plugin_opts: outbound.plugin_opts
		};
		break;
	case 'shadowtls':
		config = {
			label: outbound.tag,
			type: 'shadowtls',
			address: outbound.server,
			port,
			password: outbound.password,
			shadowtls_version: to_string(outbound.version || 1),
			tls: '1'
		};
		break;
	case 'hysteria':
		config = {
			label: outbound.tag,
			type: 'hysteria',
			address: outbound.server,
			port,
			hysteria_hopping_port: outbound.server_ports,
			hysteria_auth_type: outbound.auth_str ? 'string' : (outbound.auth ? 'base64' : null),
			hysteria_auth_payload: outbound.auth_str || outbound.auth,
			hysteria_obfs_password: outbound.obfs,
			hysteria_down_mbps: to_string(outbound.down_mbps),
			hysteria_up_mbps: to_string(outbound.up_mbps),
			tls: '1'
		};
		break;
	case 'hysteria2':
		config = {
			label: outbound.tag,
			type: 'hysteria2',
			address: outbound.server,
			port,
			password: outbound.password,
			hysteria_hopping_port: outbound.server_ports,
			hysteria_down_mbps: to_string(outbound.down_mbps),
			hysteria_up_mbps: to_string(outbound.up_mbps),
			hysteria_obfs_type: outbound.obfs?.type,
			hysteria_obfs_password: outbound.obfs?.password,
			tls: '1'
		};
		break;
	case 'tuic':
		config = {
			label: outbound.tag,
			type: 'tuic',
			address: outbound.server,
			port,
			uuid: outbound.uuid,
			password: outbound.password,
			tuic_congestion_control: outbound.congestion_control,
			tuic_udp_relay_mode: outbound.udp_relay_mode,
			tuic_udp_over_stream: bool_to_uci(outbound.udp_over_stream),
			tuic_enable_zero_rtt: bool_to_uci(outbound.zero_rtt_handshake),
			tuic_heartbeat: to_string(outbound.heartbeat),
			tls: '1'
		};
		break;
	case 'socks':
		config = {
			label: outbound.tag,
			type: 'socks',
			address: outbound.server,
			port,
			username: outbound.username,
			password: outbound.password,
			socks_version: outbound.version || '5'
		};
		break;
	case 'http':
		config = {
			label: outbound.tag,
			type: 'http',
			address: outbound.server,
			port,
			username: outbound.username,
			password: outbound.password
		};
		break;
	case 'ssh':
		config = {
			label: outbound.tag,
			type: 'ssh',
			address: outbound.server,
			port,
			username: outbound.user || outbound.username,
			password: outbound.password,
			ssh_client_version: outbound.client_version,
			ssh_host_key: normalize_list(outbound.host_key),
			ssh_host_key_algo: normalize_list(outbound.host_key_algorithms),
			ssh_priv_key: normalize_list(outbound.private_key),
			ssh_priv_key_pp: outbound.private_key_passphrase
		};
		break;
	case 'wireguard':
		config = {
			label: outbound.tag,
			type: 'wireguard',
			address: outbound.server,
			port,
			wireguard_local_address: normalize_list(outbound.local_address || outbound.address),
			wireguard_private_key: outbound.private_key,
			wireguard_peer_public_key: outbound.peer_public_key,
			wireguard_pre_shared_key: outbound.pre_shared_key,
			wireguard_reserved: normalize_list(outbound.reserved),
			wireguard_mtu: to_string(outbound.mtu),
			wireguard_persistent_keepalive_interval: to_string(outbound.persistent_keepalive_interval)
		};
		break;
	default:
		return null;
	}

	if (!isEmpty(config)) {
		apply_sing_box_tls(config, outbound);
		apply_sing_box_transport(config, outbound);
		config.tcp_fast_open = bool_to_uci(outbound.tcp_fast_open);
		config.tcp_multi_path = bool_to_uci(outbound.tcp_multi_path);
		config.udp_fragment = bool_to_uci(outbound.udp_fragment);
	}

	return config;
}

/* 按协议列出「缺了内核就必然起不来」的字段名，返回缺失项数组（空数组=齐全）。
   只覆盖生成器直接透传、且 sing-box 会硬性校验的字段；不追求完备，
   目标是拦住 238 那次「reality 缺 public_key 导致整机断网」这一类。 */
function node_config_missing_fields(config) {
	let need = [];
	switch (config.type) {
	case 'vless':
	case 'vmess':
	case 'tuic':
		need = [ 'uuid' ];
		break;
	case 'trojan':
	case 'hysteria2':
	case 'anytls':
		need = [ 'password' ];
		break;
	case 'shadowsocks':
		need = [ 'shadowsocks_encrypt_method', 'password' ];
		break;
	}

	let missing = [];
	for (let f in need)
		if (isEmpty(config[f]))
			push(missing, f);

	/* reality：sing-box 要求 public_key 合法；short_id 允许为空。 */
	if (config.tls_reality === '1' && isEmpty(config.tls_reality_public_key))
		push(missing, 'tls_reality_public_key');

	return missing;
}

function parse_uri(uri) {
	let config, url, params;

	if (type(uri) === 'object') {
		if (uri.nodetype === 'mihomo') {
			return parse_mihomo_proxy(uri);
		}
		if (uri.nodetype === 'sing-box') {
			return parse_sing_box_outbound(uri);
		}
		if (uri.nodetype === 'sip008') {
			/* https://shadowsocks.org/guide/sip008.html */
			config = {
				label: uri.remarks,
				type: 'shadowsocks',
				address: uri.server,
				port: uri.server_port,
				shadowsocks_encrypt_method: uri.method,
				password: uri.password,
				shadowsocks_plugin: uri.plugin,
				shadowsocks_plugin_opts: uri.plugin_opts
			};
		}
	} else if (type(uri) === 'string') {
		uri = split(trim(uri), '://');

		switch (uri[0]) {
	case 'anytls':
		/* https://github.com/anytls/anytls-go/blob/v0.0.8/docs/uri_scheme.md */
		url = parseURL('http://' + uri[1]) || {};
		params = url.searchParams || {};
		let anytls_fp = params.fp || params.fingerprint;
		if (anytls_fp === 'none' || anytls_fp === 'disable' || anytls_fp === 'disabled')
			anytls_fp = null;
		else if (!has_value(anytls_fp))
			anytls_fp = 'chrome';

		config = {
			label: url.hash ? urldecode(url.hash) : null,
			type: 'anytls',
			address: url.hostname,
			port: url.port,
			password: urldecode(url.username),
			tls: '1',
			tls_insecure: tls_insecure_param(params),
			tls_sni: params.sni,
			tls_utls: sing_features.with_utls ? anytls_fp : null
		};

		break;
		case 'http':
		case 'https':
			url = parseURL('http://' + uri[1]) || {};

			config = {
				label: url.hash ? urldecode(url.hash) : null,
				type: 'http',
				address: url.hostname,
				port: url.port,
				username: url.username ? urldecode(url.username) : null,
				password: url.password ? urldecode(url.password) : null,
				tls: (uri[0] === 'https') ? '1' : '0'
			};

			break;
		case 'hysteria':
			/* https://github.com/HyNetwork/hysteria/wiki/URI-Scheme */
			url = parseURL('http://' + uri[1]) || {};
			params = url.searchParams || {};

			if (!sing_features.with_quic || (params.protocol && params.protocol !== 'udp')) {
				if (!sing_features.with_quic)
					return note_skipped_quic(uri[0], urldecode(url.hash) || url.hostname);

				log(sprintf('Skipping unsupported %s node: %s（传输方式不支持）.', uri[0], urldecode(url.hash) || url.hostname));
				return null;
			}

			config = {
				label: url.hash ? urldecode(url.hash) : null,
				type: 'hysteria',
				address: url.hostname,
				port: url.port,
				hysteria_hopping_port: normalize_hysteria_hopping_port(params.mport),
				hysteria_protocol: params.protocol || 'udp',
				hysteria_auth_type: params.auth ? 'string' : null,
				hysteria_auth_payload: params.auth,
				hysteria_obfs_password: params.obfsParam,
				hysteria_down_mbps: params.downmbps,
				hysteria_up_mbps: params.upmbps,
				tls: '1',
				tls_insecure: tls_insecure_param(params),
				tls_sni: params.peer,
				tls_alpn: params.alpn
			};

			break;
		case 'hysteria2':
		case 'hy2':
			/* https://v2.hysteria.network/docs/developers/URI-Scheme/ */
			url = parseURL('http://' + uri[1]) || {};
			params = url.searchParams || {};

			if (!sing_features.with_quic)
				return note_skipped_quic(uri[0], urldecode(url.hash) || url.hostname);

			config = {
				label: url.hash ? urldecode(url.hash) : null,
				type: 'hysteria2',
				address: url.hostname,
				port: url.port,
				password: url.username ? (
					urldecode(url.username + (url.password ? (':' + url.password) : ''))
				) : null,
				hysteria_hopping_port: normalize_hysteria_hopping_port(params.mport),
				hysteria_obfs_type: params.obfs,
				hysteria_obfs_password: params['obfs-password'],
				tls: '1',
				tls_insecure: tls_insecure_param(params),
				tls_sni: params.sni
			};

			break;
		case 'socks':
		case 'socks4':
		case 'socks4a':
		case 'socks5':
		case 'socsk5':
		case 'socks5h':
			url = parseURL('http://' + uri[1]) || {};

			config = {
				label: url.hash ? urldecode(url.hash) : null,
				type: 'socks',
				address: url.hostname,
				port: url.port,
				username: url.username ? urldecode(url.username) : null,
				password: url.password ? urldecode(url.password) : null,
				socks_version: (uri[0] === 'socks4a') ? '4a' : ((match(uri[0], /4/)) ? '4' : '5')
			};

			break;
		case 'ss':
			/* "Lovely" Shadowrocket format */
			const ss_suri = split(uri[1], '#');
			let ss_slabel = '';
			if (length(ss_suri) <= 2) {
				if (length(ss_suri) === 2)
					ss_slabel = '#' + urlencode(ss_suri[1]);
				if (decodeBase64Str(ss_suri[0]))
					uri[1] = decodeBase64Str(ss_suri[0]) + ss_slabel;
			}

			/* Legacy format is not supported, it should be never appeared in modern subscriptions */
			/* https://github.com/shadowsocks/shadowsocks-org/commit/78ca46cd6859a4e9475953ed34a2d301454f579e */

			/* SIP002 format https://shadowsocks.org/guide/sip002.html */
			url = parseURL('http://' + uri[1]) || {};

			let ss_userinfo = {};
			if (url.username && url.password)
				/* User info encoded with URIComponent */
				ss_userinfo = [url.username, urldecode(url.password)];
			else if (url.username)
				/* User info encoded with base64 */
				ss_userinfo = split(decodeBase64Str(urldecode(url.username)), ':', 2);

			let ss_plugin, ss_plugin_opts;
			if (url.search && url.searchParams.plugin) {
				const ss_plugin_info = split(url.searchParams.plugin, ';', 2);
				ss_plugin = ss_plugin_info[0];
				if (ss_plugin === 'simple-obfs')
					/* Fix non-standard plugin name */
					ss_plugin = 'obfs-local';
				ss_plugin_opts = ss_plugin_info[1];
			}

			config = {
				label: url.hash ? urldecode(url.hash) : null,
				type: 'shadowsocks',
				address: url.hostname,
				port: url.port,
				shadowsocks_encrypt_method: ss_userinfo[0],
				password: ss_userinfo[1],
				shadowsocks_plugin: ss_plugin,
				shadowsocks_plugin_opts: ss_plugin_opts
			};

			break;
		case 'trojan':
			/* https://p4gefau1t.github.io/trojan-go/developer/url/ */
			url = parseURL('http://' + uri[1]) || {};
			params = url.searchParams || {};

			config = {
				label: url.hash ? urldecode(url.hash) : null,
				type: 'trojan',
				address: url.hostname,
				port: url.port,
				password: urldecode(url.username),
				transport: (params.type !== 'tcp' && params.type !== 'raw') ? params.type : null,
				tls: '1',
				tls_insecure: tls_insecure_param(params),
				tls_sni: params.sni
			};
			switch(params.type) {
			case 'grpc':
				config.grpc_servicename = params.serviceName;
				break;
			case 'ws':
				config.ws_host = params.host ? urldecode(params.host) : null;
				config.ws_path = params.path ? urldecode(params.path) : null;
				if (config.ws_path && match(config.ws_path, /\?ed=/)) {
					config.websocket_early_data_header = 'Sec-WebSocket-Protocol';
					config.websocket_early_data = split(config.ws_path, '?ed=')[1];
					config.ws_path = split(config.ws_path, '?ed=')[0];
				}
				break;
			}

			break;
		case 'tuic':
			/* https://github.com/daeuniverse/dae/discussions/182 */
			url = parseURL('http://' + uri[1]) || {};
			params = url.searchParams || {};

			if (!sing_features.with_quic)
				return note_skipped_quic(uri[0], urldecode(url.hash) || url.hostname);

			config = {
				label: url.hash ? urldecode(url.hash) : null,
				type: 'tuic',
				address: url.hostname,
				port: url.port,
				uuid: url.username,
				password: url.password ? urldecode(url.password) : null,
				tuic_congestion_control: params.congestion_control,
				tuic_udp_relay_mode: params.udp_relay_mode,
				tls: '1',
				tls_insecure: tls_insecure_param(params),
				tls_sni: params.sni,
				tls_alpn: params.alpn ? split(urldecode(params.alpn), ',') : null,
			};

			break;
		case 'vless':
			/* https://github.com/XTLS/Xray-core/discussions/716 */
			url = parseURL('http://' + uri[1]) || {};
			params = url.searchParams || {};

			/* Unsupported protocol */
			if (params.type === 'kcp') {
				log(sprintf('跳过不支持的 %s 节点：%s。', uri[0], urldecode(url.hash) || url.hostname));
				return null;
			} else if (params.type === 'quic' && ((params.quicSecurity && params.quicSecurity !== 'none') || !sing_features.with_quic)) {
				if (!sing_features.with_quic)
					return note_skipped_quic(uri[0], urldecode(url.hash) || url.hostname);

				log(sprintf('Skipping unsupported %s node: %s（传输方式不支持）.', uri[0], urldecode(url.hash) || url.hostname));
				return null;
			}

			config = {
				label: url.hash ? urldecode(url.hash) : null,
				type: 'vless',
				address: url.hostname,
				port: url.port,
				uuid: url.username,
				transport: (params.type !== 'tcp' && params.type !== 'raw') ? params.type : null,
				tls: (params.security in ['tls', 'xtls', 'reality']) ? '1' : '0',
				tls_insecure: tls_insecure_param(params),
				tls_sni: params.sni,
				tls_alpn: params.alpn ? split(urldecode(params.alpn), ',') : null,
				tls_reality: (params.security === 'reality') ? '1' : '0',
				tls_reality_public_key: params.pbk ? urldecode(params.pbk) : null,
				tls_reality_short_id: params.sid,
				tls_utls: sing_features.with_utls ? params.fp : null,
				vless_flow: (params.security in ['tls', 'reality']) ? params.flow : null,
				/* 节点自己声明的 UDP 编码优先级最高（Xray 分享链接里叫
				   packetEncoding，v2rayN 等也接受 packet-encoding 别名）。
				   0.2.2 前完全没读：一律被下面的全局兜底覆盖成 xudp，
				   于是机场显式写了 packetEncoding=none 的节点被改成 xudp
				   —— 能连上但 UDP 不通（UDP Blocked），表现为「节点拉下来了
				   却用不了」。只有真的没声明时才让全局默认值生效。 */
				packet_encoding: normalize_packet_encoding(params.packetEncoding || params['packet-encoding'])
			};
			switch(params.type) {
			case 'grpc':
				config.grpc_servicename = params.serviceName;
				break;
			case 'http':
			case 'tcp':
				if (params.type === 'http' || params.headerType === 'http') {
					config.http_host = params.host ? split(urldecode(params.host), ',') : null;
					config.http_path = params.path ? urldecode(params.path) : null;
				}
				break;
			case 'httpupgrade':
				config.httpupgrade_host = params.host ? urldecode(params.host) : null;
				config.http_path = params.path ? urldecode(params.path) : null;
				break;
			case 'ws':
				config.ws_host = params.host ? urldecode(params.host) : null;
				config.ws_path = params.path ? urldecode(params.path) : null;
				if (config.ws_path && match(config.ws_path, /\?ed=/)) {
					config.websocket_early_data_header = 'Sec-WebSocket-Protocol';
					config.websocket_early_data = split(config.ws_path, '?ed=')[1];
					config.ws_path = split(config.ws_path, '?ed=')[0];
				}
				break;
			}

			break;
		case 'vmess':
			/* "Lovely" shadowrocket format */
			if (match(uri, /&/)) {
				log(sprintf('跳过不支持的 %s 格式。', uri[0]));
				return null;
			}

			/* https://github.com/2dust/v2rayN/wiki/Description-of-VMess-share-link */
			try {
				uri = json(decodeBase64Str(uri[1])) || {};
			} catch(e) {
				log(sprintf('跳过不支持的 %s 格式。', uri[0]));
				return null;
			}

			if (uri.v != '2') {
				log(sprintf('跳过不支持的 %s 格式。', uri[0]));
				return null;
			/* Unsupported protocol */
			} else if (uri.net === 'kcp') {
				log(sprintf('跳过不支持的 %s 节点：%s。', uri[0], uri.ps || uri.add));
				return null;
			} else if (uri.net === 'quic' && ((uri.type && uri.type !== 'none') || uri.path || !sing_features.with_quic)) {
				if (!sing_features.with_quic)
					return note_skipped_quic(uri[0], uri.ps || uri.add);

				log(sprintf('Skipping unsupported %s node: %s（传输方式不支持）.', uri[0], uri.ps || uri.add));
				return null;
			}
			/*
			 * https://www.v2fly.org/config/protocols/vmess.html#vmess-md5-%E8%AE%A4%E8%AF%81%E4%BF%A1%E6%81%AF-%E6%B7%98%E6%B1%B0%E6%9C%BA%E5%88%B6
			 * else if (uri.aid && int(uri.aid) !== 0) {
			 * 	log(sprintf('跳过不支持的 %s 节点：%s。', uri[0], uri.ps || uri.add));
			 * 	return null;
			 * }
			 */

			config = {
				label: uri.ps ? urldecode(uri.ps) : null,
				type: 'vmess',
				address: uri.add,
				port: uri.port,
				uuid: uri.id,
				vmess_alterid: uri.aid,
				vmess_encrypt: uri.scy || 'auto',
				vmess_global_padding: '1',
				/* vmess JSON 里的 UDP 编码（v2rayN 写 packetEncoding）；
				   没写就用全局默认值，见下面统一兜底那段的注释。 */
				packet_encoding: normalize_packet_encoding(uri.packetEncoding || uri['packet-encoding']),
				transport: (uri.net !== 'tcp' && uri.net !== 'raw') ? uri.net : null,
				tls: (uri.tls === 'tls') ? '1' : '0',
				tls_sni: uri.sni || uri.host,
				tls_alpn: uri.alpn ? split(uri.alpn, ',') : null,
				tls_utls: sing_features.with_utls ? uri.fp : null
			};
			switch (uri.net) {
			case 'grpc':
				config.grpc_servicename = uri.path;
				break;
			case 'h2':
			case 'tcp':
				if (uri.net === 'h2' || uri.type === 'http') {
					config.transport = 'http';
					config.http_host = uri.host ? split(uri.host, ',') : null;
					config.http_path = uri.path;
				}
				break;
			case 'httpupgrade':
				config.httpupgrade_host = uri.host;
				config.http_path = uri.path;
				break;
			case 'ws':
				config.ws_host = uri.host;
				config.ws_path = uri.path;
				if (config.ws_path && match(config.ws_path, /\?ed=/)) {
					config.websocket_early_data_header = 'Sec-WebSocket-Protocol';
					config.websocket_early_data = split(config.ws_path, '?ed=')[1];
					config.ws_path = split(config.ws_path, '?ed=')[0];
				}
				break;
			}

			break;
		}
	}

	if (!isEmpty(config)) {
		if (config.address)
			config.address = replace(config.address, /\[|\]/g, '');

		if (!validation('host', config.address) || !validation('port', config.port)) {
			log(sprintf('跳过无效的 %s 节点：%s。', config.type, config.label || 'NULL'));
			return null;
		} else if (!config.label)
			config.label = (validation('ip6addr', config.address) ?
				`[${config.address}]` : config.address) + ':' + config.port;

		/* 必填字段校验：宁可少一个节点，也不能让一个残缺节点写进 UCI 后
		   把整份内核配置变成非法。历史教训（2026-12-21 238 现场）：
		   机场把某节点从普通 TLS 改成 reality，但 UCI 段里没有公钥，
		   生成器照旧输出 `reality.enabled=true`，`sing-box check` 直接
		   `FATAL initialize outbound[N]: invalid public_key`，整个实例
		   起不来、全屋断网 6 小时。
		   这里只拦「生成器/内核一定会因此报错」的字段，不追求完备：
		     · vless / vmess / tuic 必须有 uuid；
		     · trojan / hysteria2 / anytls 必须有 password；
		     · shadowsocks 必须有 method 与 password；
		     · reality 节点必须有 public_key（短 ID 可空，sing-box 允许）。
		   缺字段的节点直接跳过并记日志，用户能在「各机场结果」里看到。 */
		const missing = node_config_missing_fields(config);
		if (length(missing)) {
			log(sprintf('跳过字段不全的 %s 节点 %s：缺少 %s（生成内核配置会失败）。',
				config.type, config.label || 'NULL', join('、', missing)));
			return null;
		}
	}

	return config;
}

function split_top_level(str, separator) {
	let items = [], current = '', quote = null, depth = 0;

	for (let i = 0; i < length(str); i++) {
		const ch = substr(str, i, 1);

		if (quote) {
			current += ch;
			if (ch === quote)
				quote = null;
			continue;
		}

		if (ch === '"' || ch === "'") {
			quote = ch;
			current += ch;
			continue;
		}

		if (ch === '[' || ch === '{')
			depth++;
		else if (ch === ']' || ch === '}')
			depth--;

		if (ch === separator && depth === 0) {
			push(items, trim(current));
			current = '';
		} else {
			current += ch;
		}
	}

	if (length(trim(current)))
		push(items, trim(current));

	return items;
}

function strip_yaml_quotes(value) {
	value = trim(value);
	if ((match(value, /^".*"$/) || match(value, /^'.*'$/)) && length(value) >= 2)
		return substr(value, 1, length(value) - 2);

	return value;
}

function parse_yaml_key_value(line) {
	const m = match(line, /^([^:]+):\s*(.*)$/);
	if (!m)
		return null;

	return {
		key: strip_yaml_quotes(trim(m[1])),
		value: m[2]
	};
}

function parse_yaml_value(value) {
	value = trim(value || '');
	if (value === '' || value === 'null' || value === '~')
		return null;

	if (match(value, /^\[.*\]$/)) {
		let arr = [];
		const inner = substr(value, 1, length(value) - 2);
		for (let item in split_top_level(inner, ','))
			push(arr, parse_yaml_value(item));
		return arr;
	}

	if (match(value, /^\{.*\}$/)) {
		let obj = {};
		const inner = substr(value, 1, length(value) - 2);
		for (let part in split_top_level(inner, ',')) {
			const kv = parse_yaml_key_value(part);
			if (kv)
				obj[kv.key] = parse_yaml_value(kv.value);
		}
		return obj;
	}

	value = strip_yaml_quotes(value);
	if (value === 'true')
		return true;
	if (value === 'false')
		return false;

	return value;
}

function yaml_indent(line) {
	const m = match(line, /^(\s*)/);
	return m ? length(m[1]) : 0;
}

function stack_pop(stack) {
	let next = [];
	for (let i = 0; i < length(stack) - 1; i++)
		push(next, stack[i]);
	return next;
}

function parse_mihomo_yaml(text) {
	if (isEmpty(text) || type(text) !== 'string')
		return null;

	let in_proxies = false, proxies = [], current = null, stack = [];

	for (let raw_line in split(text, '\n')) {
		raw_line = replace(raw_line, /\r$/, '');
		let line = trim(raw_line);

		if (!line || match(line, /^#/))
			continue;

		if (line === 'proxies:' || match(line, /^proxies:\s*$/)) {
			in_proxies = true;
			continue;
		}
		if (!in_proxies)
			continue;

		if (yaml_indent(raw_line) === 0 && match(line, /^[A-Za-z0-9_-]+:\s*$/))
			break;

		if (match(line, /^-\s*/)) {
			if (current)
				push(proxies, current);

			current = {};
			stack = [{ indent: yaml_indent(raw_line), obj: current }];
			line = replace(line, /^-\s*/, '');

			if (!line)
				continue;

			if (match(line, /^\{.*\}$/)) {
				current = parse_yaml_value(line);
				current.nodetype = 'mihomo';
				stack = [{ indent: yaml_indent(raw_line), obj: current }];
				continue;
			}
		}

		if (!current)
			continue;

		const kv = parse_yaml_key_value(line);
		if (!kv)
			continue;

		const indent = yaml_indent(raw_line);
		while (length(stack) > 1 && indent <= stack[length(stack) - 1].indent)
			stack = stack_pop(stack);

		const parent = stack[length(stack) - 1].obj;
		if (trim(kv.value) === '') {
			parent[kv.key] = {};
			push(stack, { indent, obj: parent[kv.key] });
		} else {
			parent[kv.key] = parse_yaml_value(kv.value);
		}
	}

	if (current)
		push(proxies, current);

	for (let proxy in proxies)
		proxy.nodetype = 'mihomo';

	return length(proxies) ? proxies : null;
}

/* 把一次抓取失败的原因压成一行：exitcode / 真实字节数 / stderr 摘要。

   ⚠️ 抓不到正文时**必须**留下「为什么」。0.2.03 现场这里只打一行
   `Failed to fetch resources`，exitcode 与 stderr 全丢，于是
   「DNS 解析失败 / TLS 失败 / 服务器 4xx 被 curl -f 吞掉正文 /
   环境里根本没有下载器（127）」四种情况在日志上长得一模一样，
   只能让用户在设备上手动重敲 curl 反推。排查纪律 §8：诊断内建。

   为什么连 stderr 一起打：curl 的失败原因（`curl: (6) Could not
   resolve host` 等）只出现在 stderr 里；而成功但正文为空时，
   stderr 里是 -D 写过去的响应头，同样能说明服务器回了什么。 */
function describe_fetch_failure(response) {
	if (!response)
		return 'no response object';

	let err = replace(trim(sprintf('%s', response.headers || '')), '\n', ' | ');

	if (length(err) > 300)
		err = substr(err, 0, 300) + '...';

	return sprintf('exit=%d, bytes=%d, stderr=%s',
		response.exitcode, response.size, length(err) ? err : '(empty)');
}

/* ── 本地代理入口是否真的在监听 ────────────────────────────────────────────
 *
 * 回退代理这一跳只能打到 `127.0.0.1:<mixed_port>`，而那个端口是 sing-box
 * 的 mixed-in（generate_client.uc 无条件创建）。内核没在跑、或者刚重启还没
 * 起来时，端口上根本没有监听者：curl 立刻 ECONNREFUSED（exit 7），**不耗时**
 * ——所以这一跳从来不是「卡住」的原因，但日志里会留下
 * `Direct fetch failed … retrying via …` 紧接着 `Proxy fetch failed …`，
 * 看起来像「代理也试过了」，实际上连一个 TCP 包都没发出去。排查时这两行
 * 会把「用户没开内核」伪装成「代理不可用」，所以先探一下再决定要不要写
 * 那两行。
 *
 * 探测读 /proc/net/tcp(6) 里的 LISTEN 项，不起子进程、不发包：
 *   · 不能用 `curl --connect-timeout 1` —— 那本身就是一次连接尝试，且
 *     ucode 里同步等它又是一次 fork/exec 开销；
 *   · 不能用 netstat/ss —— 精简固件不一定有，iStoreOS 上也不保证在 PATH 里。
 *
 * ⚠️ match() 走 musl TRE，`\d`/`\s`/`{n,m}` 会整条抛异常，所以下面一律用
 * split/trim/index 拆字段，不写正则。字段布局（/proc/net/tcp 头一行是标题）：
 *   0=sl 1=local_address 2=rem_address 3=st …
 * st 为 `0A` 才是 LISTEN；TIME_WAIT/ESTABLISHED 的残留不能被当成「可用」。
 * 端口在 local_address 里是**十六进制**（如 5330 → 14D2），所以自己转换，
 * 不依赖 sprintf 的 `%X`（不同 ucode 版本的格式符支持不一定一致）。 */
function hex_digit(c) {
	const up = index('0123456789ABCDEF', c);

	if (up >= 0)
		return up;

	return index('0123456789abcdef', c);
}

function hex_int(str) {
	let n = 0;

	if (!length(str))
		return -1;

	for (let i = 0; i < length(str); i++) {
		const d = hex_digit(substr(str, i, 1));

		if (d < 0)
			return -1;

		n = n * 16 + d;
	}

	return n;
}

function local_proxy_listening(proxy) {
	if (!length(proxy))
		return false;

	/* proxy 形如 http://127.0.0.1:5330，取最后一段当端口 */
	const hostport = replace(proxy, /^[a-zA-Z]+:\/\//, ''),
	      parts = split(hostport, ':');
	const port = parts[length(parts) - 1];

	if (!length(port) || length(port) > 5)
		return false;

	for (let i = 0; i < length(port); i++) {
		const c = substr(port, i, 1);

		if (length(c) !== 1 || index('0123456789', c) < 0)
			return false;
	}

	const want = int(port);

	for (let path in [ '/proc/net/tcp', '/proc/net/tcp6' ]) {
		let raw = '';

		try {
			raw = readfile(path) || '';
		} catch (e) {
			raw = '';
		}

		if (!length(raw))
			continue;

		const lines = split(raw, '\n');

		/* 从 1 开始：第 0 行是标题 */
		for (let i = 1; i < length(lines); i++) {
			const fields = [];

			for (let f in split(trim(lines[i]), ' '))
				if (length(f))
					push(fields, f);

			if (length(fields) < 4)
				continue;

			if (fields[3] !== '0A')
				continue;

			const addr = split(fields[1], ':');

			if (length(addr) < 2)
				continue;

			if (hex_int(addr[1]) === want)
				return true;
		}
	}

	return false;
}

/* 抓一个订阅：**直连优先**，直连拿不到正文、且开关打开（proxy_url 非空）
   时才用本地代理重试一次。两跳的实际走向都写进日志，失败时两跳的原因都要
   看得见——否则「直连没通」和「代理也没通」在日志上无法区分。

   返回的对象上打 `via_proxy`（true/false），调用方后面补 userinfo 头时
   沿用同一条路径，不要出现「正文直连拉的、响应头却去问代理」的错位。 */
/* 抓一次，遇到「临时性失败」再试一次。
 *
 * 两种会被重试的失败，都是**这一秒的事**，跟订阅本身无关：
 *   · exit=6 域名没解析出来 —— 点完「保存并应用」立刻更新，正好撞上 stop→start
 *     把 dnsmasq 重启、缓存清空、上游又抖一下（0.2.6 现场：两条订阅报
 *     `Could not resolve host`，两分钟后的下一轮同样的域名全通）；
 *   · HTTP 502/503/504 —— 机场前面的 CDN 抽风（0.2.9 现场：SNY 报
 *     `error: 504`、`x-cache: Error from cloudfront`，下一轮就正常）。
 * 429 不在其列：那是机场限流，重试只会把封禁拖长。
 *
 * 代价可控：DNS 没答案时 curl 立刻返回；5xx 是一个已经回来的响应。两种情况
 * 都只多花 1 秒，不会像 --max-time 那样把整轮拖住。用 `system()` 调 busybox
 * 的 sleep，不用 ucode 的 `sleep()`——后者的单位在文档里没有明确写死是秒还是
 * 毫秒，靠猜等于给主链路埋一个「等错量级」的坑。 */
function transient_failure(response) {
	if (isEmpty(response?.body) === false)
		return null;

	if (response?.exitcode === 6)
		return 'dns lookup failed';

	/* musl 的 TRE 不支持 \d / {n,m}，这里只用字符组。curl -f 把 4xx/5xx 都
	   记成 exit=22，区别只在 stderr 里那一行 `error: 5xx`。500 也算：服务端
	   出错一样是「这一次的事」，而 429/4xx 不在其中。 */
	if (response?.exitcode === 22 && match(response.headers ?? '', /error: 50[0-4]/))
		return 'upstream 5xx';

	return null;
}

/* 429 = 机场限流，不是「这条路不通」。
 *
 * 直连被限流后立刻换代理再打一次，同一个 token 在 Retry-After 窗口内一样被拒
 * ——2026-11-01 现场（237）：liangxin 直连 429，1 秒后走 127.0.0.1:5330 仍
 * 429，响应头明写 `retry-after: 10`。这一跳既不可能成功，又白花 1~2 秒，还把
 * 主日志刷成两大段 curl stderr（每条 300 字符的 header dump）。结果与「直接
 * 放弃」完全相同：这个源这一轮失败，旧节点全保留。
 *
 * 与 transient_failure() 里排除 429 的区别：那里管的是「原地再打一次」，
 * 这里管的是「换一条路径再打一次」——两种重试都不该发生。
 *
 * headers 是 curl 的 stderr（见 homeproxy.uc 的 wGETResponse）：`-f` 把 4xx
 * 记成 exit=22，具体状态码只出现在 `curl: (22) … error: 429` 那一行。 */
function rate_limited(response) {
	if (!response || !isEmpty(response.body))
		return false;

	/* 显式收成布尔：ucode 的 match() 命中时返回的是**匹配数组**、未命中是
	   null，`&&` 又会把最后一个操作数原样交出去 —— 写成
	   `exitcode === 22 && match(...)` 时函数会返回 `[ "error: 429" ]` 或
	   null，靠 if 的真值判断能跑，但拿它做 `=== true` 比较就是假的。 */
	return response.exitcode === 22
		&& length(match(response.headers ?? '', /error: 429/)) > 0;
}

/* 机场侧直接拒绝：401/403/451。与「网络不通」要分开说。
 *
 * 现场（2026-12-04，238/234）：LY 机场对出口 IP 做了风控，直连和代理都返回
 * HTTP 403，正文是一张「您可能正在使用代理访问本网站」的 Cloudflare 页面。
 * 以前日志只写 `exit=22, bytes=0, stderr=curl: (22) … error: 403`，读起来跟
 * DNS 失败、证书错误、路由不通长得一样，用户会去查本地网络——方向就错了。
 * 这类失败的正确处置是「换出口 IP / 换时间窗 / 联系机场」，不是查 DNS。
 *
 * 判据必须同时满足：
 *   · 正文为空（拿到了内容就说明没被拦）；
 *   · exitcode 22（curl -f 把 4xx 记成 22）；
 *   · stderr 里那行 `error: 401/403/451`。
 * 429 不并入这里：429 是限流（rate_limited 已单独处理），不是「拒绝访问」。 */
function rejected_by_airport(response) {
	if (!response || !isEmpty(response.body))
		return false;

	if (response.exitcode !== 22)
		return false;

	return length(match(response.headers ?? '', /error: (401|403|451)/)) > 0;
}

/* 只用于日志里标明「是哪个机场」，不参与任何判断。 */
function url_host_part(url) {
	let host = replace(url, /^[a-z]+:\/\//, '');
	host = replace(host, /^[^@]*@/, '');
	host = replace(host, /[\/?#].*$/, '');
	return host;
}

/* 从 curl 的 stderr 里抠出 HTTP 状态码（`curl: (22) ... error: 403`）。
   curl -f 把 4xx/5xx 都记成 exit=22，真正的码只在那一行里。 */
function http_status_of(response) {
	if (!response)
		return null;

	const m = match(response.headers ?? '', /error: ([0-9][0-9][0-9])/);

	return (length(m) > 0) ? m[1] : null;
}

/* 把「抓取失败」的 response 归成一句人能直接行动的原因。
   顺序重要：越具体的越先判（DNS → 限流 → 风控 → 具体状态码 → 网络层）。
   全部基于已实测过的字段，不做猜测：
     · exit=6  → DNS 解析失败（curl 的 CURLE_COULDNT_RESOLVE_HOST）
     · 429     → 机场限流
     · 401/403/451 → 机场按出口 IP / 访问控制拒绝
     · 400     → 请求被拒（地址/参数问题，或机场侧拒绝）—— 不与风控合并
     · 其它 4xx/5xx → 直接把状态码报出来
     · 其余 → 报 curl 退出码（超时 28 / 连接失败 7 / 证书 60 …）
   ⚠️ 只用于「正文为空」的失败；拿到了正文但 0 节点是另一类原因，
   由调用方（count == 0 分支）单独描述。 */
function fetch_failure_reason(response) {
	if (!response)
		return '没有拿到响应（抓取器未执行或返回空）';

	if (response.exitcode === 6)
		return 'DNS 解析失败（域名解析不出 IP）';

	const code = http_status_of(response);

	if (code === '429')
		return 'HTTP 429 机场限流（同一时间窗内请求过多）';

	if (code === '401' || code === '403' || code === '451')
		return sprintf('HTTP %s 机场按出口 IP / 访问控制拒绝（换出口或联系机场）', code);

	/* 400 与 403 语义不同，别混成「风控」：403 是「知道你是谁但不让你看」，
	   400 是「你发来的请求本身有问题」——常见于订阅转换服务不认某个参数、
	   或内层订阅地址失效（237 现场 LY 的 URL 里嵌了 url=… 转换参数）。
	   归成风控会让用户去换出口/联系机场，方向就错了，所以单独说清楚。 */
	if (code === '400')
		return 'HTTP 400 请求被拒（订阅地址/参数可能有问题，或机场侧拒绝）';

	if (code)
		return sprintf('HTTP %s 服务器拒绝该请求', code);

	switch (response.exitcode) {
	case 28:
		return '连接或传输超时（curl exit=28）';
	case 7:
		return '连接被拒绝（curl exit=7，端口不可达）';
	case 35:
		return 'TLS 握手失败（curl exit=35）';
	case 60:
		return '证书校验失败（curl exit=60，多为系统时间未同步）';
	case 22:
		return '服务器返回错误状态（curl exit=22，未取到状态码）';
	}

	return sprintf('抓取失败（curl exit=%s）', response.exitcode ?? '?');
}

/* 日志里只保留主机名 + URL 指纹，绝不写完整订阅地址（含 token/查询参数）。
 * 必须定义在 fetch_with_dns_retry 之前：ucode 的函数声明不是 JavaScript 那样
 * 整体提升，运行到调用行时函数变量还没创建，会抛
 * `access to undeclared variable url_log_label`，整轮订阅更新直接失败。 */
function url_log_label(url) {
	const clean = replace(url, /#.*$/, '');
	return sprintf('%s#%s', url_host_part(clean), substr(md5(clean), 0, 8));
}

function fetch_with_dns_retry(url, ua, proxy) {
	let response = wGETResponse(url, ua, proxy);
	const reason = transient_failure(response);

	if (reason == null)
		return response;

	log(sprintf('%s 遇到临时性失败（%s: %s），1 秒后重试一次。',
		url_log_label(url), reason, describe_fetch_failure(response)));

	system('sleep 1');

	const retried = wGETResponse(url, ua, proxy);

	if (isEmpty(retried?.body))
		log(sprintf('%s 重试后仍失败（%s）。',
			url_log_label(url), describe_fetch_failure(retried)));
	else
		log(sprintf('%s 重试成功。', url_log_label(url)));

	return retried;
}

/* 用单个 UA 走一遍抓取（直连或代理，见下文语义），返回 response 对象。
   这是原来 fetch_subscription 的主体，抽出来是为了让主备 UA 各调一次。 */
function fetch_with_ua(url, ua) {
	/* 勾选「使用代理更新」(proxy_url 非空) → **只走代理（默认出站/漏网之鱼）**，
	   不再尝试直连。未勾选 → 只走直连。二者互斥，不再有「直连优先→失败回退」。 */
	if (proxy_url) {
		/* 端口没有监听者（内核没起/未就绪）时这一跳必然失败。不退回直连，
		   否则就违背了「只走代理」的语义；明确记一行并返回失败（保留旧节点）。 */
		if (!local_proxy_listening(proxy_url)) {
			log(sprintf('仅代理模式：本地代理 %s 未在监听，跳过（保留上一轮节点）。', proxy_url));

			return null;
		}

		const proxied = fetch_with_dns_retry(url, ua, proxy_url);

		if (proxied)
			proxied.via_proxy = true;

		if (isEmpty(proxied?.body))
			log(sprintf('%s 经代理抓取失败（%s）。', url_log_label(url), describe_fetch_failure(proxied)));
		else
			log(sprintf('%s 已通过 %s 抓取。', url_log_label(url), proxy_url));

		return proxied;
	}

	/* 未勾选：仅直连。 */
	const direct = fetch_with_dns_retry(url, ua);

	if (direct)
		direct.via_proxy = false;

	return direct;
}

/* ── 函数定义顺序（ucode 在编译期解析标识符，后定义的 function 对先定义的不可见）──
 *
 * 踩过的坑：fetch_subscription_with_ua_probe() 曾定义在 detect_subscription_format()
 * 之前，运行到调用行直接抛
 *   Reference error: access to undeclared variable detect_subscription_format
 * 整轮订阅更新中断（2026-12-06）。
 * 回退实现 detect_format_legacy_ucode / parse_nodes_legacy_ucode 也曾被放到各自
 * 包装函数之后，缺少 homeproxy-native 时回退路径必炸（2026-12-25）。
 * 规则：被调用者必须排在调用者之前；不要再把这两个 legacy 实现挪到后面。 */

/* ── 订阅 UA 顺序探测 + 记忆（2026-12-06 用户定稿，2026-12-06 二次定稿）──────
 *
 * 背景：不同机场对 UA 的挑剔程度差别很大，且会随季节/风控变化。237 实测
 * （2026-12-06，同一条 LY 订阅、同一时刻、直连）：
 *     v2rayN/6.31        → 403
 *     Wget/1.21 (HomeProxy, like v2rayN) → 403
 *     Clash/1.18.0       → 200 (198030 bytes)
 *     mihomo/1.18.0      → 200 (198030 bytes)
 *     sing-box/1.14.4    → 200 (198030 bytes)
 *   即：v2rayN 系 UA 被这家机场直接拒绝，而 Clash/mihomo/sing-box 都放行。
 *
 * 策略：用户只填**一个可编辑的 UA 列表**（`user_agent`，`;` 分隔，从左到右
 * 顺序探测），不再有「主 UA / 备 UA」两栏。默认值
 *   `sing-box/1.14.4;mihomo/1.18.0;Clash/1.18.0;v2rayN/6.31`
 * 就是经验排序（命中率高的在前）。
 *
 * 候选顺序：**该机场上次成功的 UA（记忆）排第一** → 用户列表按填写顺序逐个试。
 *   命中即停，不再往下发请求（省流量、少触发风控）。成功的 UA 记到 uci 的
 *   `ua_<grouphash>` 里；下次更新这条订阅时优先用它，命中就直接过，
 *   失败才回到完整列表从头试。
 *
 * 去重：按原串（大小写敏感），空项跳过。
 */

/* 界面上 `user_agent` 的默认 UA 列表（`;` 分隔）。改这里同时改 node.js 的
 * o.default / o.placeholder，两处必须一致。 */
const DEFAULT_USER_AGENT = 'sing-box/1.14.4;mihomo/1.18.0;Clash/1.18.0;v2rayN/6.31';
function subscription_ua_option(group_hash) {
	return 'ua_' + group_hash;
}

function remembered_subscription_ua(group_hash) {
	const value = uci.get(uciconfig, ucisubscription, subscription_ua_option(group_hash));

	return isEmpty(value) ? null : trim(value);
}

function remember_subscription_ua(group_hash, ua) {
	if (isEmpty(group_hash) || isEmpty(ua))
		return;

	uci.set(uciconfig, ucisubscription, subscription_ua_option(group_hash), ua);
}

/* 把用户填的 `user_agent`（`;` 分隔的 UA 列表）拆成数组。
   去重按原串（大小写敏感，与 fetch 用的一致），空项跳过，保持从左到右顺序。 */
function user_agent_list() {
	const raw = user_agent;

	if (isEmpty(raw))
		return split(DEFAULT_USER_AGENT, ';');

	const parts = split(raw, ';');
	const ordered = [];
	const seen = {};

	for (let i = 0; i < length(parts); i++) {
		const ua = trim(parts[i] || '');

		if (!length(ua))
			continue;

		const key = ua;

		if (key in seen)
			continue;

		seen[key] = true;
		push(ordered, ua);
	}

	/* 用户把列表清空成 `;;;` 之类：退回默认，不让探测列表变成空。 */
	if (!length(ordered))
		return split(DEFAULT_USER_AGENT, ';');

	return ordered;
}

/* 生成候选 UA 列表：记忆优先 → 用户列表（从左到右）→ 浏览器兜底。
   去重（大小写敏感，与 fetch 用的一致），空值跳过。 */
function subscription_ua_candidates(group_hash) {
	const ordered = [];
	const seen = {};

	const push_ua = function(ua) {
		ua = trim(ua || '');

		if (!length(ua))
			return;

		const key = ua;

		if (key in seen)
			return;

		seen[key] = true;
		push(ordered, ua);
	};

	push_ua(remembered_subscription_ua(group_hash));

	const list = user_agent_list();

	for (let i = 0; i < length(list); i++)
		push_ua(list[i]);

	/* 浏览器 UA 作为最后兜底（有些机场只放行浏览器）。 */
	push_ua('Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36');

	return ordered;
}

/* 用指定 UA 抓一次；null/空 UA 时走默认。仅用于 `?flag=singbox` 的对比抓取
   （choose_subscription_body），常规订阅抓取走 fetch_subscription_with_ua_probe
   的顺序探测。 */
function fetch_subscription(url, ua) {
	const primary = fetch_with_ua(url, ua);

	if (!isEmpty(primary?.body))
		return primary;

	return primary;
}

/* ── 订阅正文格式自动识别与规范化（2026-12-06）───────────────────────────────
 *
 * 需求：用户只会复制粘贴订阅链接，分不清机场返回的是什么格式。插件必须自己
 * 认出来并转成 sing-box 能吃的形态，而不是把原始正文直接丢给内核。
 *
 * 实测（237，sing-box 1.14.4-reF1nd）内核 provider 能吃这些：
 *   · sing-box JSON         {"outbounds":[...]}              ✅
 *   · Clash/mihomo JSON     {"proxies":[...]}                ✅（内核认 proxies）
 *   · Clash/mihomo YAML     明文 `port: 7890 / proxies:`      ✅
 *   · base64 包裹的上面任一种                                  ✅
 *   · base64 节点列表       `dmxlc3M6Ly8...`（解出 vless://…） ✅
 *   · SIP008 JSON           {"servers":[...]}                 ✅
 *
 * 所以「识别」不是为了挑格式，而是为了**挡住内核解析不了的东西**：
 *   · 机场风控/维护时返回的 HTML 错误页（`<!DOCTYPE html>`、403 页面）；
 *   · 返回空正文、或只有提示文字没有节点的正文；
 *   · 被 gzip/br 压坏、或半截截断的正文。
 * 这类内容一旦写进 provider 种子，内核启动时解析失败 → provider 0 节点 →
 * 「no servers found」→ 整个服务起不来。历史现场（2026-12-05）踩过。
 *
 * v2rayN 兼容（2026-12-06 补充）：v2rayN 的订阅就是「base64 编码的节点链接
 * 列表」，属于上面的 uri-list 分支。但实测 ucode 的 b64dec 对几种真实存在的
 * 变体会直接返回 null，导致整条订阅被判成 unknown 而**拒绝写种子**：
 *   · URL-safe base64（`-` `_` 代替 `+` `/`）—— 部分面板/JS 库这样导出；
 *   · 带 UTF-8 BOM（`\uFEFF`）—— Windows 记事本保存过的文件；
 *   · 二次 base64（base64 的内容还是 base64）—— 少见但确实遇到过。
 * 这里在解码前做归一化，并对二次 base64 再解一层，把这三种救回来。
 *
 * 返回 { format: '...', ok: bool, nodes: n }：ok=false 时调用方应保留上一份
 * 好的种子、不要覆盖。 */
function normalize_base64_text(input) {
	let s = input;

	/* 去掉 UTF-8 BOM 与所有空白（base64 里不允许出现空白，但机场/工具常插入
	   换行、空格；ucode 的 b64dec 容忍换行却不容忍前导空格）。 */
	s = replace(s, /\uFEFF/g, '');
	s = replace(s, /[\r\n\t ]/g, '');

	/* URL-safe → 标准字母表 */
	s = replace(s, /-/g, '+');
	s = replace(s, /_/g, '/');

	/* 补回被省略的 '=' padding：长度不是 4 的倍数时补齐。 */
	const rem = length(s) % 4;
	if (rem === 2)
		s += '==';
	else if (rem === 3)
		s += '=';

	return s;
}

function try_base64_decode(input) {
	const candidates = [ input, normalize_base64_text(input) ];

	for (let candidate in candidates) {
		if (!length(candidate))
			continue;
		try {
			const out = b64dec(candidate);

			if (type(out) === 'string' && length(trim(out)) > 0)
				return trim(out);
		} catch (e) {
			/* 换下一个候选 */
		}
	}

	return null;
}

/*
 * 这个 sing-box outbound type 是不是「一条真节点」？
 *
 * 必须与 parse_sing_box_outbound 的 case 列表保持一致 —— 那边 switch 走
 * default 会 return null，也就是这些 type 根本不会被当成节点计数。
 * selector / urltest / direct / block 这类是 sing-box 的策略条目，不是节点。
 * 2026-12-18 233 现场：机场对 sing-box UA 返回空壳 JSON（3 条 outbounds：
 * 节点选择=selector、自动选择=urltest、direct），旧代码按 length(outbounds)=3
 * 判 ok=true → 「flag=singbox 后 3 个 → 采用后者」→ 最后 0 节点 → 报
 * 「no valid node found」。
 */
function is_real_outbound_type(t) {
	if (type(t) !== 'string')
		return false;

	return t in [ 'anytls', 'vmess', 'vless', 'trojan', 'shadowsocks',
		'shadowtls', 'hysteria', 'hysteria2', 'tuic', 'socks', 'http',
		'ssh', 'wireguard' ];
}

let native_body_call_seq = 0;

/* 订阅正文的格式识别与节点拆解已迁到 homeproxy-native：ucode 只负责把正文
   交给 Rust、把结果读回来，临时文件放在 RUN_DIR 并在调用后清理。 */
function native_body_call(command, body, result_type) {
	native_body_call_seq++;
	const stamp = sprintf('%s.%s.%d', command, time(), native_body_call_seq),
	      native_in = sprintf('%s/.hp-body-%s.in', RUN_DIR, stamp),
	      native_out = sprintf('%s/.hp-body-%s.out', RUN_DIR, stamp);
	let result = null;
	try {
		writefile(native_in, body);
		const rc = system(sprintf('%s %s %s > %s',
			shellQuote('/usr/bin/homeproxy-native'), command,
			shellQuote(native_in), shellQuote(native_out)));
		if (rc === 0) {
			const parsed = json(readfile(native_out));
			if (type(parsed) === result_type)
				result = parsed;
		}
	} catch (e) {}
	system('rm -f ' + shellQuote(native_in) + ' ' + shellQuote(native_out));
	return result;
}

function detect_format_legacy_ucode(body) {
	const empty = { format: 'empty', ok: false, nodes: 0 };

	if (isEmpty(body))
		return empty;

	let text = trim(body);
	if (!length(text))
		return empty;

	/* HTML 错误页：机场风控、维护页、CDN 报错。绝对不能让内核看到。 */
	if (match(text, /^<!DOCTYPE\s+html/i) || match(text, /^<html[\s>]/i))
		return { format: 'html', ok: false, nodes: 0 };

	/* base64 正文：先解一次再判断。解不开就当明文继续走下面的分支。
	   注意这里放宽了字符集判断 —— 先去掉 BOM/空白、把 URL-safe 字符算进来，
	   否则 URL-safe 或带 BOM 的正文根本进不了解码分支。 */
	let decoded = null;
	{
		const stripped = replace(replace(text, /\uFEFF/g, ''), /[\r\n\t ]/g, '');
		const looks_b64 = length(stripped) > 0 &&
			match(stripped, /^[A-Za-z0-9+/=_-]+$/) &&
			!match(stripped, /^[\s]*[{[]/);

		if (looks_b64)
			decoded = try_base64_decode(text);
	}

	if (decoded != null && match(decoded, /^<!DOCTYPE\s+html/i))
		decoded = null;

	/* 二次 base64：解出来仍是纯 base64 字符（且不是 JSON/URI/YAML），再解一层。
	   v2rayN 的某些导出链路会套两层。 */
	if (decoded != null && !match(decoded, /^[\s]*[{[]/) &&
	    !match(decoded, /^[a-z0-9+.-]+:\/\//i) &&
	    !match(decoded, /(^|\n)\s*(proxies|proxy-groups)\s*:/) &&
	    match(replace(decoded, /[\r\n\t ]/g, ''), /^[A-Za-z0-9+/=_-]+$/)) {
		const twice = try_base64_decode(decoded);

		if (twice != null && length(twice) && !match(twice, /^<!DOCTYPE\s+html/i))
			decoded = twice;
	}

	/* 判定一份文本属于哪种格式；返回 null 表示认不出来。 */
	const classify = function(s) {
		if (isEmpty(s))
			return null;

		const head = substr(trim(s), 0, 1);

		if (head === '{' || head === '[') {
			let parsed = null;
			try { parsed = json(s); } catch (e) { parsed = null; }

			if (type(parsed) === 'object') {
				if (type(parsed.outbounds) === 'array') {
					/* ⚠️ 不能只看「有 outbounds 数组」就认成 sing-box：
					   V2Ray/Xray 客户端配置同样有 outbounds，但条目用的是
					   `protocol`（+ settings/vnext 嵌套），而 sing-box 用
					   `type`（+ 扁平字段）。前者内核解析不了，误判成可用会
					   把垃圾正文写进 provider 种子、内核启动即 FATAL。
					   判据：outbounds 里至少有一条带 `type` 才算 sing-box；
					   全是 `protocol` 则明确判为不支持的 v2ray 配置。

					   ⚠️ 数节点时**只数真节点类型**，不能数 outbounds 的数组长度：
					   sing-box 格式里还有 selector / urltest / direct / block 这类
					   不是节点的条目（parse_sing_box_outbound 对它们返回 null）。
					   2026-12-18 233 现场：机场对 sing-box UA 返回的是空壳 JSON —
					   outbounds 只有 3 条（节点选择=selector、自动选择=urltest、
					   direct），一条真节点都没有。以前这里量 length(outbounds)=3
					   就判 ok=true，于是「默认格式解析出 0 个 → flag=singbox 后 3 个
					   → 采用后者」，最后 Node types: none → 剥 0 个 → 报
					   「no valid node found」。 */
					let typed = 0, protocolled = 0, real_nodes = 0;

					for (let ob in parsed.outbounds) {
						if (type(ob) !== 'object')
							continue;
						if (length(ob.type)) {
							typed++;
							if (is_real_outbound_type(ob.type) && length(ob.server))
								real_nodes++;
						}
						if (length(ob.protocol))
							protocolled++;
					}

					if (typed > 0)
						return { format: 'sing-box', nodes: real_nodes };

					if (protocolled > 0)
						return { format: 'v2ray-config', nodes: 0, unusable: true };

					/* 空 outbounds 或字段都不认识：当作空壳，不可用。 */
					return { format: 'sing-box(no-node)', nodes: 0, unusable: true };
				}
				if (type(parsed.proxies) === 'array')
					return { format: 'clash-json', nodes: length(parsed.proxies) };
				if (type(parsed.servers) === 'array')
					return { format: 'sip008', nodes: length(parsed.servers) };
				/* 顶层就是单节点（少数机场这么给） */
				if (parsed.type && parsed.server)
					return { format: 'sing-box', nodes: 1 };
			}
			if (type(parsed) === 'array') {
				let n = 0;
				for (let item in parsed)
					if (type(item) === 'object' && (item.type || item.server))
						n++;
				return { format: 'node-array', nodes: n };
			}

			return null;
		}

		/* Clash / mihomo YAML */
		if (match(s, /(^|\n)\s*proxies\s*:/) || match(s, /(^|\n)\s*proxy-groups\s*:/)) {
			/* 只数 `proxies:` 段里的条目。以前数整篇所有 `- {name: …}`：
			   proxy-groups 也是这个形状，于是 iKuuu（46 节点 + 11 组）在
			   日志里被报成「57 个节点」，用户以为多出一批节点没过滤
			   （2026-12-19 237 现场）。 */
			let n = 0, in_proxies = false;
			for (let line in split(s, '\n')) {
				if (match(line, /^proxies\s*:/)) {
					in_proxies = true;
					continue;
				}
				if (in_proxies && match(line, /^[A-Za-z0-9_-]+\s*:/))
					break;
				if (in_proxies && match(trim(line), /^-\s*\{?\s*(name|type)\s*:/))
					n++;
			}
			return { format: 'clash-yaml', nodes: n };
		}

		/* 节点 URI 列表（每行一条 xxx://）—— v2rayN / Shadowrocket / Quantumult
		   等客户端导出的就是这种，v2rayN 的订阅再多套一层 base64。
		   只认「已知的代理协议」：正文里常见的机场官网链接（https://…）、
		   公告里的 http 地址都不是节点，把它们算进来会得到假节点数、还会让
		   「只有公告没有节点」的正文被误判成可用。 */
		const known_schemes = /^(vmess|vless|trojan|ss|ssr|hysteria|hysteria2|hy2|tuic|anytls|socks|socks5):\/\//i;
		let proxy_uris = 0;
		for (let line in split(s, '\n')) {
			line = trim(line);
			if (length(line) && match(line, known_schemes))
				proxy_uris++;
		}
		if (proxy_uris > 0)
			return { format: 'uri-list', nodes: proxy_uris };

		return null;
	};

	/* 明文优先，其次 base64 解出来的。两份都认不出 → 拒绝写种子。 */
	const direct = classify(text);

	if (direct != null && direct.nodes > 0)
		return { format: direct.format, ok: true, nodes: direct.nodes };

	const viaBase64 = (decoded != null) ? classify(decoded) : null;

	if (viaBase64 != null && viaBase64.nodes > 0)
		return { format: 'base64-' + viaBase64.format, ok: true, nodes: viaBase64.nodes };

	/* 认得格式但一个节点都没有（空壳配置 / v2ray 客户端配置）：也算不可用。
	   classify() 对这类内容已经标了 unusable 或带了 '(no-node)' 后缀，
	   这里不重复追加。 */
	const with_no_node = function(info) {
		const fmt = info.format || 'unknown';

		if (info.unusable || match(fmt, /\(no-node\)$/))
			return { format: fmt, ok: false, nodes: 0 };

		return { format: fmt + '(no-node)', ok: false, nodes: 0 };
	};

	if (direct != null)
		return with_no_node(direct);
	if (viaBase64 != null)
		return with_no_node({ format: 'base64-' + viaBase64.format,
			unusable: viaBase64.unusable, nodes: 0 });

	return { format: 'unknown', ok: false, nodes: 0 };
}

function detect_subscription_format(body) {
	if (type(body) === 'string') {
		const result = native_body_call('detect-format', body, 'object');
		if (result && type(result.format) === 'string'
		    && ('ok' in result) && ('nodes' in result))
			return result;
		log('订阅格式识别助手不可用，回退 ucode 识别。');
	}
	return detect_format_legacy_ucode(body);
}



/* 按候选顺序逐个 UA 试，第一个「拿到正文且能解析出节点」的成功即停。
 *
 * 判据必须含「能解析出节点」：机场风控时也会 200 返回一个 HTML 说明页，
 * 只看 body 非空会把 403 页面当成功、把垃圾正文写进 provider 种子。
 *
 * 返回 { response, ua, format, nodes, attempts }：
 *   · response —— 成功那次（或全部失败时最后一次）的抓取结果
 *   · ua       —— 成功的 UA（失败时为 null）
 *   · attempts —— 尝试过的 UA 列表，供日志说明
 */
function fetch_subscription_with_ua_probe(url, group_hash) {
	const candidates = subscription_ua_candidates(group_hash);
	const attempts = [];
	let last = null;

	for (let i = 0; i < length(candidates); i++) {
		const ua = candidates[i];
		const response = fetch_with_ua(url, ua);
		const body = response?.body;

		last = response;
		push(attempts, ua);

		if (isEmpty(body)) {
			log(sprintf('UA 探测 %d/%d 失败（未取到正文）%s: %s',
				i + 1, length(candidates), url_log_label(url), ua));
			continue;
		}

		const detected = detect_subscription_format(body);

		if (!detected.ok) {
			log(sprintf('UA 探测 %d/%d 拿到了 %s，但内容不可用 %s: %s',
				i + 1, length(candidates), detected.format, url_log_label(url), ua));
			continue;
		}

		/* 成功：记住这个 UA，下次优先用。 */
		const previous = remembered_subscription_ua(group_hash);

		if (previous !== ua) {
			remember_subscription_ua(group_hash, ua);

			if (isEmpty(previous))
				log(sprintf('订阅 %s 的 UA 「%s」可用（已记住，下次优先使用）。',
					url_log_label(url), ua));
			else
				log(sprintf('订阅 %s 的 UA 从「%s」切换为「%s」（已记住）。',
					url_log_label(url), previous, ua));
		}

		if (i > 0)
			log(sprintf('订阅 %s 在尝试 %d 次失败后，用 UA「%s」成功。',
				url_log_label(url), i, ua));

		return { response: response, ua: ua, format: detected.format,
			nodes: detected.nodes, attempts: attempts };
	}

	return { response: last, ua: null, format: null, nodes: 0, attempts: attempts };
}

/* ==== 自动附加 ?flag=singbox ==== */
/*
 * 机场按 UA 和查询参数决定「给哪种客户端准备节点」。实测（2026-10-28，237）：
 * 同一时刻、同一条订阅，用户填的地址返回 base64、节点较少；追加
 * `?flag=singbox` 之后返回 sing-box 专用 JSON、节点明显更多 ——
 * YU 56→82、PKM 31→37、SNY 11→31、WS 4→9，而 NB 不认这个参数（24→24）。
 * 所以不能无脑加：必须抓两次比一比，**只有确实变多才采用**，机场不认时
 * 原样丢弃，用户无感。
 *
 * 硬约束：**绝不改写 uci 里的 subscription_url**。参数只拼在这一次请求上，
 * 因为 md5(去掉 # 的原始 url) 是节点归属键（节点段 grouphash、provider 的
 * update_id）：改了它，整批节点会重新归属，面板上该机场立刻变成 0/0
 * （0.2.9 第 39 条事故）。界面显示的也就永远是用户自己填的那个地址。
 */

function auto_flag_enabled() {
	if (isEmpty(auto_flag_option))
		return true;

	const value = trim(sprintf('%s', auto_flag_option));

	/* 与 isSectionEnabled() 同一口径：只有明确的关闭值才算关。 */
	if (value === '0' || value === 'false' || value === 'no' ||
	    value === 'off' || value === 'disabled')
		return false;

	return true;
}

function parse_nodes_legacy_ucode(body) {
	let nodes;

	try {
		const parsed = json(body);
		if (type(parsed?.servers) === 'array') {
			nodes = parsed.servers;

			/* Shadowsocks SIP008 format */
			if (nodes[0].server && nodes[0].method)
				map(nodes, (_, i) => nodes[i].nodetype = 'sip008');
		} else if (type(parsed?.proxies) === 'array') {
			nodes = parsed.proxies;
			map(nodes, (_, i) => nodes[i].nodetype = 'mihomo');
		} else if (type(parsed?.outbounds) === 'array') {
			/* 只留真节点条目（selector / urltest / direct / block 等策略条目不是节点）。
			   choose_subscription_body 拿本函数的 length 当「节点数」比较，
			   不过滤会把空壳 JSON 的 3 条策略条目误当 3 个节点（2026-12-18 233 现场）。 */
			nodes = filter(parsed.outbounds, (ob) => type(ob) === 'object' && is_real_outbound_type(ob.type));
			map(nodes, (_, i) => nodes[i].nodetype = 'sing-box');
		} else if (type(parsed) === 'array') {
			nodes = parsed;
			if (nodes[0]?.server && nodes[0]?.method)
				map(nodes, (_, i) => nodes[i].nodetype = 'sip008');
			else if (nodes[0]?.type && nodes[0]?.server)
				map(nodes, (_, i) => nodes[i].nodetype = 'sing-box');
		} else {
			nodes = [];
		}
	} catch(e) {
		nodes = parse_mihomo_yaml(body);
		if (isEmpty(nodes)) {
			nodes = decodeBase64Str(body);
			const decoded_nodes = parse_mihomo_yaml(nodes);
			if (!isEmpty(decoded_nodes))
				nodes = decoded_nodes;
			else
				nodes = nodes ? split(trim(replace(nodes, / /g, '_')), '\n') : [];
		}
	}

	return nodes ?? [];
}

/*
 * 把一份正文解析成节点数组（JSON / YAML / base64 / 纯 URI 都在里面分派）。
 *
 * ⚠️ 探测比较**必须**走这个函数，不能用「数 `"type"` 出现几次」那种粗活。
 * WS 这家机场的 sing-box 格式是个空壳：outbounds 里只有 selector / urltest /
 * direct，**一个节点都没有**，但字面上有 9 个 `"type"`；而它的默认格式
 * （base64）有 4 个真节点。粗数会得出 9 > 4 的假阳，把 4 个节点换成 0 个
 * —— 2026-10-28 真机上就这么翻过一次车。
 */
function parse_subscription_nodes(body) {
	/* 非节点 outbound 的 is_real_outbound_type 过滤已在 Rust parse-subscription 完成。 */
	if (type(body) === 'string') {
		const result = native_body_call('parse-subscription', body, 'array');
		if (result)
			return result;
		log('订阅节点解析助手不可用，回退 ucode 解析。');
	}
	return parse_nodes_legacy_ucode(body);
}

/*
 * 返回 { body, nodes }：nodes 不为 null 表示这份正文已经解析过，调用方直接
 * 复用，别再解析一遍。
 */
function choose_subscription_body(url, body) {
	if (!auto_flag_enabled())
		return { body: body, nodes: null };

	/* 用户自己已经写了 flag 参数：尊重他的选择，既不重复加也不再探测。 */
	if (index(url, 'flag=') >= 0)
		return { body: body, nodes: null };

	/* 已经是 JSON，说明机场按 sing-box 格式给了，通常没必要多抓一次。
	   ★ 小保护（2026-12-05）：主 UA 改为 sing-box 后，有些机场会对 sing-box
	   UA 直接吐 JSON，但那份 JSON 的节点可能被裁得很少（比默认 base64 少）。
	   所以不能一律「是 JSON 就跳过探测」——先解析 JSON 的节点数，若明显偏少
	   （< SMALL_NODE_HINT，机场几乎不会有这么少的节点），仍补一次 ?flag=singbox
	   对比，取多的那份；若 JSON 节点数正常，保持原快路径、不额外发请求。
	   （flag=singbox 是显式要「sing-box 完整格式」，即便默认已是 JSON，它通常
	   仍返回更全的 outbounds，正好用来判定「JSON 是不是被裁过」。） */
	const head = substr(trim(body), 0, 1);
	const looks_json = (head === '{' || head === '[');

	if (looks_json) {
		const json_nodes = parse_subscription_nodes(body);

		if (length(json_nodes) >= SMALL_NODE_HINT)
			return { body: body, nodes: json_nodes };

		/* JSON 但节点偏少：继续走下面的 flag 探测对比。 */
	}

	const separator = index(url, '?') >= 0 ? '&' : '?';
	const flag_url = url + separator + 'flag=singbox';
	const response = fetch_subscription(flag_url, user_agent);
	const alternative = response?.body;

	/* 探测拿不到正文，或与默认正文完全一样：无可换，用默认正文。
	   nodes 传 null 让调用方自行解析一次（与旧行为一致）。 */
	if (isEmpty(alternative) || alternative === body)
		return { body: body, nodes: null };

	const nodes = parse_subscription_nodes(body),
	      alternative_nodes = parse_subscription_nodes(alternative);

	/* 没有变多就当作「这个机场的 sing-box 格式没用」：保留默认正文。
	   用**解析出的节点数**比，不是用正文里 `"type"` 的个数比（见上面）。 */
	if (length(alternative_nodes) <= length(nodes))
		return { body: body, nodes: nodes };

	log(sprintf('订阅「%s」(%s) 默认格式解析出 %d 个节点，自动附加 ?flag=singbox 后 %d 个，本次采用后者；你填写的地址没有被改动。',
		subscription_display_name(url), url_host_part(url),
		length(nodes), length(alternative_nodes)));

	return { body: alternative, nodes: alternative_nodes };
}

/* 把本次成功解析的订阅正文写一份给内核的 remote provider 当「种子」
   （initial_path）。路径必须与 generate_client.uc 的 provider_seed_path()
   逐字一致：`<HP_DIR>/providers/<md5(去掉 # 的 url)>.sub`，两处一旦分叉，
   内核就找不到种子 —— 而没有种子时它会在启动阶段**同步**拉订阅，机场不可达
   就直接 FATAL，整个 sing-box 起不来（provider/remote.go: StartContext）。
   写失败只记日志、不影响订阅更新本身。 */
/* 内核 provider 正文的首行约定（provider/remote.go 的 decodeContent → parseInfo）：
   `upload=..;download=..;total=..;expire=..`。内核自己写缓存时也会在正文前面加这一行
   （remote.go: `content = append([]byte(infoStr+"\n"), content...)`），只是它不把它存进
   bbolt 的 SavedBinary —— 所以流量/到期只能从「内容」里读。
   插件写种子时带上这一行后：重启内核 → loadInitialPath/loadCacheFile → decodeContent
   → parseInfo，**不联网就能还原上次的流量与到期**；不再出现「重启后供应商流量全变 0」。
   （237 现场：重启后 LX/PKM/SNY 的 subscriptionInfo 全 0，只有能立刻拉到头的 NB 有数字。） */
function provider_seed_info_line(info) {
	if (type(info) !== 'object' || isEmpty(info))
		return null;

	let parts = [];
	for (let key in ['upload', 'download', 'total', 'expire']) {
		const value = info[key];
		if (isEmpty(value))
			continue;
		push(parts, sprintf('%s=%s', key, value));
	}

	return length(parts) ? join(';', parts) : null;
}

/* ── 订阅 URL 变更时同步策略组引用（2026-12-06）─────────────────────────────
 *
 * 背景：grouphash = md5(订阅 URL)。用户改了 URL（换 token / 加参数 / 换域名）
 * 之后 hash 就变了，而策略组的 subscription_groups 里存的是**旧 hash**：
 *   · 旧 hash 的节点本轮变成孤儿被删除；
 *   · 新 hash 的节点虽然拉到了，却没有任何策略组引用它；
 *   · generate_client.uc 的 collect_group_nodes 只收「被策略组引用的 hash」下的
 *     节点 → 这个机场的节点**全部不进配置**，面板上整个机场消失。
 * 237 现场（2026-12-06）：LY 改 URL 后 47 个节点全部消失，正是这条链路。
 *
 * ⚠️ 关键：不能「本轮开头快照一次、结尾再快照一次」来比对 —— 用户是先在
 * LuCI 里改好 URL 再点更新的，脚本跑起来时 uci 里已经是新 URL，两次快照
 * 完全一样，永远发现不了变化（第一版就栽在这里，237 实测同步日志一行都没有）。
 *
 * 所以把「上一次成功更新时的 机场名→hash」持久化到 uci 的
 * `subscription_hash_map` 选项里，本轮拿它当「旧值」：
 *   prev_map[名字] = 上次的 hash，cur_map[名字] = 本轮的 hash
 * 两者不同且都非空 → 该机场改过 URL → 把策略组里的 prev 换成 cur。
 * 全部只在内存里算完，最后随主流程一次 uci.commit。 */
function subscription_hash_map_option() {
	return 'subscription_hash_map';
}

/* 从当前 uci 的 subscription_url / subscription_name 算出 { 机场名: hash }。 */
function current_subscription_hash_map() {
	const names = normalize_list(uci.get(uciconfig, ucisubscription, 'subscription_name')) || [];
	const urls = normalize_list(uci.get(uciconfig, ucisubscription, 'subscription_url')) || [];
	const map = {};

	for (let i = 0; i < length(urls); i++) {
		const clean = replace(urls[i] || '', /#.*$/, '');
		if (isEmpty(clean))
			continue;
		const name = trim(names[i] || '');
		if (isEmpty(name))
			continue;
		map[name] = md5(clean);
	}

	return map;
}

/* 读上一轮存下的 { 机场名: hash }；没有/坏了就返回空对象。 */
function previous_subscription_hash_map() {
	const raw = uci.get(uciconfig, ucisubscription, subscription_hash_map_option());

	if (isEmpty(raw))
		return {};

	try {
		const parsed = json(raw);

		if (type(parsed) === 'object')
			return parsed;
	} catch (e) {}

	return {};
}

/* 把策略组里「指向 old_map 中某个机场旧 hash」的引用，换成 new_map 里同名机场
   的新 hash。返回替换次数（0 表示无需改动）。 */
function sync_group_hashes(old_map, new_map) {
	let changed = 0;

	uci.foreach(uciconfig, 'routing_node', (cfg) => {
		const groups = uci.get(uciconfig, cfg['.name'], 'subscription_groups');
		if (type(groups) !== 'array' || !length(groups))
			return null;

		let dirty = false;
		const next = [];

		for (let h in groups) {
			let replaced = null;

			/* 这个 hash 是不是某个机场「改 URL 前」的旧值？ */
			for (let name in old_map) {
				if (old_map[name] !== h)
					continue;
				const fresh = new_map[name];
				/* 新旧相同（URL 没变）或新值缺失（该机场本轮被删了）→ 不动 */
				if (isEmpty(fresh) || fresh === h)
					break;
				replaced = fresh;
				break;
			}

			if (replaced === null) {
				push(next, h);
				continue;
			}

			/* 去重：新 hash 可能已经在列表里（用户手动加过） */
			if (!~index(next, replaced))
				push(next, replaced);
			dirty = true;
			changed++;
			log(sprintf('订阅地址变了：分组 %s 现在用 %s（原来是 %s）。',
				cfg.label || cfg['.name'], substr(replaced, 0, 8), substr(h, 0, 8)));
		}

		if (dirty)
			uci.set(uciconfig, cfg['.name'], 'subscription_groups', next);

		return null;
	});

	return changed;
}
/* 把 provider 种子正文按「订阅页同一套」关键词过滤（2026-12-19 237 现场）。
 *
 * 为什么必须在这里做：uci 节点在解析阶段已经按 filter_check() 过滤（iKuuu
 * 46 个里丢掉 7 个「免费-日本」），但种子/镜像此前写的是机场**原始正文**；
 * Clash YAML 在 filter_sub.uc 里又是原样透传，于是面板 provider 仍是 46 个，
 * zashboard 照样显示被拉黑的节点 —— uci、种子、镜像三处口径不一致。
 * 这里直接复用 filter_sub.uc（与 update_provider_mirror.sh 完全同一条命令），
 * 保证三处过滤结果一致，且格式（base64 包装）与内核从镜像取到的内容相同。
 *
 * 返回 { body, empty, failed }：
 *   empty  = 过滤后一条不剩 → 调用方保留旧种子（不能写 0 节点，内核会
 *            `no servers found` 后整个退出）
 *   failed = 助手无输出（脚本坏了/参数错）→ 调用方按旧行为写原始正文兜底
 */
function filtered_seed_body(body) {
	if (isEmpty(body) || filter_mode === 'disabled' || isEmpty(filter_keywords))
		return { body: body, empty: false, failed: false };

	const stamp = sprintf('%d', time()),
	      body_tmp = sprintf('%s/.seed-body.%s', RUN_DIR, stamp),
	      kw_tmp = sprintf('%s/.seed-kw.%s', RUN_DIR, stamp),
	      out_tmp = sprintf('%s/.seed-out.%s', RUN_DIR, stamp),
	      kw_text = type(filter_keywords) === 'array'
	              ? join('\n', filter_keywords)
	              : sprintf('%s', filter_keywords);

	try {
		writefile(body_tmp, body);
		writefile(kw_tmp, kw_text + '\n');
	} catch (e) {
		system('rm -f ' + shellQuote(body_tmp) + ' ' + shellQuote(kw_tmp));
		return { body: body, empty: false, failed: true };
	}

	system(sprintf('cd %s && ucode -S filter_sub.uc %s %s %s > %s 2>/dev/null',
		shellQuote(HP_DIR + '/scripts'), shellQuote(body_tmp),
		shellQuote(filter_mode === 'whitelist' ? 'whitelist' : 'blacklist'),
		shellQuote(kw_tmp), shellQuote(out_tmp)));

	let out = readfile(out_tmp);
	system('rm -f ' + shellQuote(body_tmp) + ' ' + shellQuote(kw_tmp) + ' ' + shellQuote(out_tmp));

	out = trim(out || '');
	if (out == '__HP_FILTER_EMPTY__')
		return { body: '', empty: true, failed: false };
	if (out == '')
		return { body: body, empty: false, failed: true };
	return { body: out, empty: false, failed: false };
}

function write_provider_seed(group_hash, body, info) {
	if (isEmpty(group_hash) || isEmpty(body))
		return;

	const filtered = filtered_seed_body(body);
	if (filtered.empty) {
		log(sprintf('订阅 %s 的节点全部被关键词过滤掉，provider 种子保留上一份不覆盖。',
			substr(group_hash, 0, 8)));
		return;
	}
	if (filtered.failed)
		log(sprintf('订阅 %s 的关键词过滤助手无输出，provider 种子按原始正文写入（本轮未过滤）。',
			substr(group_hash, 0, 8)));
	body = filtered.body;

	const dir = HP_DIR + '/providers',
	      path = sprintf('%s/%s.sub', dir, group_hash),
	      info_line = provider_seed_info_line(info),
	      payload = info_line ? info_line + '\n' + body : body;

	system(`mkdir -p ${dir}`);

	try {
		writefile(path, payload);
	} catch (e) {
		log(sprintf('写入 provider 种子 %s 失败：%s', path, trim(sprintf('%s', e))));
		return;
	}

	/* 回读校验：写了一半/被磁盘写满时，内核会拿这份残缺正文去解析，
	   表现为 provider 0 节点 → 「no servers found」→ 服务起不来。 */
	const check = readfile(path);
	if (isEmpty(check) || length(check) !== length(payload))
		log(sprintf('provider 种子 %s 疑似被截断（%d/%d 字节）；内核启动时可能回退为自行抓取。',
			path, length(check ?? ''), length(payload)));
}

/* ── 正文指纹：内容未变就跳过解析与写 uci ────────────────────────────────────
 *
 * 借鉴 Passwall（subscribe.lua `old_md5 == new_md5` 时「没有变化，无需更新」）：
 * 定时任务与「更新全部」每轮都把 6 个机场的正文重新解析、逐节点 diff、重写
 * uci，即便机场这轮返回的是一模一样的正文。对「机场侧 10 分钟窗口内反复
 * 拉同一份缓存」这种场景尤其浪费，且让日志被大量 Skipping duplicate 淹没。
 *
 * 指纹只存「机场实际返回的正文」的 md5（不含 userinfo 首行——流量/到期每轮
 * 都可能变，不能进指纹），文件与种子同目录：<HP_DIR>/providers/<hash>.body.md5。
 *
 * ⚠️ 只在**非手动**触发时跳过。面板单机场「更新」按钮、手动「更新全部」/
 *    终端触发都必须真解析真写入——用户点了按钮却看到「没有变化」、节点没刷新，
 *    会以为功能坏了（这也是 Passwall `not manual_sub` 的用意）。 */
function subscription_body_md5_path(group_hash) {
	return sprintf('%s/providers/%s.body.md5', HP_DIR, group_hash);
}

function read_body_md5(group_hash) {
	return trim(readfile(subscription_body_md5_path(group_hash)) || '');
}

/* 指纹 = 正文 + 过滤配置（模式/关键词）。
   以前只对正文取 md5：用户改了黑名单关键词、机场正文又恰好没变时，
   非手动触发会一直走「正文未变化，跳过解析」—— 新关键词对 uci 与种子
   都不生效，看起来就像「过滤关键词没起作用」（2026-12-19 用户追问）。
   把过滤配置并进指纹，改关键词后第一轮就会重新解析、重写种子。 */
function subscription_body_fingerprint(body) {
	const kw = type(filter_keywords) === 'array'
	         ? join('|', filter_keywords)
	         : sprintf('%s', filter_keywords ?? '');
	return md5(sprintf('%s\n#hp-filter=%s:%s', body, filter_mode ?? '', kw));
}

function write_body_md5(group_hash, body) {
	try {
		writefile(subscription_body_md5_path(group_hash),
			subscription_body_fingerprint(body) + '\n');
	} catch (e) {}
}

function main() {
	cleanup_subscription_info();

	/* 定时任务由 update_crond.sh 先写一个标记文件，这里据此区分触发来源：
	 * 否则日志里只有「Successfully updated subscriptions.」，用户没法判断
	 * 到底是 cron 到点跑了，还是自己点了按钮。 */
	const scheduled = !isEmpty(readfile(RUN_DIR + '/schedule-run') || ''),
	      trigger = cli_source ||
	                (provider_update_id ? '面板单个机场「更新」按钮' :
	                (scheduled ? '定时任务（cron，update_crond.sh）' : '手动（终端/SSH）'));
	log(sprintf('==== 订阅更新开始：来源=%s，共 %d 个订阅 ====', trigger, length(subscription_urls)));

	/* 手动触发必须真解析、真写 uci，不能因「正文没变」而跳过——否则用户点了
	   按钮却看到节点没刷新，会以为功能坏了。判定：面板单机场按钮、或来源里
	   带「手动」（终端/SSH、界面「更新全部」都会带这个词）。cron 与开机自愈
	   不受此约束，可走 MD5 跳过。 */
	const manual_trigger = (provider_update_trigger || match(cli_source, /手动/));

	/* 抓取方式必须在日志开头就能对上：这个开关在 0.2.4 之前是死的，
	   日志里骂「到底走没走代理」根本无从判断。
	   现语义：勾选=只走代理（默认出站/漏网之鱼），不勾=只走直连，二者互斥。 */
	log(sprintf('抓取方式：%s。', proxy_url
		? sprintf('proxy only (%s, default outbound)', proxy_url)
		: 'direct only'));

	/* 全程**不停服务**（用户 0.2.2 定稿）：下载、解析、写 uci 全部成功才在
	 * main() 末尾 stop+start 一次让新节点生效；任何一步失败都在不动服务的
	 * 前提下退出。旧版在下载前就 `init_action('homeproxy','stop')`（所谓
	 * 「绕过自身代理」），失败再 start 回来——更新不成功也会把当前服务断
	 * 一次流，面板上就是「点了更新、代理闪断一下、节点却没变」。 */
	if (proxy_url && !local_proxy_listening(proxy_url)) {
		log(sprintf('仅代理模式：本地代理 %s 未在监听，最多等 15 秒等服务启动。', proxy_url));

		for (let i = 0; i < 15; i++) {
			system('sleep 1');

			if (local_proxy_listening(proxy_url))
				break;
		}

		if (local_proxy_listening(proxy_url))
			log('仅代理模式：本地代理已就绪，继续。');
	}

	let succeeded = 0, failed = 0, failed_groups = {}, unchanged = 0;
	/* 抓取层面就失败的条数（连正文都没拿到），与「拿到正文但解析出 0 节点」
	   区分开：前者在代理模式下几乎总是「代理不可达」，后者才是「节点无效」。
	   收尾那行据此给出可执行的提示（见下方 isEmpty(node_result) 分支）。 */
	let fetch_failed = 0;

	/* 每个机场的最终结果，供末尾「按机场逐条汇总」使用。
	   元素：{ name, result, reason, nodes }
	     result: 'ok' | 'unchanged' | 'failed'
	     reason: 失败时的具体原因（中文，给人看）
	     nodes:  本轮解析出的节点数（失败时为 0）
	   为什么要单独收一份：循环里每个机场的结果散落在多处（continue 有 3 个出口），
	   末尾只凭 succeeded/failed 两个计数回答不了「是哪个机场、为什么」——而
	   用户真正要的就是这个（2026-12-18 现场：6 个订阅报 4 失败，得自己翻
	   30 行日志才能逐个对出来）。 */
	let per_sub_result = [];

	/* 读「上一次成功更新时」存下的 机场名→hash 作为旧值。用户改过订阅 URL 时，
	   策略组里存的还是旧 hash，更新结束后要把它们换成新 hash（见
	   sync_group_hashes）。注意不能在本函数开头现算一次当旧值——那时 uci 里
	   已经是用户改好的新 URL 了，算出来跟结尾一样，永远发现不了变化。 */
	const old_subscription_hashes = previous_subscription_hash_map();

	for (let url in subscription_urls) {
		url = replace(url, /#.*$/, '');
		const groupHash = md5(url);
		node_cache[groupHash] = {};

		/* 本次订阅按协议类型的解析结果计数。机场「某个协议整批没了」时，
		   第一手信息就该是「到底解析出了哪些类型、各几条」，而不是让用户
		   数 uci 里剩几个节点反推——0.2.03 的 vless 事故就是这么绕远的。 */
		const type_tally = {};
		/* P6b：黑名单命中计数与明细（汇总成一行，见节点循环之后）。 */
		let skipped_blacklist = 0;
		let skipped_blacklist_names = [];

		/* 按 UA 顺序探测：记忆 UA → 主 UA → sing-box/mihomo/Clash/v2rayN →
		   备 UA → 浏览器。第一个「拿到正文且能解析出节点」的成功即停，
		   并把该 UA 记下来供下次优先使用（见 fetch_subscription_with_ua_probe）。 */
		const probe = fetch_subscription_with_ua_probe(url, groupHash);
		let response = probe.response;
		let res = response?.body;

		if (isEmpty(res)) {
			/* fetch_subscription() 已按模式逐跳记过原因，这里只收口成一行总失败。
			   新模式：勾选=只走代理、不勾=只走直连，二者互斥，没有「两跳」。
			   429 与 401/403/451 是例外：前者是机场限流，后者是机场按出口 IP
			   直接拒绝（风控），都要单独标出来，别让人误以为是本地网络坏了。 */
			const why = describe_fetch_failure(response);
			const hops = rejected_by_airport(response)
				? (proxy_url ? 'rejected by airport (egress IP / access control), not a local network failure'
				             : 'direct-only, rejected by airport (egress IP / access control), not a local network failure')
				: (rate_limited(response)
					? (proxy_url ? 'throttled by airport (429)' : 'direct-only, throttled by airport (429)')
					: (proxy_url ? 'proxy-only mode' : 'direct-only mode'));

			log(sprintf('从 %s 抓取失败（%s%s）。', url_log_label(url),
				length(hops) ? hops + ': ' : '', why));
			failed_groups[groupHash] = true;
			failed++;
			fetch_failed++;
			push(per_sub_result, {
				name: subscription_display_name(url),
				host: url_host_part(url),
				result: 'failed',
				reason: fetch_failure_reason(response),
				nodes: 0
			});
			continue;
		}

		/* 正文超过采集上限（16 MiB）时会被截断：必须显式告警，否则用户只
		   看到「节点少了」，却不知道是响应太大而不是订阅本身的问题。 */
		if (response.truncated)
			log(sprintf('警告：%s 的响应超过 16 MiB 被截断，节点列表可能不完整。', url_log_label(url)));

		/* 非手动触发且正文 md5 与上次相同：跳过解析与写 uci，沿用现有节点。
		   - 指纹只比「机场返回的正文」，不含 userinfo 首行（流量/到期每轮都可能变）。
		   - 手动/面板按钮触发时 manual_trigger 为真，绝不跳过（用户点了要看到刷新）。
		   - 跳过时 node_cache[groupHash] 仍是空表，下方孤儿清理会走
		     `length(...)===0 → return null` 分支保留旧节点，不会误删。
		   - 但要刷新一次 userinfo（流量/到期），并写回 seed 首行 —— 否则重启后
		     流量显示会停留在上一轮。这里只更新 subinfo，不碰节点。 */
		const body_md5 = subscription_body_fingerprint(res);
		if (!manual_trigger && read_body_md5(groupHash) === body_md5) {
			const info_option = subscription_info_option(url),
			      previous_info = previous_subscription_info(info_option),
			      fresh_info = parse_subscription_userinfo(response.headers);

			if (fresh_info || previous_info) {
				const merged = merge_subscription_info(fresh_info, previous_info);
				merged.updated_at = getTime();
				uci.set(uciconfig, ucisubscription, info_option, sprintf('%.J', merged));
			}

			log(sprintf('订阅「%s」(%s) 正文未变化，跳过解析、沿用现有节点。',
				subscription_display_name(url), url_host_part(url)));
			unchanged++;
			push(per_sub_result, {
				name: subscription_display_name(url),
				host: url_host_part(url),
				result: 'unchanged',
				reason: '正文未变化（内容与上轮相同，无需重新解析）',
				nodes: -1
			});
			continue;
		}

		/* 默认格式（base64 / YAML）常常比 sing-box 专用格式少一批节点。
		   开关打开时按需补抓一次带 ?flag=singbox 的正文，只有**解析出的节点
		   数确实更多**才换用（见 choose_subscription_body）；关掉开关即完全
		   回到旧行为，连这次探测请求都不会发出。 */
		/* 指纹记录的是「默认抓取正文」：choose 可能换用 ?flag=singbox 的正文，
		   若把换用后的正文写进指纹，下一轮拿默认正文来比永远对不上，非手动
		   触发会退化成每轮都重解析。 */
		const fetched_body = res;
		const chosen = choose_subscription_body(url, res);
		res = chosen.body;

		/* chosen.nodes 非 null 表示探测时已经解析过同一份正文，直接复用；
		   否则在这里解析一次。 */
		let nodes = chosen.nodes ?? parse_subscription_nodes(res);

		let count = 0;
		pinned_node_count = 0;
		skipped_quic = [];

		/* 节点解析已迁到 homeproxy-native：一次写入全部条目，Rust 逐条解析后
		   原样返回 config / 日志 / pinned / skipped_quic，顺序与 nodes 一致。
		   任何一步失败都回退旧的 ucode parse_uri，订阅更新不会因为助手缺失而
		   整轮中断。 */
		let native_records = null;
		const native_stamp = sprintf('%d', time()),
		      native_in = sprintf('%s/.parse-nodes-in.%s.%s', RUN_DIR, groupHash, native_stamp),
		      native_out = sprintf('%s/.parse-nodes-out.%s.%s', RUN_DIR, groupHash, native_stamp);
		try {
			writefile(native_in, sprintf('%.J', nodes));
			const native_rc = system(sprintf('%s parse-nodes %s %s %s > %s',
				shellQuote('/usr/bin/homeproxy-native'), shellQuote(native_in),
				sing_features.with_utls ? '1' : '0',
				sing_features.with_quic ? '1' : '0',
				shellQuote(native_out)));
			if (native_rc === 0) {
				const parsed = json(readfile(native_out));
				if (type(parsed) === 'object' && type(parsed.records) === 'array'
				    && length(parsed.records) === length(nodes))
					native_records = parsed.records;
			}
		} catch (e) {}
		system('rm -f ' + shellQuote(native_in) + ' ' + shellQuote(native_out));
		if (!native_records)
			log(sprintf('%s 的节点解析助手不可用，回退 ucode 解析。', url_log_label(url)));

		for (let i = 0; i < length(nodes); i++) {
			const node = nodes[i];
			let config = null;
			if (!isEmpty(node)) {
				if (native_records) {
					const record = native_records[i] || {},
					      record_logs = record.logs || [],
					      record_quic = record.quic || [];
					for (let line in record_logs)
						log(line);
					pinned_node_count += record.pins || 0;
					for (let skipped in record_quic)
						push(skipped_quic, skipped);
					if (!isEmpty(record.error))
						log(sprintf('%s 中有无法解析的节点条目：%s',
							url_log_label(url), trim(sprintf('%s', record.error))));
					config = record.config;
				} else {
					/* 任意一条坏节点（畸形 base64、非预期 JSON 结构、缺字段）都只
					   跳过它自己：解析异常漏出去会让整条订阅中断，用户看到的是
					   「这次更新一个节点都没有」。 */
					try {
						config = parse_uri(node);
					} catch (e) {
						log(sprintf('%s 中有无法解析的节点条目：%s', url_log_label(url), trim(sprintf('%s', e))));
						config = null;
					}
				}
			}
			if (isEmpty(config))
				continue;

			const label = config.label;
			config.label = null;
			const confHash = md5(sprintf('%J', config)),
			      nameHash = md5(label);
			config.label = label;

			if (filter_check(config.label)) {
				/* P6b：黑名单命中不再逐行打日志 —— 机场一轮下发几十个提示
				   节点时，日志会被「Skipping blacklist node」刷满十屏，真正
				   有用的行被淹没。改为计数汇总，明细只留前 5 个名字。 */
				skipped_blacklist++;
				push(skipped_blacklist_names, config.label);
			}
			else if (node_cache[groupHash][confHash] || node_cache[groupHash][nameHash])
				log(sprintf('跳过重复节点：%s。', config.label));
			else {
				if (config.tls === '1' && allow_insecure === '1')
					config.tls_insecure = '1';
				/* ⚠️ 这里**不能**用 isEmpty() 判断「节点有没有声明」：显式
				   packetEncoding=none 归一化后就是空串 ''，而 isEmpty('') 为
				   真 → 全局默认值会把用户的 none 覆盖回 xudp，修改白做。
				   归一函数的契约：null = 没声明、'' = 显式 none，必须分开。
				   也不要再补 `undefined` 判据：ucode 没有这个关键字，
				   模块里读它直接抛 access to undeclared variable。 */
				if (config.type in ['vless', 'vmess'] && config.packet_encoding === null)
					config.packet_encoding = packet_encoding;

				config.grouphash = groupHash;
				push(node_result, []);
				push(node_result[length(node_result)-1], config);
				node_cache[groupHash][confHash] = config;
				node_cache[groupHash][nameHash] = config;

				type_tally[config.type] = (type_tally[config.type] || 0) + 1;
				count++;
			}
		}

		/* 「拿到 M 行、解析出 N 个」之外再给出按协议的明细：用户说「某个协议
		   拉不到」时，这一行直接区分「根本没解析出来」与「解析出来又被过滤
		   掉了」。为排查服务，不要删。 */
		let type_parts = [];
		map(keys(type_tally), (t) => push(type_parts, sprintf('%s=%d', t, type_tally[t])));
		log(sprintf('%s 的节点类型：%s。', url_log_label(url), length(type_parts) ? join(' ', type_parts) : 'none'));

		/* P6b：黑名单汇总一行。前 5 个名字进正文，其余以计数收尾；
		   logview 的错误判定按「error/fail」等关键字，本行不沾这些词，
		   不会被误染成红色。 */
		if (skipped_blacklist > 0) {
			/* ucode 的数组没有成员形式的 slice 方法（那是 JS 的）——2026-12-05
			   现场：在数组上点了 slice 之后，处理到第一个命中黑名单的机场即抛
			   `Type error: left-hand side is not a function`，整轮订阅更新中断。
			   ucode 的正确写法是全局函数 slice(arr, start, len)。 */
			const preview = join('、', slice(skipped_blacklist_names, 0, 5));
			log(sprintf('%s 黑名单过滤跳过 %d 个节点：%s%s。',
				url_log_label(url), skipped_blacklist, preview,
				skipped_blacklist > 5 ? sprintf(' (+%d more)', skipped_blacklist - 5) : ''));
		}

		/* 安全降级必须留痕：这些节点的证书 sing-box 验不了（旧式 CN），只能不验。 */
		if (pinned_node_count > 0)
			log(sprintf('%s 里有 %d 个节点带 pinSHA256：sing-box 无法校验证书（旧版 CN 校验），已对这些节点关闭证书校验。', url_log_label(url), pinned_node_count));

		/* 需要 QUIC 的节点被跳过的原因只有一个：内核不支持，或者内核根本没装
		   （features 读不到任何 tag）。这里一次说清，不再每个节点写两行 ——
		   0.2.12 现场一个机场 18 个 hysteria2 节点产生 36 行噪音，反而把
		   「内核不可用」那句真正有用的话埋掉了。 */
		if (length(skipped_quic)) {
			const quic_why = isEmpty(sing_features.version)
				? '当前内核未安装或读不到版本（不是编译时缺 QUIC）'
				: sprintf('当前内核 %s 未声明 QUIC 支持', sing_features.version);

			log(sprintf('跳过 %d 个需要 QUIC 的节点：%s。装好内核后重新更新订阅即可恢复。明细：%s',
				length(skipped_quic), quic_why, join('、', skipped_quic)));
			skipped_quic = [];
		}

		if (count == 0) {
			log(sprintf('%s 中没有可用节点。', url_log_label(url)));
			failed_groups[groupHash] = true;
			failed++;

			/* 抓到了正文却 0 节点。原因要分三种，按「证据强度」从强到弱判：
			   ① **强判据**：机场自己返回的节点名里明确写了「已过期/续费」——
			      这是直接证据，可以确定地告诉用户「订阅已过期」，并把机场
			      原话摘出来（比任何推断都可信）；
			   ② **启发式兜底**：没有过期关键词，但有节点被黑名单过滤了 ——
			      可能过期、也可能只是「客户端太旧」「剩余流量」这类公告，
			      所以措辞要弱，只说「可能」；
			   ③ 既无关键词、也没过滤：正文本身就没有可解析的节点，
			      属格式/内容问题。
			   为什么要有 ①：以前只看「有没有被过滤」，于是机场返回
			   「❗客户端太旧导致无法显示」时也会被说成「订阅已过期」，
			   用户跑去续费，方向就错了（2026-12-18 用户提出）。 */
			/* 关键词要覆盖机场的真实写法。实机探针（237，2026-12-18）发现
			   「🔗 请到官网续费 🔗」这种中间插字的写法用「请续费」匹配不到，
			   所以「续费」单独成一项（宁可宽一点：只要机场在节点名里提续费，
			   基本就是过期/欠费，而不是「客户端太旧」那类公告）。
			   ⚠️ 刻意**不收**「到期」二字：机场的常规公告常写「到期时间：
			   <日期>」（那是流量/有效期提示，不是过期声明），收进来会把
			   正常公告误报成「已过期」——探针已验证过这个风险。 */
			const expired_re = /已过期|订阅过期|已经过期|过期|续费|expired|renew/i;
			let expired_hit = null;

			for (let nm in skipped_blacklist_names) {
				const s = trim(sprintf('%s', nm ?? ''));
				if (length(s) && match(s, expired_re)) {
					expired_hit = s;
					break;
				}
			}

			let zero_reason;
			if (expired_hit != null)
				zero_reason = sprintf('订阅已过期（机场返回：%s）；请去机场续费后重新更新',
					expired_hit);
			else if (skipped_blacklist > 0)
				zero_reason = sprintf('订阅里没有可用节点：收到 %d 条记录，其中 %d 条被当作「续费/公告」类提示过滤，可能是订阅已过期（正文里没有明确的过期字样，也可能是客户端版本/格式问题）',
					length(nodes), skipped_blacklist);
			else
				zero_reason = sprintf('订阅里没有可用节点：收到 %d 条记录，全部无法解析成本插件支持的协议（检查订阅格式或机场是否改了内容）',
					length(nodes));

			push(per_sub_result, {
				name: subscription_display_name(url),
				host: url_host_part(url),
				result: 'failed',
				reason: zero_reason,
				nodes: 0
			});
		}
		else {
			/* 先解析 userinfo 头，把结果留给下面「种子首行」用；种子本身在信息
			   合并完成后再落盘（见下方 write_provider_seed 的调用点）。 */
			let subscription_info = parse_subscription_userinfo(response.headers);

			const info_option = subscription_info_option(url),
			      display_name = subscription_display_name(url);
			const previous_info = previous_subscription_info(info_option);

			/* 补 userinfo 头这一跳要跟正文走同一条路径（response.via_proxy
			   由 fetch_subscription 标注）：正文是直连拉的、头却去问代理，
			   拿回来的可能根本是另一台出口看到的东西。 */
			if (!subscription_info || !('total' in subscription_info) || !('expire' in subscription_info)) {
				const fallback_headers = wGETHeaders(url, 'clash.meta',
					response.via_proxy === true ? proxy_url : null);
				const fallback_info = parse_subscription_userinfo(fallback_headers);
				if (fallback_info) {
					if (subscription_info)
						log(sprintf('已用 Clash Meta UA 为 %s 补取到订阅流量信息。', display_name));
					else
						log(sprintf('已用 Clash Meta UA 为 %s 取到订阅流量信息。', display_name));
					subscription_info = merge_subscription_info(subscription_info, fallback_info);
				}
			}

			if (!subscription_info) {
				subscription_info = previous_info || {};
				if (length(subscription_info))
					log(sprintf('订阅 %s 没返回流量信息，沿用上次的值。', display_name));
				else
					log(sprintf('订阅 %s 没返回 Subscription-Userinfo 头。', display_name));
			} else {
				if (!('expire' in subscription_info))
					log(sprintf('订阅 %s 返回了流量数据但没有到期时间%s。', display_name,
						previous_info && ('expire' in previous_info) ? '; keeping the previous value' : ''));
				if (!('total' in subscription_info))
					log(sprintf('订阅 %s 返回的流量信息没有总量%s。', display_name,
						previous_info && ('total' in previous_info) ? '; keeping the previous value' : ''));
				subscription_info = merge_subscription_info(subscription_info, previous_info);
			}

			subscription_info.updated_at = getTime();

			/* 种子放在「信息合并完成之后」写，且仍在写 uci 节点之前：
			   ① 正文要在写 uci 之前落盘 —— 即便后面某一步失败，内核启动也不会因为
			      「既无缓存又无种子」去同步拉订阅；
			   ② 首行必须用**最终合并后**的 userinfo（很多机场只有带 Clash Meta UA
			      的第二次请求才返回 subscription-userinfo，用第一次的头会写不出首行，
			      重启后流量就变 0 —— 237 现场 LX/PKM/SNY 就是这样）。
			   内核 loadInitialPath/loadCacheFile → decodeContent → parseInfo 会读首行，
			   因此重启后**不联网**也能还原上次的流量与到期。 */
			/* 写种子前先认格式：认不出（HTML 错误页 / 空壳 / 半截正文）就**不覆盖**
			   上一份好种子，并明确记一行，免得用户只看到「内核起不来」。
			   能认出的格式（sing-box / clash-json / clash-yaml / sip008 /
			   uri-list / base64 包裹）内核都吃得下，原样落盘即可 —— 不必转换成
			   统一 JSON，那样反而会在转换里丢字段（reality / ech / plugin 等）。 */
			const body_format = detect_subscription_format(res);

			if (body_format.ok) {
				write_provider_seed(groupHash, res, subscription_info);
				/* 每轮都记一行「认成了什么格式、几个节点」：用户贴的链接五花八门，
				   出问题时这一行能立刻区分「机场换了格式」和「我们没认出来」。 */
				const filtering = filter_mode !== 'disabled' && !isEmpty(filter_keywords);
				log(sprintf('订阅 %s 正文被识别为 %s（%d 个节点）—— %s交给内核使用。',
					url_log_label(url), body_format.format, body_format.nodes,
					filtering ? '已按关键词过滤，过滤后' : '原样'));
			} else {
				log(sprintf('订阅 %s 的正文是 %s，内核无法使用；保持上一份 provider 种子不变。',
					url_log_label(url), body_format.format));
			}
			uci.set(uciconfig, ucisubscription, info_option, sprintf('%.J', subscription_info));
			/* 正文指纹只在成功解析后写：这样下次同内容的非手动触发才能跳过。
			   放在这里而非抓取后立刻写——解析失败时不落指纹，下一轮该重试。 */
			write_body_md5(groupHash, fetched_body);

			log(sprintf('成功从 %s 拉取 %s / %s 个节点。', url_log_label(url), count, length(nodes)));
			succeeded++;
			push(per_sub_result, {
				name: subscription_display_name(url),
				host: url_host_part(url),
				result: 'ok',
				reason: skipped_blacklist > 0
					? sprintf('已拉取 %d 个节点（另有 %d 个被黑名单过滤）', count, skipped_blacklist)
					: sprintf('已拉取 %d 个节点', count),
				nodes: count
			});
		}
	}

	/* 「本轮一个都没解析」有两种原因，必须区分：
	 *   ① 所有订阅都**抓取失败**（failed 条数 == 订阅总数）→ 真失败，返回 false；
	 *   ② 所有订阅都是「正文未变化，跳过解析」（unchanged 条数 == 订阅总数）→
	 *      这是**成功**：内容没变，无需动 uci/服务。若不特判，会被下面当成
	 *      「no valid node found」返回 false，界面误报失败、cron 记 rc≠0。 */
	if (isEmpty(node_result)) {
		if (unchanged > 0 && failed === 0) {
			log(sprintf('全部 %d 个订阅正文均未变化，保持现有配置（无需重启内核）。', unchanged));
			log('各机场节点数：' + join(' ', map(all_subscription_urls, (u) => {
				const gh = md5(replace(u, /#.*$/, ''));
				let c = 0;
				uci.foreach(uciconfig, ucinode, (cfg) => {
					if (cfg.grouphash === gh)
						c++;
					return null;
				});
				return sprintf('%s=%d', subscription_display_name(u), c);
			})) + '.');
			/* 这条路径也有 uci.set：本轮的 subinfo（流量/到期）和 UA 记忆
			   （fetch_subscription_with_ua_probe 里 remember_subscription_ua）。
			   以前这里直接 return true，没有 commit —— 于是「UA 从 sing-box 换到
			   mihomo」的日志明明写了，配置里却还是旧的（2026-12-18 233 现场：
			   日志 switched to mihomo，uci get 仍是 sing-box）。一次 commit 让它生效。 */
			uci.commit(uciconfig);
			return true;
		}

		log('订阅更新失败：没有可用节点。');

		/* 收尾一行必须能指向「下一步该查什么」。以前无论什么原因都只写
		   「no valid node found」——233 现场（2026-12-18）代理模式下节点服务器
		   TCP 不通，日志前几行明明写着 exit=35 / Connection reset by peer，
		   收尾却说「节点无效」，用户会去机场面板找节点问题，方向就错了。
		   两类失败要分开说：
		     · fetch_failed > 0（连正文都没拿到）→ 网络/代理链路问题；
		     · fetch_failed == 0（拿到正文但解析出 0 个节点）→ 订阅内容问题。 */
		if (fetch_failed > 0) {
			if (proxy_url)
				log(sprintf('全部 %d 个订阅在抓取阶段就失败了：本次勾选了「使用代理更新」，所有请求都从本地代理 %s（默认出站）发出，代理不可达时必然全部失败。请先在「服务状态」确认内核在运行、且默认出站节点可用（可停掉本插件直连同一订阅地址对比，直连能通即说明问题在节点侧）。',
					fetch_failed, proxy_url));
			else
				log(sprintf('全部 %d 个订阅在抓取阶段就失败了：本次为直连模式，请检查本机能否访问该订阅地址（DNS / 出网 / 机场侧风控）。', fetch_failed));
		} else {
			log('订阅地址能访问，但正文里解析不出任何可用节点（订阅内容/格式问题，不是网络问题）。');
		}

		/* 服务从未被停过（见 main() 开头的注释），失败时什么都不用恢复。
		 * 旧版这里要 start 回来，是因为它先前把服务停了。 */
		return false;
	}

	/* 一条都没成功：不动 uci、不动服务。以前这里会照样走到末尾的
	 * stop+start，等于「机场全挂了 / 断网时，把正在正常跑的内核也重启一次」
	 * —— 用户看到的是代理无缘无故断流五秒，节点还一个没变。
	 * 返回 false 让上层给非零退出码：界面据此提示失败，cron 也会在日志里
	 * 留下 rc≠0，而不是被一句 Successfully 糊过去。 */
	if (succeeded === 0) {
		log(sprintf('%d 个订阅全部失败，保持当前配置不变（不重启内核）。', failed));
		return false;
	}

	/* 更新之前这台机器上有几个节点段。用来区分「全新安装第一次拉订阅」
	 * 和「老用户主动把主节点设成禁用」——出厂模板把 main_node 显式写成
	 * 'nil'，跟面板上点「禁用」是同一个值，光看选项本身分不出来。 */
	let nodes_before = 0;
	uci.foreach(uciconfig, ucinode, (cfg) => {
		nodes_before++;
		return null;
	});

	/* 当前配置里**所有**订阅 URL 的 grouphash 集合。注意用 all_subscription_urls
	 * （含本轮抓取失败、节点被 kept 的订阅），而不是只含本轮更新成功者的
	 * subscription_urls —— 否则失败订阅的现存节点会被当成孤儿误删。
	 *
	 * ⚠️ grouphash 的算法必须与写入节点时逐字一致：md5(去掉 #fragment 的 url)，
	 * 见本函数开头 `url = replace(url, /#.*$/, ''); groupHash = md5(url);`。
	 * 两处一旦不一致，这里算出的“合法集合”就和节点上存的 grouphash 对不上，
	 * 会把好节点全当孤儿删光。 */
	/* valid_group_hashes 与 live_hashes 是同一个集合（当前所有订阅 URL 的
	   md5），合并算一次，不再扫两遍。 */
	const valid_group_hashes = {};
	/* 策略组里的「自建节点」伪机场（无 grouphash 节点的整包选择）不是订阅哈希，
	   但必须保留在各组的 subscription_groups 里，不能被下面的过期清理删掉。
	   取值与 client.js / generate_client.uc 的哨兵逐字一致。 */
	valid_group_hashes['self-built'] = true;
	for (let u in all_subscription_urls)
		valid_group_hashes[md5(replace(u, /#.*$/, ''))] = true;

	/* ★ 先同步「改过 URL 的订阅」在策略组里的 hash 引用，再走下面的清理逻辑。
	   顺序很重要：
	     · 先同步 —— 旧 hash 被换成新 hash，新 hash 进了策略组，节点才不会被
	       collect_group_nodes 漏掉；
	     · 后清理 —— 清理只删「不在 valid_group_hashes 里」的幽灵 hash，此时列表
	       里已经没有旧 hash 了，不会把刚换上的新 hash 误删。 */
	try {
		const new_subscription_hashes = current_subscription_hash_map();
		const synced = sync_group_hashes(old_subscription_hashes, new_subscription_hashes);

		if (synced > 0)
			log(sprintf('已把 %d 个策略组的订阅引用同步到新的订阅哈希。', synced));

		/* 把本轮结果存成下一轮的「旧值」。只有本轮真的拿到过订阅信息才写，
		   避免一次全失败把映射冲成空、下次改 URL 时无从比对。 */
		if (length(keys(new_subscription_hashes)))
			uci.set(uciconfig, ucisubscription, subscription_hash_map_option(),
				sprintf('%.J', new_subscription_hashes));

		/* 清掉「订阅 URL 已不存在」的 UA 记忆项（ua_<hash>）。
		   用户换过 URL（换 token / 换域名）后，旧 hash 的 ua_ 记录会一直留在
		   uci 里；改几次 URL 就攒几条，越积越多且永远不会再被用到。
		   只保留当前 subscription_url 列表算出来的 hash 对应的记录。
		   复用上面已算好的 valid_group_hashes，不再重算。 */
		const live_hashes = valid_group_hashes;

		const stale_ua = [];
		const subcfg = uci.get_all(uciconfig, ucisubscription) || {};

		/* ⚠️ ucode 的 `for (let k in obj)` 直接遍历键名，不要再套 keys() ——
		   写成 `for (let k in keys(subcfg))` 会抛
		     Type error: left-hand side is not a function
		   （2026-12-06 现场：整段清理被 catch 吞掉，只剩一行 Failed to sync）。 */
		for (let key in subcfg) {
			if (!match(key, /^ua_[0-9a-f]+$/))
				continue;
			const hash = substr(key, 3);

			if (!(hash in live_hashes))
				push(stale_ua, key);
		}

		if (length(stale_ua))
			log(sprintf('发现 %d 条失效的 UA 记忆待清理：%s',
				length(stale_ua), join(' ', map(stale_ua, (k) => substr(k, 3, 8)))));

		for (let key in stale_ua) {
			/* ⚠️ ucode 的 uci 游标**没有 unset() 方法**，只有 delete()。
			   写成 uci.unset(...) 会抛 `left-hand side is not a function`，
			   整段清理被外层 catch 吞掉、只留下一条 Failed to sync
			   （2026-12-06 现场：Found 1 stale 打出来了，但记录没删掉）。 */
			uci.delete(uciconfig, ucisubscription, key);
			log(sprintf('已清理指向不存在订阅的失效 UA 记忆（%s）。',
				substr(key, 3, 8)));
		}
	} catch (e) {
		log(sprintf('同步策略组订阅哈希失败：%s', trim(sprintf('%s', e))));
	}

	let added = 0, removed = 0;
	const orphan_body_md5_cleaned = {};
	uci.foreach(uciconfig, ucinode, (cfg) => {
		/* Nodes created by the user */
		if (!cfg.grouphash)
			return null;

		/* 订阅 URL 被改过（换 token / 删了重加 / 换镜像）时，旧 URL 的 md5
		 * 会失效，落在旧 grouphash 下的节点既不在本轮 node_cache、也不在
		 * valid_group_hashes —— 它们就是“孤儿节点”。旧逻辑只在
		 * `cfg.grouphash in node_cache` 时处理，孤儿从此永远留在 uci 里：
		 * 面板上显示为无主节点、归属订阅卡片算成 0 个可用（0/xx）、整片变灰。
		 * 这里把这类孤儿直接删除，避免 URL 变更后越攒越多。
		 * 判据二选一都满足才算孤儿：不在本轮缓存、且不在任何现存订阅的合法集合里 */
		if (!(cfg.grouphash in node_cache)) {
			if (!(cfg.grouphash in valid_group_hashes)) {
				/* 该 URL 已被删除/更换：连同它的正文指纹文件一起清掉，
				   否则下次再加回同名 URL 会因「指纹命中」而跳过应有的首次解析。 */
				if (cfg.grouphash && !orphan_body_md5_cleaned[cfg.grouphash]) {
					system('rm -f ' + subscription_body_md5_path(cfg.grouphash));
					orphan_body_md5_cleaned[cfg.grouphash] = true;
				}
				uci.delete(uciconfig, cfg['.name']);
				removed++;
				log(sprintf('移除孤儿节点：%s。', cfg.label || cfg['.name']));
			}
			return null;
		}

		/* Empty object - failed to fetch nodes */
		if (length(node_cache[cfg.grouphash]) === 0)
			return null;

		if (!node_cache[cfg.grouphash] || !node_cache[cfg.grouphash][cfg['.name']]) {
			uci.delete(uciconfig, cfg['.name']);
			removed++;

			log(sprintf('移除节点：%s。', cfg.label || cfg['name']));
		} else {
			/* ⚠️ 必须写「旧键 ∪ 新键」，不能只遍历旧键。
			   旧写法 `map(keys(cfg), ...)` 只遍历 UCI 段里**已有**的键，于是
			   机场给同一节点新增字段时（典型：普通 TLS 改成 reality，多出
			   tls_reality_public_key / tls_reality_short_id / vless_flow /
			   packet_encoding / tls_utls），这些新键永远不会被写进去。
			   结果是 tls_reality 被更新成 '1'，公钥却仍为空 →
			   `sing-box check` 报 `initialize outbound[N]: invalid public_key`
			   → 整个客户端实例起不来、服务停摆。
			   2026-12-21 238 现场：03:00 定时订阅更新后服务再没起来，日志里
			   连续 13 次「检测到客户端配置有误」，就是这个原因。
			   现在先把新键全部写入，再删掉新配置里已不存在的旧键。 */
			const _new = node_cache[cfg.grouphash][cfg['.name']];
			const _seen = {};
			for (let v in keys(_new)) {
				if (substr(v, 0, 1) === '.')
					continue;
				_seen[v] = true;
				uci.set(uciconfig, cfg['.name'], v, _new[v]);
			}
			for (let v in keys(cfg)) {
				if (substr(v, 0, 1) === '.')
					continue;
				if (!(v in _seen))
					uci.delete(uciconfig, cfg['.name'], v);
			}
			_new.isExisting = true;
		}
	});
	for (let nodes in node_result)
		map(nodes, (node) => {
			if (node.isExisting)
				return null;

			const nameHash = md5(node.label);
			uci.set(uciconfig, nameHash, 'node');
			map(keys(node), (v) => uci.set(uciconfig, nameHash, v, node[v]));

			added++;
			log(sprintf('添加节点：%s。', node.label));
		});

	/* 清掉所有 routing_node 分组里指向“已失效订阅”的 grouphash 引用。
	 * subscription_groups 存的是 md5(订阅URL)；URL 一改（换 token / 删了
	 * 重加 / 换镜像），旧 hash 就成了幽灵：分组仍把它列在“从哪些机场导入”
	 * 里，但那个机场已不存在 → 分组导入节点数变 0、面板整片变灰。这里把
	 * 不在 valid_group_hashes 里的 hash 从每个分组的 subscription_groups
	 * 里剔除。保留 subscription_nodes/selected_nodes（它们存的是节点段名，
	 * 孤儿节点已在上面删除，generate_client 会对不存在的节点自然跳过）。 */
	uci.foreach(uciconfig, 'routing_node', (cfg) => {
		const groups = uci.get(uciconfig, cfg['.name'], 'subscription_groups');
		if (type(groups) !== 'array' || !length(groups))
			return null;

		const kept = filter(groups, (h) => (h in valid_group_hashes));
		if (length(kept) === length(groups))
			return null;

		for (let h in groups)
			if (!(h in valid_group_hashes))
				log(sprintf('从分组 %s 移除过期的机场哈希 %s。', cfg.label || cfg['.name'], substr(h, 0, 8)));

		if (length(kept))
			uci.set(uciconfig, cfg['.name'], 'subscription_groups', kept);
		else
			uci.delete(uciconfig, cfg['.name'], 'subscription_groups');

		return null;
	});

	uci.commit(uciconfig);

	/* 成功才重启：到这里 uci 已 commit，stop+start 让新节点进内核。服务在
	 * 整个更新过程中一直活着——只有这一处会碰它，且只在成功路径上。 */
	let need_restart = true;

	/* 装完插件、或配置刚从备份里恢复回来，`config` 段可能连 main_node
	 * 这个选项都没有（不是面板上「禁用」的 'nil'，是压根没写）。这种配置
	 * 内核照样起得来，但生成的 client 配置里没有代理出站，表现就是
	 * 「节点全拉到了，流量还是直连」。
	 *
	 * 注意不能拿 main_node 变量来判：第 90 行 `|| 'nil'` 已经把「未设置」
	 * 归一成 'nil'，而 isEmpty('nil') 为真 —— 下面那个 if 会整块跳过，
	 * 自动选节点的逻辑永远跑不到（0.2.5 实测：日志里既没有
	 * 'Main node is gone' 也没有 'No available node'，直接 Restarting）。
	 * 所以这里看 uci 里的原始值。
	 *
	 * 出厂模板把 main_node 写成显式的 'nil'（client.js 里 ListValue 的
	 * default 也是 'nil'，用户一保存表单就会被写进去），所以「选项缺失」
	 * 只覆盖了「从备份恢复的旧配置」这一种情况；全新安装走的是另一条：
	 * 更新前一个节点都没有时，这个 'nil' 只可能是模板/表单默认值 ——
	 * 没节点可选，用户不可能真的选过「禁用」。两种情况都要补。 */
	const declared_main_node = uci.get(uciconfig, ucimain, 'main_node');
	const main_node_missing = (declared_main_node === null || declared_main_node === '');
	const main_node_untouched = (declared_main_node === 'nil' && nodes_before === 0);

	if (routing_mode !== 'custom' && (main_node_missing || main_node_untouched)) {
		let auto_first = null;

		uci.foreach(uciconfig, ucinode, (cfg) => {
			if (auto_first === null)
				auto_first = cfg['.name'];
			return null;
		});

		if (auto_first !== null) {
			uci.set(uciconfig, ucimain, 'main_node', auto_first);
			if (uci.get(uciconfig, ucimain, 'main_udp_node') === null)
				uci.set(uciconfig, ucimain, 'main_udp_node', auto_first);
			uci.commit(uciconfig);
			main_node = auto_first;

			log(main_node_missing
				? sprintf('未设置主节点，自动选择 %s。', auto_first)
				: sprintf('首次导入订阅，自动把 %s 选为主节点。', auto_first));
		}
	}

	if (!isEmpty(main_node)) {
		/* 取第一个 node 段的段名。原先是 `uci.get_first(uciconfig, ucinode)`
		 * —— 但 ucode 的 get_first 签名是 `get_first(config, section,
		 * option)`，语义是「取第一个匹配的 section 里某个 option 的
		 * 值」，只传两个参数取不到段名。这段代码从前一直被上面那个
		 * isEmpty('nil') 挡着没执行过，所以从来没暴露；现在自动选节点会
		 * 走到这里，换成 foreach 取第一条。 */
		let first_server = null;
		uci.foreach(uciconfig, ucinode, (cfg) => {
			if (first_server === null)
				first_server = cfg['.name'];
			return null;
		});
		if (first_server) {
			let main_urltest_nodes;
			if (main_node === 'urltest') {
				main_urltest_nodes = filter(uci.get(uciconfig, ucimain, 'main_urltest_nodes'), (v) => {
					if (!uci.get(uciconfig, v)) {
						log(sprintf('节点 %s 已不存在，从 urltest 列表移除。', v));
						return false;
					}
					return true;
				});
			}

			if ((main_node === 'urltest') ? !length(main_urltest_nodes) : !uci.get(uciconfig, main_node)) {
				uci.set(uciconfig, ucimain, 'main_node', first_server);
				uci.commit(uciconfig);
				need_restart = true;

				log('主节点不存在，切换到第一个节点。');
			}

			if (!isEmpty(main_udp_node) && main_udp_node !== 'same') {
				let main_udp_urltest_nodes;
				if (main_udp_node === 'urltest') {
					main_udp_urltest_nodes = filter(uci.get(uciconfig, ucimain, 'main_udp_urltest_nodes'), (v) => {
						if (!uci.get(uciconfig, v)) {
							log(sprintf('节点 %s 已不存在，从 urltest 列表移除。', v));
							return false;
						}
						return true;
					});
				}

				if ((main_udp_node === 'urltest') ? !length(main_udp_urltest_nodes) : !uci.get(uciconfig, main_udp_node)) {
					uci.set(uciconfig, ucimain, 'main_udp_node', first_server);
					uci.commit(uciconfig);
					need_restart = true;

					log('主 UDP 节点不存在，切换到第一个节点。');
				}
			}
		} else {
			uci.set(uciconfig, ucimain, 'main_node', 'nil');
			uci.set(uciconfig, ucimain, 'main_udp_node', 'nil');
			uci.commit(uciconfig);
			need_restart = true;

			log('没有可用节点，关闭 tproxy。');
		}
	}

	if (need_restart) {
		/* ⚠️ 重启前必须清掉内核的 bbolt 缓存（2026-12-19 现场，238）：
		   内核的 provider 内容**优先从 cache.db 读**，而不是 initial_path。
		   于是「订阅已更新、种子也写对了」之后，面板仍可能显示上一轮的旧节点
		   （实测：SNY 种子已是 6 个真节点、HTTP 镜像也返回真节点，面板却
		   还是 4 个「订阅已过期」伪节点；`grep 您的订阅已过期 cache.db` 命中，
		   说明数据来自缓存）。单独重启**不能**解决，删掉 cache.db 再启动才行。
		   代价：store_selected 的手动选择会一起丢失（内核重启后会按当前
		   配置重新写一份）。这是有意的取舍 —— 「面板显示的节点与实际不符」
		   比「手动选择需要重选一次」严重得多。只在**确实要重启**时清
		   （need_restart 为真 = 本轮真有节点变化），unchanged 那轮不动它。 */
		const cache_path = uci.get(uciconfig, 'cache', 'path') || (HP_DIR + '/cache.db');
		if (lstat(cache_path)) {
			system('rm -f ' + shellQuote(cache_path));
			if (lstat(cache_path))
				log(sprintf('警告：删除内核缓存 %s 失败，面板可能仍显示上一轮的 provider 内容。', cache_path));
			else
				log(sprintf('已清除内核缓存（%s），面板将重新读取刚写入的 provider 种子。', cache_path));
		}

		log('正在重启服务…');
		/* ⚠️ 必须用 restart，不能写成 stop 紧跟 start。每次 init_action 都是
		   一次独立的 /etc/init.d/homeproxy 调用，各自去抢 rc.common 的
		   procd 锁（lock -w，**没有超时**）：只要 procd 触发器、面板或另一个
		   更新任务同时在跑，stop 就会无限等锁。2026-10-28 现场：订阅更新卡在
		   `Restarting service...` 整整 5 分钟不动，`ps` 里 stop 与 start 两个
		   init.d 进程并存，最后只能 kill 掉那个 stop。restart 由 rc.common
		   在**同一个进程**里顺序执行 stop+start（`restart(){ stop; start; }`），
		   只取一次锁，不会自己跟自己抢。 */
		init_action('homeproxy', 'restart');
	}

	/* 这里必须把「总数」写出来。`9 nodes added` 只是本次的增量（机场改名、新增
	   节点），用户读到的却是「怎么就更新出 9 个节点」——0.2.9 现场就是这句被
	   误会成「只更新了 9 个」。总数 + 每个机场各自的条数一起打，"这次到底有
	   多少节点"这个问题就不需要再回来问我一遍。 */
	let total_nodes = 0;
	uci.foreach(uciconfig, ucinode, (cfg) => {
		if (cfg.grouphash)
			total_nodes++;

		return null;
	});

	/* 每个机场现有多少节点：直接数 uci 里的段。
	   ⚠️ 不能数 node_cache —— 往里塞的时候每个节点存了**两份**（confHash 与
	   nameHash 各一份，见 :1882），数出来正好翻倍（YU 48 会报成 96）。 */
	let nodes_per_group = {};
	uci.foreach(uciconfig, ucinode, (cfg) => {
		if (!isEmpty(cfg.grouphash))
			nodes_per_group[cfg.grouphash] = (nodes_per_group[cfg.grouphash] ?? 0) + 1;

		return null;
	});

	let per_subscription = [];
	for (let url in subscription_urls) {
		const group_hash = md5(replace(url, /#.*$/, '')),
		      count = nodes_per_group[group_hash] ?? 0;

		/* 这次没抓到的机场：节点的确是这些，但它们是上一轮留下的 —— 标个
		   kept，免得被读成「这轮刚拉到的」。
		   再带上「上次成功的时间」：机场侧限流/风控（如 403）往往是按时间窗
		   或出口 IP 拦的，只看 (kept) 判断不出「是刚失败一次，还是已经几天没
		   更新成功、数据早就过期」。这里只读已存的 subinfo.updated_at，不改。 */
		let kept_note = '';
		if (failed_groups[group_hash]) {
			const prev = previous_subscription_info(subscription_info_option(url));
			const stamp = prev?.updated_at;
			kept_note = stamp ? sprintf('(kept, last success %s)', stamp) : '(kept, never succeeded)';
		}

		push(per_subscription, sprintf('%s=%d%s', subscription_display_name(url), count, kept_note));
	}

	log(sprintf('新增 %s 个节点、删除 %s 个，共 %d 个节点。',
		added, removed, total_nodes));
	log(sprintf('各机场节点数：%s。', join(' ', per_subscription)));

	/* 分母必须用「订阅总数」而不是 succeeded+failed：
	   正文未变化而跳过的机场既不在 succeeded 也不在 failed，用两者之
	   和会把总数说少（现场 6 个订阅报成 5）。 */
	const total_subs = length(subscription_urls);

	/* 部分失败时不许再说「Successfully」：这句话骗过一次排查——日志写着成功，
	   用户却少了一整个机场的节点。失败数直接写进结论行和完成横幅。
	   「正文未变化跳过」也算正常成功，只是不重复解析，单独点出条数。 */
	if (failed > 0)
		log(sprintf('已更新 %s 个订阅（共 %s 个），%s 个失败（已保留上一轮节点）%s。',
			succeeded, total_subs, failed,
			unchanged > 0 ? sprintf('，另有 %s 个未变化', unchanged) : ''));
	else if (unchanged > 0)
		log(sprintf('订阅更新成功：%s 个有变化，%s 个未变化（跳过重新解析）。',
			succeeded, unchanged));
	else
		log('订阅更新成功。');

	log(sprintf('==== 订阅更新完成：新增 %s 个、删除 %s 个，现有 %d 个订阅节点，共 %d 个订阅%s ====',
		added, removed, total_nodes, total_subs,
		failed > 0 ? sprintf('，其中 %d 个抓取失败', failed) : ''));

	/* ── 按机场逐条汇总（2026-12-18 用户要求）─────────────────────────────
	 * 上面的结论行只说「6 个订阅、4 个失败」，用户要自己翻三十行日志才能对出
	 * 「是哪个机场、为什么失败、是过期还是 403」。这里一次性列清楚：
	 *   · 先列成功（含「正文未变化」），再列失败 —— 失败放最后，便于一眼看到；
	 *   · 每个机场给「名称 + 主机名 + 结果 + 具体原因 + 现有节点数」；
	 *   · 失败原因直接给可行动的结论（已过期 / HTTP 403 / 超时 …），
	 *     不是把 curl 的原始 stderr 再抄一遍（那行前面已经有了）。
	 * 数量以 per_sub_result 为准；它与 succeeded/unchanged/failed 同源，
	 * 不会出现「汇总里 3 条、结论说 4 个失败」这种自相矛盾。
	 *
	 * 单机场（面板上点某个机场的「更新」）也走这里 —— 那条路径是把
	 * subscription_urls 过滤成 1 个再进 main()，所以天然共用同一段汇总。
	 * 只有一个机场时换个标题措辞，免得「各机场结果（共 1）」读起来别扭。 */
	let ok_lines = [], bad_lines = [];
	/* 现有节点数从 uci 里取。先一次性建「显示名 → grouphash」表，
	   避免每个结果都重新扫一遍 subscription_urls（原来是 O(n²)）。 */
	const gh_by_name = {};
	for (let url in subscription_urls)
		gh_by_name[subscription_display_name(url)] = md5(replace(url, /#.*$/, ''));

	for (let r in per_sub_result) {
		const have = nodes_per_group[gh_by_name[r.name]] ?? 0;

		if (r.result === 'failed')
			push(bad_lines, sprintf('  ✗ %s（%s）：失败 — %s；现有 %d 个节点是上一轮留下的',
				r.name, r.host, r.reason, have));
		else
			push(ok_lines, sprintf('  ✓ %s（%s）：正常 — %s；现有 %d 个节点',
				r.name, r.host, r.reason, have));
	}

	if (length(per_sub_result)) {
		if (total_subs <= 1)
			log(sprintf('──── 本次更新的机场结果（%s）────',
				failed > 0 ? '失败' : '成功'));
		else
			log(sprintf('──── 各机场结果（成功 %d / 未变化 %d / 失败 %d，共 %d）────',
				succeeded, unchanged, failed, total_subs));

		for (let line in ok_lines)
			log(line);
		for (let line in bad_lines)
			log(line);
	}

	/* 把本轮每个机场的结论落一份 JSON 状态文件，供调用方（面板单机场更新走
	   update_provider.sh）直接读 —— 它只认得 32 位 hash，要拿「机场名 + 原因」
	   得跨进程传，不能指望它去解析日志文本（那个脚本可能跑在极简 PATH 下，
	   也不该复制一份判断逻辑）。判断只在这里做一次，那边只负责展示。
	   格式：[{ id, name, host, result, reason, nodes }, ...]
	   id 是 md5(去掉 # 的 URL)，与 provider-update-id / grouphash 同一口径。 */
	try {
		let dump = [];
		for (let r in per_sub_result) {
			let gh = null;
			for (let url in subscription_urls) {
				if (subscription_display_name(url) !== r.name)
					continue;
				gh = md5(replace(url, /#.*$/, ''));
				break;
			}
			push(dump, {
				id: gh, name: r.name, host: r.host,
				result: r.result, reason: r.reason,
				nodes: (r.nodes < 0) ? null : r.nodes
			});
		}
		writefile(RUN_DIR + '/subscription-last-result.json', sprintf('%.J\n', dump));
	} catch (e) {
		/* 写不出来不影响更新本身，只影响面板那侧的一句提示。 */
	}

	return true;
}

if (provider_update_id && isEmpty(subscription_urls)) {
	log(sprintf('provider %s 不匹配任何订阅。', provider_update_id));
	exit(1);
}

if (!isEmpty(subscription_urls))
	try {
		if (call(main) === false)
			exit(1);
	} catch(e) {
		log('[致命错误] 更新订阅时出错：');
		log(sprintf('%s: %s', e.type, e.message));
		log(e.stacktrace[0].context);

		/* 异常 ≠ 成功：不重启服务（用户 0.2.2 定稿——更新不成功不得影响
		 * 当前服务）。uci 可能改了一半，但没 commit 的改动不会生效；
		 * 已 commit 的部分（节点增删）会在下次成功更新或手动重载时收敛。
		 * 旧版无条件 stop+start：更新崩了还把正在跑的代理断一次流。 */
		exit(1);
	}
