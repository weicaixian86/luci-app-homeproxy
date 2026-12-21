#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
#
# 方案 B（provider 过滤镜像）：sing-box 内核的 remote provider 不支持节点过滤
# （fork 的 provider 结构体只有 Outbounds/Endpoints/HealthCheck，无 filter 字段；
# 二进制 strings + 实测双重验证），机场订阅里的「如果/客户端太旧/请到网站…」
# 提示节点会直达面板。本脚本把每个订阅**按导入同一套关键词过滤后**落到回环
# 镜像文件，generate_client.uc 把 provider 的 url 指向
# http://127.0.0.1:8595/<hash>.sub（init.d 起的回环 uhttpd 实例，仅本机可达），
# 内核拉到的永远是过滤后的内容——垃圾节点从源头进不了内核。
#
# 触发点：init.d start_service（生成配置前）、update_crond.sh（订阅定时更新后）、
# update_provider.sh（面板「更新」按钮链路末尾）。
#
# 缓存：镜像文件 mtime 在 1 小时内直接复用（--force 强制刷新），频繁 reload
# 不会反复拉订阅。拉取失败保留旧镜像——provider 至少还有上次的过滤内容可用。
#
# 并发（2026-12-19）：原来是「一个机场抓完才抓下一个」的串行循环，6 个机场
# 全卡超时要 ~90 秒。改为每个机场一个子 shell、最多 PARA 个同时在跑：总耗时
# ≈ 最慢的一批，6 机场实测 12s → 4s。每个子 shell 有独立的临时文件（按
# hash 隔离）和独立的 trap，互不清理对方的文件；写盘仍走「临时文件 + mv」。

export PATH="/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

HP_DIR="/etc/homeproxy"
MIRROR_DIR="$HP_DIR/providers-mirror"
RUN_DIR="${HP_RUN_DIR:-/var/run/homeproxy}"
CONF="homeproxy"
MAX_AGE=3600
PARA=5

FORCE="${1:-}"

log() { logger -t homeproxy "provider-mirror: $*" 2>/dev/null; }

# 删除机场后，镜像/种子/本地副本/正文指纹都还留在 /etc/homeproxy 下；
# 以前只有下次成功更新订阅时才可能清 ua_/subinfo_，这些文件则永远不会清。
# 这里以当前 subscription_url 的 md5 与节点 grouphash 的并集为真源，把不再
# 被任何订阅/节点引用的 32 位十六进制缓存文件删掉（文件名就是 URL 的 md5）。
cleanup_orphan_files() {
	for dir in "$MIRROR_DIR" "$HP_DIR/providers" "$HP_DIR/providers-local"; do
		[ -d "$dir" ] || continue
		for f in "$dir"/*.sub "$dir"/*.body.md5; do
			[ -f "$f" ] || continue
			name="${f##*/}"
			case "$name" in
				*.body.md5) hash="${name%.body.md5}" ;;
				*.sub) hash="${name%.sub}" ;;
				*) continue ;;
			esac
			case "$hash" in
				????????????????????????????????) ;;
				*) continue ;;
			esac
			case "$hash" in
				*[!0-9a-f]*) continue ;;
			esac
			if ! grep -qxF "$hash" "$LIVE_FILE" 2>/dev/null; then
				rm -f "$f" 2>/dev/null && log "清理已删除机场的缓存：$f"
			fi
		done
	done

	for f in "$HP_DIR"/*.sub; do
		[ -f "$f" ] || continue
		hash="${f##*/}"
		hash="${hash%.sub}"
		case "$hash" in
			????????????????????????????????) ;;
			*) continue ;;
		esac
		case "$hash" in
			*[!0-9a-f]*) continue ;;
		esac
		if ! grep -qxF "$hash" "$LIVE_FILE" 2>/dev/null; then
			rm -f "$f" 2>/dev/null && log "清理已删除机场的 uhttpd 缓存：$f"
		fi
	done
}

[ -r "/etc/config/$CONF" ] || { log "配置不可读，跳过。"; exit 0; }
[ -f /lib/functions.sh ] || { log "缺 /lib/functions.sh，跳过。"; exit 0; }

MODE="disabled"
KW_LIST=""
UA="Wget/1.21 (HomeProxy, like v2rayN)"

