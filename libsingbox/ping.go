package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"runtime/debug"
	"strings"
	"time"

	M "github.com/sagernet/sing/common/metadata"
)

type pingRequest struct {
	Config      string `json:"config"`
	URL         string `json:"url"`
	Timeout     int    `json:"timeout"`
	OutboundTag string `json:"outboundTag,omitempty"`
}

type pingResponse struct {
	Delay int64 `json:"delay"`
}

func pingSingbox(configJSON string, targetURL string, timeoutSec int, outboundTag string) (int64, error) {
	if strings.TrimSpace(configJSON) == "" {
		return -1, fmt.Errorf("sing-box ping config is empty")
	}
	targetURL = strings.TrimSpace(targetURL)
	if targetURL == "" {
		return -1, fmt.Errorf("sing-box ping URL is empty")
	}
	if timeoutSec <= 0 {
		timeoutSec = 8
	}
	if outboundTag == "" {
		outboundTag = "proxy"
	}

	instance, cancel, _, err := createSingboxInstance(configJSON)
	if err != nil {
		return -1, err
	}
	defer func() {
		_ = instance.Close()
		cancel()
	}()

	if err := instance.Start(); err != nil {
		return -1, err
	}

	ob, loaded := instance.Outbound().Outbound(outboundTag)
	if !loaded || ob == nil {
		ob = instance.Outbound().Default()
	}
	if ob == nil {
		return -1, fmt.Errorf("sing-box ping outbound %q not found", outboundTag)
	}

	timeout := time.Duration(timeoutSec) * time.Second
	reqCtx, reqCancel := context.WithTimeout(context.Background(), timeout)
	defer reqCancel()

	// 启用 HTTP Keep-Alive：第 1 次请求完成 DNS、QUIC/TLS/Hysteria2 握手与鉴权，
	// 第 2 次请求复用已建立的通道测纯 1-RTT 真延迟（与 v2rayN / libXray warm 口径一致）。
	transport := &http.Transport{
		DialContext: func(dialCtx context.Context, network, addr string) (net.Conn, error) {
			return ob.DialContext(dialCtx, network, M.ParseSocksaddr(addr))
		},
		DisableKeepAlives:     false,
		MaxIdleConns:          2,
		MaxIdleConnsPerHost:   2,
		ForceAttemptHTTP2:     false,
		TLSHandshakeTimeout:   timeout,
		ResponseHeaderTimeout: timeout,
	}
	defer transport.CloseIdleConnections()

	client := &http.Client{
		Transport: transport,
		Timeout:   timeout,
		CheckRedirect: func(_ *http.Request, _ []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}

	doProbe := func() (int64, error) {
		req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, targetURL, nil)
		if err != nil {
			return -1, err
		}
		start := time.Now()
		resp, err := client.Do(req)
		if err != nil {
			return -1, err
		}
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
		_ = resp.Body.Close()

		delayMs := time.Since(start).Milliseconds()
		if delayMs < 0 {
			delayMs = 0
		}
		return delayMs, nil
	}

	firstMs, err := doProbe()
	if err != nil {
		return -1, err
	}
	// 复用连接测第 2 次往返；若目标端关闭了 Keep-Alive 导致第 2 次失败，平滑回退到第 1 次结果。
	secondMs, err := doProbe()
	if err != nil {
		return firstMs, nil
	}
	return secondMs, nil
}

//export CGoPingSingBox
func CGoPingSingBox(base64Text *C.char) (result *C.char) {
	defer func() {
		if r := recover(); r != nil {
			result = encode("", fmt.Errorf("sing-box ping panic: %v | %s", r, string(debug.Stack())))
		}
	}()

	var req pingRequest
	if err := decodeRequest(base64Text, &req); err != nil {
		return encode("", err)
	}
	delayMs, err := pingSingbox(req.Config, req.URL, req.Timeout, req.OutboundTag)
	if err != nil {
		return encode("", err)
	}
	raw, err := json.Marshal(pingResponse{Delay: delayMs})
	if err != nil {
		return encode("", err)
	}
	return encode(string(raw), nil)
}
