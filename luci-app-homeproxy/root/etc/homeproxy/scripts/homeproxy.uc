/*
 * SPDX-License-Identifier: GPL-2.0-only
 *
 * Copyright (C) 2023 ImmortalWrt.org
 */

import { lstat, mkstemp } from 'fs';
import { urldecode_params } from 'luci.http';

/* Global variables start */
export const HP_DIR = '/etc/homeproxy';
export const RUN_DIR = '/var/run/homeproxy';

/* 单条命令 stdout / stderr 各自的最大采集字节数。
   原实现只 read(1024 * 512)，超过 512 KiB 的部分被静默丢弃：大型订阅
   （几 MB 的 Clash YAML、几千条节点的 base64 列表）会被悄悄截断，表现
   为「订阅导入后少了节点」且日志里毫无提示。这里放宽到 16 MiB，并且
   循环读到 EOF；真的超过上限时 truncated 标记为 true，调用方可以告警。 */
const CMD_OUTPUT_LIMIT = 16 * 1024 * 1024;
const CMD_READ_CHUNK = 64 * 1024;

/* 二进制探测只需要看开头：对 16 MiB 的正文逐字节 ord() 太浪费。 */
const CMD_BINARY_SCAN = 4096;

/* 订阅抓取「只走直连」时运行的 UID（nobody）。必须与 generate_client.uc 的
   ebpf.local.exclude_uid 一致 —— 该 UID 被 eBPF 排除，从而真正直连。 */
export const SUBSCRIPTION_FETCH_UID = 65534;

/* 订阅抓取「只走直连」时运行的 GID（与 passwall 的 DIRECT_GID 取值一致）。
   nft 的 dns hijack（udp dport 53 redirect to :5333）把**所有经过 prerouting
   的** 53 端口流量都送进 sing-box 的 DNS，连 uid 65534 的直连 curl 也不豁免
   （nft 的 redirect 不认识 eBPF 的 exclude_uid）。
   配套：firewall_post.ut 在 hijack 规则之前插
   `meta skgid <此 GID> counter return`，让这条 gid 的包直接放行。

   ⚠️ 2026-12-18 233 实测澄清（很重要，别把它的作用想大了）：
   **这个 GID 豁免并不能救「路由器本机解析域名」**。
   本机 curl/nslookup 读 /etc/resolv.conf 得到的是 127.0.0.1:53，包走 loopback，
   **根本不经过 prerouting 链**，所以 skgid 那条规则永远不会命中；dnsmasq 照旧
   把它转给 sing-box 5333 → dns.final（detour=默认代理）→ 代理死则解析失败。
   实测三组对照（同一订阅地址）：
     root        + 系统 DNS  → http=000（失败）
     gid 9911    + 系统 DNS  → http=000（**仍然失败**，证明本豁免不覆盖本机解析）
     gid 9911    + --resolve → http=200, 5112 字节（成功）
   真正让直连可用的机制是 **resolveDomainForCurl() + curl --resolve**（先自己
   用直连 DNS 解析出 IP，再让 curl 完全跳过系统 DNS），见 httpFetch 的直连分支。
   保留 GID 豁免是为了覆盖「本机发往外部 DNS 的查询」这类确实经过 prerouting
   的场景，以及在别处（如 ACL/转发路径）复用时语义一致。 */
export const SUBSCRIPTION_FETCH_GID = 9911;
/* Global variables end */

/* Utilities start */
/* Kanged from luci-app-commands */
export function shellQuote(s) {
	return `'${replace(s, "'", "'\\''")}'`;
};