handle_kw() {
	# 多个关键词条目时用 | 连接；单条目本身已是 官网|剩余|… 形态，两种都对。
	KW_LIST="${KW_LIST:+$KW_LIST|}$1"
}

. /lib/functions.sh
config_load "$CONF"
config_get MODE subscription filter_nodes disabled
config_get AUTO_FLAG subscription auto_flag 1
config_list_foreach subscription filter_keywords handle_kw
config_get UA subscription user_agent "$UA"
config_get MIXED_PORT infra mixed_port 5330
config_get UPDATE_VIA_PROXY subscription update_via_proxy 0

# ── UA 列表：与 update_subscriptions.uc 同一口径 ────────────────────────────
# `subscription.user_agent` 是**分号分隔的列表**（界面说明：从左到右顺序
# 探测，第一个成功即用），不是单个 UA。本脚本原来直接把它整个当 UA 发出去，
# 于是请求头变成
#   User-Agent: sing-box/1.14.4;mihomo/1.18.0;Clash/1.18.0;v2rayN/6.31
# 机场不认识这种拼接值 —— 238 实测：LY 返回 403，镜像永远刷新不了
# （日志只写「订阅拉取失败，保留旧镜像」，看不出是 UA 的问题；而同一个
# 地址用 sing-box/1.14.4 单个 UA 就是 200）。结果 uci 与种子已过滤干净，
# 镜像却停在旧内容，内核 provider 继续显示本该被过滤的节点。
#
# 修法：拆成列表，逐个试到「拿到正文」为止；该机场上次成功的 UA
# （ua_<hash>，由 update_subscriptions.uc 记忆）排第一，与主流程一致。
UA_LIST=""
handle_ua() {
	# 去掉首尾空白；空项跳过。
	local v
	v="$(printf '%s' "$1" | tr -d '\r' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
	[ -n "$v" ] || return 0
	UA_LIST="${UA_LIST:+$UA_LIST|}$v"
}
config_list_foreach subscription user_agent handle_ua
# user_agent 是 option（分号串），config_list_foreach 只对 list 生效，
# 所以还要显式按 ; 拆一次。
if [ -z "$UA_LIST" ] && [ -n "$UA" ]; then
	_old_ifs="$IFS"
	IFS=';'
	for _u in $UA; do
		IFS="$_old_ifs"
		handle_ua "$_u"
		IFS=';'
	done
	IFS="$_old_ifs"
	unset _old_ifs _u
fi
[ -n "$UA_LIST" ] || UA_LIST="Wget/1.21 (HomeProxy, like v2rayN)"

# 浏览器 UA 兜底（与 update_subscriptions.uc 的候选表末尾一致）。
UA_LIST="$UA_LIST|Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

# 直连抓取用的 su（BusyBox 常见 /bin/su 或 /usr/bin/su）。有它才能以 nobody
# 运行 curl、命中 eBPF exclude_uid 真正直连；没有就退化为原 UID。
SU_BIN=""
for _s in /bin/su /usr/bin/su /sbin/su; do
	[ -x "$_s" ] && { SU_BIN="$_s"; break; }
done
unset _s

