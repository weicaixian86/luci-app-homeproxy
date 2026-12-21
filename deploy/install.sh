#!/bin/sh
# =============================================================================
# HomeProxy 一体化部署脚本
#   本目录必须包含：
#     - luci-app-homeproxy_<版本>-all.apk         （本仓库 CI 编译的 all 架构包）
#       IPK（OpenWrt 24.10 及更早）已不再提供：那些版本内核过低，启用不了 eBPF，请升级到 25.12。
#     - sing-box                 （打补丁的 reF1nd 内核，版本为 1.14.4-reF1nd_<插件版本>；
#                                 离线包按 CPU 分为 amd64 / amd64v3 / arm64）
#     - homeproxy-native         （可选的原生计算助手；缺省时脚本自动回退 ucode）
#     - homeproxy-topology-collector / .init（可选拓扑采集器；安装后默认不启动）
#     - install.sh / README.md   （本脚本与说明）
#     - kernel-variant           （CI 生成的 amd64 / amd64v3 / arm64 标记，老包可缺省）
#
# 用法（在路由器上，本脚本所在目录内执行）：
#   sh install.sh
#
# 它会：预检内核与本机 CPU 是否兼容 → 停服务 → 安装 luci（自动解决依赖）→
# 铺设打补丁内核 → 启用并启动。反复执行等价于「升级」（先卸旧 luci 保留配置，
# 再装新 luci + 覆盖内核）。
# =============================================================================
set -e

self="$(cd "$(dirname "$0")" && pwd)"
cd "$self"

echo "===== HomeProxy 一体化部署 ====="
echo "工作目录: $self"

# ---- 1. 识别包管理器 --------------------------------------------------------
if command -v apk >/dev/null 2>&1; then
  PKG=apk
  PKG_INSTALL="apk add --allow-untrusted"
  PKG_REMOVE="apk del"
elif command -v opkg >/dev/null 2>&1; then
  echo ":: 错误：检测到 opkg（OpenWrt 24.10 及更早）。本版本已不再提供 .ipk 安装包。"
  echo "   eBPF 透明代理需要 Linux 6.6+ 且内核带 with_ebpf，24.10 内核过低，装上也启用不了。"
  echo "   请升级到 OpenWrt 25.12（apk）后再安装。"
  exit 1
else
  echo ":: 错误：未找到 apk 包管理器，无法安装 luci。"
  echo "   本版本仅支持 OpenWrt 25.12（apk）。"
  exit 1
fi
echo "==> 包管理器: $PKG"

# ---- 2. 预检内核二进制（必须早于停服务） ------------------------------------
# 离线包按 amd64 / amd64v3 / arm64 分开提供；x86_64 的两种包不能只靠 uname -m
# 区分。先按 kernel-variant 标记和 CPU flags 校验，再试运行内核，能在停服务/覆盖内核之前拦住：
#   - 选错架构（例如把 arm64 包装到 x86_64）
#   - 把 amd64v3 装到不支持 x86-64-v3 的老 CPU
echo "==> [0/5] 校验内核二进制与本机 CPU 兼容性"
if [ ! -f ./sing-box ]; then
  echo ":: 错误：当前目录缺少内核文件 ./sing-box"
  exit 1
fi
# 新离线包带 kernel-variant 标记：先用 uname + CPU flags 判断，避免把 v3 内核
# 放到不支持的 CPU 上（试运行未必立刻触发非法指令，不能只靠它）。
variant=""
if [ -f ./kernel-variant ]; then
  variant="$(cat ./kernel-variant 2>/dev/null || true)"
fi
machine="$(uname -m 2>/dev/null || echo unknown)"
if [ -n "$variant" ]; then
  case "$variant:$machine" in
    amd64:x86_64|amd64v3:x86_64|arm64:aarch64|arm64:arm64) ;;
    *)
      echo ":: 错误：离线包内核变体（${variant}）与本机架构（${machine}）不匹配。"
      echo "   请下载对应架构的 homeproxy-deploy zip 后重试。"
      echo "   已中止：现有服务与内核均未改动。"
      exit 1
      ;;
  esac
