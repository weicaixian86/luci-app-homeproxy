#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
#
# Runtime download / install of the reF1nd sing-box core for HomeProxy.
#
# HomeProxy is now shipped as an architecture-independent LuCI package
# (LUCI_PKGARCH:=all). It does NOT bundle any single-arch sing-box binary.
# Instead, this script detects the device architecture at runtime and fetches
# the matching reF1nd sing-box build, verifies its SHA-256 when a checksum is
# published, and installs it to /usr/bin/sing-box.
#
# 0.4.0 起内核基础源码升级到 reF1nd v1.14.4-reF1nd，并叠加本项目补丁
# （003 store_selected；002 providers 已由 reF1nd 1.14.4 官方自带，不再单独打），
# 由本仓库 GitHub Actions 编译并编入 with_ebpf（支持 Linux 内核 eBPF），
# 以 tar.gz 资产随本仓库 Release 发布，供运行时自动下载。
# 自建资产命名：sing-box-1.14.4-reF1nd_<发布tag>-linux-<架构>-musl.tar.gz
#   - x86_64  -> -linux-amd64-musl / -linux-amd64v3-musl（含 x86-64-v3 优先候选）
#   - aarch64 -> -linux-arm64-musl
#   - armv7* / mipsel* -> 0.4.0 起不再构建，脚本会明确提示并保留已有内核。
# armv5/armv6（arm-* 而非 armv7-*）、大端 mips 同样暂不发布。
#
# Download methodology follows luci-app-vnt2cli:
#   - curl is the preferred downloader, with --retry 2 inside a single mirror;
#   - if a mirror fails, fail over to the next source (gh-proxy -> github);
#   - if EVERY source fails, stop the service for a moment and retry the whole
#     list over a real direct connection: while homeproxy runs, its own outbound
#     traffic is tproxy-hijacked into the selected proxy node, so a dead node
#     looks exactly like "all mirrors are down" (see core_direct_retry);
#   - the download cache is cleared before every download;
#   - SHA-256 is verified when an official checksum can be located.

set -u

# 显式固定 PATH：本脚本会被 init.d、LuCI（ubus）、install.sh 以不同环境调用，
# PATH 不全时 uci/awk/tar 之类的调用会静默失败（stderr 多被 /dev/null 吞掉）。
export PATH="/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"

HP_DIR="/etc/homeproxy"
RUN_DIR="/var/run/homeproxy"
CORE_BIN="/usr/bin/sing-box"
STATE_FILE="${HP_DIR}/core.state"
DOWNLOAD_LOG="${RUN_DIR}/core_download.log"
CACHE_DIR="/tmp/homeproxy-core-dl"

# 每个下载源的失败明细，形如 `gh-proxy.com=rc28/http000; github.com=rc6/http000`。
# 由 download_file() 累积、download_and_install() 汇总成最后一行日志。
# 必须在全局初始化：脚本带 `set -u`，函数里读未定义变量会直接退出。
# 两轮分开记：第一轮经代理劫持，第二轮是真直连，混在一起会让人以为试了 8 次。
DOWNLOAD_ATTEMPTS=""
DOWNLOAD_ATTEMPTS_PROXIED=""

# 「下载途中内核被别的途径补好就停手」的开关与信号。
#
# 场景：内核缺失时 init.d 会把下载转后台，用户随后又跑离线包 install.sh 把
# 86.9MB 的 sing-box 铺好。此时继续下 26–34MB 纯属白耗流量，而且下载成功后
# 的 extract_and_install 会把刚铺好的内核覆盖回 Release 里的旧内容。
#
# CORE_BAILOUT=1 只由 update_core() 在「开始时内核还没就绪」时置位：面板
# 「更新内核」按钮是用户明确要求强制重下，内核已就绪也必须照下，不能被它挡掉。
# CORE_READY_ABORT=1 是 download_file() 真的中途放弃时留下的信号，让上层
# （fetch_core_asset → download_and_install → update_core）把它当成
# 「已经没必要下载」而不是「下载失败」，从而不去尝试下一个候选。
CORE_BAILOUT=0
CORE_READY_ABORT=0

# Pinned reF1nd release. Only the leading 'v' differs between the git tag and
# the download path; the version string itself is reused verbatim.
#
# 0.4.0 起内核基础源码升级到 reF1nd 的 v1.14.4-reF1nd，并叠加本项目补丁
# （003 store_selected；002 providers 已由 reF1nd 1.14.4 官方自带，不再单独打）
# 由本仓库 GitHub Actions 编译，编入 with_ebpf（支持 Linux 内核 eBPF）。
# 二进制报告的版本串为 "1.14.4-reF1nd_<插件版本>"（如 1.14.4-reF1nd_0.4.0），
# 与官方原版区分。仍从本仓库 Release 发布与下载。
REFIND_REPO="weicaixian86/luci-app-homeproxy"
REFIND_TAG="v1.14.4-reF1nd"
REFIND_VERSION="1.14.4-reF1nd"
# 发布标签同时充当 Release 名（可能带 v）与内核压缩包文件名组件（不带 v）。
# CI 打包时会把 REFIND_TAG 改写为本次发布标签（如 0.4.0）。
REFIND_ASSET_TAG="${REFIND_TAG#v}"
REFIND_ASSET_TAG="${REFIND_ASSET_TAG#V}"

# 「目标版本」= 下载安装后 `sing-box version` 会报告的完整版本串。
# CI 构建时把 REFIND_TAG 改成本次发布标签（如 0.4.0），内核二进制的
# ldflags 写的是 1.14.4-reF1nd_<发布标签>，所以这里也要带上下划线后缀，
# 否则 UI 会显示成 reF1nd 官方版本号，和已安装的版本对不上。
# 未走 CI（REFIND_TAG 仍是默认的 v1.14.4-reF1nd）时不拼后缀。
CORE_TARGET_VERSION="$REFIND_VERSION"
if [ "$(printf '%s' "$REFIND_ASSET_TAG" | tr 'A-Z' 'a-z')" != "$(printf '%s' "$REFIND_VERSION" | tr 'A-Z' 'a-z')" ]; then
	CORE_TARGET_VERSION="${REFIND_VERSION}_${REFIND_ASSET_TAG}"
fi

# CI 是否把发布标签注入了（决定「在线下载内核」能不能用）。
#
# 仓库里的 REFIND_TAG 默认是内核源码 tag（v1.14.4-reF1nd），CI 打包时用
# sed 改写成本次插件发布标签（如 0.4.71）。两者去掉前导 v 后相同 ⇒ 没走过 CI，
# 此时 REFIND_ASSET_TAG 等于内核版本，拼出的资产名会变成
#   sing-box-1.14.4-reF1nd_1.14.4-reF1nd-linux-amd64-musl.tar.gz
# —— Release 里没有这个文件，**必然 404**。
#
# 旧版对这种情况毫无提示：日志里只有一堆「下载失败（返回码 22，HTTP 404）」，
# 用户会以为是自己网络或镜像坏了，实际是包本身没注入元数据。现在明确拒绝，
# 并说清原因（离线包不受影响：install.sh 直接铺内核，不走这条下载路径）。
ci_metadata_injected() {
	[ "$(printf '%s' "$REFIND_ASSET_TAG" | tr 'A-Z' 'a-z')" != "$(printf '%s' "$REFIND_VERSION" | tr 'A-Z' 'a-z')" ]
}

# ---------- 内置完整性校验（发版时由 CI 注入） ----------
# 每个发布版本的内核压缩包 SHA256，由 .github/workflows/build-deploy.yml 在
# 编译完内核后 sed 写入下面这些变量（键为架构名，amd64 与 amd64v3 各一份）。之所以用「内置常量」而不是
# 从 Release 再下一个 .sha256：校验和若与压缩包走同一个镜像，镜像/中间人把
# 两者一起换掉就形同虚设；内置值随包发布，只信任本仓库的构建产物。
#
# 空值 = 该版本没有内置校验值（本地手工编译、或 REFIND_TAG 指向旧 release）。
# 此时按 CORE_SHA256_MISSING 处理：默认 warn（只告警不拦截），避免把内核更新
# 整条链路堵死；想严格起来就把下面改成 fail，或运行时用环境变量覆盖。
CORE_SHA256_AMD64=""
CORE_SHA256_AMD64V3=""
CORE_SHA256_ARM64=""
CORE_SHA256_ARMV7=""
CORE_SHA256_MIPSLE=""
CORE_SHA256_AMD64_UPX=""
CORE_SHA256_AMD64V3_UPX=""
CORE_SHA256_ARM64_UPX=""
CORE_SHA256_MISSING="${CORE_SHA256_MISSING:-warn}"   # warn=放行并告警；fail=拒绝安装
# 安装前要求的最小剩余空间。多留 2MB 给 chmod/chown、目录项和文件系统元数据，
# 避免刚好卡在 ENOSPC 边缘把刚下好的内核写坏。
CORE_INSTALL_MARGIN=2097152

