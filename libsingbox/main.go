// Package main 是 sing-box 内核的 HarmonyOS c-shared 封装（libsingbox.so）。
//
// 架构说明：
//   Hey 统一采用「HarmonyOS TUN fd -> tun2socks/hev -> 本地 SOCKS/mixed 入站 -> 内核」数据面，
//   并在仅代理模式下直接开放本地 SOCKS/HTTP 入站，无需把 TUN fd 交给 sing-box。
//   因此这里直接调用 sing-box 核心 API（box.New + include.*Registry），不再依赖易随大版本
//   断裂的 experimental/libbox 与 PlatformInterface：
//   - 通过 outbound.Registry 注册轻量自定义均衡出站（hey-balance: roundRobin / random）；
//   - 通过 router.AppendTracker 挂载 ConnectionTracker，实时统计各 outbound tag 上下行字节；
//   - 导出协议延续 base64(JSON) -> base64(CallResponse JSON)，复用 napi_init.cpp 解码逻辑。
package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"os"
	"runtime/debug"
	"sync"

	box "github.com/sagernet/sing-box"
	"github.com/sagernet/sing-box/adapter/outbound"
	CBox "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/include"
	"github.com/sagernet/sing-box/option"
)

func main() {}

var (
	mu             sync.Mutex
	boxInstance    *box.Box
	boxCancel      context.CancelFunc
	activeTracker  *trafficTracker
	savedTunFd     int32 = -1
)

type callResponse struct {
	Success bool   `json:"success"`
	Data    string `json:"data,omitempty"`
	Err     string `json:"err,omitempty"`
}

type startRequest struct {
	BasePath string `json:"basePath"`
	Config   string `json:"config"`
}

func encode(data string, err error) *C.char {
	resp := callResponse{Success: err == nil, Data: data}
	if err != nil {
		resp.Err = err.Error()
	}
	raw, _ := json.Marshal(resp)
	return C.CString(base64.StdEncoding.EncodeToString(raw))
}

func decodeRequest(base64Text *C.char, out any) error {
	raw, err := base64.StdEncoding.DecodeString(C.GoString(base64Text))
	if err != nil {
		return err
	}
	return json.Unmarshal(raw, out)
}

func newOutboundRegistry() *outbound.Registry {
	registry := include.OutboundRegistry()
	registerBalanceOutbound(registry)
	return registry
}

func newSingboxContext(parent context.Context) context.Context {
	return box.Context(
		parent,
		include.InboundRegistry(),
		newOutboundRegistry(),
		include.EndpointRegistry(),
		include.DNSTransportRegistry(),
		include.ServiceRegistry(),
		include.CertificateProviderRegistry(),
	)
}

func parseSingboxOptions(ctx context.Context, configJSON string) (option.Options, error) {
	var options option.Options
	err := options.UnmarshalJSONContext(ctx, []byte(configJSON))
	if err != nil {
		return option.Options{}, err
	}
	return options, nil
}

func createSingboxInstance(configJSON string) (*box.Box, context.CancelFunc, *trafficTracker, error) {
	ctx, cancel := context.WithCancel(newSingboxContext(context.Background()))
	options, err := parseSingboxOptions(ctx, configJSON)
	if err != nil {
		cancel()
		return nil, nil, nil, err
	}
	instance, err := box.New(box.Options{
		Context: ctx,
		Options: options,
	})
	if err != nil {
		cancel()
		return nil, nil, nil, err
	}
	tracker := newTrafficTracker()
	instance.Router().AppendTracker(tracker)
	return instance, cancel, tracker, nil
}

//export CGoSingBoxVersion
func CGoSingBoxVersion() *C.char {
	return encode(CBox.Version, nil)
}

//export CGoSetTunFd
func CGoSetTunFd(fd C.int) {
	mu.Lock()
	savedTunFd = int32(fd)
	mu.Unlock()
}

//export CGoCheckSingBoxConfig
func CGoCheckSingBoxConfig(base64Text *C.char) (result *C.char) {
	defer func() {
		if r := recover(); r != nil {
			result = encode("", fmt.Errorf("sing-box check panic: %v | %s", r, string(debug.Stack())))
		}
	}()

	var req startRequest
	if err := decodeRequest(base64Text, &req); err != nil {
		return encode("", err)
	}
	instance, cancel, _, err := createSingboxInstance(req.Config)
	if err != nil {
		return encode("", err)
	}
	_ = instance.Close()
	cancel()
	return encode("ok", nil)
}

//export CGoStartSingBox
func CGoStartSingBox(base64Text *C.char) (result *C.char) {
	defer func() {
		if r := recover(); r != nil {
			result = encode("", fmt.Errorf("sing-box start panic: %v | %s", r, string(debug.Stack())))
		}
	}()

	var req startRequest
	if err := decodeRequest(base64Text, &req); err != nil {
		return encode("", err)
	}

	mu.Lock()
	defer mu.Unlock()

	if boxInstance != nil {
		return encode("already running", nil)
	}

	if req.BasePath != "" {
		_ = os.MkdirAll(req.BasePath, 0o755)
		_ = os.Chdir(req.BasePath)
	}

	instance, cancel, tracker, err := createSingboxInstance(req.Config)
	if err != nil {
		return encode("", err)
	}
	if err := instance.Start(); err != nil {
		_ = instance.Close()
		cancel()
		return encode("", err)
	}

	boxInstance = instance
	boxCancel = cancel
	activeTracker = tracker
	return encode("started", nil)
}

//export CGoStopSingBox
func CGoStopSingBox() *C.char {
	mu.Lock()
	defer mu.Unlock()
	if boxInstance == nil {
		return encode("not running", nil)
	}
	err := boxInstance.Close()
	if boxCancel != nil {
		boxCancel()
	}
	boxInstance = nil
	boxCancel = nil
	activeTracker = nil
	return encode("stopped", err)
}

//export CGoQuerySingBoxStats
func CGoQuerySingBoxStats() *C.char {
	mu.Lock()
	tracker := activeTracker
	mu.Unlock()
	if tracker == nil {
		return encode("", fmt.Errorf("sing-box is not running"))
	}
	raw, err := tracker.marshalJSON()
	if err != nil {
		return encode("", err)
	}
	return encode(raw, nil)
}
