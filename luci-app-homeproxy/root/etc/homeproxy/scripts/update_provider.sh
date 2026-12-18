#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only

set -u

# ── 时区修正：必须放在任何 date / ucode 调用之前 ─────────────────────────────
# 本脚本是被 sing-box 内核 exec 起来的（面板「更新」按钮那条链路），而内核为了
# 让 Go 拿到正确时区，给自己设了 `TZ=:/var/run/homeproxy/core.zone` —— 那是 Go
# 认得的「冒号 + TZif 文件路径」写法。子进程会**继承**这个变量，可 ucode 是 C
# 程序跑在 musl 上，musl 只认 POSIX 串（如 CST-8）和 IANA 名，**不支持任意路径
# 的 TZif**，遇到这个值会静默回退 UTC。于是 ucode 写的 [SUBSCRIBE] 日志比 shell
# 的 date 整整早 8 小时。
# 现场（0.1.25 装机）：19:51:52 的 [DAEMON] 行后面紧跟着 11:51:52 的 [SUBSCRIBE]
# 行，而手动在 shell 里跑 `sh update_crond.sh` 的时间是对的（那种环境没有 TZ，
# musl 会读 /etc/TZ）。「只有面板触发的日志时间错」就是这条继承链的标志。
# 修法：把 TZ 改回系统时区。/etc/TZ 是 OpenWrt 标准的 POSIX 串，musl 能解析；
# 都没有就 unset，让 libc 走默认路径（比设一个它解析不了的值安全）。
if [ -s /etc/TZ ]; then
	hp_tz="$(cat /etc/TZ 2>/dev/null)"
	[ -n "$hp_tz" ] && { TZ="$hp_tz"; export TZ; }
	unset hp_tz
else
	unset TZ
fi

NAME="homeproxy"
HP_DIR="/etc/$NAME"
RUN_DIR="/var/run/$NAME"
REQUEST_FILE="$RUN_DIR/provider-update-id"
LOCK_DIR="$RUN_DIR/provider-update.lock"
LOG_FILE="$RUN_DIR/homeproxy.log"
UPDATER="/etc/homeproxy/scripts/update_subscriptions.uc"
# 提供者标识的来源有两个，必须都支持：
#   ① 命令行参数 $1 —— 手动执行 `update_provider.sh <32位hash>`；
#   ② 请求文件 $REQUEST_FILE —— 内核 Clash API 的
#      `PUT /providers/proxies/<name>` 由补丁 004 处理：它把 md5(订阅URL)
#      写进 provider-update-id，再 `exec.Command(脚本)` **不带参数** 启动。
# 之前这里只读 $1，于是面板点「更新」时 $1 为空 → 日志
#   `更新请求被忽略：提供者标识非法（''）`
# → 直接 exit 1，面板按钮点了没反应（237 现场复现）。
# 改为「参数优先，缺省读请求文件」。
PROVIDER_ID="${1:-}"
if [ -z "$PROVIDER_ID" ] && [ -s "$REQUEST_FILE" ]; then
	# 只删真正的空白字符。**不要**用方括号字符类（space 那一类）去删空白：
	# 方括号表达式当成「这些字符的集合」，于是连 a/c/e/s/p 一起删掉，
	# 32 位 hash 被削成 28 位 → 后面长度校验失败（237 现场：
	# `提供者标识长度不是 32 位（'634385764b1d845843fdb4f82b1d'）`）。
	PROVIDER_ID="$(tr -d ' \t\r\n' < "$REQUEST_FILE" 2>/dev/null)"
fi
LOCK_WAIT=30
LOCK_HELD=0

log() {
	printf '%s [SUBSCRIBE] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG_FILE"
}


