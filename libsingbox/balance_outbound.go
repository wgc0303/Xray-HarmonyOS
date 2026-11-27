package main

import (
	"context"
	"io"
	"math/rand/v2"
	"net"
	"slices"
	"strings"
	"sync/atomic"

	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/adapter/outbound"
	"github.com/sagernet/sing-box/common/interrupt"
	"github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing/common"
	E "github.com/sagernet/sing/common/exceptions"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
	"github.com/sagernet/sing/service"
)

const (
	typeHeyBalance       = "hey-balance"
	strategyRoundRobin   = "roundRobin"
	strategyRandom       = "random"
)

type heyBalanceOptions struct {
	Outbounds []string `json:"outbounds"`
	Strategy  string   `json:"strategy,omitempty"`
}

func registerBalanceOutbound(registry *outbound.Registry) {
	outbound.Register[heyBalanceOptions](registry, typeHeyBalance, newHeyBalance)
}

var (
	_ adapter.OutboundGroup = (*heyBalance)(nil)
	_ adapter.Lifecycle     = (*heyBalance)(nil)
	_ adapter.Referrer      = (*heyBalance)(nil)
)

// heyBalance 是面向 Hey 内部策略组的轻量负载均衡出站组：
// 通过 sing-box 官方 OutboundGroup 协议在每次建链（resolveOutbound）时按
// roundRobin 或 random 挑选成员出站，零侵入上游 sing-box 源码。
type heyBalance struct {
	outbound.Adapter
	ctx            context.Context
	outboundMgr    adapter.OutboundManager
	tags           []string
	strategy       string
	members        []adapter.Outbound
	rrCounter      atomic.Uint64
	interruptGroup *interrupt.Group
}

func newHeyBalance(
	ctx context.Context,
	_ adapter.Router,
	_ log.ContextLogger,
	tag string,
	options heyBalanceOptions,
) (adapter.Outbound, error) {
	if len(options.Outbounds) == 0 {
		return nil, E.New("hey-balance: missing outbounds")
	}
	for i, memberTag := range options.Outbounds {
		if slices.Contains(options.Outbounds[:i], memberTag) {
			return nil, E.New("hey-balance: duplicate outbound tag: ", memberTag)
		}
	}
	strategy := strategyRoundRobin
	if strings.EqualFold(strings.TrimSpace(options.Strategy), strategyRandom) {
		strategy = strategyRandom
	}
	return &heyBalance{
		Adapter:        outbound.NewAdapter(typeHeyBalance, tag, []string{N.NetworkTCP, N.NetworkUDP}, options.Outbounds),
		ctx:            ctx,
		outboundMgr:    service.FromContext[adapter.OutboundManager](ctx),
		tags:           append([]string(nil), options.Outbounds...),
		strategy:       strategy,
		interruptGroup: interrupt.NewGroup(),
	}, nil
}

func (b *heyBalance) Start(stage adapter.StartStage, _ *adapter.Scope) error {
	if stage != adapter.StartStateStart {
		return nil
	}
	members := make([]adapter.Outbound, 0, len(b.tags))
	for i, tag := range b.tags {
		detour, loaded := b.outboundMgr.Outbound(tag)
		if !loaded {
			return E.New("hey-balance: outbound ", i, " not found: ", tag)
		}
		members = append(members, detour)
	}
	b.members = members
	return nil
}

func (b *heyBalance) Network() []string {
	if len(b.members) == 0 {
		return []string{N.NetworkTCP, N.NetworkUDP}
	}
	hasTCP := false
	hasUDP := false
	for _, m := range b.members {
		if common.Contains(m.Network(), N.NetworkTCP) {
			hasTCP = true
		}
		if common.Contains(m.Network(), N.NetworkUDP) {
			hasUDP = true
		}
	}
	networks := make([]string, 0, 2)
	if hasTCP {
		networks = append(networks, N.NetworkTCP)
	}
	if hasUDP {
		networks = append(networks, N.NetworkUDP)
	}
	if len(networks) == 0 {
		return []string{N.NetworkTCP, N.NetworkUDP}
	}
	return networks
}

func (b *heyBalance) All() []string {
	return b.tags
}

func (b *heyBalance) Selected(network string) adapter.Outbound {
	if len(b.members) == 0 {
		return nil
	}
	candidates := b.members
	if network != "" {
		filtered := make([]adapter.Outbound, 0, len(b.members))
		for _, m := range b.members {
			if common.Contains(m.Network(), network) {
				filtered = append(filtered, m)
			}
		}
		if len(filtered) == 0 {
			return nil
		}
		candidates = filtered
	}
	if len(candidates) == 1 {
		return candidates[0]
	}
	if b.strategy == strategyRandom {
		return candidates[rand.IntN(len(candidates))]
	}
	idx := (b.rrCounter.Add(1) - 1) % uint64(len(candidates))
	return candidates[idx]
}

func (b *heyBalance) AttachConnection(closer io.Closer) func() {
	return b.interruptGroup.Add(closer, true)
}

func (b *heyBalance) References() ([]string, []string) {
	return b.tags, nil
}

func (b *heyBalance) DialContext(ctx context.Context, network string, destination M.Socksaddr) (net.Conn, error) {
	selected := b.Selected(N.NetworkName(network))
	if selected == nil {
		return nil, E.New("hey-balance: no outbound available for ", network)
	}
	return selected.DialContext(ctx, network, destination)
}

func (b *heyBalance) ListenPacket(ctx context.Context, destination M.Socksaddr) (net.PacketConn, error) {
	selected := b.Selected(N.NetworkUDP)
	if selected == nil {
		return nil, E.New("hey-balance: no outbound available for udp")
	}
	return selected.ListenPacket(ctx, destination)
}
