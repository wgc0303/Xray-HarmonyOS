# Hey Native Core

English · [简体中文](README.zh-CN.md)

`libheyvpn.so` is the ArkTS N-API bridge. It `dlopen`s the packaged native shared
libraries beside it:

- `libxray.so` — the Xray proxy core (`Xray-core v26.11.9` + `XTLS/libXray` API v3,
  `cgo_bridge/`). Exports only two symbols:
  - `CGoInvoke(char* requestJSON) -> char*` — the single dispatch entry. The
    bridge sends `{"apiVersion":3,"method":"...","payload":{...}}` and gets back
    raw (not base64) JSON `{success, data, error}`. It uses `runXray` (opening
    `127.0.0.1:18082` in VPN mode), `stopXray`, `pingBatch` (default `warm: true`
    1-RTT probe with cold fallback), `testXray`, `xrayVersion`, `getFreePorts`,
    and share-link converters.
  - `CGoFree(char* value)` — frees a string returned by `CGoInvoke`; never use
    `free()` on it.
- `libsingbox.so` — the second core (`sing-box v1.14.4+`, built from `libsingbox/`
  directly against `box.New`). Exports 7 symbols: `CGoStartSingBox`, `CGoStopSingBox`,
  `CGoSingBoxVersion`, `CGoQuerySingBoxStats` (per-outbound `ConnectionTracker`),
  `CGoCheckSingBoxConfig`, `CGoPingSingBox` (isolated 1-RTT warm ping for
  Hysteria2/TUIC/AnyTLS), and `CGoSetTunFd` (ABI compatibility).
- `libheytun2socks.so` — the default gvisor `tun2socks` adapter. Exports
  `HeyTun2SocksStart(fd, host, port, mtu)` / `HeyTun2SocksStop()` and byte
  counters.
- `libhevsocks5tun.so` — the optional pure-C `hev-socks5-tunnel` adapter.

## Data path

```text
TUN fd  ->  libheytun2socks.so / libhevsocks5tun.so  ->  127.0.0.1:18082 (core inbound)  ->  outbound
```

Neither core uses native TUN on the VPN data path; both relay through the TUN
adapter into a local SOCKS/mixed inbound, and both also support proxy-only mode
without TUN. See [`docs/harmonyos-go-tls-wall.md`](../../../../docs/harmonyos-go-tls-wall.md).

## Build

The shipped `libxray.so` / `libsingbox.so` / `libheytun2socks.so` are built with
an **OpenHarmony-port Go toolchain** (`star4277/ohos-go`, `go1.27.4-ohos`,
`GOOS=openharmony`, arm64 **TLSDESC**) so that cgo works from ArkTS/TaskPool/VPN
foreign threads and the libraries `dlopen` cleanly on musl.

The authoritative build recipe (toolchain setup, pinned revisions, per-library
exports, and artifact checks) lives in
[`docs/building-native-cores.md`](../../../../docs/building-native-cores.md);
the underlying TLS rationale is in
[`docs/harmonyos-go-tls-wall.md`](../../../../docs/harmonyos-go-tls-wall.md).
CMake copies the prebuilt `.so` files from
`entry/src/main/cpp/prebuilt/arm64-v8a/` into the HAP native library directory
after building `libheyvpn.so`.

## Environment variables and `dlopen`

`PrepareXrayAssetDir` in `napi_init.cpp` sets `XRAY_LOCATION_ASSET` **before**
the first `dlopen` of **any** Go shared library (`libxray.so`, `libsingbox.so`,
or `libheytun2socks.so`). Never call `setenv` after any Go c-shared library is
loaded: Go copies `environ` only once during asynchronous runtime init after
`dlopen` returns, so a later C `setenv` (musl reallocs/frees `environ`) races
with it and can cause SIGSEGV. Details are in
[`docs/building-native-cores.md`](../../../../docs/building-native-cores.md) §5.