# Accelerator prefixes. Order matters: a reachable-but-slow source still burns
# its whole --max-time before we fail over, so the fastest wins the front slot.
#
# Ordered by RELIABILITY first, throughput second. github.com direct is the
# fastest when it works (~89 KB/s measured on the target router on 2026-10-19,
# vs ~22 KB/s for gh-proxy.com and ~12 KB/s for ghproxy.net) but it is also
# the least dependable: from mainland China it is frequently blocked outright
# or drops mid-transfer, and a stalled direct connection burns the whole
# --max-time before failing over. Peak throughput on a good day is worth less
# than actually completing the download, so the mirrors lead and github.com is
# tried last as the authoritative fallback.
#
# gh-proxy.com leads because it was reachable on every network we measured
# (router: ~22 KB/s; dev machine: ~114 KB/s on the 34 MB core).
#
# 2026-10-28 现场复测（237，每个源只取 1 KB，避开 34 MB 全量下载）：
#   gh-proxy.com  206 可用      ghproxy.net  206 可用
#   ghfast.top    rc=28 超时    gh.llkk.cc   rc=28 超时
#   hub.gitmirror.com / github.moeyy.xyz  ——  nslookup 直接 NXDOMAIN，域名已注销
# 两个死域名已移除。留着的代价不只是浪费一次尝试：日志里会写
# `下载失败（返回码 6，HTTP 000）`，而返回码 6 是「域名解析不了」，
# 用户会误以为是自己路由器 DNS 或网络坏了，实际是我们的镜像列表过期了。
GH_PROXY_PREFIXES="https://gh-proxy.com/ https://ghproxy.net/"

# NOTE: do NOT source /lib/functions.sh here. This helper does not use any of
# its functions, and under `set -u` sourcing it is fatal: if that library
# references a single undefined variable (which varies by firmware, e.g.
# iStoreOS), the whole shell exits with "parameter not set". Because the line
# was written as `. /lib/functions.sh 2>/dev/null || true`, the error was
# swallowed and `|| true` could not help (set -u aborts the shell, not a
# command), so the script died silently here: zero output, empty log, and
# `status` returned nothing — which made the UI look like "download failed".

# ---------- logging ----------
ensure_log() {
	mkdir -p "${RUN_DIR}" 2>/dev/null
}

log_download() {
	ensure_log
	printf '%s download : %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"${DOWNLOAD_LOG}" 2>/dev/null
}

# ---------- 单实例互斥 ----------
# 内核安装会被三处触发：init.d 启动时的 ensure、LuCI「更新内核」、以及
# 定时/手动执行。两个进程同时下载会往同一个 /usr/bin/sing-box 交替写，
# 还会互相清空 ${CACHE_DIR}，最终可能装上一个只写了一半的二进制。
# mkdir 在 POSIX 上是原子的，用它当锁比 lock/flock 更可移植；
# 持锁进程被 kill 留下的陈旧锁按 pid 是否存活清理。
LOCK_DIR="${RUN_DIR}/core-update.lock"
LOCK_HELD=0

lock_acquire() {
	local holder
	mkdir -p "${RUN_DIR}" 2>/dev/null

	while :; do
		if mkdir "${LOCK_DIR}" 2>/dev/null; then
			printf '%s\n' "$$" > "${LOCK_DIR}/pid" 2>/dev/null
			LOCK_HELD=1
			return 0
		fi

		holder="$(cat "${LOCK_DIR}/pid" 2>/dev/null || true)"

		if [ -n "$holder" ] && kill -0 "$holder" 2>/dev/null; then
			return 1
		fi

		rm -rf "${LOCK_DIR}" 2>/dev/null
	done
}

lock_release() {
	# 只删自己持有的锁：没拿到锁就退出时绝不能把别人的锁清掉
	[ "${LOCK_HELD}" = "1" ] || return 0
	rm -rf "${LOCK_DIR}" 2>/dev/null
	LOCK_HELD=0
	return 0
}
# 把字节数格式化为可读字符串（B/KB/MB/GB），便于日志阅读。
human_size() {
	local n="$1"
	case "$n" in ''|*[!0-9]*) n=0 ;; esac
	if [ "$n" -ge 1073741824 ]; then
		echo "$((n / 1073741824)) GB"
	elif [ "$n" -ge 1048576 ]; then
		echo "$((n / 1048576)) MB"
	elif [ "$n" -ge 1024 ]; then
		echo "$((n / 1024)) KB"
	else
		echo "${n} B"
	fi
	return 0
}

# 返回某目录所在分区的可用字节数（拿不到时返回 0，调用方应放行）。
disk_free_bytes() {
	local dir="$1" kb
	kb="$(df -Pk "$dir" 2>/dev/null | awk 'NR==2{print $4}')"
	case "$kb" in ''|*[!0-9]*) echo 0; return ;; esac
	echo $((kb * 1024))
	return 0
}


# ---------- ELF / arch detection (BusyBox safe) ----------
is_elf_binary() {
	local bin="$1" magic expected
	[ -s "$bin" ] || return 1
	magic="$(dd if="$bin" bs=1 count=4 2>/dev/null)"
	expected="$(printf '\177ELF')"
	[ "$magic" = "$expected" ]
}

# Read the 32-bit little-endian EI_DATA byte (offset 5) of /proc/self/exe to
# decide MIPS endianness. 1 = little-endian (mipsel), 2 = big-endian (mips).
detect_mips_endian() {
	local ei_data
	ei_data="$(dd if=/proc/self/exe bs=1 skip=5 count=1 2>/dev/null)"
	if [ "$ei_data" = "$(printf '\001')" ]; then
		echo "mipsel"
	else
		echo "mips"
	fi
}

read_elf_eflags_le() {
	local f="$1" b0 b1 b2 b3 v
	[ -r "$f" ] || { echo 0; return; }
	is_elf_binary "$f" >/dev/null 2>&1 || { echo 0; return; }
	# `od` is missing on some minimal BusyBox builds (e.g. iStoreOS). Its stderr
	# must be silenced too, otherwise "od: not found" leaks into the captured
	# output of every caller and pollutes the LuCI log.
	b0="$(dd if="$f" bs=1 skip=24 count=1 2>/dev/null | od -An -tx1 2>/dev/null | tr -dc '0-9a-fA-F')"
	b1="$(dd if="$f" bs=1 skip=25 count=1 2>/dev/null | od -An -tx1 2>/dev/null | tr -dc '0-9a-fA-F')"
	b2="$(dd if="$f" bs=1 skip=26 count=1 2>/dev/null | od -An -tx1 2>/dev/null | tr -dc '0-9a-fA-F')"
	b3="$(dd if="$f" bs=1 skip=27 count=1 2>/dev/null | od -An -tx1 2>/dev/null | tr -dc '0-9a-fA-F')"
	b0="${b0:-0}"; b1="${b1:-0}"; b2="${b2:-0}"; b3="${b3:-0}"
	[ -z "${b0}${b1}${b2}${b3}" ] && { echo 0; return; }
	v=$(( 0x$b0 + (0x$b1 << 8) + (0x$b2 << 16) + (0x$b3 << 24) ))
	echo "$v"
}

# Decide ARM float ABI from the ELF e_flags of a system binary.
detect_arm_float() {
	local f flags eabi
	for f in /proc/self/exe /bin/busybox /lib/libc.so* /bin/sh /sbin/init /lib/ld-musl-arm*.so.1; do
		[ -r "$f" ] || continue
		flags="$(read_elf_eflags_le "$f")"
		eabi=$(( (flags >> 24) & 0xFF ))
		[ "$eabi" -ge 1 ] || continue
		if [ $((flags & 0x400)) -ne 0 ]; then
			echo "musleabihf"; return 0
		elif [ $((flags & 0x200)) -ne 0 ]; then
			echo "musleabi"; return 0
		fi
	done
	echo ""
}

