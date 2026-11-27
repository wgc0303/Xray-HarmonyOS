//go:build with_utls && with_clash_api && with_gvisor && with_quic && with_wireguard

package main

import (
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"
)

func validateConfig(t *testing.T, name string, cfg string) {
	t.Helper()
	instance, cancel, _, err := createSingboxInstance(cfg)
	if err != nil {
		t.Errorf("[%s] sing-box rejected config: %v", name, err)
		return
	}
	_ = instance.Close()
	cancel()
	t.Logf("[%s] OK", name)
}

func TestGeneratedConfigs(t *testing.T) {
	validateConfig(t, "vless-reality-tcp", vlessRealityTcp)
	validateConfig(t, "vmess-ws-tls", vmessWsTls)
	validateConfig(t, "trojan-grpc-tls", trojanGrpcTls)
	validateConfig(t, "shadowsocks", shadowsocksPlain)
	validateConfig(t, "anytls", anytlsTls)
	validateConfig(t, "tuic", tuicTls)
	validateConfig(t, "hysteria2", hysteria2Obfs)
	validateConfig(t, "proxy-chain", proxyChainConfig)
	validateConfig(t, "policy-group-urltest", policyGroupUrltestConfig)
	validateConfig(t, "policy-group-roundrobin", policyGroupRoundRobinConfig)
	validateConfig(t, "policy-group-random", policyGroupRandomConfig)
	validateConfig(t, "proxy-only-socks-http", proxyOnlyConfig)
	validateConfig(t, "wireguard-endpoint", wireguardEndpointConfig)
}

func TestSingBoxPingLoopback(t *testing.T) {
	hits := 0
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits++
		w.WriteHeader(http.StatusNoContent)
	}))
	defer ts.Close()

	cfg := `{
		"log":{"disabled":true},
		"dns":{"servers":[{"tag":"direct-dns","type":"local"}],"final":"direct-dns"},
		"outbounds":[{"type":"direct","tag":"proxy"}],
		"route":{"final":"proxy","default_domain_resolver":"direct-dns"}
	}`
	delayMs, err := pingSingbox(cfg, ts.URL, 5, "proxy")
	if err != nil {
		t.Fatalf("pingSingbox failed: %v", err)
	}
	if delayMs < 0 {
		t.Fatalf("expected non-negative delayMs, got %d", delayMs)
	}
	if hits != 2 {
		t.Fatalf("expected 2 HTTP requests (warmup + timed), got %d", hits)
	}
	t.Logf("pingSingbox warm loopback ok: %d ms (hits=%d)", delayMs, hits)
}

func TestTrafficTrackerLoopback(t *testing.T) {
	echoLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen echo: %v", err)
	}
	defer echoLn.Close()
	go func() {
		for {
			c, err := echoLn.Accept()
			if err != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				_, _ = io.Copy(conn, conn)
			}(c)
		}
	}()

	// Pick a free port for the mixed inbound
	tmpLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("pick free port: %v", err)
	}
	mixedPort := tmpLn.Addr().(*net.TCPAddr).Port
	_ = tmpLn.Close()

	cfg := `{
		"log":{"level":"error"},
		"inbounds":[{"type":"mixed","tag":"socks-in","listen":"127.0.0.1","listen_port":` + itoa(mixedPort) + `}],
		"outbounds":[{"type":"direct","tag":"direct"}],
		"route":{"rules":[{"action":"sniff"}],"final":"direct"}
	}`
	instance, cancel, tracker, err := createSingboxInstance(cfg)
	if err != nil {
		t.Fatalf("createSingboxInstance: %v", err)
	}
	defer func() {
		_ = instance.Close()
		cancel()
	}()
	if err := instance.Start(); err != nil {
		t.Fatalf("start: %v", err)
	}

	// Connect through HTTP CONNECT via mixed inbound to local echo server
	conn, err := net.DialTimeout("tcp", "127.0.0.1:"+itoa(mixedPort), 3*time.Second)
	if err != nil {
		t.Fatalf("dial mixed: %v", err)
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(5 * time.Second))

	target := echoLn.Addr().String()
	_, err = conn.Write([]byte("CONNECT " + target + " HTTP/1.1\r\nHost: " + target + "\r\n\r\n"))
	if err != nil {
		t.Fatalf("write connect: %v", err)
	}
	respBuf := make([]byte, 256)
	n, err := conn.Read(respBuf)
	if err != nil || n == 0 {
		t.Fatalf("read connect resp: %v", err)
	}

	payload := []byte("hello-hey-singbox-traffic-tracker-1234567890")
	if _, err := conn.Write(payload); err != nil {
		t.Fatalf("write payload: %v", err)
	}
	echoBuf := make([]byte, len(payload))
	if _, err := io.ReadFull(conn, echoBuf); err != nil {
		t.Fatalf("read echo: %v", err)
	}
	if string(echoBuf) != string(payload) {
		t.Fatalf("echo mismatch: got %q", string(echoBuf))
	}

	rawStats, err := tracker.marshalJSON()
	if err != nil {
		t.Fatalf("marshalJSON: %v", err)
	}
	var parsed statsSnapshotRoot
	if err := json.Unmarshal([]byte(rawStats), &parsed); err != nil {
		t.Fatalf("unmarshal stats: %v", err)
	}
	directStats := parsed.Stats.Outbound["direct"]
	if directStats.Uplink < int64(len(payload)) || directStats.Downlink < int64(len(payload)) {
		t.Fatalf("unexpected traffic stats: %+v (raw=%s)", directStats, rawStats)
	}
	t.Logf("traffic stats ok: %s", rawStats)
}