# ── 把本轮该机场的结论写成一行中文日志 ─────────────────────────────────────
# 数据来自 update_subscriptions.uc 末尾写的
#   $RUN_DIR/subscription-last-result.json
# 元素：{ id, name, host, result, reason, nodes }（result: ok / unchanged / failed）
#
# 这里只做「按 id 找一条 + 拼一句中文」，**不重复任何失败分类逻辑** ——
# 分类只在 update_subscriptions.uc 里做一次；两处各判一次，早晚会出现
# 「面板说 HTTP 403、日志说过期」这种自相矛盾。
#
# ⚠️ 为什么把 ucode 代码放独立文件（provider_result.uc）而不是内联在下面：
#   OpenWrt 的 /bin/sh 是 dash 系，dash 解析「heredoc 里含 for-in、后面再跟
#   while 循环」时会报 `Syntax error: ... expecting "do"`（bash 能过）。
#   移出去之后 shell 侧只剩一行调用，也顺带能用 `ucode -c` 单独验语法。
prov_report_result() {
	_prov_id="${1:-}"
	[ -n "$_prov_id" ] || return 0

	_hp_helper="$HP_DIR/scripts/provider_result.uc"
	[ -f "$_hp_helper" ] || return 0
	command -v ucode >/dev/null 2>&1 || return 0

	# 环境变量传参：`ucode 文件 arg` 会把 arg 当成另一个输入文件（见 ucode -h），
	# 靠位置参数传值不可靠。
	_hp_out="$(HP_PROV_ID="$_prov_id" HP_RUN_DIR="$RUN_DIR" ucode "$_hp_helper" 2>/dev/null)"

	if [ -n "$_hp_out" ]; then
		printf '%s\n' "$_hp_out" | while IFS= read -r _hp_line; do
			[ -n "$_hp_line" ] && log "$_hp_line"
		done
	fi

	unset _hp_helper _hp_out _hp_line
}


case "$PROVIDER_ID" in
	*[!0-9a-f]*|'') log "更新请求被忽略：提供者标识非法（'${PROVIDER_ID}'）。"; exit 1 ;;
esac
[ "${#PROVIDER_ID}" -eq 32 ] || { log "更新请求被忽略：提供者标识长度不是 32 位（'${PROVIDER_ID}'）。"; exit 1; }

mkdir -p "$RUN_DIR" 2>/dev/null

# 互斥用 mkdir（POSIX 原子操作，BusyBox 必有）。
#
# ⚠️ 这里原来写的是 `lock -n "$LOCK_FILE"` / `lock "$LOCK_FILE"`。锁本身**不是
# 问题所在**（现场 iStoreOS 上 `/bin/lock`、`/usr/bin/flock` 都有，`lock -n` 对
# 一个新路径返回 0），问题是这套写法：
#   · 用的是固定路径且**从不释放**（没有 `lock -u`，无任何清理）→ 只要有一次
#     拿锁后中途失败（curl 失败、更新脚本返回非 0），锁文件就永久残留在
#     /var/run 里，之后每次都直接走「已有任务在跑」，再也跑不动；
#   · 写成 `lock -n 文件 true` 也不行：锁在那条命令结束时就被释放，保护不到
#     后续步骤；
#   · `flock` 只在部分镜像里有，cron 的 PATH 还常常不含 /usr/bin。
# 而内核 `exec.Command(...).Start()` 只要 /bin/sh 起来就立刻回 204，脚本内部
# 任何提前退出都不会反馈给面板 —— 现象就是「面板上那个刷新按钮点了没反应」。
# 所以：互斥必须用自带陈旧判定与清理的 mkdir 锁，出错也绝不能静默。
# 于是脚本在写请求文件之前就退出（127），而内核那边 `command.Start()`
# 早已成功返回 204，面板显示「操作成功」却什么都没发生 —— 现场感受
# 就是「面板上那个刷新按钮点了没反应」。所以：绝不能用外部 lock 命令，
# 出错也绝不能静默，每一步都要留痕。
lock_acquire() {
	local waited=0 holder empty_seen=0

	# 旧版（≤0.1.24）用**同名文件**当锁，且从不释放；升级后它还留在 /var/run
	# 里，正好挡住新版要建的**同名目录** —— 不处理的话「点了没反应」会一直
	# 持续到重启。凡「存在但不是目录」必是旧版残留，直接删掉。
	if [ -e "$LOCK_DIR" ] && [ ! -d "$LOCK_DIR" ]; then
		log "清理旧版遗留的锁文件（$LOCK_DIR）。"
		rm -f "$LOCK_DIR" 2>/dev/null
	fi

	while ! mkdir "$LOCK_DIR" 2>/dev/null; do
		holder="$(cat "$LOCK_DIR/pid" 2>/dev/null)"
		if [ -z "$holder" ]; then
			# mkdir 成功到写 pid 之间有一个极短窗口；持锁进程若正好在此
			# 被 kill，锁目录会永远没有 pid，旧逻辑就会一直等到超时。
			# 连续几次都读不到 pid 才判定为陈旧锁，避免误删刚建好的锁。
			empty_seen=$((empty_seen + 1))
			if [ "$empty_seen" -ge 3 ]; then
				log "清理没有 pid 的陈旧更新锁（$LOCK_DIR）。"
				rm -rf "$LOCK_DIR" 2>/dev/null
				empty_seen=0
				continue
			fi
		else
			empty_seen=0
			if ! kill -0 "$holder" 2>/dev/null; then
				log "清理陈旧的更新锁（pid $holder 已不存在）。"
				rm -rf "$LOCK_DIR" 2>/dev/null
				continue
			fi
		fi
		if [ "$waited" -ge "$LOCK_WAIT" ]; then
			log "另一个更新任务已运行超过 ${LOCK_WAIT} 秒，放弃本次更新。"
			return 1
		fi
		[ "$waited" -eq 0 ] && log "另一个机场正在更新，排队等待…"
		sleep 1
		waited=$((waited + 1))
	done

	printf '%s\n' "$$" > "$LOCK_DIR/pid" 2>/dev/null
	LOCK_HELD=1
	return 0
}