# Detect device architecture. Returns one of:
#   x86_64 | aarch64 | armv7-musleabihf | armv7-musleabi |
#   arm-musleabihf | arm-musleabi | mips | mipsel | unsupported
detect_arch_name() {
	local mach package_arch arm_family arm_abi
	mach="$(uname -m 2>/dev/null)"
	package_arch="$(opkg print-architecture 2>/dev/null | awk '$2 != "all" && $2 != "noarch" {print $2; exit}')"
	# OpenWrt 25.12+ switched to apk; opkg may be absent there. Fall back to
	# apk's arch query so the package_arch heuristics below still apply.
	[ -n "$package_arch" ] || package_arch="$(apk --print-arch 2>/dev/null)"

	case "$mach" in
		x86_64|amd64)
			echo "x86_64"; return 0 ;;
		aarch64|arm64)
			echo "aarch64"; return 0 ;;
		armv7*)
			arm_family="armv7" ;;
		armv6*|arm*)
			arm_family="arm" ;;
		mipsel*)
			echo "mipsel"; return 0 ;;
		mips*)
			detect_mips_endian; return 0 ;;
	esac

	if [ -n "$arm_family" ]; then
		arm_abi="$(detect_arm_float)"
		[ -z "$arm_abi" ] && {
			if [ -e /lib/ld-musl-armhf.so.1 ] || [ -e /lib/ld-musl-armhf.so.1.* ]; then
				arm_abi="musleabihf"
			elif [ -e /lib/ld-musl-arm.so.1 ] || [ -e /lib/ld-musl-arm.so.1.* ]; then
				arm_abi="musleabi"
			else
				case "$package_arch" in
					*eabihf*|*hard*|*hf*|*neon*|*vfp*) arm_abi="musleabihf" ;;
					*eabi*|*soft*) arm_abi="musleabi" ;;
				esac
			fi
		}
		[ -n "$arm_abi" ] && { echo "${arm_family}-${arm_abi}"; return 0; }
		echo "unsupported"; return 0
	fi

	case "$package_arch" in
		*x86_64*|*amd64*) echo "x86_64" ;;
		*aarch64*|*arm64*) echo "aarch64" ;;
		*mipsel*) echo "mipsel" ;;
		*mips*) detect_mips_endian ;;
		*) echo "unsupported" ;;
	esac
}

# Detect x86-64-v3. Go's GOAMD64=v3 requires all of:
# AVX, AVX2, BMI1, BMI2, F16C, FMA, LZCNT, MOVBE, XSAVE.
# Linux exposes LZCNT as the "abm" flag in /proc/cpuinfo, not "lzcnt";
# checking "lzcnt" misclassifies Intel Tiger Lake and other v3 CPUs.
# reF1nd/本仓库 ships a dedicated amd64v3 build for this micro-architecture
# level; preferring it on capable CPUs yields better performance, while the
# baseline amd64 build remains as a fallback. Each flag is checked
# independently (no ordering assumption, /proc/cpuinfo lists them with gaps).
cpu_supports_x86_64_v3() {
	local f flag
	f="$(grep -m1 '^flags' /proc/cpuinfo 2>/dev/null)"
	[ -n "$f" ] || return 1
	for flag in avx avx2 bmi1 bmi2 f16c fma abm movbe xsave; do
		case " $f " in *" $flag "*) ;; *) return 1 ;; esac
	done
	return 0
}

# Return the ordered candidate asset filenames for an architecture (space
# separated). On x86_64, when the CPU advertises x86-64-v3 we prefer the faster
# amd64v3 build and fall back to the baseline amd64 build (which runs on every
# x86_64 CPU); otherwise only the baseline amd64 build is used.
asset_candidates_for_arch() {
	local arch="$1"
	# 本仓库（自建带补丁内核）发布的资产命名（沿用 0.4.0 之前一致的约定，仅版本部分升级）：
	#   sing-box-<REFIND_VERSION>_<REFIND_ASSET_TAG>-linux-<arch>-musl.tar.gz
	# 例：sing-box-1.14.4-reF1nd_0.4.0-linux-amd64-musl.tar.gz
	# CI 打包时会把 REFIND_TAG 改写为本次发布标签（如 0.4.0）。
	# 注意：本项目自建，仅构建 amd64 / amd64v3 / arm64 三种（放弃 armv7/mipsle）。
	local ver="${REFIND_VERSION}" tag="${REFIND_ASSET_TAG}"
	case "$arch" in
		x86_64)
			if cpu_supports_x86_64_v3; then
				echo "sing-box-${ver}_${tag}-linux-amd64v3-musl.tar.gz sing-box-${ver}_${tag}-linux-amd64-musl.tar.gz"
			else
				echo "sing-box-${ver}_${tag}-linux-amd64-musl.tar.gz"
			fi
			;;
		aarch64)
			echo "sing-box-${ver}_${tag}-linux-arm64-musl.tar.gz"
			;;
		armv7*|mipsel*|*mipsle*)
			# 0.4.0 起本项目自建内核只构建 amd64/amd64v3/arm64 三种，不再提供
			# armv7 / mipsle。返回失败让上层提示「当前架构暂不支持」并保留
			# 现有内核，绝不误导用户去下载一个会 404 的文件。
			return 1
			;;
		*)
			return 1
			;;
	esac
}

# ---------- SHA-256 ----------
sha256_of() {
	local f="$1"
	[ -s "$f" ] || return 1
	command -v sha256sum >/dev/null 2>&1 || return 1
	sha256sum "$f" 2>/dev/null | awk '{print $1}'
}

# ---------- downloader ----------
get_downloader() {
	if command -v curl >/dev/null 2>&1; then
		echo "curl"; return 0
	elif command -v wget >/dev/null 2>&1; then
		echo "wget"; return 0
	fi
	return 1
}

# Best-effort NTP correction before downloading. A wrong-but-plausible clock
# (e.g. a few days/weeks behind, yet still a "normal" year) is invisible to the
# year-only clock_looks_unsynced heuristic in the init script, but it can still
# break HTTPS certificate validation (curl exit 60) and thus the core download.
# We attempt a bounded one-shot NTP step here so a mis-set clock gets a chance
# to correct itself right before we hit GitHub. Failure is non-fatal: if no NTP
# server is reachable, we proceed and the download fails with a clear curl
# return code. Bounded to ~10s so an unreachable server never hangs the update.
sync_time() {
	local ntpd_bin servers s args=''
	ntpd_bin="$(command -v ntpd 2>/dev/null)" || return 0
	servers="$(uci -q get system.ntp.server 2>/dev/null | tr '\n' ' ')"
	if [ -n "$servers" ]; then
		# Build the "-p <server>" args without relying on `printf --`, which
		# some minimal BusyBox printf builds do not special-case; a plain loop
		# is unambiguously ash-safe.
		for s in $servers; do
			args="$args -p $s"
		done
		# shellcheck disable=SC2086
		$ntpd_bin -n -q $args 2>/dev/null &
	else
		# No servers configured in UCI: fall back to public pools so the
		# one-shot sync still has something to query on a freshly flashed box.
		$ntpd_bin -n -q -p time1.aliyun.com -p pool.ntp.org 2>/dev/null &
	fi
	local pid=$!
	local i=0
	while [ "$i" -lt 10 ]; do
		sleep 1
		i=$((i + 1))
		kill -0 "$pid" 2>/dev/null || return 0
	done
	return 0
}

# 本地代理入口（mixed-inbound）。订阅更新那边叫 proxy_url，这里按需现取：
# init.d、面板、SSH 三种调用环境下 uci 都可用，多读一次的开销可以忽略。
proxy_endpoint() {
	local port

	port="$(uci -q get homeproxy.infra.mixed_port 2>/dev/null)"
	[ -n "$port" ] || return 1

	printf 'http://127.0.0.1:%s' "$port"
}

# 候选源列表，每条是「模式 URL」：P = 经本地代理，D = 直连。
#
# 顺序按现场需求定：**原地址走代理优先**。代理能用时它是唯一一条既快又完整
# 的路 —— 镜像服务器本身也是替我们回 GitHub 取，多绕这一圈只会更慢；而
# 直连 github.com 在国内基本拿不到。只有代理不可用（服务没跑、或节点全坏）
# 时才换成镜像地址走直连：镜像存在的意义正是「直连可达」。
#
# mode=direct 时跳过 P 那条：core_direct_retry() 已经把服务停了，代理端口
# 必然不通，再试一次只是白等一轮连接超时。
candidate_urls() {
	local url="$1" mode="${2:-auto}" prefix

	[ "$mode" = "github" ] && { printf 'D|%s\n' "$url"; return 0; }
	# auto 轮**只**给代理那条：服务运行时任何「直连」请求都会被 tproxy 劫持
	# 回当前节点，等于用同一个（可能已坏掉的）节点再试一次，白白多等一轮超时。
	# 直连是第二轮的职责——core_direct_retry() 会先停服务再走这里。
	if [ "$mode" = "auto" ]; then
		printf 'P|%s\n' "$url"
		return 0
	fi

	for prefix in $GH_PROXY_PREFIXES; do
		printf 'D|%s\n' "${prefix}${url}"
	done
	printf 'D|%s\n' "$url"
}