URLS=""
handle_url() { URLS="$URLS
$1"; }
config_list_foreach subscription subscription_url handle_url

# fetch：先直连；失败走本机 mixed 入站回环代理——内核 provider 的默认出站
# 就是这条链（机场域名常被墙，直连抖动时这条兜底保住镜像刷新）。
# ⚠️ 不能用命令替换 $(fetch_sub ...) 取 body：那会在子 shell 里执行，
# 里面设置的 LAST_UI 不会传回父 shell。改为写文件，调用方从文件读。
# 直连抓取以 nobody 运行，/var/run/homeproxy 是 root 0755，nobody 无法在这里
# 创建 -D 响应头或 -o 正文文件（curl 直接 exit 23，provider 镜像永远刷新失败）。
# 三个抓取中间文件放 /tmp（1777），由 nobody 自己创建；每个机场的抓取子
# shell 有自己的文件（$FETCH_BODY/$FETCH_UI/$hdr 都由调用方按 hash 传入），
# 互不覆盖。
# 按 UA 列表逐个试（该机场上次成功的 UA 由调用方排到最前），
# 但判据不能只是「正文非空」：必须**过滤后仍有节点**才算拿到可用正文。
# 2026-12-21 238 现场（SNY 水牛云）：记住的 Clash/1.18.0 对原地址返回一份
# 合法的 Clash YAML，proxies 里只有 6 条公告/广告伪节点（剩余流量、套餐到期、
# 官网地址……），全部命中黑名单 → filter_sub 输出 __HP_FILTER_EMPTY__；
# 而紧接着的 sing-box/1.14.4 返回 8 个真实节点。旧逻辑拿到 Clash 正文即停，
# 于是每一轮镜像刷新都「黑名单全过滤 → 保留旧镜像」，镜像从 12-20 起再没更新。
# 现在逐个 UA 试过滤结果，过滤为空就继续下一个；只有过滤出节点才停。
# 若所有 UA 都不可用且订阅未显式带 flag=，再按同一顺序抓一次 ?flag=singbox
# （与 update_subscriptions.uc 的自动探测同一口径）。
# 通过全局变量返回：
#   B64_RESULT   filter_sub 的 base64 结果（成功后非空）
#   LAST_UA      命中的 UA
#   RAW_UA       过滤助手无输出时的 UA（旧式透传兜底）
#   PROBE_STATE  0=没有拿到正文 1=拿到过正文但都被过滤空 2=助手无输出 3=成功
fetch_sub() {
	local u="$1"
	local ua_try _old_ifs out
	_old_ifs="$IFS"
	IFS='|'
	for ua_try in $UA_LIST; do
		IFS="$_old_ifs"
		[ -n "$ua_try" ] || { IFS='|'; continue; }
		_fetch_once "$u" "$FETCH_BODY" "$FETCH_UI" "$HDR" "$ua_try"
		if [ -s "$FETCH_BODY" ]; then
			[ "$PROBE_STATE" = "0" ] && PROBE_STATE=1
			out="$(cd "$HP_DIR/scripts" && ucode -S filter_sub.uc "$FETCH_BODY" "$MODE" "$KW_FILE" 2>/dev/null)"
			case "$out" in
				__HP_FILTER_EMPTY__)
					# 过滤生效但一条不剩：换下一个 UA，别就此认定订阅失效。
					;;
				'')
					# 助手异常：留着这份原文做旧式透传兜底，但继续试后面的 UA。
					cp -f "$FETCH_BODY" "$FETCH_BODY.raw" 2>/dev/null
					cp -f "$FETCH_UI" "$FETCH_UI.raw" 2>/dev/null
					RAW_UA="$ua_try"
					PROBE_STATE=2
					;;
				*)
					B64_RESULT="$out"
					LAST_UA="$ua_try"
					PROBE_STATE=3
					break
					;;
			esac
		fi
		IFS='|'
	done
	IFS="$_old_ifs"
}

# 用单个 UA 抓一次。
_fetch_once() {
	local u="$1" FETCH_BODY="$2" FETCH_UI="$3" hdr="$4" ua_try="$5"
	rm -f "$FETCH_BODY" "$FETCH_UI" "$hdr" 2>/dev/null
	# 直连时以 nobody 运行 curl：generate_client.uc 把该 UID 写进 eBPF
	# local.exclude_uid，从而在内核层绕过 eBPF、真正直连（否则 eBPF 把本机
	# 所有进程劫持进代理出站，出口变成代理节点 IP，被风控拉黑的机场 403）。
	# ⚠️ BusyBox su 必须显式带用户名 nobody：`su nobody -s /bin/sh -c '<cmd>'`，
	#    否则 `su -s /bin/sh <路径>` 会把路径当用户名报 No passwd entry。
	# 只有「通过代理更新」走 mixed 端口时才用原身份。
	if [ "$UPDATE_VIA_PROXY" = "1" ]; then
		curl -fsSL -m 20 --compressed -D "$hdr" -x "http://127.0.0.1:${MIXED_PORT:-5330}" -A "$ua_try" "$u" -o "$FETCH_BODY" 2>/dev/null
	else
		if [ -n "$SU_BIN" ]; then
			# URL/UA 不能插值进 su 的 shell 程序：单引号会截断命令，&、$() 等
			# 还会改变语义。位置参数由 su 原样传给子 shell，已在 237 实测
			# 含空格、单引号、& 的三种值均不拆分、不执行。
			HOME=/tmp "$SU_BIN" nobody -s /bin/sh -c \
				'curl -fsSL -m 15 --compressed -D "$1" -A "$2" "$3" -o "$4" 2>/dev/null' \
				sh "$hdr" "$ua_try" "$u" "$FETCH_BODY" 2>/dev/null
		else
			curl -fsSL -m 15 --compressed -D "$hdr" -A "$ua_try" "$u" -o "$FETCH_BODY" 2>/dev/null
		fi
	fi
	if [ -s "$FETCH_BODY" ]; then
		# 从响应头提取 subscription-userinfo（去掉 CR）写到文件
		grep -i '^subscription-userinfo:' "$hdr" 2>/dev/null | head -1 \
			| sed 's/^[Ss]ubscription-[Uu]serinfo:[[:space:]]*//' | tr -d '\r' > "$FETCH_UI" 2>/dev/null
	fi
	rm -f "$hdr" 2>/dev/null
}

