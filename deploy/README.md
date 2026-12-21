# HomeProxy 一体化部署包（luci + 打补丁内核）

本 ZIP 由 GitHub Actions 自动构建，内含：

- `luci-app-homeproxy_<版本>-all.apk` —— 本仓库用 OpenWrt 25.12 SDK 编译的 **all 架构** luci 包（含中文 lmo）
  （IPK / OpenWrt 24.10 及更早已不再提供：内核过低，启用不了 eBPF）
- `sing-box` —— **打过补丁的 reF1nd sing-box 1.14.4-reF1nd** 静态二进制（对应内核变体，含 with_ebpf）
- `homeproxy-native` —— **可选的原生计算助手**（静态 musl，对应内核变体；`amd64v3` 包复用 `amd64` 版本）。
  解析订阅/节点、过滤和评分由它加速；未安装时自动回退到 ucode 实现（评分/解析在助手执行失败时也会回退）。
- `homeproxy-topology-collector` / `homeproxy-topology-collector.init` —— 可选拓扑历史采集器及启动脚本；**安装后默认不启用、不启动**，不影响现有拓扑页。
- `kernel-variant` —— 内核变体标记（`amd64` / `amd64v3` / `arm64`），供 `install.sh` 在停服务前校验 CPU
- `install.sh` —— 一键部署脚本
- `README.md` —— 本说明

补丁让内核原生支持 `proxy_providers` 配置与 `/providers/proxies` API，
实现与 Mihomo / OpenClash 一样的「无损对接 Zashboard 面板」（含 WebSocket 实时页）。

---

## 一、怎么拿到这个 ZIP（在 GitHub 上自动编译）

1. 打开你的仓库 **Actions** 页面：
   `https://github.com/<你>/luci-app-homeproxy/actions`
2. 选择工作流 **Build & Release All-in-One** → **Run workflow**
3. 填写：
   - `tag`：版本号，例如 `0.1.01`（建议不带 `v` 前缀；它就是 Release 标签与包版本）
   - `description`：Release 描述（可选）
4. 等待所有 job 完成（luci 编译 + 3 个内核变体 amd64/amd64v3/arm64 + 原生助手 amd64/arm64 + 打包，约 10–20 分钟）
5. 到 **Releases** 页面，该版本只有一个 Release（标签即你填的版本号），内含：
   - `homeproxy-deploy_<ver>-amd64.zip` / `-amd64v3` / `-arm64`：各内核变体的一体化部署包（命名与 luci 包一致：版本号在前、架构在后）
   - `luci-app-homeproxy_<ver>-all.apk`：独立 luci 包（不含内核，装后自动下载）
   - `sing-box-1.14.4-reF1nd_<版本>-linux-{amd64,amd64v3,arm64}-musl.tar.gz`：打补丁内核（供「更新内核」自动下载）

> 说明：luci 包是架构无关的（all），每个 zip 只是内核和原生助手不同。
> `amd64` 是 `GOAMD64=v1` 基线内核，兼容所有 x86_64；`amd64v3` 是
> `GOAMD64=v3` 内核，要求 AVX/AVX2/BMI1/BMI2/F16C/FMA/LZCNT（Linux 标记为 `abm`）/MOVBE/XSAVE。
> 一个版本 = 一个 Release 标签（如 `0.1.01`），所有产物都在里面。
>
> 独立的 `luci-app-homeproxy_<ver>-all.apk` 仍可单独安装，但不含架构相关的
> `homeproxy-native` 与 `homeproxy-topology-collector`；缺少计算助手时订阅过滤/解析和评分会自动回退到 ucode 实现。
> 想要原生加速请使用对应架构的一体化 zip，或把匹配架构的 `homeproxy-native`
> 手动放到 `/usr/bin/homeproxy-native`（`chmod 0755`）。

---

## 二、安装（传到路由器 tmp，SSH 登录后一条命令装好）

```bash
# 在本机把 zip 传到路由器
scp homeproxy-deploy_0.4.71-amd64v3.zip root@路由器IP:/tmp/
```

