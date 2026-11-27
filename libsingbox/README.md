# libsingbox：sing-box 的 HarmonyOS 封装

`libsingbox/` 是 Hey 内置 sing-box 内核的 Go c-shared wrapper。它直接调用
`github.com/sagernet/sing-box` 的 `box.New` 与 `include.*Registry`（不再依赖随大版本断裂的
`experimental/libbox`），交叉编译为 `entry/src/main/cpp/prebuilt/arm64-v8a/libsingbox.so`，
再由 `libheyvpn.so` 通过 `dlopen` 加载。

## 当前状态

- **工具链与构建方式**：OpenHarmony Go fork（`go1.27.4-ohos`），`GOOS=openharmony GOARCH=arm64`，
  `CGO_CFLAGS="-ftls-model=global-dynamic"`，产物带 `PT_TLS + R_AARCH64_TLSDESC`。
- **sing-box 版本**：`v1.14.4+`（`go.mod` 声明 `github.com/sagernet/sing-box v1.14.4`，构建脚本支持
  `SINGBOX_SRC` 指定本地源码目录）。
- **运行能力（已与 Xray 对齐）**：
  - 单节点出站：VLESS / VMess / Trojan / Shadowsocks / SOCKS / HTTP / WireGuard（`endpoints`） / AnyTLS / TUIC / Hysteria2
  - 代理链（`proxy-chain`，通过 `outbound.detour` 逐跳串接）
  - 策略组（`policy-group`，静态与动态订阅过滤；`roundRobin`/`random` 走自定义出站 `hey-balance`，`leastPing`/`leastLoad` 走 `urltest` 或 `selector`）
  - 原生 sing-box 完整配置（`full`，自动剥离 `tun`、VPN 模式按需注入 `127.0.0.1:18082` `mixed` 入站，并在关闭 IPv6 时补齐防泄漏规则）
  - VPN 模式与仅代理模式（`APP_MODE_PROXY_ONLY`，本地 SOCKS 鉴权/局域网共享 + 可选 HTTP 入站）
  - 细粒度（per-outbound）实时流量统计、配置预检、核心日志读取（`singbox-core.log`）
  - 隔离热连接测速（`CGoPingSingBox`，为 Hysteria2 / TUIC / AnyTLS 提供 1-RTT 真实延迟测速）

## 数据面

VPN 模式下与 Xray 统一走本地 SOCKS/mixed 转发链路（支持 gvisor `libheytun2socks.so` 与 `libhevsocks5tun.so` 二选一）：

```text
HarmonyOS VPN TUN fd
  -> libheytun2socks.so / libhevsocks5tun.so
  -> 127.0.0.1:18082 mixed inbound
  -> sing-box outbound
```

仅代理模式下直接开放本地 SOCKS/HTTP 入站，不创建 TUN 与 `18082` 入站。

## 原生导出

`libsingbox.so` 通过 version-script 导出 7 个 C 符号：

| 符号 | 用途 |
| --- | --- |
| `CGoStartSingBox` | 启动 sing-box 实例（VPN 扩展进程或仅代理模式主进程）。 |
| `CGoStopSingBox` | 停止并释放 sing-box 实例。 |
| `CGoSingBoxVersion` | 返回内核版本号（About 页仍优先使用 `CoreInfo.ets` 编译期常量）。 |
| `CGoQuerySingBoxStats` | 查询 `ConnectionTracker` 统计的每出站 `tag` 实时上下行字节数 JSON。 |
| `CGoCheckSingBoxConfig` | 实例化并关闭配置用于启动前预检（不监听端口）。 |
| `CGoPingSingBox` | 隔离临时 `box.Box` 实例热连接测速（Keep-Alive 2 次请求测 1-RTT，不占端口，支持并发）。 |
| `CGoSetTunFd` | 历史 ABI 兼容符号，当前 SOCKS 数据面不调用。 |

入参和返回值沿用 `base64(JSON)` → `base64(CallResponse JSON)` 协议，复用 `entry/src/main/cpp/napi_init.cpp` 解码逻辑。

## 文件说明

| 文件 | 作用 |
| --- | --- |
| `main.go` | `box.New` 生命周期、Registry 组装与 CGo 导出入口。 |
| `balance_outbound.go` | 注册轻量自定义出站组 `hey-balance`（`roundRobin` / `random`），无需修改上游 sing-box。 |
| `traffic_tracker.go` | `adapter.ConnectionTracker` 实现，通过 `bufio.NewCounterConn` / `NewCounterPacketConn` 统计每出站流量。 |
| `ping.go` | `CGoPingSingBox` 隔离实例热连接测速实现。 |
| `validate_test.go` | 基于真实 `sing-box` 内核的 13 类配置 schema 校验 + 流量回环测试 + 热连接测速回环测试。 |
| `go.mod` / `go.sum` | 声明 `sing-box v1.14.4` 依赖（提交态不含本地 `replace` 路径）。 |
| `../scripts/build_libsingbox_ohos.sh` | 使用 OpenHarmony Go fork 交叉编译 `libsingbox.so`。 |

## 构建与测试

按 [`docs/building-native-cores.md`](../docs/building-native-cores.md) §2 准备好 OHOS Go 工具链（`go1.27.4-ohos`）和 DevEco Native 后：

```bash
# 运行 Go 单元测试（15 项，含 schema、流量统计回环、ping 回环）
cd libsingbox && go test -tags "with_gvisor with_utls with_clash_api with_quic with_wireguard" -v ./...

# 交叉编译 libsingbox.so
bash scripts/build_libsingbox_ohos.sh
```

默认配置：

```text
GO_TAGS="with_gvisor with_utls with_clash_api with_quic with_wireguard"
OHOS_GO_FORK=~/hey-ohos-build/ohos-go
```

各 build tag 作用：
- `with_gvisor`：保留 gVisor 相关组件。
- `with_utls`：Reality / uTLS 指纹支持。
- `with_clash_api`：兼容完整配置中的 Clash API 字段。
- `with_quic`：TUIC / Hysteria2 出站必需。
- `with_wireguard`：WireGuard `endpoints` 必需。
- **不可加 `netgo`**（openharmony 端口的 net 包依赖 cgo）。
