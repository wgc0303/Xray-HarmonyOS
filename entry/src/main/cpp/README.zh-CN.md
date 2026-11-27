# Hey 原生内核

[English](README.md) · 简体中文

`libheyvpn.so` 是 ArkTS 的 N-API 桥。它在运行时 `dlopen` 同目录下打包的原生共享库：

- `libxray.so` —— Xray 代理内核（`Xray-core v26.11.9` + `XTLS/libXray` API v3，`cgo_bridge/`）。
  只导出两个符号：
  - `CGoInvoke(char* requestJSON) -> char*` —— 单一分发入口。桥发送
    `{"apiVersion":3,"method":"…","payload":{…}}`，拿回原始 JSON（不是 base64）
    `{success, data, error}`。当前使用 `runXray`（VPN 模式开 `127.0.0.1:18082` 本地入站）、
    `stopXray`、`pingBatch`（默认 `"warm":true` 1-RTT 热连接测速，非 Keep-Alive 端点自动回退）、
    `testXray`、`xrayVersion`、`getFreePorts` 及分享链转换方法。
  - `CGoFree(char* value)` —— 释放 `CGoInvoke` 返回的字符串，不能用 `free()`。
- `libsingbox.so` —— 第二内核（`sing-box v1.14.4+`，基于 `libsingbox/` 直连 `box.New` 编译）。
  导出 7 个符号：`CGoStartSingBox`、`CGoStopSingBox`、`CGoSingBoxVersion`、`CGoQuerySingBoxStats`
  （每出站细粒度流量统计）、`CGoCheckSingBoxConfig`（配置预检）、`CGoPingSingBox`（Hysteria2 /
  TUIC / AnyTLS 隔离 1-RTT 热连接测速）与 `CGoSetTunFd`（ABI 兼容保留）。
- `libheytun2socks.so` —— 默认 gvisor `tun2socks` 适配器，导出 `HeyTun2SocksStart` / `HeyTun2SocksStop` 与字节计数器。
- `libhevsocks5tun.so` —— 可选纯 C `hev-socks5-tunnel` 适配器。

## 数据面

```text
TUN fd  ->  libheytun2socks.so / libhevsocks5tun.so  ->  127.0.0.1:18082（内核入站）  ->  出站
```

两个内核的 VPN 数据面均走 TUN 适配器转发至本地入站，且均支持仅代理模式（不创建 TUN）。详见
[`docs/harmonyos-go-tls-wall.md`](../../../../docs/harmonyos-go-tls-wall.md)。

## 构建

随包发布的 `libxray.so` / `libsingbox.so` / `libheytun2socks.so` 都用带 OpenHarmony 端口的
**Go 工具链**（`star4277/ohos-go`，`go1.27.4-ohos`，`GOOS=openharmony`，arm64 **TLSDESC**）
编译，确保 ArkTS / TaskPool / VPN 扩展线程调用 cgo 不崩且 musl 可正常 `dlopen`。

权威构建步骤（工具链配置、版本、导出符号与产物校验）见
[`docs/building-native-cores.md`](../../../../docs/building-native-cores.md)；
底层 TLS 原理见 [`docs/harmonyos-go-tls-wall.md`](../../../../docs/harmonyos-go-tls-wall.md)。
CMake 在编完 `libheyvpn.so` 后将 `entry/src/main/cpp/prebuilt/arm64-v8a/` 下的 `.so` 拷进 HAP。

## 环境变量与 `dlopen`

`napi_init.cpp` 的 `PrepareXrayAssetDir` 负责设置 `XRAY_LOCATION_ASSET`，且只在**任何 Go 库**
（`libxray.so` / `libsingbox.so` / `libheytun2socks.so`）都尚未 `dlopen` 时 `setenv` 一次。
任一 Go c-shared 库加载后不得再调用 `setenv`，避免与 Go 异步初始化读取 musl `environ` 竞争导致
SIGSEGV。详见 [`docs/building-native-cores.md`](../../../../docs/building-native-cores.md) §5。