# Download a file with curl --retry 2 inside each mirror, then fail over.
# Usage: download_file SOURCE_URL OUTPUT_PATH PURPOSE [MIRROR]
# 下载文件并在日志中显示进度百分比与可读字节数。
# transfer 在后台运行，同时轮询已下载字节大小，使 UI（tail core_download.log）
# 能看到稳定推进，而不是在 4~33 分钟的下载里长时间无输出。
download_file() {
	local url="$1" out="$2" purpose="${3:-generic}" mirror="${4:-auto}"
	local downloader rc actual_url connect_timeout codefile LAST_HTTP=""
	local round_attempts="" label via_proxy candidate candidate_mode

	downloader="$(get_downloader "$purpose")" || return 1

	if [ "$purpose" = "asset" ]; then
		connect_timeout=15
	else
		connect_timeout=10
	fi

	for candidate in $(candidate_urls "$url" "$mirror"); do
		# 每换一个源之前复查：内核若已在下载途中被补好（离线包铺上了），
		# 立刻收手，别再换镜像重试。只对「开始时没就绪」的下载生效。
		# 返回 3 而不是 0/1：上层据此区分「没必要下了」与「下载失败」，
		# 既不会去试下一个候选，也不会把这次记成失败。
		if [ "$CORE_BAILOUT" = "1" ] && core_ready && core_variant_matches; then
			CORE_READY_ABORT=1
			log_download "检测到内核已就绪（$(installed_core_version)），停止下载"
			return 3
		fi
		candidate_mode="${candidate%%|*}"
		actual_url="${candidate#*|}"
		via_proxy=""

		if [ "$candidate_mode" = "P" ]; then
			via_proxy="$(proxy_endpoint)" || via_proxy=""

			# 读不到 mixed 端口（老配置没写 / uci 异常）就当没有代理，
			# 跳过这条直接走镜像轮，不要在这里卡住。
			[ -z "$via_proxy" ] && continue
		fi

		# 34MB 的包按镜像速度需 4~26 分钟。先打印源地址，避免首条进度
		# （慢链路上可能要等约 10 秒）之前 UI 看起来像卡死。
		if [ -n "$via_proxy" ]; then
			log_download "正在下载（源：${actual_url}，经代理 ${via_proxy}）"
		else
			log_download "正在下载（源：${actual_url}，直连）"
		fi
		case "$downloader" in
			curl)
				local total=0 cur=0 pct=0 last_pct=0 last_time=0 last_cur=0 pid now
				codefile="${out}.code"
				# HEAD 探测总大小；部分镜像不支持 HEAD 时 total=0，
				# 退化为只显示已下载字节数。
				if [ -n "$via_proxy" ]; then
					total="$(curl -sI --http1.1 --connect-timeout "$connect_timeout" --proxy "$via_proxy" "$actual_url" 2>/dev/null \
						| awk '{s=tolower($0)} s ~ /^content-length:/ {gsub(/\r/,"",$2); v=$2} END{print v+0}')"
				else
					total="$(curl -sI --http1.1 --connect-timeout "$connect_timeout" "$actual_url" 2>/dev/null \
						| awk '{s=tolower($0)} s ~ /^content-length:/ {gsub(/\r/,"",$2); v=$2} END{print v+0}')"
				fi
				rm -f "$codefile" "$out"
				if [ -n "$via_proxy" ]; then
					curl -fsSL --http1.1 --connect-timeout "$connect_timeout" \
						--speed-limit 6144 --speed-time 60 --max-time 7200 \
						-A "luci-app-homeproxy" --proxy "$via_proxy" \
						-o "$out" -w '%{http_code}' "$actual_url" >"$codefile" 2>/dev/null &
				else
					curl -fsSL --http1.1 --connect-timeout "$connect_timeout" \
						--speed-limit 6144 --speed-time 60 --max-time 7200 \
						-A "luci-app-homeproxy" \
						-o "$out" -w '%{http_code}' "$actual_url" >"$codefile" 2>/dev/null &
				fi
				pid=$!
				while kill -0 "$pid" 2>/dev/null; do
					# 同 fetch_panel.sh：curl 后台启动，输出文件可能尚未创建，
					# 直接 `wc -c < 文件` 会触发 shell 重定向报错，先判存在。
					cur=0
					[ -f "$out" ] && cur="$(wc -c < "$out" 2>/dev/null | tr -d ' ')"
					[ -z "$cur" ] && cur=0
					now=$(date +%s)
					# 下载途中内核被补好（离线包铺上了）就掐掉这次 curl：
					# 一次传输可能跑几十分钟，只在候选轮次之间检查来不及。
					if [ "$CORE_BAILOUT" = "1" ] && core_ready && core_variant_matches; then
						kill "$pid" 2>/dev/null
						wait "$pid" 2>/dev/null
						rm -f "$out" "$codefile"
						CORE_READY_ABORT=1
						log_download "检测到内核已就绪（$(installed_core_version)），停止下载"
						return 3
					fi
					if [ "$total" -gt 0 ]; then
						pct=$(( cur * 100 / total ))
						if [ "$pct" -ge "$((last_pct + 5))" ] || [ "$pct" -ge 100 ] || [ "$((now - last_time))" -ge 10 ]; then
							log_download "下载进度 ${pct}%（$(human_size "$cur")/$(human_size "$total")）：${actual_url}"
							last_pct=$pct; last_time=$now
						fi
					else
						if [ "$cur" -ge "$((last_cur + 1048576))" ] || [ "$((now - last_time))" -ge 10 ]; then
							log_download "已下载 $(human_size "$cur")（总大小未知）：${actual_url}"
							last_cur=$cur; last_time=$now
						fi
					fi
					sleep 1
				done
				wait "$pid"; rc=$?
		if [ "$rc" -eq 0 ] && [ "$total" -gt 0 ]; then
			log_download "下载进度 100%（$(human_size "$total")/$(human_size "$total")）：${actual_url}"
		fi
				LAST_HTTP="$(cat "$codefile" 2>/dev/null | tr -d ' \r\n')"
				rm -f "$codefile"
				;;
			wget)
				if [ -n "$via_proxy" ]; then
					http_proxy="$via_proxy" https_proxy="$via_proxy" \
						wget -q -T 60 -O "$out" "$actual_url" >/dev/null 2>&1
				else
					wget -q -T 60 -O "$out" "$actual_url" >/dev/null 2>&1
				fi
				rc=$?
				;;
			*)
				return 1
				;;
		esac

		if [ "$rc" -eq 0 ] && [ -s "$out" ]; then
			if [ "$purpose" = "asset" ]; then
				# 校验镜像确实返回了 gzip 压缩的 tar 包。错误镜像可能以
				# HTTP 200 返回 HTML 错误页，必须校验内容。
				if ! tar -tzf "$out" >/dev/null 2>&1; then
					log_download "下载内容不是有效的 tar.gz 包（疑似错误页面），继续尝试下一个源：${actual_url}"
					rm -f "$out"
					continue
				fi
			fi
			log_download "下载成功：${actual_url}"
			DOWNLOAD_ATTEMPTS="${DOWNLOAD_ATTEMPTS}${DOWNLOAD_ATTEMPTS:+; }${round_attempts}"
			return 0
		fi
		# 每个源失败的返回码都要留档：全失败时汇总成一行给用户看，
		# 才分得清「域名死了(6)」「超时(28)」「文件不对(22)」。
		label="${actual_url#*://}"
		label="${label%%/*}"
		log_download "下载失败（返回码 ${rc}，HTTP ${LAST_HTTP:-000}）：${actual_url}"
		round_attempts="${round_attempts}${round_attempts:+; }${label}=rc${rc}/http${LAST_HTTP:-000}"
		rm -f "$out"
	done

	DOWNLOAD_ATTEMPTS="${DOWNLOAD_ATTEMPTS}${DOWNLOAD_ATTEMPTS:+; }${round_attempts}"
	return 1
}

# 压缩包名 -> 内置校验值（见文件顶部 CORE_SHA256_* 常量）
builtin_sha256_for_asset() {
	local asset="$1"
	case "$asset" in
		*-linux-amd64v3-musl-upx.tar.gz) printf '%s' "$CORE_SHA256_AMD64V3_UPX" ;;
		*-linux-amd64-musl-upx.tar.gz)   printf '%s' "$CORE_SHA256_AMD64_UPX" ;;
		*-linux-arm64-musl-upx.tar.gz)   printf '%s' "$CORE_SHA256_ARM64_UPX" ;;
		*-linux-amd64v3-musl.tar.gz)     printf '%s' "$CORE_SHA256_AMD64V3" ;;
		*-linux-amd64-musl.tar.gz)       printf '%s' "$CORE_SHA256_AMD64" ;;
		*-linux-arm64-musl.tar.gz)       printf '%s' "$CORE_SHA256_ARM64" ;;
		*-linux-armv7-musl.tar.gz)       printf '%s' "$CORE_SHA256_ARMV7" ;;
		*-linux-mipsle-musl.tar.gz)      printf '%s' "$CORE_SHA256_MIPSLE" ;;
		*) printf '%s' "" ;;
	esac
}