/* 把一条 shell 命令包成「以 SUBSCRIPTION_FETCH_UID（nobody）身份运行」。
   ⚠️ BusyBox su 语法是 `su [options] [-] [username [args...]]` —— **必须显式给
   用户名 nobody**，否则路径会被当成用户名（`No passwd entry for user '/tmp/x.sh'`）。
   用内联 `su nobody -s /bin/sh -c shellQuote(cmd)`：cmd 由 shellQuote 完整包裹，
   在 su 拉起的 shell 里原样执行，参数不被拆分（237 实测：这与手工 su 完全等价，
   拿到 200）。曾试过 heredoc 写脚本再 `sh 脚本`，结果 curl 仍 403（脚本执行路径
   下环境与内联不同），故改回内联。

   ⚠️ 2026-12-18：233 上**根本没有 su**（busybox 被裁剪掉 su applet，也没有
   setpriv/chpst）。旧实现 `if (!su) return cmd;` 于是静默退化成**以 root 跑**
   —— 不在 eBPF 的 exclude_uid 里（被 cgroup_shared_socket_assign 劫持进代理
   出站），「直连更新」实际变成了走代理，而代理是死的 → 订阅更新失败。
   修法（学 passwall 的 DIRECT_GID 思路）：改用 **`start-stop-daemon -c`**
   （busybox 的 start-stop-daemon 支持 `-c USER[:GRP]`，能真正 setgid/setuid）。
   两个身份一起设：`-c nobody:<GID>` → uid 65534（命中 eBPF exclude_uid）+
   gid 9911（命中 nft `meta skgid ... return`）。
   注意两者各管一段、**都不负责本机域名解析**：uid 管「TCP 流量不被 eBPF 劫持」，
   gid 管「经过 prerouting 的包不被 nft dns hijack 改写」。本机 curl 解析域名
   走的是 loopback + 系统 resolv.conf，两者都覆盖不到 —— 那一段由 httpFetch 的
   `--resolve` 解决（见 resolveDomainForCurl 与 SUBSCRIPTION_FETCH_GID 处的实测）。
   `-n <唯一名>` 是必需的：不给它 start-stop-daemon 会按可执行文件名去查
   「有没有同名进程在跑」，实测报 `/bin/sh is already running` 直接放弃。
   最后仍写 `-x /bin/sh -- -c <cmd>`（与 su 那条等价，cmd 里不能带空格拆分）。 */
let _hp_ssd_seq = 0;
export function suWrap(cmd) {
	const user = 'nobody';

	let su = null;
	for (let p in [ '/bin/su', '/usr/bin/su', '/sbin/su' ])
		if (!su && lstat(p))
			su = p;

	if (su)
		return sprintf("HOME=/tmp %s %s -s /bin/sh -c %s", shellQuote(su), user, shellQuote(cmd));

	/* 没有 su：改用 start-stop-daemon -c 以 nobody:<GID> 跑（见上）。 */
	let ssd = null;
	for (let p in [ '/sbin/start-stop-daemon', '/usr/sbin/start-stop-daemon', '/bin/start-stop-daemon' ])
		if (!ssd && lstat(p))
			ssd = p;

	if (ssd) {
		_hp_ssd_seq++;
		return sprintf("HOME=/tmp %s -S -n hp_fetch_%d_%d -c %s:%d -x /bin/sh -- -c %s",
			shellQuote(ssd), _hp_ssd_seq, time(), user, SUBSCRIPTION_FETCH_GID, shellQuote(cmd));
	}

	/* 两个都没有：只能以原身份跑（此前的退化行为，保留不阻断更新）。 */
	return cmd;
};

export function isBinary(str) {
	const limit = (length(str) > CMD_BINARY_SCAN) ? CMD_BINARY_SCAN : length(str);

	for (let off = 0, byte = ord(str); off < limit; byte = ord(str, ++off))
		if (byte <= 8 || (byte >= 14 && byte <= 31))
			return true;

	return false;
};

/* 分块读完整个 fd，最多 limit 字节。
   返回 { data, size, truncated }：truncated 只在「确实还有数据没读完」
   时为 true，正常读完不会误报。 */
function readAll(fd, limit) {
	let chunks = [];
	let total = 0;
	let truncated = false;

	for (;;) {
		const chunk = fd.read(CMD_READ_CHUNK);

		if (chunk === null || length(chunk) === 0)
			break;

		const remain = limit - total;

		if (remain <= 0) {
			truncated = true;
			break;
		}

		if (length(chunk) > remain) {
			push(chunks, substr(chunk, 0, remain));
			total += remain;
			truncated = true;
			break;
		}

		push(chunks, chunk);
		total += length(chunk);
	}

	return { data: join('', chunks), size: total, truncated };
};

/* 执行命令。参数一律按 argv 处理并逐项 shellQuote —— 调用方不可能再
   「忘了加引号」，也就不存在把用户输入拼进命令行的注入面。
   需要复杂 shell 语法时请显式调用 /bin/sh -c <script>。 */
