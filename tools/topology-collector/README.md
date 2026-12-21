# homeproxy topology collector

可选的 Rust 小 daemon。它每 2 秒读取一次 sing-box 的 Clash `/connections`，按连接 id 跟踪当前活跃连接，并保留最近关闭的流一段时间（默认 300 秒），把统计写到：

```
/var/run/homeproxy/topology-history.json
```

LuCI 的「分流拓扑」页通过 `luci.homeproxy` 的 `topology_status` RPC 返回这份快照中的 `history`、`by_chain`、`by_rule` 等字段，前端不直接接触 Clash secret。当前页面尚不展示采集器历史，因此采集器默认只安装、不启用、不启动；未安装或未启动时页面保持原样。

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

`homeproxy-deploy_<版本>-<架构>.zip` 已包含 `homeproxy-topology-collector` 和 `homeproxy-topology-collector.init`；`install.sh` 会在停服务前预检，并安装到 `/usr/bin/homeproxy-topology-collector` 与 `/etc/init.d/homeproxy-topology-collector`。**新安装默认不启用、不启动**；升级前已经手动运行的实例会自动恢复运行。启用并启动：

```sh
/etc/init.d/homeproxy-topology-collector enable
/etc/init.d/homeproxy-topology-collector start
/etc/init.d/rpcd restart
```

独立 `luci-app-homeproxy_<版本>-all.apk` 不含架构相关的采集器；也可以按上面的构建步骤自行编译，把二进制和 init 脚本放到对应路径后手动 `chmod 755`。init 脚本发现二进制不存在时会直接跳过，不会阻止系统启动。

卸载时先 `/etc/init.d/homeproxy-topology-collector stop`、`disable`，再删除 `/usr/bin/homeproxy-topology-collector`、`/etc/init.d/homeproxy-topology-collector` 和 `/var/run/homeproxy/topology-history.json`。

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
