# 构建原生内核库（libxray / libsingbox / libheytun2socks / libhevsocks5tun）

Hey 打包了四个 `.so`（前三个 Go，第四个 C）：

| 库 | 语言 | 作用 | 构建脚本 |
| --- | --- | --- | --- |
| `libxray.so` | Go | Xray 内核（默认内核，`Xray-core v26.11.9` / `libXray` API v3），提供本地 SOCKS/HTTP 入站与 1-RTT 热连接测速 | `scripts/build_libxray_ohos.sh` |
| `libsingbox.so` | Go | sing-box 内核（`sing-box v1.14.4+`，直连 `box.New`），支持单节点、代理链、策略组（含自定义 `hey-balance`）、完整配置、仅代理模式、细粒度流量统计与隔离热连接测速 | `scripts/build_libsingbox_ohos.sh` |
| `libheytun2socks.so` | Go | 默认 tun2socks 引擎（gvisor/xjasonlyu），把 VPN TUN fd 的流量转发进核心的本地 SOCKS 入站 | `scripts/build_tun2socks_ohos.sh` |
| `libhevsocks5tun.so` | C | 可选 tun2socks 引擎（hev-socks5-tunnel），同样把 TUN fd 转发进本地 SOCKS 入站；「使用 Hev TUN 引擎」开关打开时启用 | `scripts/build_hev_ohos.sh` |

产物统一落在 `entry/src/main/cpp/prebuilt/arm64-v8a/`，由 CMake 在构建 `libheyvpn.so` 后拷进 HAP。

> `libheytun2socks.so`（gvisor，默认）与 `libhevsocks5tun.so`（hev，可选）是**同一数据面的
> 两套实现**，运行时由设置项 `useHevTun` 二选一，互斥。原生侧（`napi_init.cpp`）按当前引擎
> 分发 start/stop/stats，停止统一走 `stopTun2Socks`。

> 这是“怎么从源码构建这四个库”的权威说明（single source of truth）。
> **为什么必须这么编**的深度原理见 [`harmonyos-go-tls-wall.md`](harmonyos-go-tls-wall.md)。

---

## 1. 为什么是 OHOS Go fork + `GOOS=openharmony`

HarmonyOS 是 **musl** libc（`ld-musl-aarch64.so.1`）。Go 在 arm64 上怎么存 goroutine 指针 `g`（线程本地存储 TLS），决定了 c-shared 库能不能被 `dlopen`、外来线程（ArkTS/VPN）能不能调 cgo：

| 编法 | `g` 存哪 | 在 HarmonyOS(musl) 上的结果 |
| --- | --- | --- |
| 标准 Go + `GOOS=android` | bionic 固定 TLS 槽 | `dlopen` 能过，但外来线程那个槽是垃圾 → cgo→Go **SIGSEGV** |
| 标准 Go + `GOOS=linux` | initial-exec TLS | musl **拒绝 dlopen** 含 IE-TLS 的库 → 整个原生桥加载失败 |
| **OHOS fork + `GOOS=openharmony`** | **TLSDESC（通用动态 TLS）** | `dlopen` 能过 **且** 外来线程 cgo 正常 ✅ |

fork 给 arm64 补了 **TLSDESC**，产物带真正的 `PT_TLS` + `R_AARCH64_TLSDESC`。这是目前真机上唯一不崩的编法，三个 Go 库现役产物（`strings` 可见 `GOOS=openharmony`）都走这条路线。