func itoa(v int) string {
	b, _ := json.Marshal(v)
	return string(b)
}

const vlessRealityTcp = `{
 "log":{"level":"warn","timestamp":true},
 "dns":{"servers":[{"tag":"proxy-dns","type":"https","server":"1.1.1.1","detour":"proxy"},{"tag":"direct-dns","type":"local"}],"final":"proxy-dns","strategy":"ipv4_only"},
 "inbounds":[{"type":"mixed","tag":"socks-in","listen":"127.0.0.1","listen_port":18082}],
 "outbounds":[
   {"type":"vless","tag":"proxy","server":"1.2.3.4","server_port":443,"uuid":"b831381d-6324-4d53-ad4f-8cda48b30811","packet_encoding":"xudp","flow":"xtls-rprx-vision","tls":{"enabled":true,"server_name":"a.example.com","utls":{"enabled":true,"fingerprint":"firefox"},"reality":{"enabled":true,"public_key":"jNXHt1yRo0vDuchQlIP6Z0ZvjT3KtzVI-T4E7RoLJS0","short_id":"0123abcd"}}},
   {"type":"direct","tag":"direct"}
 ],
 "route":{"rules":[{"action":"sniff"},{"protocol":"dns","action":"hijack-dns"},{"ip_is_private":true,"outbound":"direct"}],"final":"proxy","default_domain_resolver":"direct-dns"}
}`

const vmessWsTls = `{
 "log":{"level":"warn","timestamp":true},
 "dns":{"servers":[{"tag":"proxy-dns","type":"https","server":"1.1.1.1","detour":"proxy"},{"tag":"direct-dns","type":"local"}],"final":"proxy-dns","strategy":"ipv4_only"},
 "inbounds":[{"type":"mixed","tag":"socks-in","listen":"127.0.0.1","listen_port":18082}],
 "outbounds":[
   {"type":"vmess","tag":"proxy","server":"5.6.7.8","server_port":443,"uuid":"b831381d-6324-4d53-ad4f-8cda48b30811","security":"auto","alter_id":0,"tls":{"enabled":true,"server_name":"b.example.com","utls":{"enabled":true,"fingerprint":"chrome"}},"transport":{"type":"ws","path":"/wspath","headers":{"Host":"b.example.com"}}},
   {"type":"direct","tag":"direct"}
 ],
 "route":{"rules":[{"action":"sniff"},{"protocol":"dns","action":"hijack-dns"},{"ip_is_private":true,"outbound":"direct"}],"final":"proxy","default_domain_resolver":"direct-dns"}
}`

