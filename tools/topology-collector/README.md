# homeproxy topology collector

可选的 Rust 小 daemon。它每 2 秒读取一次 sing-box 的 Clash `/connections`，按连接 id 跟踪当前活跃连接，并保留最近关闭的流一段时间（默认 300 秒），把统计写到：

```
/var/run/homeproxy/topology-history.json
```

LuCI 的「分流拓扑」页会通过 `luci.homeproxy` 的 `topology_status` RPC 读取这份快照。没有安装或没有启动采集器时，页面保持原样，统计胶囊自动隐藏。

## 构建

采集器不依赖第三方 crate，也不需要 build script：

```sh
rustup target add x86_64-unknown-linux-musl
cargo build --release --manifest-path tools/topology-collector/Cargo.toml --target x86_64-unknown-linux-musl
```

产物是静态 musl 可执行文件：

```
tools/topology-collector/target/x86_64-unknown-linux-musl/release/homeproxy-topology-collector
```

在 Windows 上交叉编译时，需要给 rustc 指定随工具链提供的 `rust-lld` 并启用 `link-self-contained`；具体路径以本机 `rustc --print sysroot` 为准。

## 安装

把二进制放到 `/usr/bin/homeproxy-topology-collector`，把 `homeproxy-topology-collector.init` 放到 `/etc/init.d/homeproxy-topology-collector`，然后：

```sh
chmod 755 /usr/bin/homeproxy-topology-collector /etc/init.d/homeproxy-topology-collector
/etc/init.d/homeproxy-topology-collector enable
/etc/init.d/homeproxy-topology-collector start
/etc/init.d/rpcd restart
```

采集器是架构相关的，而 `luci-app-homeproxy` 本身是 `LUCI_PKGARCH:=all`，因此没有把二进制塞进主包；它作为可选组件单独安装。init 脚本发现二进制不存在时会直接跳过，不会阻止系统启动。

## 配置

默认值：

- Clash API：`127.0.0.1:9090`
- 采样间隔：`2` 秒
- 保留窗口：`300` 秒
- 输出：`/var/run/homeproxy/topology-history.json`

优先读取环境变量，其次读取 UCI `homeproxy.clash_api.external_controller` / `homeproxy.clash_api.secret`：

- `HP_CLASH_PORT`
- `HP_CLASH_SECRET`
- `HP_TOPOLOGY_OUT`
- `HP_TOPOLOGY_INTERVAL`
- `HP_TOPOLOGY_RETAIN`

命令行支持 `--once`、`--port`、`--output`、`--interval`、`--retain`。secret 只用于本地 HTTP 请求，不会写入快照，也不会出现在日志或命令行参数中。

## 验证

```sh
/usr/bin/homeproxy-topology-collector --once
cat /var/run/homeproxy/topology-history.json
ubus call luci.homeproxy topology_status '{"options":{"groups":true,"connections":false}}'
```

快照包含 `active`、`retained`、`closed`、`api_ok`、`error`，以及按链和按规则聚合的 `by_chain` / `by_rule`。其中 `retained` 是窗口内保留的流总数（活跃 + 已关闭），`closed = retained - active`。`last_success` 为空表示还没有成功读到 Clash API；页面会在采集器超过 20 秒未更新或 `api_ok` 为 false 时标记为过期。

## 测试

```sh
cargo test --manifest-path tools/topology-collector/Cargo.toml --target x86_64-unknown-linux-musl
```

测试覆盖 chunked 解码、连接/链解析、Unicode 转义和聚合计数。若本机没有 musl 运行环境，可只做交叉编译并在目标设备上运行测试二进制。