# 只在真正持有锁时才清请求文件与锁目录：拿不到锁而退出时，这两样属于
# 正在跑的那个任务，删掉会把别人的更新搞坏。
cleanup() {
	[ "$LOCK_HELD" = "1" ] || return 0
	rm -f "$REQUEST_FILE" 2>/dev/null
	rm -rf "$LOCK_DIR" 2>/dev/null
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

lock_acquire || exit 3

umask 077
printf '%s\n' "$PROVIDER_ID" > "$REQUEST_FILE" || {
	log "无法写入请求文件 $REQUEST_FILE，放弃本次更新。"
	exit 4
}

# Give the Clash API response time to reach the panel before HomeProxy restarts.
log "收到面板的机场更新请求（${PROVIDER_ID}），开始更新该机场订阅…"
sleep 1

if [ ! -f "$UPDATER" ]; then
	log "更新失败：$UPDATER 不存在。"
	exit 5
fi

rc=0
# 优先用 ucode 显式执行：脚本执行位万一丢了（644），直接调用只会
# "Permission denied"，而面板早已收到内核的 204，看起来就像「点了没反应」。
if command -v ucode >"/dev/null" 2>&1; then
	ucode "$UPDATER" --source "面板单个机场「更新」按钮" || rc=$?
elif [ -x "$UPDATER" ]; then
	"$UPDATER" --source "面板单个机场「更新」按钮" || rc=$?
else
	log "更新失败：$UPDATER 既不可执行，也找不到 ucode。"
	exit 5
fi

if [ "$rc" -eq 0 ]; then
	# 方案 B：该机场的订阅内容可能已变，强制刷新过滤镜像（内核 provider 从
	# 本机镜像拉取，见 update_provider_mirror.sh 头注）。
	[ -f "$HP_DIR/scripts/update_provider_mirror.sh" ] && \
		/bin/sh "$HP_DIR/scripts/update_provider_mirror.sh" --force >/dev/null 2>&1
	log "机场更新完成（${PROVIDER_ID}）。"
	prov_report_result "$PROVIDER_ID"
else
	# ⚠️ 这里以前只写「机场更新失败（<32位hash>），返回码 N，详见上方日志」：
	# hash 对用户没有意义（他只知道机场叫 LX/PKM），「详见上方日志」又要自己
	# 翻三十行。现在把「哪个机场、为什么」直接写出来。
	#
	# 数据来源是 update_subscriptions.uc 末尾写下的
	#   $RUN_DIR/subscription-last-result.json
	# 而不是在本脚本里重新判断一遍 —— 判断只有一处（那个脚本），这里只负责
	# 把结论翻译成一行中文。这样面板单机场与「更新全部」的措辞永远一致。
	log "机场更新失败（${PROVIDER_ID}），更新脚本返回码 ${rc}，详见上方日志。"
	prov_report_result "$PROVIDER_ID"
	exit 4
fi