const trojanGrpcTls = `{
 "log":{"level":"warn","timestamp":true},
 "dns":{"servers":[{"tag":"proxy-dns","type":"https","server":"1.1.1.1","detour":"proxy"},{"tag":"direct-dns","type":"local"}],"final":"proxy-dns","strategy":"ipv4_only"},
 "inbounds":[{"type":"mixed","tag":"socks-in","listen":"127.0.0.1","listen_port":18082}],
 "outbounds":[
   {"type":"trojan","tag":"proxy","server":"9.10.11.12","server_port":443,"password":"trojan-pass","tls":{"enabled":true,"server_name":"c.example.com"},"transport":{"type":"grpc","service_name":"grpcsvc"}},
   {"type":"direct","tag":"direct"}
 ],
 "route":{"rules":[{"action":"sniff"},{"protocol":"dns","action":"hijack-dns"},{"ip_is_private":true,"outbound":"direct"}],"final":"proxy","default_domain_resolver":"direct-dns"}
}`

const shadowsocksPlain = `{
 "log":{"level":"warn","timestamp":true},
 "dns":{"servers":[{"tag":"proxy-dns","type":"https","server":"1.1.1.1","detour":"proxy"},{"tag":"direct-dns","type":"local"}],"final":"proxy-dns","strategy":"ipv4_only"},
 "inbounds":[{"type":"mixed","tag":"socks-in","listen":"127.0.0.1","listen_port":18082}],
 "outbounds":[
   {"type":"shadowsocks","tag":"proxy","server":"13.14.15.16","server_port":8388,"method":"aes-256-gcm","password":"ss-pass"},
   {"type":"direct","tag":"direct"}
 ],
 "route":{"rules":[{"action":"sniff"},{"protocol":"dns","action":"hijack-dns"},{"ip_is_private":true,"outbound":"direct"}],"final":"proxy","default_domain_resolver":"direct-dns"}
}`

const anytlsTls = `{
 "log":{"level":"warn","timestamp":true},
 "dns":{"servers":[{"tag":"proxy-dns","type":"https","server":"1.1.1.1","detour":"proxy"},{"tag":"direct-dns","type":"local"}],"rules":[{"domain":["anytls.example.com"],"server":"direct-dns"}],"final":"proxy-dns","strategy":"ipv4_only"},
 "inbounds":[{"type":"mixed","tag":"socks-in","listen":"127.0.0.1","listen_port":18082}],
 "outbounds":[
   {"type":"anytls","tag":"proxy","server":"anytls.example.com","server_port":8443,"password":"anytls-pass","tls":{"enabled":true,"server_name":"anytls.example.com","utls":{"enabled":true,"fingerprint":"chrome"}}},
   {"type":"direct","tag":"direct"}
 ],
 "route":{"rules":[{"action":"sniff"},{"protocol":"dns","action":"hijack-dns"},{"ip_is_private":true,"outbound":"direct"}],"final":"proxy","default_domain_resolver":"direct-dns"}
}`

const tuicTls = `{
 "log":{"level":"warn","timestamp":true},
 "dns":{"servers":[{"tag":"proxy-dns","type":"https","server":"1.1.1.1","detour":"proxy"},{"tag":"direct-dns","type":"local"}],"rules":[{"domain":["tuic.example.com"],"server":"direct-dns"}],"final":"proxy-dns","strategy":"ipv4_only"},
 "inbounds":[{"type":"mixed","tag":"socks-in","listen":"127.0.0.1","listen_port":18082}],
 "outbounds":[
   {"type":"tuic","tag":"proxy","server":"tuic.example.com","server_port":443,"uuid":"b831381d-6324-4d53-ad4f-8cda48b30811","password":"tuic-pass","tls":{"enabled":true,"server_name":"tuic.example.com","alpn":["h3"]},"congestion_control":"bbr","udp_relay_mode":"native"},
   {"type":"direct","tag":"direct"}
 ],
 "route":{"rules":[{"action":"sniff"},{"protocol":"dns","action":"hijack-dns"},{"ip_is_private":true,"outbound":"direct"}],"final":"proxy","default_domain_resolver":"direct-dns"}
}`