# 「启用 UPX 压缩」开关（默认关闭）。开启后下载/安装 UPX 压缩内核，关闭后
# 下载/安装未压缩内核；这正是「保存并应用」时切换内核形态的依据。
core_upx_enabled() {
	local v
	v="$(uci -q get homeproxy.config.core_upx 2>/dev/null)"
	# 默认关闭；只有用户明确保存为 1 才开启。老配置没有这个选项时也按关闭处理。
	[ -z "$v" ] && v=0
	[ "$v" = "1" ]
}

core_variant_wanted() {
	if core_upx_enabled; then
		printf '%s\n' "upx"
	else
		printf '%s\n' "normal"
	fi
}

# UPX 压缩过的 ELF 会保留 "UPX!" 标记；用实际文件判断，避免 core.state 与
# 手工替换后的二进制不一致。grep -q 命中即停，29MB 内核在设备上开销很小。
core_installed_variant() {
	[ -x "$CORE_BIN" ] || return 1
	# UPX 压缩过的 ELF 会在文件头附近留下 "UPX!" 标记。只读前 512KB 判断即可，
	# 切勿 grep 整个二进制：sing-box 解压后 ~87MB，全文件扫描在冷缓存 / 低内存
	# 设备上要 6 秒以上——这会让 singbox_core_status（内核管理）卡到 5~6 秒，
	# 进而拖住整个「服务状态」页（2026-12-06 用户反馈：内核管理一直「加载中」、
	# 切选项卡卡顿）。head -c 512K 只读首块，恒定 ~0ms。
	if head -c 524288 "$CORE_BIN" 2>/dev/null | LC_ALL=C grep -q 'UPX!' 2>/dev/null; then
		printf '%s\n' "upx"
	else
		printf '%s\n' "normal"
	fi
}

core_variant_matches() {
	local wanted installed
	wanted="$(core_variant_wanted)"
	installed="$(core_installed_variant)" || return 1
	[ "$installed" = "$wanted" ]
}

# 普通资产 -> 同版本的 UPX 压缩资产。CI 只发布 -musl.tar.gz 的压缩副本。
upx_asset_for_asset() {
	local asset="$1"
	case "$asset" in
		*-musl.tar.gz) printf '%s\n' "${asset%-musl.tar.gz}-musl-upx.tar.gz" ;;
		*) return 1 ;;
	esac
}

# SHA-256 verification.
#
# 校验值优先级：
#   1) 内置常量（CI 发版注入，最可信：不经过镜像、不依赖 Release 附带文件）
#   2) /etc/homeproxy/<asset>.sha256（手工放置，第一列 = 十六进制摘要）
# 两者都没有时按 CORE_SHA256_MISSING 处理（默认告警放行）。
#
# 注意：reF1nd 上游本身不发布 .sha256（v1.14.3-reF1nd 与 v1.15.0-alpha.11-reF1nd
# 的 asset 列表里都没有），所以旧实现逐个镜像去请求 `<asset>.sha256`，白扔了
# 7 个候选 URL x 每次 3 次重试的延迟，还刷出一堆假「下载失败」。这里不再联网
# 找校验和，只认内置值或本地文件。
verify_sha256() {
	local asset="$1" file="$2" expected='' sum source=''
	local sum_file="${HP_DIR}/${asset}.sha256"

	expected="$(builtin_sha256_for_asset "$asset")"
	if [ -n "$expected" ]; then
		source="内置校验值"
	elif [ -f "$sum_file" ]; then
		expected="$(awk '{print $1}' "$sum_file" 2>/dev/null | head -n1)"
		[ -n "$expected" ] && source="本地校验文件 ${sum_file}"
	fi

	# Guard against a malformed digest: only a real 64-character hex digest
	# counts as a checksum. Normalised to lower case so a hand-written (or
	# upper-case) built-in constant still matches sha256sum's output.
	case "$expected" in
		*[!0-9a-fA-F]*) expected='' ;;
	esac
	[ ${#expected} -eq 64 ] || expected=''
	[ -n "$expected" ] && expected="$(printf '%s' "$expected" | tr 'A-F' 'a-f')"

	if [ -z "$expected" ]; then
		if [ "$CORE_SHA256_MISSING" = "fail" ]; then
			log_download "拒绝安装：${asset} 没有内置 SHA256 校验值，且 CORE_SHA256_MISSING=fail（若用的是本仓库 release，说明 CI 未成功注入校验值）"
			return 1
		fi
		log_download "警告：${asset} 没有内置 SHA256 校验值（本地编译或指向旧 release），跳过完整性校验，仅依赖 HTTPS 传输保护；可把 CORE_SHA256_MISSING 设为 fail 强制校验"
		return 0
	fi

	sum="$(sha256_of "$file")"
	if [ -z "$sum" ]; then
		log_download "拒绝安装：无法计算 ${asset} 的 SHA256（缺少 sha256sum 或文件为空）"
		return 1
	fi

	if [ "$sum" = "$expected" ]; then
		log_download "SHA256 校验通过（${source}）：${sum}"
		return 0
	fi

	log_download "SHA256 校验失败（${source}）：期望 ${expected}，实际 ${sum}（拒绝安装。若通过第三方镜像下载，请换镜像或改用 github 直连）"
	return 1
}

# ---------- cache / install ----------
clear_cache() {
	rm -rf "${CACHE_DIR}"
	mkdir -p "${CACHE_DIR}"
}

record_state() {
	local version="$1" arch="$2" dir tmp
	dir="$(dirname "$STATE_FILE")"
	mkdir -p "$dir" 2>/dev/null
	tmp="${STATE_FILE}.$$"
	{
		echo "version=${version}"
		echo "arch=${arch}"
		echo "time=$(date '+%Y-%m-%d %H:%M:%S')"
	} >"$tmp" 2>/dev/null && mv -f "$tmp" "$STATE_FILE" 2>/dev/null
}

installed_core_version() {
	[ -x "$CORE_BIN" ] || return 1
	"$CORE_BIN" version 2>/dev/null | sed -n 's/^sing-box version //p' | head -n1
}

extract_and_install() {
	local archive="$1" tmp_dir bin bin_size free old_size dest_dir staged old_removed=0

	tmp_dir="$(mktemp -d "${CACHE_DIR}/extract.XXXXXX")" || return 1
	tar -xzf "$archive" -C "$tmp_dir" >/dev/null 2>&1 || { rm -rf "$tmp_dir"; return 1; }

	bin="$(find "$tmp_dir" -type f -name sing-box 2>/dev/null | head -n1)"
	if [ -z "$bin" ]; then
		log_download "压缩包内未找到 sing-box 可执行文件"
		rm -rf "$tmp_dir"
		return 1
	fi

	chmod 0755 "$bin" 2>/dev/null
	# Health check: a wrong-arch binary (e.g. amd64v3 on a non-v3 CPU) would
	# SIGILL here. Refuse to install so the caller can fall back to the next
	# candidate (the baseline amd64 build) instead of leaving a dead binary.
	if ! "$bin" version >/dev/null 2>&1; then
		# NOTE: log the archive path, not `${asset}`. `asset` lives in the
		# caller (download_and_install); under `set -u` referencing it here
		# is only safe when the caller happens to have set it, and the
		# manual-archive path can reach this function with no such variable.
		log_download "内核健康检查未通过（可能架构不匹配或缺少运行依赖），不安装此候选：${archive}"
		rm -rf "$tmp_dir"
		return 1
	fi

	bin_size="$(wc -c <"$bin" 2>/dev/null | tr -d ' ')"
	case "$bin_size" in ''|*[!0-9]*) bin_size=0 ;; esac
	dest_dir="$(dirname "$CORE_BIN")"
	free="$(disk_free_bytes "$dest_dir")"
	case "$free" in ''|*[!0-9]*) free=0 ;; esac
	old_size=0
	if [ -f "$CORE_BIN" ]; then
		old_size="$(wc -c <"$CORE_BIN" 2>/dev/null | tr -d ' ')"
		case "$old_size" in ''|*[!0-9]*) old_size=0 ;; esac
	fi

	# 同目录 cp + mv 才不会跨文件系统截断。原先直接 `mv "$bin" "$CORE_BIN"`：
	# 缓存通常在 /tmp(tmpfs)，目标在 overlay，跨设备时 BusyBox mv 先拷贝再删除，
	# 中途 ENOSPC 会把旧内核覆盖成半截文件（234 现场 core 从 83M 变 78.1M，
	# 之后每次 version 都 SIGSEGV）。这里先确认空间；不够但旧内核腾出来够时，
	# 明确记录后移除旧内核再复制。
	if [ "$free" -gt 0 ] && [ "$free" -lt "$((bin_size + CORE_INSTALL_MARGIN))" ]; then
		if [ "$old_size" -gt 0 ] && [ "$((free + old_size))" -ge "$((bin_size + CORE_INSTALL_MARGIN))" ]; then
			log_download "目标分区可用空间 $(human_size "$free") 不足以安装 $(human_size "$bin_size")，先移除旧内核 $(human_size "$old_size") 再写入新内核"
			if ! rm -f "$CORE_BIN"; then
				log_download "移除旧内核失败，放弃本次安装（未改动其他文件）"
				rm -rf "$tmp_dir"
				return 1
			fi
			old_removed=1
		else
			log_download "空间不足：新内核 $(human_size "$bin_size")，目标分区仅剩 $(human_size "$free")；未改动现有内核"
			rm -rf "$tmp_dir"
			return 2
		fi
	fi

	staged="${CORE_BIN}.new.$$"
	if ! cp -f "$bin" "$staged"; then
		log_download "复制内核到目标分区失败（空间不足或只读文件系统）"
		rm -f "$staged"
		rm -rf "$tmp_dir"
		# 旧内核已经为了让位被删除：按“空间不足”返回 2，让调用方明确
		# 记录空间不足；否则调用方只会看到普通安装失败。
		[ "$old_removed" = 1 ] && return 2
		return 1
	fi
	chmod 0755 "$staged" 2>/dev/null
	chown root:root "$staged" 2>/dev/null
	if ! mv -f "$staged" "$CORE_BIN"; then
		log_download "替换内核失败，保留临时文件 ${staged}"
		rm -rf "$tmp_dir"
		[ "$old_removed" = 1 ] && return 2
		return 1
	fi
	rm -rf "$tmp_dir"
	return 0
}