mkdir -p "$RUN_DIR" 2>/dev/null
LIVE_FILE="$RUN_DIR/provider-live.$$"
: > "$LIVE_FILE" 2>/dev/null
# 父进程只清 LIVE_FILE；每个机场的临时文件由它自己的子 shell 按 hash 清理。
cleanup_parent() {
	rm -f "$LIVE_FILE" 2>/dev/null
}
trap cleanup_parent EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
printf '%s\n' "$URLS" | while IFS= read -r url; do
	[ -n "$url" ] || continue
	url_clean="${url%%#*}"
	hash="$(printf '%s' "$url_clean" | md5sum 2>/dev/null | cut -d' ' -f1)"
	[ -n "$hash" ] && printf '%s\n' "$hash" >> "$LIVE_FILE"
done

# 还在被节点引用的 grouphash 也不能删：万一面板清理异常、节点暂时还留着，
# 镜像/种子被删会让内核的 provider 直接失效。URL 与节点引用取并集。
handle_node_hash() {
	local g
	config_get g "$1" grouphash
	[ -n "$g" ] && printf '%s\n' "$g" >> "$LIVE_FILE"
}
config_foreach handle_node_hash node
cleanup_orphan_files

if [ -z "$URLS" ]; then
	log "没有配置订阅 URL，跳过。"
	exit 0
fi

mkdir -p "$MIRROR_DIR" "$RUN_DIR" 2>/dev/null