const hysteria2Obfs = `{
 "log":{"level":"warn","timestamp":true},
 "dns":{"servers":[{"tag":"proxy-dns","type":"https","server":"1.1.1.1","detour":"proxy"},{"tag":"direct-dns","type":"local"}],"rules":[{"domain":["hy2.example.com"],"server":"direct-dns"}],"final":"proxy-dns","strategy":"ipv4_only"},
 "inbounds":[{"type":"mixed","tag":"socks-in","listen":"127.0.0.1","listen_port":18082}],
 "outbounds":[
   {"type":"hysteria2","tag":"proxy","server":"hy2.example.com","server_port":443,"password":"hy2-pass","tls":{"enabled":true,"server_name":"hy2.example.com","alpn":["h3"]},"obfs":{"type":"salamander","password":"obfs-pass"},"up_mbps":100,"down_mbps":200},
   {"type":"direct","tag":"direct"}
 ],
 "route":{"rules":[{"action":"sniff"},{"protocol":"dns","action":"hijack-dns"},{"ip_is_private":true,"outbound":"direct"}],"final":"proxy","default_domain_resolver":"direct-dns"}
}`

const proxyChainConfig = `{
 "log":{"level":"warn","timestamp":true},
 "dns":{"servers":[{"tag":"proxy-dns","type":"https","server":"1.1.1.1","detour":"proxy"},{"tag":"direct-dns","type":"local"}],"rules":[{"domain":["hop1.example.com","hop2.example.com"],"server":"direct-dns"}],"final":"proxy-dns","strategy":"ipv4_only"},
 "inbounds":[{"type":"mixed","tag":"socks-in","listen":"127.0.0.1","listen_port":18082}],
 "outbounds":[
   {"type":"trojan","tag":"proxy","server":"hop1.example.com","server_port":443,"password":"p1","detour":"proxy-chain-1","tls":{"enabled":true,"server_name":"hop1.example.com"}},
   {"type":"shadowsocks","tag":"proxy-chain-1","server":"hop2.example.com","server_port":8388,"method":"aes-256-gcm","password":"p2"},
   {"type":"direct","tag":"direct"}
 ],
 "route":{"rules":[{"action":"sniff"},{"protocol":"dns","action":"hijack-dns"},{"ip_is_private":true,"outbound":"direct"}],"final":"proxy","default_domain_resolver":"direct-dns"}
}`

const policyGroupUrltestConfig = `{
 "log":{"level":"warn","timestamp":true},
 "dns":{"servers":[{"tag":"proxy-dns","type":"https","server":"1.1.1.1","detour":"proxy"},{"tag":"direct-dns","type":"local"}],"final":"proxy-dns","strategy":"ipv4_only"},
 "inbounds":[{"type":"mixed","tag":"socks-in","listen":"127.0.0.1","listen_port":18082}],
 "outbounds":[
   {"type":"urltest","tag":"proxy","outbounds":["proxy-policy-group-1","proxy-policy-group-2"],"url":"http://127.0.0.1/","interval":"3m","tolerance":50},
   {"type":"shadowsocks","tag":"proxy-policy-group-1","server":"1.1.1.1","server_port":8388,"method":"aes-256-gcm","password":"p1"},
   {"type":"shadowsocks","tag":"proxy-policy-group-2","server":"2.2.2.2","server_port":8388,"method":"aes-256-gcm","password":"p2"},
   {"type":"direct","tag":"direct"}
 ],
 "route":{"rules":[{"action":"sniff"},{"protocol":"dns","action":"hijack-dns"},{"ip_is_private":true,"outbound":"direct"}],"final":"proxy","default_domain_resolver":"direct-dns"}
}`