# 选择可用空间足够的缓存目录。默认的 /tmp 在 OpenWrt 上是 tmpfs（内存盘），
# 在小内存路由器上可能小于 34MB 内核包 + 解压所需，导致下载报
# “No space left on device”。/tmp 空间不足时改到 /etc/homeproxy（overlay 闪存），
# 通常空间更充裕。
setup_cache_dir() {
	local tmp_free need=104857600  # 100MB 余量：34MB tar 包 + 解压
	tmp_free="$(disk_free_bytes /tmp)"
	if [ "$tmp_free" -lt "$need" ]; then
		CACHE_DIR="${HP_DIR}/core-dl"
		log_download "提示：/tmp（内存盘）可用空间仅 $(human_size "$tmp_free")，不足 100MB，缓存目录改用 ${CACHE_DIR}（/etc/homeproxy 在闪存 overlay 上空间通常更足）。"
	else
		CACHE_DIR="/tmp/homeproxy-core-dl"
	fi
}

# 服务运行时，路由器自身出站会被 homeproxy 的 nft tproxy 规则劫持
# （firewall_post.ut 的 homeproxy_output_redir）：curl 拿到的不是「直连」，
# 而是「当前选中的那个代理节点」。而「要更新内核」往往恰恰是「代理已经
# 不工作」的时刻 —— 于是镜像一个都连不上，日志里一片 `返回码 6` / `28`。
#
# 第一轮（不停服务）全失败后，临时停一次服务：stop_service 会做
# firewall_teardown，nft 劫持与 DNS 劫持一起撤掉，这一轮才是真的直连。
# 无论成败都立刻恢复，避免把局域网一直挂在「代理停了」的状态上。
CORE_DIRECT_RETRY_STOPPED=''

# 服务是否在运行。**不走 `init.d running`**：rc.common 的每个动作都要拿
# procd 锁（`lock -w`，没有超时），而这里只是想知道一个事实。0.2.14 现场：
# 内核缺失 → 后台下载 → 本函数去问 `init.d running`，恰好同时有 procd 触发器
# 发起的 start 握着那把锁，两边永久互等 —— `ps` 里一个 `init.d running` 挂了
# 十分钟，三个 start 排在它后面，整套自救彻底停摆（内核已经装好也起不来，
# 只能人工 kill）。判断「有没有进程」不需要任何锁。
service_running() {
	if command -v pgrep >/dev/null 2>&1; then
		pgrep -f '[s]ing-box run' >/dev/null 2>&1
	else
		ps w 2>/dev/null | grep -q '[s]ing-box run'
	fi
}

# 有没有别的 init.d start 正在跑（不要和自己、自己的父进程混淆）。
other_start_running() {
	local p
	for p in $(pgrep -f 'init\.d/homeproxy start' 2>/dev/null); do
		[ "$p" = "$$" ] && continue
		[ "$p" = "$PPID" ] && continue
		return 0
	done
	return 1
}

# 面板下载脚本是否正在跑。
#
# core_direct_retry() 会临时 stop 服务来走真直连，而 fetch_panel.sh 的
# 「直连轮」做的是同一件事（也是 stop → 下载 → start）。两边各自的
# other_start_running() 只看 init.d start，**互相看不见对方**，于是：
#   面板刚 stop 掉服务走直连 → 内核下载这一轮失败也去 stop（已停，无害）
#   → 但两边随后各 start 一次，第二次 start 会把第一次刚拉起的实例重启掉，
#   面板下载因此被掐断，日志里是「下载进度突然停在 x%」。
# 这里让内核侧先看一眼面板侧：它在跑就跳过「停服务」，用当前状态直接试，
# 宁可这一轮直连不纯，也不去打断对方。
panel_download_running() {
	if command -v pgrep >/dev/null 2>&1; then
		pgrep -f '[f]etch_panel\.sh' >/dev/null 2>&1
	else
		ps w 2>/dev/null | grep -q '[f]etch_panel\.sh'
	fi
}

core_direct_retry() {
	local url="$1" out="$2"

	# 服务在跑：路由器自身出站被 tproxy 劫持，「直连镜像」其实还是走当前那个
	# 节点（而它往往正是坏掉的那个）。停一次服务，firewall_teardown 会把 nft
	# 与 DNS 劫持一并撤掉，这一轮才是真直连；下完由 core_direct_restore 起回来。
	#
	# 服务**没在跑**：没有劫持可绕 —— 但这不等于「不用试」！0.2.12 现场：
	# 内核文件缺失导致服务根本起不来，这里 return 1 直接放弃，四个镜像一次
	# 都没试，设备在「无内核」状态卡了 12 分钟（41 次重试全部只打了 github
	# 直连，全部 rc7），只能人工 SSH 传内核。内核缺失正是最需要镜像的时刻，
	# 此时应当**不停服务、直接进镜像轮**。
	if panel_download_running; then
		# 面板下载正在跑：它自己会 stop/start 服务走真直连。这里再 stop 一次
		# 会把它的直连轮掐断（随后两次 start 互相重启实例）。宁可这一轮直连
		# 不纯，也不打断对方 —— 面板下不下来比内核慢一点更影响用户。
		log_download "面板下载任务正在运行，本轮跳过「临时停服务」（避免打断它），直接走镜像轮。"
	elif service_running; then
		log_download "全部源都不可用，疑似当前代理节点已失效。临时停止 homeproxy 改用直连再试一轮（下载结束后自动恢复服务）"
		/etc/init.d/homeproxy stop >/dev/null 2>&1
		CORE_DIRECT_RETRY_STOPPED=1

		# stop_service 要 teardown nft、重启 dnsmasq，给它一点时间落地，
		# 否则紧接着发出的 curl 仍可能命中尚未撤掉的规则。
		sleep 2
	else
		log_download "服务当前未运行（没有代理可借），不停服务，直接走镜像直连再试一轮。"
	fi

	# 无论哪条分支都要先把「第一轮的账」挪到 proxied 桶里，否则汇总行会把
	# 经代理的失败写成「直连：github.com=rc7」，看起来像镜像没配上。
	DOWNLOAD_ATTEMPTS_PROXIED="$DOWNLOAD_ATTEMPTS"
	DOWNLOAD_ATTEMPTS=""

	download_file "$url" "$out" asset direct
	return 0
}

core_direct_restore() {
	[ -n "$CORE_DIRECT_RETRY_STOPPED" ] || return 0
	CORE_DIRECT_RETRY_STOPPED=''

	# 已经有人在启动就别再插一脚：rc.common 的锁没有超时，两个 start 撞在
	# 一起会互相等到天荒地老。这时内核已经装好，对方那次启动会把它用起来。
	if other_start_running; then
		log_download "已有启动流程在跑，跳过自动重启（内核已就绪）。"
		return 0
	fi

	if /etc/init.d/homeproxy start >/dev/null 2>&1; then
		log_download "已重新启动 homeproxy。"
	else
		log_download "警告：homeproxy 未能自动重新启动，请到「服务状态」页确认，必要时手动执行 /etc/init.d/homeproxy start"
	fi

	return 0
}