# ── 单机场处理函数：在独立子 shell 里并发执行 ─────────────────────────────
# 所有临时文件路径都含 $hash，不同机场的子 shell 互不覆盖；每个子 shell
# 有自己的 trap，退出时只清自己的文件。返回 0=成功，1=失败（父进程统计）。
handle_airport() {
	local url_clean="$1" hash="$2"
	local mirror="$MIRROR_DIR/$hash.sub"
	local seed="$HP_DIR/providers/$hash.sub"
	local FETCH_BODY="/tmp/.hp_mirror_body.$hash"
	local FETCH_UI="/tmp/.hp_mirror_ui.$hash"
	local HDR="/tmp/.hp_mirror_hdr.$hash"
	local KW_FILE="$RUN_DIR/mirror-kw.$hash"
	local SUBINFO_FILE="$RUN_DIR/mirror-subinfo.$hash"
	local CURRENT_TMP=""

	# 子 shell 自己的 trap：只清自己的临时文件，不碰兄弟进程和父进程的。
	# ⚠️ 不能用「local + 函数」组合：BusyBox ash 在函数里定义的内层函数
	# 不会捕获 local 变量（trap 触发时看到的是同名全局/外层变量，值为空），
	# 临时文件会全部漏清（237 实测）。改成把路径写死进清理函数体，变量只
	# 在函数体内展开一次，与 trap 触发时机无关。
	cleanup_airport() {
		rm -f \
			"/tmp/.hp_mirror_body.$hash" \
			"/tmp/.hp_mirror_body.$hash.raw" \
			"/tmp/.hp_mirror_ui.$hash" \
			"/tmp/.hp_mirror_ui.$hash.raw" \
			"/tmp/.hp_mirror_hdr.$hash" \
			"$RUN_DIR/mirror-kw.$hash" \
			"$RUN_DIR/mirror-subinfo.$hash" \
			"$MIRROR_DIR/$hash.sub.$hash.tmp" \
			"$HP_DIR/providers/$hash.sub.$hash.tmp" \
			"$HP_DIR/providers/$hash.sub.$hash.cmp" \
			"$HP_DIR/$hash.sub.$hash.tmp" \
			"$HP_DIR/providers-local/$hash.sub.$hash.tmp" \
			$CURRENT_TMP 2>/dev/null
	}
	trap cleanup_airport EXIT
	trap 'exit 130' INT
	trap 'exit 143' TERM

	# 修复历史/旧包留下的 0600 镜像文件：uhttpd 以非 root 身份读取时
	# 会直接 403，导致 provider 刷新失败（238 现场）。缓存命中也要修。
	[ -f "$mirror" ] && chmod 644 "$mirror" 2>/dev/null
	[ -f "$HP_DIR/$hash.sub" ] && chmod 644 "$HP_DIR/$hash.sub" 2>/dev/null

	local now mt
	now="$(date +%s 2>/dev/null)"; case "$now" in ''|*[!0-9]*) now=0 ;; esac
	mt="$(stat -c %Y "$mirror" 2>/dev/null)"; case "$mt" in ''|*[!0-9]*) mt=0 ;; esac
	if [ "$FORCE" != "--force" ] && [ "$mt" -gt 0 ] && [ "$now" -gt 0 ] \
	   && [ $((now - mt)) -lt "$MAX_AGE" ]; then
		return 0
	fi

	# 该机场上次成功的 UA（update_subscriptions.uc 记在 ua_<完整32位hash>）
	# 排到最前，与主流程的探测顺序一致：命中率最高，也避免每轮都从列表头重试。
	# ⚠️ 键名必须是完整 32 位 hash：update_subscriptions.uc 的
	#    subscription_ua_option() 返回 'ua_' + group_hash（完整 md5），
	#    这里若截成 16 位会永远查不到（2026-12-20 复查发现）。
	local remembered_ua
	remembered_ua="$(uci -q get "homeproxy.subscription.ua_$hash" 2>/dev/null)"
	if [ -n "$remembered_ua" ]; then
		UA_LIST="$remembered_ua|$UA_LIST"
	fi

	# 关键词文件先写好：UA 探测阶段就要用 filter_sub.uc 判断「过滤后是否
	# 还有节点」，不能只看正文非空（SNY 现场：Clash UA 的 YAML 全是公告/
	# 广告节点，过滤后为 0；同一地址换 sing-box UA 就是 8 个真节点）。
	printf '%s\n' "$KW_LIST" > "$KW_FILE" 2>/dev/null

	B64_RESULT=""
	LAST_UA=""
	RAW_UA=""
	PROBE_STATE=0
	fetch_sub "$url_clean"

	# 所有 UA 在原地址上都过滤不出节点时，自动补一次 ?flag=singbox 再试
	# （与 update_subscriptions.uc 的 choose_subscription_body 同一口径；
	# 用户自己写了 flag= 就不动它，订阅地址也不会被改写）。
	local FLAG_USED=0
	if [ -z "$B64_RESULT" ] && [ "$PROBE_STATE" != "2" ] \
	   && [ "$AUTO_FLAG" != "0" ] && [ "$AUTO_FLAG" != "false" ] \
	   && [ "$AUTO_FLAG" != "no" ] && [ "$AUTO_FLAG" != "off" ] \
	   && [ "$AUTO_FLAG" != "disabled" ]; then
		case "$url_clean" in
			*flag=*)
				;;
			*)
				local flag_url
				case "$url_clean" in
					*\?*) flag_url="$url_clean&flag=singbox" ;;
					*) flag_url="$url_clean?flag=singbox" ;;
				esac
				fetch_sub "$flag_url"
				[ "$PROBE_STATE" = "3" ] && FLAG_USED=1
				;;
		esac
	fi

	if [ -z "$B64_RESULT" ] && [ "$PROBE_STATE" != "2" ]; then
		if [ "$PROBE_STATE" = "1" ]; then
			if [ -f "$mirror" ]; then
				log "$hash: 黑名单把该订阅的节点全部过滤掉了（$MODE 模式），保留上一次的有效镜像不动。若这是「订阅已过期」导致的，面板会继续显示旧节点与上次成功时间。"
			else
				log "$hash: 黑名单把该订阅的节点全部过滤掉了，且此前没有可用镜像 —— 本次不生成镜像（避免内核 provider 0 节点崩溃）。"
			fi
		else
			# 把「试过哪些 UA」写进日志：否则只看到「拉取失败」，
			# 无法判断是网络问题还是 UA 被机场拒（238 现场就是后者）。
			log "$hash: 订阅拉取失败（已按 UA 列表逐个尝试，未取到正文），保留旧镜像（provider 继续用上次的过滤内容）。"
		fi
		rm -f "$KW_FILE" 2>/dev/null
		return 1
	fi

	# 过滤助手对所有正文都没有输出：恢复旧行为，原样透传不过滤。
	if [ -z "$B64_RESULT" ] && [ "$PROBE_STATE" = "2" ]; then
		if [ -s "$FETCH_BODY.raw" ]; then
			cp -f "$FETCH_BODY.raw" "$FETCH_BODY" 2>/dev/null
			cp -f "$FETCH_UI.raw" "$FETCH_UI" 2>/dev/null
		fi
		[ -n "$RAW_UA" ] && LAST_UA="$RAW_UA"
	fi

	local body
	body="$(cat "$FETCH_BODY" 2>/dev/null)"
	if [ -z "$body" ]; then
		log "$hash: 订阅拉取失败（已按 UA 列表逐个尝试，未取到正文），保留旧镜像（provider 继续用上次的过滤内容）。"
		rm -f "$KW_FILE" 2>/dev/null
		return 1
	fi
	[ -n "$LAST_UA" ] && log "$hash: 用 UA「$LAST_UA」取到正文。"
	[ "$FLAG_USED" = "1" ] && log "$hash: 原地址各 UA 过滤后均无可用节点，自动附加 ?flag=singbox 后取到可用正文。"

	# 流量/到期（userinfo）优先用 fetch_sub 从订阅 HTTP 响应头抓到的
	# subscription-userinfo（init.d 启动前会删旧缓存，不能依赖缓存文件）。
	local ui
	ui="$(cat "$FETCH_UI" 2>/dev/null)"
	case "$ui" in
		upload=*|download=*|expire=*|total=*) ;;
		*) ui="" ;;
	esac
	if [ -z "$ui" ] && [ -f "$seed" ]; then
		# 回退 1：旧缓存首行（手动刷新场景，缓存还在）
		local seed_ui
		seed_ui="$(head -n 1 "$seed" 2>/dev/null)"
		case "$seed_ui" in
			upload=*|download=*|expire=*|total=*) ui="$seed_ui" ;;
		esac
	fi
	if [ -z "$ui" ]; then
		# 回退 2：插件自己存的 subinfo_<hash16>（update_subscriptions.uc 抓到的
		# 真实流量）。很多机场只有带 Clash-Meta UA 的那次请求才返回
		# subscription-userinfo，单次抓取拿不到；UCI 里的这份是持久化的，
		# 用它兜底可保证面板流量/到期不会因一次抓取缺失而变成 0
		# （238 现场：PKM 首行缺失 → 供应商卡片流量显示 0）。
		local subinfo
		subinfo="$(uci -q get "homeproxy.subscription.subinfo_$(printf '%s' "$hash" | cut -c1-16)")"
		if [ -n "$subinfo" ]; then
			printf '%s' "$subinfo" > "$SUBINFO_FILE" 2>/dev/null
			ui="$(cd "$HP_DIR/scripts" && ucode -S -e '