fi
if [ "$variant" = "amd64v3" ]; then
  cpuflags="$(grep -m1 '^flags' /proc/cpuinfo 2>/dev/null || true)"
  # Linux 把 LZCNT 暴露为 abm，而不是 lzcnt。
  for flag in avx avx2 bmi1 bmi2 f16c fma abm movbe xsave; do
    case " $cpuflags " in
      *" $flag "*) ;;
      *)
        echo ":: 错误：amd64v3 内核需要 x86-64-v3 CPU，但本机缺少指令集标志：${flag}"
        echo "   请改用 -amd64.zip（兼容所有 x86_64）。"
        echo "   已中止：现有服务与内核均未改动。"
        exit 1
        ;;
    esac
  done
fi
chmod 0755 ./sing-box 2>/dev/null || true
if ! ./sing-box version >/dev/null 2>&1; then
  echo ":: 错误：当前目录的 ./sing-box 无法在本机运行。"
  echo "   常见原因：离线包架构选错，或 amd64v3 内核用在不支持 x86-64-v3 的 CPU 上。"
  echo "   x86_64 不确定时请用 -amd64.zip（兼容所有 x86_64）；确认支持 v3 再用 -amd64v3.zip。"
  echo "   已中止：现有服务与内核均未改动。"
  exit 1
fi
echo "==> 内核可执行：$(./sing-box version 2>/dev/null | head -n1)"

# 原生计算助手可选；存在时先在停服务前验证它确实能执行（架构不匹配会在这里
# 被拦住），避免装完才发现解析/评分只能回退。
if [ -f ./homeproxy-native ]; then
  chmod 0755 ./homeproxy-native 2>/dev/null || true
  if ! ./homeproxy-native 2>&1 | grep -q 'score-eval'; then
    echo ":: 错误：当前目录的 ./homeproxy-native 无法在本机运行。"
    echo "   请确认下载的是与本机架构匹配的部署包；已中止：现有服务与内核均未改动。"
    exit 1
  fi
  echo "==> 原生计算助手可执行（filter-sub / parse-nodes / score-eval）"
fi

# 拓扑采集器同样必须在停服务前预检。它只写临时快照，不覆盖正在使用的历史文件；
# Clash API 不在线也允许通过，因为采集器会在后台恢复，这里只验证程序和写盘路径。
install_collector=0
if [ -f ./homeproxy-topology-collector ] || [ -f ./homeproxy-topology-collector.init ]; then
  if [ ! -f ./homeproxy-topology-collector ] || [ ! -f ./homeproxy-topology-collector.init ]; then
    echo ":: 错误：拓扑采集器与 init 脚本必须成对提供。"
    exit 1
  fi
  install_collector=1
  chmod 0755 ./homeproxy-topology-collector 2>/dev/null || true
  collector_preflight="/tmp/homeproxy-topology-collector.$$.json"
  rm -f "$collector_preflight"
  if ! HP_TOPOLOGY_OUT="$collector_preflight" \
       ./homeproxy-topology-collector --once --output "$collector_preflight" >/dev/null 2>&1 \
       || ! grep -q '"version":1' "$collector_preflight" 2>/dev/null; then
    rm -f "$collector_preflight"
    echo ":: 错误：当前目录的 ./homeproxy-topology-collector 无法在本机运行或写入快照。"
    echo "   已中止：现有服务与内核均未改动。"
    exit 1
  fi
  rm -f "$collector_preflight"
  echo "==> 拓扑采集器可执行（安装后默认不启动）"
fi

# ---- 3. 停止 homeproxy 服务 --------------------------------------------------
# 只有包内确实带采集器时才处理已有实例；正在运行的二进制不能直接覆盖。
collector_was_running=0
if [ "$install_collector" -eq 1 ] && pgrep -f '[h]omeproxy-topology-collector' >/dev/null 2>&1; then
  collector_was_running=1
  /etc/init.d/homeproxy-topology-collector stop 2>/dev/null || true
  sleep 1
  if pgrep -f '[h]omeproxy-topology-collector' >/dev/null 2>&1; then
    echo ":: 错误：无法停止正在运行的拓扑采集器，未覆盖任何文件。"
    exit 1
  fi
fi
echo "==> [1/5] 停止 homeproxy 服务"
/etc/init.d/homeproxy stop 2>/dev/null || true
sleep 1