SSH 登录路由器后执行：

```sh
z=$(ls -t /tmp/homeproxy-deploy_*.zip | head -n1); command -v unzip >/dev/null || apk add -q unzip; d=/tmp/hp-install; rm -rf "$d" && mkdir "$d" && unzip -qo "$z" -d "$d" && sh "$d/install.sh" && rm -rf "$d" "$z"
```

把示例中的 `0.4.71`、`amd64v3` 换成实际发布号和已选变体；安装失败时会停在 `&&` 处并保留临时目录和 ZIP，成功后才清理。不要用 `homeproxy-deploy_*.zip` 通配，多个变体混在一起会装错。多数 OpenWrt 的 busybox 没有 `unzip` applet，命令会先用 `apk` 装 `unzip`（需联网或已配源）。

`install.sh` 会先按 `kernel-variant` 标记校验架构和 x86-64-v3 指令集，再试运行自带内核；包内的 `homeproxy-native` 和拓扑采集器也会在停服务前验证。不匹配时在停服务前退出。通过后自动：
停服务 → 用 apk 安装 luci（自动解决依赖，需联网或已配源）→
铺设打补丁内核到 `/usr/bin/sing-box`（并部署可选原生程序）→
启用并启动 homeproxy → 刷新 LuCI 缓存。

拓扑采集器默认保持关闭；升级前已经手动运行的实例会在升级后恢复运行，原启用状态不变。需要采集 `/var/run/homeproxy/topology-history.json` 时手动执行：

```sh
/etc/init.d/homeproxy-topology-collector enable
/etc/init.d/homeproxy-topology-collector start
```

Clash API 地址或 secret 变更后需重启该采集器。

---

## 三、架构对照表

| ZIP 后缀   | 适用 `uname -m`        | 典型设备 |
|------------|------------------------|----------|
| `amd64`    | `x86_64`（全兼容）      | x86 软路由、虚拟机、不确定 CPU 支持时 |
| `amd64v3`  | `x86_64` 且支持 x86-64-v3 | 较新的 Intel Haswell / AMD Excavator 及以后 x86 软路由 |
| `arm64`    | `aarch64`              |  ARM64 软路由、N1（用此）、R2S 等 |

> 0.4.0 起不再构建 `armv7` / `mipsle` 内核（reF1nd 1.14.4 与自建构建均只发 amd64/amd64v3/arm64）。其余架构请用旧版本安装包或自行编译。

`amd64` 与 `amd64v3` 使用同一份 `uname -m`（`x86_64`），区别在 CPU 指令集能力：
`amd64v3` 需要 AVX/AVX2/BMI1/BMI2/F16C/FMA/LZCNT（Linux 标记为 `abm`）/MOVBE/XSAVE，老 CPU 会在运行内核时
触发非法指令。不确定时请选 `amd64`。`install.sh` 会在停服务前试运行内核并拦截
不匹配的包；选错后换正确 zip 重来即可，已安装的服务/内核不会被破坏。

---

## 四、重要注意事项

1. **面板「更新内核」可用且安全（全架构）**：`update_core.sh` 的 `REFIND_REPO` 指向本仓库
   （`weicaixian86/luci-app-homeproxy`），`REFIND_TAG` 在构建时被改写为该版本的 Release 标签
   （如 `0.4.0`），里面是**带补丁**的内核。点「更新内核」会从同一个 Release 拉补丁版，不会丢补丁；
   amd64 / amd64v3 / arm64 已纳入自动下载（0.4.0 起不再构建 armv7 / mipsle；大端 mips 与 armv5/6 亦未构建）。
   x86_64 在线更新会先检测 CPU：支持 x86-64-v3 时优先下载 `amd64v3`，不支持或该候选失败则回退 `amd64` 基线；两个候选分别有内置 SHA-256。
   ⚠️ 不要删除已发布的 Release——旧版 luci 的自动下载仍指向它。
