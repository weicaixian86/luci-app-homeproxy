# homeproxy-native

`homeproxy-native` 是 `luci-app-homeproxy` 的可选原生计算助手：把订阅正文识别/解析、
节点拆解、关键词过滤和综合评分中的纯计算从 ucode 迁到 Rust，ucode 只保留 UCI 读写、
日志、调度、锁和 API 配置等胶水层。

二进制是自包含的静态 musl 程序（release 配置开启 LTO、strip、panic=abort、
opt-level=z），不依赖路由器上的 Python/Node/jq，也不依赖 OpenWrt SDK 的 C 库。

## 子命令

```text
homeproxy-native filter-sub <body_file> <mode> <keywords_file>
homeproxy-native parse-nodes <nodes_file> <with_utls> <with_quic>
homeproxy-native detect-format <body_file>
homeproxy-native parse-subscription <body_file>
homeproxy-native score-eval <op> <payload_json_file>
```

`score-eval` 的 op 由 `score_nodes.uc` 通过 `native_score_call()` 调用：

- `compute-score`、`member-rank-score`、`update-baseline`、`reliability-loss`
- `quick-probe-bad`、`compute-speed-ref`、`expand-members`
- `count-biz-failures`、`load-active-speeds`
- `probe-batch`、`probe-one`、`quick-group-rank`

入口和参数与 ucode 旧实现保持一致；Rust 只处理输入文件和 JSON 输出，不读写 UCI。

## 构建

需要 Rust 工具链和 `x86_64-unknown-linux-musl` / `aarch64-unknown-linux-musl` 目标。
Windows/Linux 都可以用 Rust 自带的 `rust-lld` 交叉链接：

```sh
rustup target add x86_64-unknown-linux-musl aarch64-unknown-linux-musl

# 以 Linux x86_64 主机为例；其它主机把 host 换成 `rustc -vV` 的 host 值
host="$(rustc -vV | sed -n 's/^host: //p')"
lld="$(rustc --print sysroot)/lib/rustlib/${host}/bin/rust-lld"

# amd64
CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_LINKER="$lld" \
CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_RUSTFLAGS="-C link-self-contained=yes" \
cargo build --release --locked --target x86_64-unknown-linux-musl

# arm64
CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER="$lld" \
CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_RUSTFLAGS="-C link-self-contained=yes" \
cargo build --release --locked --target aarch64-unknown-linux-musl
```

产物位于 `target/<target>/release/homeproxy-native`。CI 的 `native` job 使用同一套
`rust-lld` + `link-self-contained=yes` 参数构建，并把产物放进对应架构的部署 zip。

## 安装与回退

- 一体化部署 zip 会带匹配架构的 `homeproxy-native`；`deploy/install.sh` 在停服务前
  试运行校验，通过后复制到 `/usr/bin/homeproxy-native`（0755）。
- 独立的 `luci-app-homeproxy_<ver>-all.apk` 是 all 架构包，不包含原生二进制。
- `score_nodes.uc`、`update_subscriptions.uc` 在助手缺失或执行失败时自动回退到
  保留的 ucode 实现；`filter_sub.uc` 在没有助手时调用 `filter_sub_legacy.uc`。
- 评分回退会记录一次 `评分计算助手不可用，回退 ucode 计算。`；解析回退会记录
  `订阅节点解析助手不可用，回退 ucode 解析。`（格式识别和节点解析分别记录）。

## 验证

```sh
cargo test --manifest-path tools/homeproxy-native/Cargo.toml
```

测试覆盖 filter 基线、订阅正文/节点解析、业务失败日志归因、活跃速度加载、
探测结果解析和评分/快速排名。部署到路由器后可检查：

```sh
homeproxy-native 2>&1 | head -n1       # 应打印 usage；无输出通常表示架构不匹配
/usr/bin/ucode -c -o /dev/null /etc/homeproxy/scripts/score_nodes.uc
```

完整的过滤、解析、评分行为对比基线见仓库 `_tmp/` 下的对照脚本（本地开发辅助，
不随部署包发布）。