# 停掉可能正在跑的「内核缺失→后台下载」任务。
#
# 场景：本离线包装上前已经 start 过服务且当时内核缺失，init.d 会把
# update_core_async.sh 派到后台去下 26–34 MB。离线包马上就会铺上 86.9 MB
# 内核，这个下载已无意义；不停掉它会继续试镜像、写日志，下载成功还会把刚铺的
# 内核覆盖回旧版本（extract_and_install）。
#
# pid 来自 /var/run/homeproxy/core_update.pid（update_core_async.sh 自己写的 $$）。
# 包成函数是因为**必须调用两次**：停服务后一次，apk 安装后再一次 —— 后者见下方注释。
hp_kill_core_download() {
  [ -f /var/run/homeproxy/core_update.pid ] || return 0
  _hp_pid="$(cat /var/run/homeproxy/core_update.pid 2>/dev/null | tr -dc '0-9')"
  if [ -n "$_hp_pid" ] && kill -0 "$_hp_pid" 2>/dev/null; then
    echo "  发现残留的在线内核下载任务（pid ${_hp_pid}），先停掉它"
    kill "$_hp_pid" 2>/dev/null || true
    # update_core.sh 是它的子进程（同一进程组）；连同子进程一起清
    for _hp_c in $(pgrep -f 'update_core\.sh update' 2>/dev/null); do
      [ "$_hp_c" = "$_hp_pid" ] || kill "$_hp_c" 2>/dev/null || true
    done
    sleep 1
    kill -9 "$_hp_pid" 2>/dev/null || true
    for _hp_c in $(pgrep -f 'update_core\.sh update' 2>/dev/null); do
      kill -9 "$_hp_c" 2>/dev/null || true
    done
  fi
  rm -f /var/run/homeproxy/core_update.pid /var/run/homeproxy/core_update.rc \
        /var/run/homeproxy/core_update.out 2>/dev/null || true
}
hp_kill_core_download

# ---- 4. 部署打补丁的 sing-box 内核（**必须早于 apk 安装**）-------------------
# ⚠️ 顺序是硬要求，238 现场（0.4.72，2026-12-18 07:46）踩过：
#   apk 安装 luci-app-homeproxy 时会执行包内 pre-deinstall / post-install，
#   它们会 stop / start 服务。若此刻 /usr/bin/sing-box 还不存在，
#   start 里的 `update_core.sh check` 必然返回 core=missing → 转入后台下载
#   26–34 MB —— 而这份内核马上就会被本脚本铺好，那次下载纯属白耗流量。
#   现场证据：/usr/bin/sing-box 的 Birth 是 07:48:25（下载装的），
#   而 install.sh 在 07:46:32 就已经 start 过；07:48:23 下载跑完还覆盖了内核。
#
# 因此把「铺内核」提前到 apk 安装**之前**：预检已在 [0/5] 通过，此时铺内核是安全的，
# 之后 apk 期间的任何 start 都会看到 core=ready，不会触发下载。
echo "==> [2/5] 部署打补丁的 sing-box 内核（版本 1.14.4-reF1nd_<插件版本>）"
# 不用 install(1)：iStoreOS/部分 OpenWrt 的 BusyBox 没有这个命令（现场报
# "install: not found"）。cp -f + chmod 在所有目标固件上都可用。
cp -f ./sing-box /usr/bin/sing-box
chmod 0755 /usr/bin/sing-box
chown root:root /usr/bin/sing-box
echo "  内核已就位：$(/usr/bin/sing-box version 2>/dev/null | head -n1)"

# 原生计算助手必须与内核一样在 apk 安装前就位，避免包脚本在启动窗口里
# 找不到它而退回较慢的 ucode 路径。
if [ -f ./homeproxy-native ]; then
  cp -f ./homeproxy-native /usr/bin/homeproxy-native
  chmod 0755 /usr/bin/homeproxy-native
  chown root:root /usr/bin/homeproxy-native
  echo "  原生计算助手已就位：/usr/bin/homeproxy-native"
fi

if [ "$install_collector" -eq 1 ]; then
  cp -f ./homeproxy-topology-collector /usr/bin/homeproxy-topology-collector
  cp -f ./homeproxy-topology-collector.init /etc/init.d/homeproxy-topology-collector
  chmod 0755 /usr/bin/homeproxy-topology-collector /etc/init.d/homeproxy-topology-collector
  chown root:root /usr/bin/homeproxy-topology-collector /etc/init.d/homeproxy-topology-collector
  echo "  拓扑采集器已就位（默认不启用、不启动）"
