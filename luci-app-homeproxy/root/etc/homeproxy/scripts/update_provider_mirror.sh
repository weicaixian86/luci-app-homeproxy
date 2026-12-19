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

export PATH="/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

HP_DIR="/etc/homeproxy"
MIRROR_DIR="$HP_DIR/providers-mirror"
RUN_DIR="${HP_RUN_DIR:-/var/run/homeproxy}"
CONF="homeproxy"
MAX_AGE=3600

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
config_list_foreach subscription filter_keywords handle_kw
config_get UA subscription user_agent "$UA"
config_get MIXED_PORT infra mixed_port 5330
config_get UPDATE_VIA_PROXY subscription update_via_proxy 0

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
# 里面设置的 LAST_UI 不会传回父 shell。改为写固定文件，调用方从文件读。
# 直连抓取以 nobody 运行，/var/run/homeproxy 是 root 0755，nobody 无法在这里
# 创建 -D 响应头或 -o 正文文件（curl 直接 exit 23，provider 镜像永远刷新失败）。
# 三个抓取中间文件放 /tmp（1777），由 nobody 自己创建；每次抓取前先删掉，
# 避免上一轮的内容残留。
FETCH_BODY="/tmp/.hp_mirror_body.$$"
FETCH_UI="/tmp/.hp_mirror_ui.$$"
CURRENT_TMP=""
cleanup() {
	rm -f "$FETCH_BODY" "$FETCH_UI" "$CURRENT_TMP" "$LIVE_FILE" \
		"/tmp/.hp_mirror_hdr.$$" "$RUN_DIR/mirror-kw.$$" \
		"$RUN_DIR/mirror-subinfo.$$" \
		"$MIRROR_DIR"/*.$$.tmp "$HP_DIR"/*.$$.tmp \
		"$HP_DIR/providers"/*.$$.tmp "$HP_DIR/providers-local"/*.$$.tmp \
		2>/dev/null
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
fetch_sub() {
	local u="$1" hdr="/tmp/.hp_mirror_hdr.$$"
	rm -f "$FETCH_BODY" "$FETCH_UI" "$hdr"
	# 直连时以 nobody 运行 curl：generate_client.uc 把该 UID 写进 eBPF
	# local.exclude_uid，从而在内核层绕过 eBPF、真正直连（否则 eBPF 把本机
	# 所有进程劫持进代理出站，出口变成代理节点 IP，被风控拉黑的机场 403）。
	# ⚠️ BusyBox su 必须显式带用户名 nobody：`su nobody -s /bin/sh -c '<cmd>'`，
	#    否则 `su -s /bin/sh <路径>` 会把路径当用户名报 No passwd entry。
	# 只有「通过代理更新」走 mixed 端口时才用原身份。
	if [ "$UPDATE_VIA_PROXY" = "1" ]; then
		curl -fsSL -m 20 --compressed -D "$hdr" -x "http://127.0.0.1:${MIXED_PORT:-5330}" -A "$UA" "$u" -o "$FETCH_BODY" 2>/dev/null
	else
		if [ -n "$SU_BIN" ]; then
			# URL/UA 不能插值进 su 的 shell 程序：单引号会截断命令，&、$() 等
			# 还会改变语义。位置参数由 su 原样传给子 shell，已在 237 实测
			# 含空格、单引号、& 的三种值均不拆分、不执行。
			HOME=/tmp "$SU_BIN" nobody -s /bin/sh -c \
				'curl -fsSL -m 15 --compressed -D "$1" -A "$2" "$3" -o "$4" 2>/dev/null' \
				sh "$hdr" "$UA" "$u" "$FETCH_BODY" 2>/dev/null
		else
			curl -fsSL -m 15 --compressed -D "$hdr" -A "$UA" "$u" -o "$FETCH_BODY" 2>/dev/null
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

printf '%s\n' "$URLS" | while IFS= read -r url; do
	[ -n "$url" ] || continue
	url_clean="${url%%#*}"
	hash="$(printf '%s' "$url_clean" | md5sum 2>/dev/null | cut -d' ' -f1)"
	[ -n "$hash" ] || { log "md5 计算失败（url=${url_clean}），跳过。"; continue; }
	mirror="$MIRROR_DIR/$hash.sub"
	seed="$HP_DIR/providers/$hash.sub"
	# 修复历史/旧包留下的 0600 镜像文件：uhttpd 以非 root 身份读取时
	# 会直接 403，导致 provider 刷新失败（238 现场）。缓存命中也要修。
	[ -f "$mirror" ] && chmod 644 "$mirror" 2>/dev/null
	[ -f "$HP_DIR/$hash.sub" ] && chmod 644 "$HP_DIR/$hash.sub" 2>/dev/null

	now="$(date +%s 2>/dev/null)"; case "$now" in ''|*[!0-9]*) now=0 ;; esac
	mt="$(stat -c %Y "$mirror" 2>/dev/null)"; case "$mt" in ''|*[!0-9]*) mt=0 ;; esac
	if [ "$FORCE" != "--force" ] && [ "$mt" -gt 0 ] && [ "$now" -gt 0 ] \
	   && [ $((now - mt)) -lt "$MAX_AGE" ]; then
		continue
	fi

	fetch_sub "$url_clean"
	body="$(cat "$FETCH_BODY" 2>/dev/null)"
	if [ -z "$body" ]; then
		log "$hash: 订阅拉取失败，保留旧镜像（provider 继续用上次的过滤内容）。"
		continue
	fi

	# 流量/到期（userinfo）优先用 fetch_sub 从订阅 HTTP 响应头抓到的
	# subscription-userinfo（init.d 启动前会删旧缓存，不能依赖缓存文件）。
	ui="$(cat "$FETCH_UI" 2>/dev/null)"
	case "$ui" in
		upload=*|download=*|expire=*|total=*) ;;
		*) ui="" ;;
	esac
	if [ -z "$ui" ] && [ -f "$seed" ]; then
		# 回退 1：旧缓存首行（手动刷新场景，缓存还在）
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
		subinfo="$(uci -q get "homeproxy.subscription.subinfo_$(printf '%s' "$hash" | cut -c1-16)")"
		if [ -n "$subinfo" ]; then
			printf '%s' "$subinfo" > "$RUN_DIR/mirror-subinfo.$$" 2>/dev/null
			ui="$(cd "$HP_DIR/scripts" && ucode -S -e '
import { readfile } from "fs";
let j = null;
try { j = json(readfile(ARGV[0]) || ""); } catch (e) { j = null; }
if (j && (j.total || j.download || j.expire))
	printf("upload=%s;download=%s;total=%s;expire=%s",
		j.upload ?? 0, j.download ?? 0, j.total ?? 0, j.expire ?? 0);
' "$RUN_DIR/mirror-subinfo.$$" 2>/dev/null)"
			rm -f "$RUN_DIR/mirror-subinfo.$$" 2>/dev/null
			case "$ui" in
				upload=*) ;;
				*) ui="" ;;
			esac
		fi
	fi

	# 解码/过滤/编码交给 ucode helper（busybox 无可用 base64 工具，openssl
	# 的 base64 在本机亦不可用；ucode 的 b64dec/b64enc + luci.http.urldecode
	# 才是 update_subscriptions.uc 解析订阅用的同一套实现，中文关键词 URL
	# 解码后才能真正匹配到节点名）。
	kw_file="$RUN_DIR/mirror-kw.$$"
	printf '%s\n' "$KW_LIST" > "$kw_file" 2>/dev/null

	b64="$(cd "$HP_DIR/scripts" && ucode -S filter_sub.uc "$FETCH_BODY" "$MODE" "$kw_file" 2>/dev/null)"
	rm -f "$kw_file" 2>/dev/null

	# 方案 B（2026-12-18 定稿）：黑名单把节点**全部**过滤掉时，保留上一次的有效镜像，
	# 既不写空（内核 provider 0 节点 → no servers found → 整个内核退出，0.4.40 的坑），
	# 也不写未过滤的原文（那等于让被拉黑的伪节点回到面板上，238 现场 LX 的
	# 「订阅已过期，需要续费」就是这样漏出来的）。
	# filter_sub.uc 现在会用哨兵串明确区分「过滤后全空」与「助手无输出」：
	# 哨兵 __HP_FILTER_EMPTY__ → 过滤生效但一条不剩 → 保留旧文件，本次不更新
	# 空字符串               → 助手真没产出（脚本坏了/参数错）→ 仍按旧行为透传兜底
	# · 其它                   → 正常 base64 结果
	if [ "$b64" = "__HP_FILTER_EMPTY__" ]; then
		if [ -f "$mirror" ]; then
			log "$hash: 黑名单把该订阅的节点全部过滤掉了（$MODE 模式），保留上一次的有效镜像不动。若这是「订阅已过期」导致的，面板会继续显示旧节点与上次成功时间。"
		else
			log "$hash: 黑名单把该订阅的节点全部过滤掉了，且此前没有可用镜像 —— 本次不生成镜像（避免内核 provider 0 节点崩溃）。"
		fi
		continue
	fi

	if [ -z "$b64" ]; then
		log "$hash: ucode 过滤助手无输出，原样透传不过滤。"
		CURRENT_TMP="$mirror.$$.tmp"
		{ [ -n "$ui" ] && printf '%s\n' "$ui"; printf '%s\n' "$body"; } > "$mirror.$$.tmp" 2>/dev/null
		if ! mv "$mirror.$$.tmp" "$mirror" 2>/dev/null; then
			log "$hash: 无法写入镜像 $mirror，保留旧文件。"
			rm -f "$mirror.$$.tmp" 2>/dev/null
			continue
		fi
		chmod 644 "$mirror" 2>/dev/null || log "$hash: 警告：无法把镜像权限设为 644。"
		CURRENT_TMP=""
		continue
	fi

	# 写两处：
	#   ① providers-mirror/<hash>.sub —— provider url（127.0.0.1:8595）拉取用
	#   ② providers/<hash>.sub —— provider 的 initial_path 缓存。内核启动优先
	#      读缓存，若这里还是旧的未过滤内容，垃圾节点就会直达面板；同时缓存
	#      首行的 userinfo 是面板流量/到期的唯一来源，必须保留。
	CURRENT_TMP="$mirror.$$.tmp"
	{
		[ -n "$ui" ] && printf '%s\n' "$ui"
		printf '%s\n' "$b64"
	} > "$mirror.$$.tmp" 2>/dev/null
	if ! mv "$mirror.$$.tmp" "$mirror" 2>/dev/null; then
		log "$hash: 无法写入镜像 $mirror，保留旧文件。"
		rm -f "$mirror.$$.tmp" 2>/dev/null
		CURRENT_TMP=""
		continue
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
	seed_changed=1
	if [ -f "$seed" ]; then
		seed_tmp="$seed.$$.cmp"
		{
			[ -n "$ui" ] && printf '%s\n' "$ui"
			printf '%s\n' "$b64"
		} > "$seed_tmp" 2>/dev/null
		if cmp -s "$seed_tmp" "$seed" 2>/dev/null; then
			seed_changed=0
		fi
		rm -f "$seed_tmp" 2>/dev/null
	fi

	if [ "$seed_changed" = "0" ]; then
		: # 内容一致：不重写种子，mtime 保持原样
	else
		CURRENT_TMP="$seed.$$.tmp"
		{
			[ -n "$ui" ] && printf '%s\n' "$ui"
			printf '%s\n' "$b64"
		} > "$seed.$$.tmp" 2>/dev/null
		if ! mv "$seed.$$.tmp" "$seed" 2>/dev/null; then
			log "$hash: 无法写入 provider 种子 $seed，镜像已更新但种子保持旧内容。"
			rm -f "$seed.$$.tmp" 2>/dev/null
			CURRENT_TMP=""
			continue
		fi
		CURRENT_TMP=""
	fi

	# ⚠️ **无论是否重写**，都要把种子 mtime 打回「真正的上次成功时间」（2026-12-18 事故的最后一环）。
	# 为什么不能只放在「重写」分支里（238 实测踩到）：cmp 守卫跳过重写时，mtime 保持原样
	# —— 而那个原样很可能是**上一次被错误刷新的时刻**（比如首次安装时反向重建写下的
	# 安装时间）。SNY 就是这样：种子内容与镜像完全一致 → 跳过重写 → mtime 停在 23:07:22
	# 那个错误值上，永远得不到纠正。所以修正必须无条件执行。
	#
	# 面板「更新于 X 前」= 种子 mtime（补丁 004），而本脚本每次启动都会重抓订阅，
	# 流量数字每轮都在涨 → 内容几乎必然不同 → 光靠 cmp 守卫挡不住。
	# 做法：从 subinfo_<hash16>.updated_at 取真实时间，`touch -d` 打回去。
	# 实测（238，BusyBox 1.37）：`touch -d "2026-12-13 03:00:12"` 可用，
	# 但**只认空格分隔**（`2026-12-13T03:00:12` 报 invalid date）；subinfo 里
	# 存的正是空格格式。取不到就保持现状（从没成功过的机场没有「上次成功」可显示）。
	seed_last_success="$(uci -q get "homeproxy.subscription.subinfo_$(printf '%s' "$hash" | cut -c1-16)" 2>/dev/null \
		| sed -n 's/.*"updated_at"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')"
	if [ -n "$seed_last_success" ]; then
		touch -d "$seed_last_success" "$seed" 2>/dev/null || \
			log "$hash: 无法把种子时间设回 $seed_last_success（面板可能显示成刚更新）。"
	fi
	unset seed_last_success

	# uhttpd docroot（/etc/homeproxy）根也写一份：provider url = /<hash>.sub
	# 直接命中这里。procd 缓存了旧实例参数（docroot 从 providers-mirror 变不回
	# 来），以实际 docroot 为准，确保内核拉到的是过滤后内容。
	CURRENT_TMP="$HP_DIR/$hash.sub.$$.tmp"
	{
		[ -n "$ui" ] && printf '%s\n' "$ui"
		printf '%s\n' "$b64"
	} > "$HP_DIR/$hash.sub.$$.tmp" 2>/dev/null
	if ! mv "$HP_DIR/$hash.sub.$$.tmp" "$HP_DIR/$hash.sub" 2>/dev/null; then
		log "$hash: 无法写入 uhttpd 根目录副本 $HP_DIR/$hash.sub。"
		rm -f "$HP_DIR/$hash.sub.$$.tmp" 2>/dev/null
		CURRENT_TMP=""
		continue
	fi
	chmod 644 "$HP_DIR/$hash.sub" 2>/dev/null || log "$hash: 警告：无法把 $HP_DIR/$hash.sub 权限设为 644。"
	CURRENT_TMP=""

	# local provider 专用：纯订阅正文（无 userinfo 头）。内核的 local provider
	# 会把首行当 JSON/YAML/SIP008 解析，userinfo（upload=…）会导致
	# "no servers found" 启动失败。只需 base64 payload 即可被正确解析成节点。
	mkdir -p "$HP_DIR/providers-local" 2>/dev/null
	CURRENT_TMP="$HP_DIR/providers-local/$hash.sub.$$.tmp"
	printf '%s\n' "$b64" > "$HP_DIR/providers-local/$hash.sub.$$.tmp" 2>/dev/null
	if ! mv "$HP_DIR/providers-local/$hash.sub.$$.tmp" "$HP_DIR/providers-local/$hash.sub" 2>/dev/null; then
		log "$hash: 无法写入 local provider 副本 $HP_DIR/providers-local/$hash.sub。"
		rm -f "$HP_DIR/providers-local/$hash.sub.$$.tmp" 2>/dev/null
		CURRENT_TMP=""
		continue
	fi
	CURRENT_TMP=""

	log "$hash: 镜像+缓存+local文件已刷新（ucode 过滤完成，userinfo=$( [ -n "$ui" ] && echo 保留 || echo 无)，mode=$MODE）。"
done

exit 0
