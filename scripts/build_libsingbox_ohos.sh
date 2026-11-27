#!/usr/bin/env bash
set -euo pipefail

# 交叉编译 sing-box 内核为 HarmonyOS 的 libsingbox.so。
#
# 走 OHOS Go fork + GOOS=openharmony（arm64 TLSDESC），与 libxray.so 同一套配方。
# 源码为仓库内第一方 wrapper libsingbox/（直接调用 box.New + include.*Registry，
# 含自定义 hey-balance 均衡出站与 ConnectionTracker 细粒度流量统计）。
# 可通过 SINGBOX_SRC 环境变量指向本地 sing-box 源码目录进行构建。

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SDK_HOME="${DEVECO_SDK_HOME:-/Applications/DevEco-Studio.app/Contents/sdk}"
OHOS_NATIVE_HOME="${OHOS_NATIVE_HOME:-${SDK_HOME}/default/openharmony/native}"
CC_BIN="${OHOS_NATIVE_HOME}/llvm/bin/aarch64-unknown-linux-ohos-clang"
CXX_BIN="${OHOS_NATIVE_HOME}/llvm/bin/aarch64-unknown-linux-ohos-clang++"
WORK_DIR="${ROOT_DIR}/build/native/libsingbox-ohos"
SRC_DIR="${ROOT_DIR}/libsingbox"
OUT_DIR="${ROOT_DIR}/entry/src/main/cpp/prebuilt/arm64-v8a"
EXPORTS_FILE="${WORK_DIR}/libsingbox.exports"
SINGBOX_VERSION="${SINGBOX_VERSION:-1.14.4}"
GO_LDFLAGS_DEFAULT="-s -w -checklinkname=0 -X github.com/sagernet/sing-box/constant.Version=${SINGBOX_VERSION} -linkmode external -extldflags \"-Wl,--version-script=${EXPORTS_FILE} -Wl,-z,lazy\""

OHOS_GO_FORK="${OHOS_GO_FORK:-${HOME}/hey-ohos-build/ohos-go-1.26.5}"
# ⚠️ 不能加 netgo：openharmony 的 net 端口需要 cgo，加了会报 _C_getifaddrs undefined。
GO_TAGS="${GO_TAGS:-with_gvisor with_utls with_clash_api with_quic with_wireguard}"
if [[ -x "${OHOS_GO_FORK}/bin/go" ]]; then
  export PATH="${OHOS_GO_FORK}/bin:${PATH}"
  export GOTOOLCHAIN=local
else
  echo "ERROR: 找不到 OHOS Go 工具链: ${OHOS_GO_FORK}/bin/go" >&2
  exit 1
fi

mkdir -p "${WORK_DIR}" "${OUT_DIR}"

cat > "${EXPORTS_FILE}" <<'MAP'
{
  global:
    CGoStartSingBox;
    CGoStopSingBox;
    CGoSetTunFd;
    CGoSingBoxVersion;
    CGoQuerySingBoxStats;
    CGoCheckSingBoxConfig;
    CGoPingSingBox;
  local: *;
};
MAP

export CGO_CFLAGS="${CGO_CFLAGS:-} -ftls-model=global-dynamic"

cd "${SRC_DIR}"

if [[ -n "${SINGBOX_SRC:-}" ]]; then
  go mod edit -replace="github.com/sagernet/sing-box=${SINGBOX_SRC}"
fi
go mod tidy

CGO_ENABLED=1 \
GOOS=openharmony \
GOARCH=arm64 \
CC="${CC_BIN}" \
CXX="${CXX_BIN}" \
go build \
  -tags "${GO_TAGS}" \
  -trimpath \
  -ldflags="${GO_LDFLAGS:-${GO_LDFLAGS_DEFAULT}}" \
  -buildmode=c-shared \
  -o "${OUT_DIR}/libsingbox.so" \
  .

if [[ -n "${SINGBOX_SRC:-}" ]]; then
  go mod edit -dropreplace="github.com/sagernet/sing-box"
  go mod tidy
fi

echo "Built ${OUT_DIR}/libsingbox.so (GOOS=openharmony, sing-box ${SINGBOX_VERSION})"