fi

# ---- 5. 安装 / 重装 luci-app-homeproxy --------------------------------------
echo "==> [3/5] 安装 luci-app-homeproxy（自动解决依赖，需联网或已配置软件源）"
# 只发 .apk（IPK 已随 24.10 一起退场；文件名带版本号）
case "$PKG" in
  apk)  PKG_EXT="apk" ;;
  *)    PKG_EXT="" ;;
esac
PKG_FILE=""
if [ -n "$PKG_EXT" ]; then
  # 多个版本共存时取最新（按 mtime；BusyBox 的 sort 没有 -V）
  PKG_FILE="$(ls -1t ./luci-app-homeproxy*.${PKG_EXT} 2>/dev/null | head -n1)"
fi
if [ -z "$PKG_FILE" ]; then
  echo ":: 错误：当前目录缺少 luci-app-homeproxy*.${PKG_EXT}"
  echo "   本版本仅提供 .apk（OpenWrt 25.12）。"
  exit 1
fi
# 已安装则先卸载（apk 默认保留 conffiles，配置不丢），保证可重复执行=升级
$PKG_REMOVE luci-app-homeproxy 2>/dev/null || true
if ! $PKG_INSTALL "$PKG_FILE"; then
  echo ":: 错误：luci 安装失败（多半是软件源不可用或依赖缺失）。"
  echo "   本次内核已铺好（[2/5] 已完成），服务未启动；修好软件源后重跑本脚本即可。"
  exit 1
fi

# apk 安装期间可能又派生了一次后台下载（包脚本的 start 在极端情况下仍可能
# 走到下载分支，例如 apk 把 /usr/bin/sing-box 当成"非本包文件"清掉）。
# 这里再清一次，保证进入启动步骤时没有多余下载在跑。
hp_kill_core_download

# ---- 6. 启用并启动，刷新 LuCI 缓存 ------------------------------------------
echo "==> [4/5] 启用并启动 homeproxy"
/etc/init.d/homeproxy enable 2>/dev/null || true
/etc/init.d/homeproxy start
sleep 2
# 新安装保持采集器关闭；升级前已经手动运行的实例才恢复运行，enable 状态不变。
if [ "$collector_was_running" -eq 1 ]; then
  /etc/init.d/homeproxy-topology-collector start
fi
# 让 LuCI 重新扫描到新装的 app
rm -rf /tmp/luci-indexcache /tmp/luci-modulecache 2>/dev/null || true
/etc/init.d/uhttpd restart 2>/dev/null || true
# rpcd 只在启动时加载 /usr/share/rpcd/ucode/*.uc，不重启就仍是旧方法表：
# 新版本新增的 RPC（如 dns_server_test 延迟测试）会一律报 Method not found。
/etc/init.d/rpcd restart 2>/dev/null || service rpcd restart 2>/dev/null || true

echo ""
echo "===== 部署完成，开始校验 ====="
echo "-- sing-box 版本（应为 1.14.4-reF1nd_<插件版本>，如 1.14.4-reF1nd_0.4.0；下载跳过条件只比对下划线前的基础版本）--"
/usr/bin/sing-box version 2>/dev/null || echo "(sing-box version 读取失败)"
echo ""
echo "-- 配置里是否生成 proxy_providers（内核补丁生效标志）--"
grep -A2 proxy_providers /var/run/homeproxy/sing-box-c.json 2>/dev/null \
  || echo "(配置尚未生成：请到面板『保存并应用』一次，再重启 homeproxy 后重试)"
echo ""
echo "提示："
echo "  1) 面板『更新内核』指向本次发布标签的 Release（如 0.1.01，含补丁内核）："
echo "     amd64/amd64v3/arm64 点它会从你的仓库拉补丁版，自动按 CPU 选择 v3 或基线；"
echo "     0.4.0 起不再构建 armv7/mipsle。"
echo "  2) 要升级内核/面板时，重新跑本脚本即可（它会再次覆盖 /usr/bin/sing-box 并重装 luci）。"
echo "  3) 面板『代理供应商』页应列出每个订阅的节点/用量/到期；"
echo "     『概览/连接/日志』三个实时页（WebSocket）也应恢复正常。"