**工具链版本**：现役是 [star4277/ohos-go](https://github.com/star4277/ohos-go)（**`go1.27.4-ohos`**，带 `openharmony` 端口 + arm64 TLSDESC），用于编译要求 `go 1.27` 的 `Xray-core v26.11.9` 与 `sing-box v1.14.4+`。早先的 `go1.24.5` 与 `go1.26.5` fork 均已无法满足 `Xray-core v26.11+` 的 Go 版本要求。

> 这是第三方 fork：“能编”不等于“真机不崩”。换工具链或升级版本后，必须按 §4 确认 `PT_TLS` + `R_AARCH64_TLSDESC`，并在真机上验证外来线程（ArkTS / VPN 扩展 / TaskPool）调 cgo 不 SIGSEGV。

---

## 2. 准备工具链

### 2.1 OHOS Go 工具链（一次性）

```bash
git clone https://github.com/star4277/ohos-go.git ~/hey-ohos-build/ohos-go
cd ~/hey-ohos-build/ohos-go/src
GOROOT_BOOTSTRAP=/usr/local/go GOTOOLCHAIN=local ./make.bash
```

- 自举需要满足 `src/cmd/dist/buildtool.go` 要求的标准 Go（`go1.24.6+`），`GOROOT_BOOTSTRAP` 指向本机标准 Go 目录。
- 编完确认：`bin/go version` 为 `go1.27.4-ohos`（或更新的 `ohos` 版本），`bin/go tool dist list | grep openharmony` 能看到 `openharmony/arm64`。
- 放在**仓库外**，默认约定路径 `~/hey-ohos-build/ohos-go`；三个 Go 脚本都支持通过环境变量 `OHOS_GO_FORK` 覆盖。

> ⚠️ **不要放进仓库的 `build/`**：`hvigor clean` 会删掉 `<repo>/build/`，曾因此丢过整套工具链。

### 2.2 DevEco Native（OHOS clang）

构建机需装 DevEco Studio / HarmonyOS Command Line Tools SDK。四个脚本共用其中的交叉编译器：

```text
CC  = <OHOS_NATIVE_HOME>/llvm/bin/aarch64-unknown-linux-ohos-clang
CXX = 同上 + clang++
```

脚本默认从 `DEVECO_SDK_HOME`（缺省 `/Applications/DevEco-Studio.app/Contents/sdk`）推导，Linux 构建机可用 `OHOS_NATIVE_HOME` 直接覆盖到 `.../sdk/default/openharmony/native`。

### 2.3 公共构建环境

三个 Go 库都用同一套 cgo 环境：

```bash
CGO_ENABLED=1 GOOS=openharmony GOARCH=arm64 \
CC=$CC CXX=${CC}++ \
CGO_CFLAGS="-ftls-model=global-dynamic" \
GOTOOLCHAIN=local
```

- `-ftls-model=global-dynamic`：去掉其余 initial-exec TLS 重定位，配合 fork 的 `tls_g` TLSDESC——musl 在 `dlopen` 的库里只接受通用动态 TLS。
- **不能加 `-tags netgo`**：openharmony 的 net 端口需要 cgo，加了会报 `_C_getifaddrs undefined`。

---

## 3. 各库构建

### 3.1 libxray.so

```bash
bash scripts/build_libxray_ohos.sh
# 若使用本地 Xray-core 源码目录覆盖：
XRAY_CORE_SRC=/path/to/Xray-core OHOS_GO_FORK=/path/to/ohos-go OHOS_NATIVE_HOME=/path/to/native bash scripts/build_libxray_ohos.sh
```

脚本要点（[`scripts/build_libxray_ohos.sh`](../scripts/build_libxray_ohos.sh)）：

- libXray 默认钉在 API v3 提交 **`6e33510`**（`LIBXRAY_PIN` / `LIBXRAY_SRC` 可覆盖；设 `XRAY_CORE_SRC` 可替换本地 `Xray-core v26.11.9+` 源码，构建结束会自动 `dropreplace`）。
- c-shared 入口是 libXray 自带的 **`cgo_bridge/`**（`go build ./cgo_bridge`）。
- version-script **只导出 2 个符号**，其余全部被 `local: *` 隐藏：
  - `CGoInvoke(jsonRequest)`：单一分发入口。请求信封为 **API v3**：`{"apiVersion":3,"method":"…","payload":{…}}`，桥接当前使用 `runXray`（`{"xrayJson":"…"}`）、`stopXray`、`pingBatch`（默认 `"warm":true` 1-RTT 热连接测速，遇到非 Keep-Alive 端点自动回退 `"warm":false`）、`testXray`、`xrayVersion`、`getFreePorts`、`convertShareLinksToXrayJson`、`convertXrayJsonToShareLinks`；返回原始 JSON `{"success":…,"data":…,"error":"…"}`。
  - `CGoFree`：释放 `CGoInvoke` 返回的字符串。必须用它，不能用 `std::free`。
- 不导出 `CGoSetTunFd`：数据面走 tun2socks/hev，libxray 只提供本地 SOCKS/HTTP 入站与测速。
- Geo 资源目录通过环境变量 `XRAY_LOCATION_ASSET` 传给 Go，必须在首次 `dlopen` 任何 Go 库之前设好，见 §5。
- 顺带把内置 Xray 核版本号（`26.11.9`）戳进 `entry/src/main/ets/core/CoreInfo.ets`（`BUNDLED_XRAY_VERSION`）。

### 3.2 libsingbox.so

```bash
bash scripts/build_libsingbox_ohos.sh
# 若使用本地 sing-box 源码目录覆盖：
SINGBOX_SRC=/path/to/sing-box OHOS_GO_FORK=/path/to/ohos-go OHOS_NATIVE_HOME=/path/to/native bash scripts/build_libsingbox_ohos.sh
```

脚本要点（[`scripts/build_libsingbox_ohos.sh`](../scripts/build_libsingbox_ohos.sh)）：

- 源码是仓库内第一方 wrapper [`libsingbox/`](../libsingbox)，**已脱离 `experimental/libbox`**，改为直接调用 `box.New` + `include.*Registry`（适配 **sing-box v1.14.4+**，支持通过 `SINGBOX_SRC` 替换本地源码，脚本结尾自动 `dropreplace`）。
- 内部包含：
  - `balance_outbound.go`：注册轻量级自定义出站组 `hey-balance`（`roundRobin` / `random`），不修改上游 sing-box 源码；
  - `traffic_tracker.go`：通过 `Router().AppendTracker` 挂接 `ConnectionTracker`，统计每条出站 `tag` 的 TCP/UDP 实时上下行字节；
  - `ping.go`：隔离临时 `box.Box` 实例热连接测速（Keep-Alive 2 次请求测纯 1-RTT，不占本地端口、支持并发）。
- version-script 导出 **7 个 C 符号**：`CGoStartSingBox`、`CGoStopSingBox`、`CGoSetTunFd`（ABI 兼容保留）、`CGoSingBoxVersion`、`CGoQuerySingBoxStats`、`CGoCheckSingBoxConfig`、`CGoPingSingBox`。
- build tags 默认 `with_gvisor with_utls with_clash_api with_quic with_wireguard`，可用 `GO_TAGS` 覆盖：
  - 缺 `with_utls` → Reality/uTLS 被拒；
  - 缺 `with_quic` → TUIC / Hysteria2 不可用；
  - 缺 `with_wireguard` → WireGuard `endpoints` 不可用；
  - **同样不能加 `netgo`**。

### 3.3 libheytun2socks.so

```bash
bash scripts/build_tun2socks_ohos.sh
```

脚本要点（[`scripts/build_tun2socks_ohos.sh`](../scripts/build_tun2socks_ohos.sh)）：

- 源码是仓库内第一方 adapter [`entry/src/main/cpp/tun2socks_adapter/`](../entry/src/main/cpp/tun2socks_adapter)（基于 xjasonlyu/tun2socks v2.6.0），`go.mod` 钉 gvisor `v0.0.0-20250523182742`。
- 导出 `HeyTun2SocksStart` / `HeyTun2SocksStop` / `HeyTun2SocksUploadBytes` / `HeyTun2SocksDownloadBytes`（后两个供流量统计兜底）；无 version-script，4 个 `//export` 符号默认全导出。
- gvisor `isSocketFD` 的 Fstat 补丁是 **required**：HarmonyOS VPN fd 拒 Fstat，不打补丁 `engine.Start()` 会退出进程。
- 构建期会对 `tun2socks_adapter/go.mod` 注入 gvisor `replace`，脚本结尾 `go mod edit -dropreplace` 撤回——提交前确认 `go.mod` 不含机器绝对路径。

### 3.4 libhevsocks5tun.so

```bash
bash scripts/build_hev_ohos.sh
```

脚本要点（[`scripts/build_hev_ohos.sh`](../scripts/build_hev_ohos.sh)）：

- 源码是上游 [heiher/hev-socks5-tunnel](https://github.com/heiher/hev-socks5-tunnel)（含 `hev-task-system` / `yaml` 子模块），`HEV_PIN` 默认 `2.9.0`。
- **纯 C，不走 Go fork**：用 OHOS clang 直接 `--target=aarch64-linux-ohos` 交叉编译即可。
- 导出 3 个符号：`hev_socks5_tunnel_main_from_str` / `hev_socks5_tunnel_quit` / `hev_socks5_tunnel_stats`。

---

## 4. 校验产物

构建后逐一确认：

```bash
# 以 libxray.so 为例
SO=entry/src/main/cpp/prebuilt/arm64-v8a/libxray.so

# 1) 确是 openharmony 产物，且用 go1.27.x-ohos 工具链编
strings -a "$SO" | grep -m1 'GOOS=openharmony'
strings -a "$SO" | grep -m1 -o 'go1\.2[67]\.[0-9]*[^ ]*'

# 2) libxray 应只见 2 个 global 导出
llvm-nm -D --defined-only "$SO" | grep ' T .*CGo'
#   CGoFree / CGoInvoke

# 3) TLSDESC 落地（fork 路线的关键标志）
llvm-readelf -l "$SO" | grep -i TLS          # 应有 PT_TLS
llvm-readelf -r "$SO" | grep -i TLSDESC       # 应有 R_AARCH64_TLSDESC
```

`llvm-nm` / `llvm-readelf` 在 `<OHOS_NATIVE_HOME>/llvm/bin/` 下。其余两个 Go 库同样检查：
- `libsingbox.so`：应见 7 个导出符号（`CGoStartSingBox` / `CGoStopSingBox` / `CGoSetTunFd` / `CGoSingBoxVersion` / `CGoQuerySingBoxStats` / `CGoCheckSingBoxConfig` / `CGoPingSingBox`），且带 `PT_TLS` + `R_AARCH64_TLSDESC`。
- `libheytun2socks.so`：应见 4 个 `HeyTun2Socks*` 符号，且带 `PT_TLS` + `R_AARCH64_TLSDESC`。

> `entry/src/main/cpp/prebuilt/arm64-v8a/*.h` 是 cgo 顺带生成的头文件，判断实际导出集请以 `llvm-nm -D` 为准。

---

## 5. 原生桥加载约束：`dlopen` 之后不要再 `setenv`

libXray 的 run / ping 请求不再带 `datDir`，Geo 资源目录只能靠环境变量 `XRAY_LOCATION_ASSET` 告诉 Go。napi 桥（[`napi_init.cpp`](../entry/src/main/cpp/napi_init.cpp) 的 `PrepareXrayAssetDir`）负责设置它，规则只有一条：**必须在首次 `dlopen` 任何 Go c-shared 库之前 `setenv`；任一 Go 库加载之后，都不能再调 `setenv`**。

原因有两层：

1. **Go 只在运行时初始化时拷贝一次 `environ`**。`dlopen` 之后 C 侧再 `setenv`，Go 根本看不到新值。
2. **c-shared 运行时在 `dlopen` 返回后另起线程异步初始化**，期间会读取 `dlopen` 时捕获的 musl `environ` 数组；此时 C 侧再 `setenv` 会导致 musl realloc/free 旧数组，引发 SIGSEGV。

因此 `PrepareXrayAssetDir` 用互斥锁保护，仅在 `g_xrayHandle == nullptr && g_singboxHandle == nullptr && g_tun2socksHandle == nullptr` 时 `setenv` 一次；之后无论先加载了哪个 Go 库都不会再改动环境变量。

---

## 6. 雷区速查

- **产物/工具链放仓库外**（`~/hey-ohos-build/`），别放 `<repo>/build/`（`hvigor clean` 会删）。
- **不加 netgo**（openharmony net 需 cgo）。
- **升级 libXray / sing-box 前核对 ABI**：libXray 现役走 API v3（`runXray` / `pingBatch`）；sing-box 现役走 `box.New` 直连，升级前先确认 `napi_init.cpp`、`libsingbox/` 与 `SingboxConfig.ets` schema 同步。
- **Go 库 `dlopen` 之后不要再 `setenv`**（§5）。
- **Windows 命令行运行 `hvigorw` 注意 Node 版本**：若系统全局 Node 为 v24+（Windows 上 `statSync().dev` 为 `0` 会导致 `BuildNativeWithNinja` 误删同名 `.so`），请将 DevEco Studio 自带的 Node 18 目录置于 `PATH` 前端，或直接在 DevEco Studio 内构建。
- **`go.mod` 里不能残留本地 `replace` 绝对路径**：提交前确认 `libsingbox/go.mod` 与 `tun2socks_adapter/go.mod` 干净。