const policyGroupRoundRobinConfig = `{
 "log":{"level":"warn","timestamp":true},
 "dns":{"servers":[{"tag":"proxy-dns","type":"https","server":"1.1.1.1","detour":"proxy"},{"tag":"direct-dns","type":"local"}],"final":"proxy-dns","strategy":"ipv4_only"},
 "inbounds":[{"type":"mixed","tag":"socks-in","listen":"127.0.0.1","listen_port":18082}],
 "outbounds":[
   {"type":"hey-balance","tag":"proxy","strategy":"roundRobin","outbounds":["proxy-policy-group-1","proxy-policy-group-2"]},
   {"type":"shadowsocks","tag":"proxy-policy-group-1","server":"1.1.1.1","server_port":8388,"method":"aes-256-gcm","password":"p1"},
   {"type":"shadowsocks","tag":"proxy-policy-group-2","server":"2.2.2.2","server_port":8388,"method":"aes-256-gcm","password":"p2"},
   {"type":"direct","tag":"direct"}
 ],
 "route":{"rules":[{"action":"sniff"},{"protocol":"dns","action":"hijack-dns"},{"ip_is_private":true,"outbound":"direct"}],"final":"proxy","default_domain_resolver":"direct-dns"}
}`

const policyGroupRandomConfig = `{
 "log":{"level":"warn","timestamp":true},
 "dns":{"servers":[{"tag":"proxy-dns","type":"https","server":"1.1.1.1","detour":"proxy"},{"tag":"direct-dns","type":"local"}],"final":"proxy-dns","strategy":"ipv4_only"},
 "inbounds":[{"type":"mixed","tag":"socks-in","listen":"127.0.0.1","listen_port":18082}],
 "outbounds":[
   {"type":"hey-balance","tag":"proxy","strategy":"random","outbounds":["proxy-policy-group-1","proxy-policy-group-2"]},
   {"type":"shadowsocks","tag":"proxy-policy-group-1","server":"1.1.1.1","server_port":8388,"method":"aes-256-gcm","password":"p1"},
   {"type":"shadowsocks","tag":"proxy-policy-group-2","server":"2.2.2.2","server_port":8388,"method":"aes-256-gcm","password":"p2"},
   {"type":"direct","tag":"direct"}
 ],
 "route":{"rules":[{"action":"sniff"},{"protocol":"dns","action":"hijack-dns"},{"ip_is_private":true,"outbound":"direct"}],"final":"proxy","default_domain_resolver":"direct-dns"}
}`

const proxyOnlyConfig = `{
 "log":{"level":"warn","timestamp":true},
 "dns":{"servers":[{"tag":"proxy-dns","type":"https","server":"1.1.1.1","detour":"proxy"},{"tag":"direct-dns","type":"local"}],"final":"proxy-dns","strategy":"ipv4_only"},
 "inbounds":[
   {"type":"socks","tag":"socks-in","listen":"127.0.0.1","listen_port":18080,"users":[{"username":"u","password":"p"}]},
   {"type":"http","tag":"http-in","listen":"127.0.0.1","listen_port":18081}
 ],
 "outbounds":[
   {"type":"socks","tag":"proxy","server":"1.2.3.4","server_port":1080,"username":"u2","password":"p2"},
   {"type":"direct","tag":"direct"}
 ],
 "route":{"rules":[{"action":"sniff"},{"ip_is_private":true,"outbound":"direct"}],"final":"proxy","default_domain_resolver":"direct-dns"}
}`

const wireguardEndpointConfig = `{
 "log":{"level":"warn","timestamp":true},
 "dns":{"servers":[{"tag":"proxy-dns","type":"https","server":"1.1.1.1","detour":"proxy"},{"tag":"direct-dns","type":"local"}],"final":"proxy-dns","strategy":"ipv4_only"},
 "inbounds":[{"type":"mixed","tag":"socks-in","listen":"127.0.0.1","listen_port":18082}],
 "endpoints":[
   {"type":"wireguard","tag":"proxy","address":["172.16.0.2/32"],"private_key":"cO+3tQ9G9w6T5k7J4x2L1m0N8p7Q6r5S4t3U2v1W0xY=","mtu":1280,"peers":[{"address":"1.2.3.4","port":51820,"public_key":"cO+3tQ9G9w6T5k7J4x2L1m0N8p7Q6r5S4t3U2v1W0xY=","allowed_ips":["0.0.0.0/0"]}]}
 ],
 "outbounds":[
   {"type":"direct","tag":"direct"}
 ],
 "route":{"rules":[{"action":"sniff"},{"protocol":"dns","action":"hijack-dns"},{"ip_is_private":true,"outbound":"direct"}],"final":"proxy","default_domain_resolver":"direct-dns"}
}`