# 下载单个发布资产到缓存并校验。普通内核与 UPX 压缩内核共用这一条路径。
# 返回 3 = 下载途中发现内核已就绪、主动放弃（不是失败），上层不应再试候选。
fetch_core_asset() {
	local asset="$1" asset_url detail rc

	setup_cache_dir
	clear_cache

	DOWNLOAD_ATTEMPTS=""
	DOWNLOAD_ATTEMPTS_PROXIED=""

	# 包没走过 CI（REFIND_TAG 还是内核源码 tag）：拼出的资产名必然 404。
	# 直接拒绝并说清原因，不要让用户对着「返回码 22 / HTTP 404」猜网络。
	if ! ci_metadata_injected; then
		log_download "拒绝下载：本包未注入发布标签（REFIND_TAG=${REFIND_TAG} 仍是内核源码 tag），拼出的资产名在 Release 里不存在。"
		log_download "原因：该包不是本仓库 CI 构建的（本地 make、或手工替换过脚本）。离线包不受影响；要在线下载内核请使用 Releases 里的官方包。"
		return 1
	fi

	asset_url="https://github.com/${REFIND_REPO}/releases/download/${REFIND_TAG}/${asset}"
	log_download "开始下载 reF1nd 内核：${asset}"

	download_file "$asset_url" "${CACHE_DIR}/${asset}" asset auto
	rc=$?
	if [ "$rc" -eq 3 ]; then
		rm -f "${CACHE_DIR}/${asset}"
		return 3
	fi
	if [ "$rc" -ne 0 ]; then
		core_direct_retry "$asset_url" "${CACHE_DIR}/${asset}"
		core_direct_restore
		# 直连重试那一轮也可能在内核被补好后主动收手。
		if [ "$CORE_READY_ABORT" = "1" ]; then
			rm -f "${CACHE_DIR}/${asset}"
			return 3
		fi
	fi

	if [ ! -s "${CACHE_DIR}/${asset}" ]; then
		# 一行收口，并且把每个源的返回码带上：6=域名解析不了，
		# 28=超时，22=HTTP 4xx/5xx。没有这串数字，用户只能看到
		# 「下载失败」四个字，分不清是自己的网络问题还是镜像失效。
		detail=""
		if [ -n "$DOWNLOAD_ATTEMPTS_PROXIED" ]; then
			detail="经代理：${DOWNLOAD_ATTEMPTS_PROXIED}"
		fi
		if [ -n "$DOWNLOAD_ATTEMPTS" ]; then
			[ -n "$detail" ] && detail="${detail}｜"
			detail="${detail}直连：${DOWNLOAD_ATTEMPTS}"
		fi
		log_download "下载失败：${asset}（所有源都不可用 ${detail:-无记录}）"
		return 1
	fi

	log_download "下载完成，开始校验"
	if ! verify_sha256 "$asset" "${CACHE_DIR}/${asset}"; then
		rm -f "${CACHE_DIR}/${asset}"
		return 1
	fi
	return 0
}

# Download and install the core variant selected by the UI switch.
#   开关关闭 -> 只下载未压缩资产；开关开启 -> 只下载同版本 -upx 资产。
# 不再把「空间不足」当成自动改下 UPX 的触发条件：用户勾了什么就装什么，
# 失败时保留现有内核，绝不让旧内核半途被截断。
download_and_install_impl() {
	local arch="$1" asset="$2"
	local wanted selected rc

	wanted="$(core_variant_wanted)"
	if [ "$wanted" = "upx" ]; then
		selected="$(upx_asset_for_asset "$asset")" || {
			log_download "没有与 ${asset} 对应的 UPX 压缩资产，保留现有内核"
			return 1
		}
	else
		selected="$asset"
	fi

	fetch_core_asset "$selected"
	rc=$?
	if [ "$rc" -eq 3 ]; then
		# 下载途中内核已被补好（离线包铺上了）：不是失败，也别装缓存里的东西。
		return 3
	fi
	if [ "$rc" -ne 0 ]; then
		return 1
	fi

	extract_and_install "${CACHE_DIR}/${selected}"
	rc=$?
	if [ "$rc" -eq 0 ]; then
		record_state "$REFIND_VERSION" "$arch"
		if [ "$wanted" = "upx" ]; then
			log_download "UPX 压缩内核安装成功：$($CORE_BIN version 2>/dev/null | head -n1)"
		else
			log_download "未压缩内核安装成功：$($CORE_BIN version 2>/dev/null | head -n1)"
		fi
		return 0
	fi

	if [ "$rc" -eq 2 ]; then
		if [ "$wanted" = "upx" ]; then
			log_download "空间不足：UPX 压缩内核 ${selected} 无法安装，保留现有内核"
		else
			log_download "空间不足：未压缩内核 ${selected} 无法安装，保留现有内核。如设备空间确实不足，可勾选「启用 UPX 压缩」后重试"
		fi
	else
		log_download "安装失败：${selected}"
	fi
	return 1
}

download_and_install() {
	local rc
	download_and_install_impl "$@"
	rc=$?
	clear_cache
	return "$rc"
}

# Ensure a usable reF1nd core is present. Returns 0 when /usr/bin/sing-box
# exists (correct version, or at least an existing binary), 1 otherwise.
# 本地是否已有「基版本匹配」的可执行内核。
#
# 纯本地判断：不联网、不下载、不加锁 —— 启动路径用它决定「继续启动」还是
# 「转入后台下载」。ensure_core() 会 sync_time、探测架构、必要时开始下载，
# 那是几十秒到几十分钟的事，绝不能放在服务启动的同步路径上
# （0.2.13 现场：apk 安装里的 init.d start 被 26 MB 下载卡住 10 分钟，
# 期间它一直占着 procd 锁，面板点「启动/重载」全部排队）。
core_ready() {
	local cur

	[ -x "$CORE_BIN" ] || return 1
	cur="$(installed_core_version)"
	[ "${cur%%_*}" = "${REFIND_VERSION}" ] || return 1
	return 0
}

ensure_core() {
	local arch candidates asset cur_ver cur_base rc

	sync_time
	arch="$(detect_arch_name)"
	log_download "检测到设备架构：${arch}"

	if [ "$arch" = "unsupported" ]; then
		log_download "当前架构暂不支持，reF1nd 尚未提供该架构二进制（作者后续可能提供）"
		[ -x "$CORE_BIN" ] && return 0
		return 1
	fi

	if ! candidates="$(asset_candidates_for_arch "$arch")"; then
		log_download "架构 ${arch} 暂无可下载的 reF1nd 二进制程序（作者后续可能提供）"
		[ -x "$CORE_BIN" ] && return 0
		return 1
	fi

	cur_ver="$(installed_core_version)"
	# 二进制可能是自编译的 "<base>_<插件版本>"（如 1.14.4-reF1nd_0.4.0），
	# 也可能是不带后缀的纯 "<base>"。只比较 `_` 之前的基础版本号，因此：
	#   · 旧版内核、或纯 "<base>" 串，都能被正确识别为「已是目标版本」；
	#   · 需要升级到 1.14.4 时（base 不同）会正常触发下载。
	cur_base="${cur_ver%%_*}"
	if [ -x "$CORE_BIN" ] && [ "$cur_base" = "$REFIND_VERSION" ] && core_variant_matches; then
		log_download "reF1nd 内核已是最新版本：${cur_ver}"
		return 0
	fi
	if [ -x "$CORE_BIN" ] && [ "$cur_base" = "$REFIND_VERSION" ]; then
		log_download "内核版本已是最新，但压缩形态为 $(core_installed_variant)，设置要求 $(core_variant_wanted)，开始切换"
	fi

	# 能走到这里说明内核还没就绪，允许在下载途中发现「已被补好」时收手
	# （典型：后台 ensure 正在下，用户同时跑离线包 install.sh 铺好了内核）。
	CORE_BAILOUT=1
	for asset in $candidates; do
		download_and_install "$arch" "$asset"
		rc=$?
		if [ "$rc" -eq 3 ]; then
			# 途中内核已就绪：当作成功，不再试下一个候选。
			return 0
		fi
		if [ "$rc" -eq 0 ]; then
			return 0
		fi
		log_download "候选内核 ${asset} 下载/安装失败，尝试下一个候选（若存在）"
	done

	# Download failed: fall back to any existing binary so the service can still
	# attempt to run (it may be a stale but working version).
	if [ -x "$CORE_BIN" ]; then
		log_download "reF1nd 内核下载/更新失败，继续使用已有内核（版本 $(installed_core_version)）"
		return 0
	fi

	# Last resort: an archive placed manually by the user, e.g. copied over
	# SSH when every mirror is unreachable:
	#   scp sing-box-1.14.4-reF1nd_<发布tag>-linux-amd64-musl.tar.gz root@router:/etc/homeproxy/sing-box.tar.gz
	if [ -f "${HP_DIR}/sing-box.tar.gz" ]; then
		log_download "尝试安装手动放置的内核：${HP_DIR}/sing-box.tar.gz"
		if extract_and_install "${HP_DIR}/sing-box.tar.gz"; then
			record_state "$REFIND_VERSION" "$arch"
			log_download "手动放置的内核安装成功：$($CORE_BIN version 2>/dev/null | head -n1)"
			return 0
		fi
		log_download "手动放置的内核安装失败：${HP_DIR}/sing-box.tar.gz"
	fi

	log_download "reF1nd 内核缺失且下载失败，无法启动服务"
	log_download "提示：若系统时间未同步（NTP 未校时），HTTPS 证书校验会失败（curl 返回码 60）；请先确认 date 与真实时间一致"
	return 1
}

