package main

import (
	"context"
	"encoding/json"
	"net"
	"sync"
	"sync/atomic"

	"github.com/sagernet/sing-box/adapter"
	tun "github.com/sagernet/sing-tun"
	"github.com/sagernet/sing/common/bufio"
	N "github.com/sagernet/sing/common/network"
)

type tagCounters struct {
	uplink   atomic.Int64
	downlink atomic.Int64
}

type outboundCounterSnapshot struct {
	Uplink   int64 `json:"uplink"`
	Downlink int64 `json:"downlink"`
}

type statsSnapshotRoot struct {
	Stats statsSnapshotBody `json:"stats"`
}

type statsSnapshotBody struct {
	Outbound map[string]outboundCounterSnapshot `json:"outbound"`
}

// trafficTracker 实现 sing-box 的 adapter.ConnectionTracker：
// 在每条路由后的 TCP/UDP 入站连接上挂接 CounterConn，按实际命中的出站 tag
// 统计上下行字节。输出结构与 Xray expvar（stats.outbound.<tag>.uplink/downlink）对齐，
// ArkTS 侧可直接复用解析逻辑，且在 VPN 模式与仅代理模式下均可工作。
type trafficTracker struct {
	mu       sync.RWMutex
	counters map[string]*tagCounters
}

var _ adapter.ConnectionTracker = (*trafficTracker)(nil)

func newTrafficTracker() *trafficTracker {
	return &trafficTracker{
		counters: make(map[string]*tagCounters),
	}
}

func (t *trafficTracker) counterFor(tag string) *tagCounters {
	if tag == "" {
		tag = "unknown"
	}
	t.mu.RLock()
	c, ok := t.counters[tag]
	t.mu.RUnlock()
	if ok {
		return c
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	if c, ok = t.counters[tag]; ok {
		return c
	}
	c = &tagCounters{}
	t.counters[tag] = c
	return c
}

func resolveTrackedOutboundTag(metadata adapter.InboundContext, matchOutbound adapter.Outbound) string {
	// 优先记到实际承载流量的末端出站（例如策略组展开后的成员节点或 direct/proxy），
	// 若无则退回 matchOutbound / metadata.RouteOutbound。
	if len(metadata.OutboundChain) > 0 {
		leaf := metadata.OutboundChain[len(metadata.OutboundChain)-1]
		if leaf != nil && leaf.Tag() != "" {
			return leaf.Tag()
		}
	}
	if matchOutbound != nil && matchOutbound.Tag() != "" {
		return matchOutbound.Tag()
	}
	if metadata.RouteOutbound != "" {
		return metadata.RouteOutbound
	}
	return "proxy"
}

func (t *trafficTracker) RoutedConnection(
	_ context.Context,
	conn net.Conn,
	metadata adapter.InboundContext,
	_ adapter.Rule,
	matchOutbound adapter.Outbound,
) net.Conn {
	c := t.counterFor(resolveTrackedOutboundTag(metadata, matchOutbound))
	// conn 是入站客户端侧连接：Read = 客户端发往远端（uplink），Write = 远端回写客户端（downlink）。
	return bufio.NewCounterConn(
		conn,
		[]N.CountFunc{func(n int64) { c.uplink.Add(n) }},
		[]N.CountFunc{func(n int64) { c.downlink.Add(n) }},
	)
}

func (t *trafficTracker) RoutedPacketConnection(
	_ context.Context,
	conn N.PacketConn,
	metadata adapter.InboundContext,
	_ adapter.Rule,
	matchOutbound adapter.Outbound,
) N.PacketConn {
	c := t.counterFor(resolveTrackedOutboundTag(metadata, matchOutbound))
	return bufio.NewCounterPacketConn(
		conn,
		[]N.CountFunc{func(n int64) { c.uplink.Add(n) }},
		[]N.CountFunc{func(n int64) { c.downlink.Add(n) }},
	)
}

func (t *trafficTracker) RoutedFlow(
	_ context.Context,
	_ adapter.InboundContext,
	_ adapter.Rule,
	_ adapter.Outbound,
) tun.FlowTracker {
	return nil
}

func (t *trafficTracker) marshalJSON() (string, error) {
	t.mu.RLock()
	out := make(map[string]outboundCounterSnapshot, len(t.counters))
	for tag, c := range t.counters {
		out[tag] = outboundCounterSnapshot{
			Uplink:   c.uplink.Load(),
			Downlink: c.downlink.Load(),
		}
	}
	t.mu.RUnlock()
	raw, err := json.Marshal(statsSnapshotRoot{
		Stats: statsSnapshotBody{
			Outbound: out,
		},
	})
	if err != nil {
		return "", err
	}
	return string(raw), nil
}