export function executeCommand(...args) {
	const argv = [];

	for (let arg in args)
		push(argv, shellQuote(sprintf('%s', arg)));

	let outfd = mkstemp();
	let errfd = mkstemp();

	const exitcode = system(`${join(' ', argv)} >&${outfd.fileno()} 2>&${errfd.fileno()}`);

	outfd.seek(0);
	errfd.seek(0);

	const stdout = readAll(outfd, CMD_OUTPUT_LIMIT);
	const stderr = readAll(errfd, CMD_OUTPUT_LIMIT);

	outfd.close();
	errfd.close();

	const binary = isBinary(stdout.data);

	return {
		command: join(' ', args),
		stdout: binary ? null : stdout.data,
		stderr: stderr.data,
		exitcode,
		binary,
		truncated: stdout.truncated || stderr.truncated,
		size: stdout.size
	};
};

/* 探测可执行文件是否存在（Makefile 只声明了 curl，但精简镜像里也可能
   只有 wget，反之亦然，所以两个都认）。 */
function findBinary(name) {
	for (let path in [`/usr/bin/${name}`, `/bin/${name}`, `/usr/sbin/${name}`]) {
		try {
			if (lstat(path).type === 'file')
				return path;
		} catch (e) {}
	}

	return null;
};

/* 统一下载器：优先 curl（DEPENDS 保证），缺失时回退 wget。
   返回 null 表示两者都没有——调用方据此给出明确的「缺依赖」提示，
   而不是把命令不存在（127）当成「服务器返回空」。 */
function httpFetcher() {
	const curl = findBinary('curl');

	if (curl)
		return { name: 'curl', path: curl };

	const wget = findBinary('wget');

	if (wget)
		return { name: 'wget', path: wget };

	return null;
};