import { readfile } from "fs";
let j = null;
try { j = json(readfile(ARGV[0]) || ""); } catch (e) { j = null; }
if (j && (j.total || j.download || j.expire))
	printf("upload=%s;download=%s;total=%s;expire=%s",
		j.upload ?? 0, j.download ?? 0, j.total ?? 0, j.expire ?? 0);
' "$SUBINFO_FILE" 2>/dev/null)"
			rm -f "$SUBINFO_FILE" 2>/dev/null
			case "$ui" in
				upload=*) ;;
				*) ui="" ;;
			esac
		fi
	fi

	# 解码/过滤/编码已在 fetch_sub 的 UA 探测阶段完成（同一套 ucode helper；
	# 哨兵 __HP_FILTER_EMPTY__ 表示过滤生效但一条不剩，已在那里决定继续换
	# UA / 自动 ?flag=singbox / 保留旧镜像）。这里只取结论。
	rm -f "$KW_FILE" 2>/dev/null
	local b64="$B64_RESULT"

	if [ -z "$b64" ]; then
		log "$hash: ucode 过滤助手无输出，原样透传不过滤。"
		CURRENT_TMP="$mirror.$hash.tmp"
		{ [ -n "$ui" ] && printf '%s\n' "$ui"; printf '%s\n' "$body"; } > "$CURRENT_TMP" 2>/dev/null
		if ! mv "$CURRENT_TMP" "$mirror" 2>/dev/null; then
			log "$hash: 无法写入镜像 $mirror，保留旧文件。"
			rm -f "$CURRENT_TMP" 2>/dev/null
			return 1
		fi
		chmod 644 "$mirror" 2>/dev/null || log "$hash: 警告：无法把镜像权限设为 644。"
		return 0
	fi

	# 写两处：
	#   ① providers-mirror/<hash>.sub —— provider url（127.0.0.1:8595）拉取用
	#   ② providers/<hash>.sub —— provider 的 initial_path 缓存。内核启动优先
	#      读缓存，若这里还是旧的未过滤内容，垃圾节点就会直达面板；同时缓存
	#      首行的 userinfo 是面板流量/到期的唯一来源，必须保留。
	CURRENT_TMP="$mirror.$hash.tmp"
	{
		[ -n "$ui" ] && printf '%s\n' "$ui"
		printf '%s\n' "$b64"
	} > "$CURRENT_TMP" 2>/dev/null
	if ! mv "$CURRENT_TMP" "$mirror" 2>/dev/null; then
		log "$hash: 无法写入镜像 $mirror，保留旧文件。"
		rm -f "$CURRENT_TMP" 2>/dev/null
		return 1
	fi
	chmod 644 "$mirror" 2>/dev/null || log "$hash: 警告：无法把镜像权限设为 644。"
	CURRENT_TMP=""

	mkdir -p "$HP_DIR/providers" 2>/dev/null
	# ⚠️ 种子（providers/<hash>.sub）**内容没变就不要重写**（2026-12-18 面板时间戳事故）：
	# 面板「更新于 X 前」取自补丁 004 的 providerInfo —— 它把 updatedAt 覆盖成这个
	# 种子的 **mtime**（见 tools/sing-box-patches/004 的注释）。而本脚本在每次服务
	# 启动（init.d 会 `--force` 跑一遍）都会无条件重写种子，于是 mtime 被刷成
	# 「刚刚」，面板永远显示「更新于 1 分钟前」——**哪怕这个机场已经几天没拉取
	# 成功**（237 现场：SNY 订阅早已过期、日志明确 failed，面板却显示「更新于
	# 17 分钟前」，用户会以为它刚更新成功）。
	# 判据：先把「要写的内容」和「现有种子」逐字节比一次，相同就跳过（mtime 保持
	# 在「上次内容真正变化」的时刻，也就是上次拉取成功）；不同才写。
	# 镜像（providers-mirror/<hash>.sub）不走这个优化：内核从它取内容，重写无害。
	local seed_changed=1 seed_tmp
	if [ -f "$seed" ]; then
		seed_tmp="$seed.$hash.cmp"
		{
			[ -n "$ui" ] && printf '%s\n' "$ui"
			printf '%s\n' "$b64"
		} > "$seed_tmp" 2>/dev/null
		if cmp -s "$seed_tmp" "$seed" 2>/dev/null; then
			seed_changed=0
		fi
		rm -f "$seed_tmp" 2>/dev/null
	fi

	if [ "$seed_changed" != "0" ]; then
		CURRENT_TMP="$seed.$hash.tmp"
		{
			[ -n "$ui" ] && printf '%s\n' "$ui"
			printf '%s\n' "$b64"
		} > "$CURRENT_TMP" 2>/dev/null
		if ! mv "$CURRENT_TMP" "$seed" 2>/dev/null; then
			log "$hash: 无法写入 provider 种子 $seed，镜像已更新但种子保持旧内容。"
			rm -f "$CURRENT_TMP" 2>/dev/null
			return 1
		fi
		CURRENT_TMP=""
	fi

	# ⚠️ **无论是否重写**，都要把种子 mtime 打回「真正的上次成功时间」（2026-12-18 事故的最后一环）。
	# 面板「更新于 X 前」= 种子 mtime（补丁 004），而本脚本每次启动都会重抓订阅，
	# 流量数字每轮都在涨 → 内容几乎必然不同 → 光靠 cmp 守卫挡不住。
	# 做法：从 subinfo_<hash16>.updated_at 取真实时间，`touch -d` 打回去。
	# 实测（238，BusyBox 1.37）：`touch -d "2026-12-13 03:00:12"` 可用，
	# 但**只认空格分隔**（`2026-12-13T03:00:12` 报 invalid date）；subinfo 里
	# 存的正是空格格式。取不到就保持现状（从没成功过的机场没有「上次成功」可显示）。
	local seed_last_success
	seed_last_success="$(uci -q get "homeproxy.subscription.subinfo_$(printf '%s' "$hash" | cut -c1-16)" 2>/dev/null \
		| sed -n 's/.*"updated_at"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')"
	if [ -n "$seed_last_success" ]; then
		touch -d "$seed_last_success" "$seed" 2>/dev/null || \
			log "$hash: 无法把种子时间设回 $seed_last_success（面板可能显示成刚更新）。"
	fi

	# uhttpd docroot（/etc/homeproxy）根也写一份：provider url = /<hash>.sub
	# 直接命中这里。procd 缓存了旧实例参数（docroot 从 providers-mirror 变不回
	# 来），以实际 docroot 为准，确保内核拉到的是过滤后内容。
	CURRENT_TMP="$HP_DIR/$hash.sub.$hash.tmp"
	{
		[ -n "$ui" ] && printf '%s\n' "$ui"
		printf '%s\n' "$b64"
	} > "$CURRENT_TMP" 2>/dev/null
	if ! mv "$CURRENT_TMP" "$HP_DIR/$hash.sub" 2>/dev/null; then
		log "$hash: 无法写入 uhttpd 根目录副本 $HP_DIR/$hash.sub。"
		rm -f "$CURRENT_TMP" 2>/dev/null
		return 1
	fi
	chmod 644 "$HP_DIR/$hash.sub" 2>/dev/null || log "$hash: 警告：无法把 $HP_DIR/$hash.sub 权限设为 644。"
	CURRENT_TMP=""

	# local provider 专用：纯订阅正文（无 userinfo 头）。内核的 local provider
	# 会把首行当 JSON/YAML/SIP008 解析，userinfo（upload=…）会导致
	# "no servers found" 启动失败。只需 base64 payload 即可被正确解析成节点。
	mkdir -p "$HP_DIR/providers-local" 2>/dev/null
	CURRENT_TMP="$HP_DIR/providers-local/$hash.sub.$hash.tmp"
	printf '%s\n' "$b64" > "$CURRENT_TMP" 2>/dev/null
	if ! mv "$CURRENT_TMP" "$HP_DIR/providers-local/$hash.sub" 2>/dev/null; then
		log "$hash: 无法写入 local provider 副本 $HP_DIR/providers-local/$hash.sub。"
		rm -f "$CURRENT_TMP" 2>/dev/null
		return 1
	fi
	CURRENT_TMP=""

	log "$hash: 镜像+缓存+local文件已刷新（ucode 过滤完成，userinfo=$( [ -n "$ui" ] && echo 保留 || echo 无)，mode=$MODE）。"
	return 0
}
# ── 并发调度：最多 PARA 个机场同时跑 ─────────────────────────────────────
# 每个机场一个子 shell（`( ... ) &`），父子之间只共享 URL 列表和 PARA；
# 子 shell 里变量互不影响。wait -n（BusyBox ≥1.36 支持）等任意一个子进程
# 结束再启动下一个，保持「同时在跑」的数量始终 ≤ PARA。
RUNNING=0
FAIL=0
for url in $URLS; do
	[ -n "$url" ] || continue
	url_clean="${url%%#*}"
	hash="$(printf '%s' "$url_clean" | md5sum 2>/dev/null | cut -d' ' -f1)"
	[ -n "$hash" ] || { log "md5 计算失败（url=${url_clean}），跳过。"; continue; }

	( handle_airport "$url_clean" "$hash" ) &
	RUNNING=$((RUNNING+1))
	if [ "$RUNNING" -ge "$PARA" ]; then
		wait -n || FAIL=$((FAIL+1))
		RUNNING=$((RUNNING-1))
	fi
done
while [ "$RUNNING" -gt 0 ]; do
	wait -n || FAIL=$((FAIL+1))
	RUNNING=$((RUNNING-1))
done

[ "$FAIL" -gt 0 ] && log "本轮有 $FAIL 个机场处理失败（详见上面对应日志）。"
exit 0