# Force a re-download regardless of the installed version.
update_core() {
	local arch candidates asset was_ready=0 rc
	sync_time
	# 本次是否「一开始内核就已就绪」。面板「更新内核」按钮走的就是本函数，
	# 那是用户明确要求强制重下 —— 下面的「就绪即停」复查不能把它挡掉。
	if core_ready && core_variant_matches; then
		was_ready=1
	fi
	arch="$(detect_arch_name)"
	if [ "$arch" = "unsupported" ]; then
		log_download "当前架构暂不支持，reF1nd 尚未提供该架构二进制"
		echo "unsupported"
		return 1
	fi
	if ! candidates="$(asset_candidates_for_arch "$arch")"; then
		log_download "架构 ${arch} 暂无可下载的 reF1nd 二进制程序"
		echo "no_asset"
		return 1
	fi
	# 只有「开始时还没就绪」的下载才允许提前收手。CORE_BAILOUT 传给
	# download_file()，让它在传输途中（每次进度轮询、每个镜像切换前）复查。
	if [ "$was_ready" = "0" ]; then
		CORE_BAILOUT=1
	fi
	for asset in $candidates; do
		# 只有「开始时还没就绪」的下载才允许提前收手：内核可能在下载途中被
		# 别的途径补上了（最典型：先 start 触发了后台下载，随后跑离线包
		# install.sh 把 86.9MB 的 sing-box 铺好）。继续下只会白耗流量，下载
		# 成功后的 extract_and_install 还会把刚铺的内核覆盖回旧版本。
		if [ "$was_ready" = "0" ] && core_ready && core_variant_matches; then
			log_download "检测到内核已就绪（$(installed_core_version)），停止下载"
			echo "ok"
			return 0
		fi
		download_and_install "$arch" "$asset"
		rc=$?
		if [ "$rc" -eq 3 ]; then
			# 下载途中内核已被补好：当作成功收手，不再试下一个候选。
			echo "ok"
			return 0
		fi
		if [ "$rc" -eq 0 ]; then
			echo "ok"
			return 0
		fi
		log_download "候选内核 ${asset} 下载/安装失败，尝试下一个候选（若存在）"
	done

	# 候选都失败后内核可能已被离线包补好（上面只在每轮开头查）。
	if [ "$was_ready" = "0" ] && core_ready && core_variant_matches; then
		log_download "检测到内核已就绪（$(installed_core_version)），停止下载"
		echo "ok"
		return 0
	fi

	# Same manual-archive fallback as ensure_core(), so the UI button can also
	# recover when no mirror is reachable.
	if [ -f "${HP_DIR}/sing-box.tar.gz" ] && extract_and_install "${HP_DIR}/sing-box.tar.gz"; then
		record_state "$REFIND_VERSION" "$arch"
		echo "ok"
		return 0
	fi

	log_download "手动更新失败：所有镜像及手动放置的内核均未成功"
	log_download "提示：若系统时间未同步（NTP 未校时），HTTPS 证书校验会失败（curl 返回码 60）；请先确认 date 与真实时间一致"
	echo "failed"
	return 1
}

# Print machine-readable status for the LuCI backend.
print_status() {
	local arch cur_ver candidates asset
	arch="$(detect_arch_name)"
	cur_ver="$(installed_core_version)"
	# Use the same candidate logic as ensure/update so the UI reflects what
	# would actually be downloaded (on x86-64-v3 capable CPUs the preferred
	# first candidate is the amd64v3 build, with baseline amd64 as fallback).
	if candidates="$(asset_candidates_for_arch "$arch")"; then
		asset_available="1"
		asset="${candidates%% *}"
		if core_upx_enabled; then
			if ! asset="$(upx_asset_for_asset "$asset")"; then
				asset_available="0"
				asset=""
			fi
		fi
	else
		asset_available="0"
		asset=""
	fi
	[ -z "$cur_ver" ] && cur_ver="-"
	echo "arch=${arch}"
	echo "asset_available=${asset_available}"
	echo "asset=${asset}"
	echo "installed_version=${cur_ver}"
	echo "installed_variant=$(core_installed_variant 2>/dev/null)"
	echo "wanted_variant=$(core_variant_wanted)"
	echo "refind_version=${REFIND_VERSION}"
	echo "target_version=${CORE_TARGET_VERSION}"
}

# 这次内核下载是谁触发的。三条入口：init.d 启动时的 ensure、面板「更新内核」
# 按钮（经 update_core_async.sh 调 update）、终端手动执行。以前日志只写
# 「命令=ensure/update」，看不出是谁发起的，排障时只能靠时间猜。
default_source() {
	case "${1:-}" in
		ensure) printf '%s' "服务启动（init.d 自动检查内核）" ;;
		update) printf '%s' "手动执行（终端/SSH）" ;;
		status) printf '%s' "状态查询" ;;
		*) printf '%s' "未标注" ;;
	esac
}

main() {
	local cmd="" source=""
	while [ $# -gt 0 ]; do
		case "$1" in
			ensure|update|status|check) cmd="$1" ;;
			--source)
				shift
				source="${1:-}"
				;;
		esac
		shift
	done
	[ -n "$cmd" ] || cmd="ensure"
	[ -n "$source" ] || source="$(default_source "$cmd")"

	# Start marker: lets us tell "the helper never ran at all" (e.g. a fatal
	# parse error before this point, or the file missing) apart from "it ran
	# but failed early". On a fresh boot /var/run/homeproxy may not exist yet,
	# so ensure_log() inside log_download creates it first.
	# check 是启动路径上每几秒就可能调一次的轻量查询，不写下载日志。
	case "$cmd" in
		ensure|update) log_download "==== 脚本启动：命令=${cmd}，来源=${source} ====" ;;
	esac
	case "$cmd" in
		ensure)
			# 另一个实例正在下载/安装内核：它做的正是 ensure 要做的事，
			# 让路即可（rc 0，不把并发当成失败写进日志）。
			if ! lock_acquire; then
				log_download "另一个内核任务正在运行，ensure 让路退出。"
				# 让路的前提是「对方会把服务拉起来」。但持锁者不一定带
				# --start-after：面板「更新内核」按钮走的是 update（rpcd 直接
				# --detach，不带 --start-after），cron/手动 update 也不带。
				# 那种情况下内核装好了、却没有人 start —— 服务一直停着。
				# 这里补一次兜底：稍等后复查内核是否就绪且服务确实没在跑，
				# 是则自己 start（后台派生，不阻塞调用方）。
				(
					exec 1000>&- 2>/dev/null
					sleep 20
					if core_ready && core_variant_matches && ! service_running; then
						log_download "让路兜底：内核已就绪但服务未运行（持锁者未负责启动），执行 init.d start。"
						/etc/init.d/homeproxy start >/dev/null 2>&1 \
							|| log_download "让路兜底：启动失败，请到「服务状态」页手动启动。"
					fi
				) >/dev/null 2>&1 &
				exit 0
			fi
			trap 'lock_release' EXIT INT TERM
			ensure_core
			;;
		update)
			if ! lock_acquire; then
				log_download "另一个内核任务正在运行，update 让路退出。"
				echo "busy"
				exit 1
			fi
			trap 'lock_release' EXIT INT TERM
			update_core
			;;
		status)  print_status ;;
		check)
			# 只回答「本地内核是否已就绪」，**不联网**。
			#   0 = 版本与压缩形态都匹配，可以继续启动
			#   1 = 缺失/版本不匹配，需要下载（调用方转后台）
			#   2 = 当前架构没有可下载的内核（转后台也没用，直接报错）
			#   3 = 版本就绪但压缩形态与设置不一致（可先启动旧内核，再由
			#       调用方决定是否在后台切换；保存并应用会触发切换）
			if core_ready; then
				if core_variant_matches; then
					echo "core=ready version=$(installed_core_version) variant=$(core_installed_variant)"
					exit 0
				fi
				echo "core=variant version=$(installed_core_version) installed_variant=$(core_installed_variant) wanted_variant=$(core_variant_wanted)"
				exit 3
			fi

			arch="$(detect_arch_name)"
			if [ "$arch" = "unsupported" ] || ! asset_candidates_for_arch "$arch" >/dev/null 2>&1; then
				echo "core=unsupported arch=${arch} version=$(installed_core_version)"
				exit 2
			fi

			echo "core=missing arch=${arch} version=$(installed_core_version) target=${CORE_TARGET_VERSION}"
			exit 1
			;;
		*)
			echo "Usage: $0 {ensure|update|status}" >&2
			exit 2
			;;
	esac
}

main "$@"