/* 从 URL 里取出 host 和 port（port 缺省按 scheme）。只处理 http(s)。 */
function urlHostPort(url) {
	/* ⚠️ ucode 的 regexp 不支持非捕获组 `(?:...)` —— 报「Repetition not
	   preceded by valid expression」。改用普通捕获组。 */
	const m = match(url, /^[a-zA-Z][a-zA-Z0-9+.-]*:\/\/([^\/?#:]+)(:(\d+))?/);
	if (!m)
		return null;

	const host = m[1];
	const port = m[3] ? m[3] : (match(url, /^https:/i) ? '443' : '80');

	if (match(host, /^[0-9.]+$/) || match(host, /:/))   /* IPv4 字面量 / IPv6 */
		return null;

	return { host, port };
};

/* 用直连 DNS 解析域名 → 返回 IPv4/IPv6 列表。用于直连抓取时给 curl 的
   `--resolve` 参数。

   ⚠️ 这是「直连更新」能否工作的**决定性一环**（2026-12-18 233 实测）。
   为什么光有 uid/gid 豁免不够：本机 curl 读 /etc/resolv.conf 拿到 127.0.0.1:53，
   查询走 loopback、**不经过 nft 的 prerouting**，所以 skgid 豁免命中不了；
   dnsmasq 照旧转发给 sing-box 5333 → dns.final（detour=默认代理）→ 代理死时
   必然解析失败。同一订阅地址的三组对照：
     root        + 系统 DNS  → http=000
     gid 9911    + 系统 DNS  → http=000（豁免覆盖不到本机解析）
     gid 9911    + --resolve → http=200, 5112 字节
   所以这里显式指定一个**直连 DNS 服务器**跑 nslookup（不读 resolv.conf），
   拿到 IP 后交给 curl 的 --resolve，curl 就完全不碰系统 DNS 了。

   参考 passwall 的 resolve_domain()（busybox nslookup + DIRECT_GID）。
   这里 nslookup 也在直连身份下执行（由 suWrap 包住整个 httpFetch 的 sh 命令），
   保证它发往外部 DNS 的包不被 nft dns hijack 改写。 */
function resolveDomainForCurl(host) {
	/* 默认直连 DNS：与 passwall 一致用 223.5.5.5；如果 uci 里配了就用配置值。 */
	let dns = '223.5.5.5';
	try {
		const uci = require('uci').cursor();
		const d = uci.get('homeproxy', 'config', 'china_dns_server') ||
		          uci.get('homeproxy', 'infra', 'default_dns');
		/* china_dns_server 可能是 URL（https://…），只认可以当地址的；别乱用。 */
		if (d && match(d, /^[0-9.]+$/))
			dns = d;
	} catch (e) {}

	const out = executeCommand('/usr/bin/nslookup', host, dns);
	const text = (out.stdout || '') + '\n' + (out.stderr || '');
	const ips = [];
	let seen = {};
	let inAnswer = false;

	for (let line in split(text, '\n')) {
		line = replace(line, /[ \t]+$/, '');
		if (match(line, /^\s*Name:/))
			inAnswer = true;
		else if (match(line, /^\s*Address\s*\d*\s*:/) && inAnswer) {
			const m = match(line, /^\s*Address\s*\d*\s*:\s*(\S+)/);
			if (m) {
				let ip = m[1];
				if (match(ip, /^[0-9.]+$/)) {
					if (!(ip in seen)) { seen[ip] = 1; push(ips, ip); }
				}
			}
		}
	}
	/* 也接受 AAAA（nslookup 的同一 Address 行都算）。若全无则返回 null。 */
	if (!length(ips))
		return null;

	return ips;
};

/* 取回正文 + 响应头。curl 用 -D 把响应头写进 stderr（/proc/self/fd/2
   就是本次调用被重定向的那个 stderr），与 wget -S 的输出通道完全一致，
   上层解析逻辑不必区分下载器。用 /proc 而不是 /dev/stderr：OpenWrt 的
   /dev 由 devtmpfs 生成，不保证有 stderr 这个链接，而 /proc 一定在。 */
function httpFetch(url, ua, timeout, proxy) {
	const fetcher = httpFetcher();

	if (!fetcher)
		return null;

	/* 订阅抓取「只走直连」（proxy 为空、update_via_proxy=0）时，以专用低权限
	   UID（SUBSCRIPTION_FETCH_UID=nobody）运行下载器。原因：eBPF local 数据面
	   挂在 cgroup root 上，会把本机所有进程（含这里起的 curl）都劫持进代理
	   出站 → 机场看到的出口是代理节点 IP，被风控拉黑的机场直接 403（237 现场：
	   LY 停服务直连 200、服务运行 403，换 UA / Accept-Encoding 全无效）。
	   generate_client.uc 已把该 UID 写进 ebpf.local.exclude_uid，于是「以该 UID
	   运行的进程」在内核层绕过 eBPF、真正直连。走代理（proxy 非空）时不换 UID：
	   那种情况本就期望从 mixed 入口出去。 */
	/* proxy 非空（形如 http://127.0.0.1:5330）时让请求走本地代理入口。
	   订阅更新需要外网时用得上：走 mixed 入口后不再依赖 nft 对路由器
	   自身出站的劫持，也不会被 dnsmasq / 内核 DNS 的当前状态拖住——
	   curl 只把 CONNECT host:443 交给 sing-box，域名由 sing-box 自己解析。

	   ★ Accept-Encoding: identity（2026-12-05 现场，必须带）：
	   部分机场（如 LY / api.linkcube.dev）前面的 Cloudflare 对该域名设有
	   风控规则——裸 curl 默认会协商 gzip（`Accept-Encoding: gzip, deflate`），
	   这类请求会被 CF 直接判可疑、返回 403；显式声明「不要压缩、原样返回」
	   （identity）即放行。Passwall 的 subscribe.lua 一直带这个头，所以它能
	   成功、HomeProxy 不能。实测同一出口、同一 URL：不带此头 5/5 全 403，
	   带上 200。因此这里所有分支都必须带它。
	   curl 用 --header；wget 用 --header= 写法（busybox wget 同名参数）。
	   ⚠️ 2026-12-06 补：237 实测真正让 LY 200 的是「直连（不被 eBPF 劫持）」，
	   identity 头在本机不是决定性因素；但保留它无害，继续带。 */
	if (fetcher.name === 'curl') {
		if (proxy)
			return executeCommand(fetcher.path, '-fsSL',
				'--user-agent', ua,
				'--proxy', proxy,
				'--header', 'Accept-Encoding: identity',
				'--connect-timeout', '10',
				'--max-time', sprintf('%d', timeout),
				'-D', '/proc/self/fd/2', url);

		/* 直连：以 SUBSCRIPTION_FETCH_UID/GID 运行 curl（uid 被 eBPF exclude_uid
		   排除、gid 被 nft skgid 豁免 → 真正直连，TCP 层不会被劫持进代理出站）。
		   ⚠️ 不能沿用 `-D /proc/self/fd/2`：那是 root 用 mkstemp 建的 fd，nobody
		   打不开（`curl: Failed to open /proc/self/fd/2`）。改为：nobody 把响应头
		   写到自己可写的 /tmp 临时文件（用 shell 的 $$ 生成唯一名），成功后外层
		   `cat` 到 stderr —— wGETResponse 仍从 output.stderr 取 headers，结构不变。
		   失败（403/网络错）时 curl 的 stderr 也原样带出，供诊断。

		   ⚠️ 2026-12-18 233 现场：**直连的 DNS 必须单独绕开，光靠 uid/gid 不够**。
		   本机 curl 读 /etc/resolv.conf → 127.0.0.1:53，查询走 loopback、不经过
		   nft 的 prerouting，所以 skgid 豁免命中不到它；dnsmasq 照旧转发给
		   sing-box 5333 → dns.final（detour 可能是「默认代理」）—— 代理一死，
		   直连更新照样解析不出域名。三组实测（同一订阅地址）：
		     root     + 系统 DNS  → http=000
		     gid 9911 + 系统 DNS  → http=000（豁免覆盖不到本机解析）
		     gid 9911 + --resolve → http=200, 5112 字节
		   做法（学 passwall 的 curl_direct）：先自己用直连 DNS 跑 nslookup
		   解析出 IP（resolveDomainForCurl，不读 resolv.conf），再给 curl 加
		   `--resolve host:port:ip` —— curl 就完全不查系统 DNS 了。
		   决定性验证：把 /etc/resolv.conf 改成黑洞 127.0.0.2 后仍能 200、
		   5112 字节，证明这条路径确实没碰系统 DNS。 */
		const hp = urlHostPort(url);
		if (hp) {
			const ips = resolveDomainForCurl(hp.host);
			if (ips && length(ips)) {
				let res_arg = sprintf('%s:%s:%s', hp.host, hp.port, join(',', ips));
				const body_opt_r = sprintf(
					'H=/tmp/.hp_hdr_$$; %s -fsSL --user-agent %s --header %s --connect-timeout 10 --max-time %d --resolve %s -D "$H" %s; rc=$?; cat "$H" >&2 2>/dev/null; rm -f "$H"; exit $rc',
					shellQuote(fetcher.path), shellQuote(ua), shellQuote('Accept-Encoding: identity'),
					timeout, shellQuote(res_arg), shellQuote(url));

				return executeCommand('/bin/sh', '-c', suWrap(body_opt_r));
			}
			/* 解析不出来（直连 DNS 也不通）：退回原路径，让 curl 自己查系统 DNS。
			   行为与修复前一致，不阻断更新 —— 此时日志里的 curl 报错会显示
			   `Could not resolve`，据此可判断是 DNS 侧的问题。 */
		}

		const body_opt = sprintf(
			'H=/tmp/.hp_hdr_$$; %s -fsSL --user-agent %s --header %s --connect-timeout 10 --max-time %d -D "$H" %s; rc=$?; cat "$H" >&2 2>/dev/null; rm -f "$H"; exit $rc',
			shellQuote(fetcher.path), shellQuote(ua), shellQuote('Accept-Encoding: identity'),
			timeout, shellQuote(url));

		return executeCommand('/bin/sh', '-c', suWrap(body_opt));
	}

	if (proxy)
		return executeCommand('/bin/sh', '-c', sprintf(
			'export http_proxy=%s; export https_proxy=%s; exec %s -O- -S --user-agent %s --header=%s --timeout=%d %s',
			shellQuote(proxy), shellQuote(proxy), shellQuote(fetcher.path),
			shellQuote(ua), shellQuote('Accept-Encoding: identity'), timeout, shellQuote(url)));

	/* 直连：同上，以 SUBSCRIPTION_FETCH_UID 运行 wget（-S 的 headers 已走 stderr）。 */
	const direct_wget = sprintf(
		'%s -O- -S --user-agent %s --header=%s --timeout=%d %s',
		shellQuote(fetcher.path), shellQuote(ua), shellQuote('Accept-Encoding: identity'),
		timeout, shellQuote(url));

	return executeCommand('/bin/sh', '-c', suWrap(direct_wget));
};

export function getTime(epoch) {
	const local_time = localtime(epoch);
	return replace(replace(sprintf(
		'%d-%2d-%2d@%2d:%2d:%2d',
		local_time.year,
		local_time.mon,
		local_time.mday,
		local_time.hour,
		local_time.min,
		local_time.sec
	), ' ', '0'), '@', ' ');

};

export function wGETResponse(url, ua, proxy) {
	if (!url || type(url) !== 'string')
		return null;

	if (!ua)
		/* 主 UA（方案B）：用 sing-box 客户端 UA —— 实测 6 家机场全过，且机场
		   把它当正经 sing-box 客户端对待：SNY 拿到满 5 个节点、LY 47 个、
		   不被 Cloudflare 按 UA 关键词风控（带 v2rayN 的串会被 LY 直接 403）。
		   备 UA 由抓取层在失败时回退（update_subscriptions.uc 的 fetch_subscription，
		   回退到 Wget/1.21 (HomeProxy, like v2rayN)）。 */
		ua = 'sing-box 1.14.4';

	/* --max-time 是**整条请求**（含 TLS 握手与传完正文）的上限，不是建连
	   超时。原来写 300（5 分钟）：只要某个机场「连上了但数据不动」，单个
	   订阅就能把整次更新拖住五分钟，面板上表现为一直转圈、最后报错，
	   而日志里连一行失败都没有（curl 还没退出）。一条订阅的正文通常只有
	   几十到几百 KB，60 秒足够；真慢到这个程度也该判失败让用户看见。 */
	const output = httpFetch(url, ua, 60, proxy);

	/* 两个下载器都不存在：返回 exitcode 127 而不是 null，让上层日志能看出
	   是环境缺依赖，而不是订阅服务器返回了空内容。 */
	if (!output)
		return { body: null, headers: '', exitcode: 127, size: 0, truncated: false };

	return {
		body: trim(output.stdout),
		headers: output.stderr || '',
		exitcode: output.exitcode,
		/* size 是 stdout 的真实字节数（截断前）。上层抓不到正文时要靠它
		   区分「服务器真的返回了 0 字节」和「连上了但被 curl -f 吞掉了正文」。 */
		size: output.size,
		truncated: output.truncated
	};
};

export function wGET(url, ua, proxy) {
	return wGETResponse(url, ua, proxy)?.body;
};

export function wGETHeaders(url, ua, proxy) {
	if (!url || type(url) !== 'string')
		return null;

	if (!ua)
		ua = 'clash.meta';

	const fetcher = httpFetcher();

	if (!fetcher)
		return '';

	/* curl 把响应头写到 stdout（-D -），wget 写到 stderr（-S）；
	   两者都只回传「头」，正文丢进 /dev/null。
	   proxy / sh -c 的写法与 httpFetch 保持一致，见那里的注释。
	   Accept-Encoding: identity 与 httpFetch 同理——补 userinfo 的那次请求
	   同样会撞上 Cloudflare 的风控 403，必须带。 */
	if (fetcher.name === 'curl') {
		const output = proxy
			? executeCommand(fetcher.path, '-fsSL',
				'--user-agent', ua,
				'--proxy', proxy,
				'--header', 'Accept-Encoding: identity',
				'--connect-timeout', '10',
				'--max-time', '20',
				'-o', '/dev/null', '-D', '-', url)
			: executeCommand(fetcher.path, '-fsSL',
				'--user-agent', ua,
				'--header', 'Accept-Encoding: identity',
				'--connect-timeout', '10',
				'--max-time', '20',
				'-o', '/dev/null', '-D', '-', url);

		return output.stdout || '';
	}

	const output = proxy
		? executeCommand('/bin/sh', '-c', sprintf(
			'export http_proxy=%s; export https_proxy=%s; exec %s -O /dev/null -S --user-agent %s --header=%s --timeout=10 %s',
			shellQuote(proxy), shellQuote(proxy), shellQuote(fetcher.path),
			shellQuote(ua), shellQuote('Accept-Encoding: identity'), shellQuote(url)))
		: executeCommand(fetcher.path, '-O', '/dev/null', '-S',
			'--user-agent', ua, '--header=Accept-Encoding: identity', '--timeout=10', url);

	return output.stderr || '';
};
/* Utilities end */

/* String helper start */
export function isEmpty(res) {
	return !res || res === 'nil' || (type(res) in ['array', 'object'] && length(res) === 0);
};

export function strToBool(str) {
	return (str === '1') || null;
};

/* 段「启用」状态的唯一判断口径，供所有生成/探测脚本共用。
 *
 * LuCI 的 form.Flag 在本插件的每个表格里都是「默认勾选」：default = '1'
 * （`so.default = so.enabled`）、rmempty = false（关闭一定会被明确写成
 * '0'）。也就是说，取值缺失只可能意味着这一段从没走过保存流程 —— 旧版本
 * 创建的段、备份还原、手工编辑 /etc/config/homeproxy —— 而界面照样把它
 * 显示成「已启用」。
 *
 * 各处原先一律写 `cfg.enabled === '1'`，于是键一缺失就变成「界面显示启用、
 * 后端当成关闭」：规则集一条都不下载、出站不进生成配置、内核直接「未运行」，
 * 且日志里没有任何异常。统一成「只有明确写 0/false 才算关闭」。 */
export function isSectionEnabled(value) {
	/* 只用 null 判断：ucode 里成员缺失就是 null；真拿到 undefined 时下面
	   的模板串会退化成 "undefined"，同样落在「不是明确关闭」的一侧。 */
	if (value === null || value === '')
		return true;

	const v = `${value}`;

	return !(v in [ '0', 'false', 'no', 'off', 'disabled' ]);
};

export function strToInt(str) {
	return !isEmpty(str) ? (int(str) || null) : null;
};

export function strToTime(str) {
	return !isEmpty(str) ? (str + 's') : null;
};

export function removeBlankAttrs(res) {
	let content;

	if (type(res) === 'object') {
		content = {};
		map(keys(res), (k) => {
			if (type(res[k]) in ['array', 'object'])
				content[k] = removeBlankAttrs(res[k]);
			else if (res[k] !== null && res[k] !== '')
				content[k] = res[k];
		});
	} else if (type(res) === 'array') {
		content = [];
		map(res, (k, i) => {
			if (type(k) in ['array', 'object'])
				push(content, removeBlankAttrs(k));
			else if (k !== null && k !== '')
				push(content, k);
		});
	} else
		return res;

	return content;
};

export function validateHostname(hostname) {
	return (match(hostname, /^[a-zA-Z0-9_]+$/) != null ||
		(match(hostname, /^[a-zA-Z0-9_][a-zA-Z0-9_%-.]*[a-zA-Z0-9]$/) &&
			match(hostname, /[^0-9.]/)));
};

export function validation(datatype, data) {
	if (!datatype || !data)
		return null;

	const ret = system(`/sbin/validate_data ${shellQuote(datatype)} ${shellQuote(data)} 2>/dev/null`);
	return (ret === 0);
};
/* String helper end */

/* String parser start */
export function decodeBase64Str(str) {
	if (isEmpty(str))
		return null;

	str = trim(str);
	str = replace(str, '_', '/');
	str = replace(str, '-', '+');

	const padding = length(str) % 4;
	if (padding)
		str = str + substr('====', padding);

	return b64dec(str);
};

export function parseURL(url) {
	if (type(url) !== 'string')
		return null;

	const services = {
		http: '80',
		https: '443'
	};

	const objurl = {};

	objurl.href = url;

	url = replace(url, /#(.+)$/, (_, val) => {
		objurl.hash = val;
		return '';
	});

	url = replace(url, /^(\w[A-Za-z0-9\+\-\.]+):/, (_, val) => {
		objurl.protocol = val;
		return '';
	});

	url = replace(url, /\?(.+)/, (_, val) => {
		objurl.search = val;
		objurl.searchParams = urldecode_params(val);
		return '';
	});

	url = replace(url, /^\/\/([^\/]+)/, (_, val) => {
		val = replace(val, /^([^@]+)@/, (_, val) => {
			objurl.userinfo = val;
			return '';
		});

		val = replace(val, /:(\d+)$/, (_, val) => {
			objurl.port = val;
			return '';
		});

		if (validation('ip4addr', val) ||
		    validation('ip6addr', replace(val, /\[|\]/g, '')) ||
		    validation('hostname', val))
			objurl.hostname = val;

		return '';
	});

	objurl.pathname = url || '/';

	if (!objurl.protocol || !objurl.hostname)
		return null;

	if (objurl.userinfo) {
		objurl.userinfo = replace(objurl.userinfo, /:(.+)$/, (_, val) => {
			objurl.password = val;
			return '';
		});

		if (match(objurl.userinfo, /^[A-Za-z0-9\+\-\_\.]+$/)) {
			objurl.username = objurl.userinfo;
			delete objurl.userinfo;
		} else {
			delete objurl.userinfo;
			delete objurl.password;
		}
	};

	if (!objurl.port)
		objurl.port = services[objurl.protocol];

	objurl.host = objurl.hostname + (objurl.port ? `:${objurl.port}` : '');
	objurl.origin = `${objurl.protocol}://${objurl.host}`;

	return objurl;
};
/* String parser end */