2. **版本钉死的意义**：二进制版本号被编译为 `1.14.4-reF1nd_<插件版本>`（如 `1.14.4-reF1nd_0.4.0`），
   `update_core.sh` 的 `ensure_core` 只比对 `_` 之前的基础版本 `1.14.4-reF1nd`，因此会判定
   「已是最新」并**跳过下载**，从而保留补丁。若用裸 `go build` 编译导致版本为 `unknown`，
   会被判定需更新而被覆盖。
3. **luci 依赖**：`apk add` 会自动拉 `firewall4 / dnsmasq-full / kmod-tun /
   kmod-nft-tproxy / curl / jsonfilter / ucode-*` 等；若你的镜像缺少源，安装会警告，
   需先配好软件源或手动补齐依赖，否则面板/分流不可用。
4. **仅支持 OpenWrt 25.12+（apk）**：每个 zip 内含 `.apk`，`install.sh` 直接安装，无需额外操作。
   同一 Release 也单独提供 `luci-app-homeproxy_<ver>-all.apk`，可直接
   `apk add --allow-untrusted` 安装后再走自动下载内核。**24.10 及更早（opkg/ipk）不再支持**：
   内核过低，启用不了 eBPF 透明代理，请升级系统。

---

## 五、验证

部署后：

```bash
sing-box version                                  # 应显示 1.14.4-reF1nd_<插件版本>
homeproxy-native 2>&1 | head -n1                  # 可选：显示 usage 即原生助手可执行
grep proxy_providers /var/run/homeproxy/sing-box-c.json   # 应有内容
curl -s -H "Authorization: Bearer homeproxy" http://127.0.0.1:9090/providers/proxies  # 返回供应商列表
```

面板上：「代理供应商」页出数据；「概览 / 连接 / 日志」实时页恢复。

---

## 六、内核构建参数（可复现）

```
CGO_ENABLED=0 GOOS=linux GOARCH=<arch> GOAMD64=<v1|v3> \
go build -trimpath -o sing-box \
  -tags "with_gvisor,with_quic,with_dhcp,with_wireguard,with_utls,with_acme,with_clash_api,with_tailscale,with_ccm,with_ocm,with_cloudflared,with_usbip,with_openvpn,with_openconnect,with_musl,with_ebpf" \
  -ldflags "-X 'github.com/sagernet/sing-box/constant.Version=1.14.4-reF1nd' -X runtime.godebugDefault=multipathtcp=0,tlssha1=1 -s -w -buildid=" \
  ./cmd/sing-box
```

- x86_64 的 `amd64` 包：`GOARCH=amd64 GOAMD64=v1`（Go 默认值，CI 显式固定）
- x86_64 的 `amd64v3` 包：`GOARCH=amd64 GOAMD64=v3`
- `arm64` 包：`GOARCH=arm64`，不设置 `GOAMD64`

（注：刻意去掉了 `with_naive_outbound`，因其依赖 cronet-go 的 musl 预编译 C 库，
无法纯静态编；naive 代理在 homeproxy 订阅中基本不会用到，去掉无影响。）

---

## 七、原生计算助手（可选）

`homeproxy-native` 是纯 Rust 的静态 musl 助手，负责订阅正文识别/解析、节点拆解、
关键词过滤和综合评分中的纯计算；ucode 只保留 UCI 读写、日志、调度和锁。
CI 的 `native` job 分别编译 `x86_64-unknown-linux-musl` 与
`aarch64-unknown-linux-musl`，再放入对应的一体化 zip。

- 一体化 zip 安装后位于 `/usr/bin/homeproxy-native`，`install.sh` 会先试运行校验。
- 独立 all 架构 APK 不含它；缺少时，`score_nodes.uc`、
  `update_subscriptions.uc`、`filter_sub.uc` 自动回退到内置 ucode 实现
  （评分/解析在助手执行失败时也会回退）。
- 手工编译/验证方式见仓库 `tools/homeproxy-native/README.md`。
