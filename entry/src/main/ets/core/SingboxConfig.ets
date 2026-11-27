import {
  APP_MODE_PROXY_ONLY,
  APP_MODE_VPN,
  AppSettings,
  isProxyOnlyRuntimeMode,
  isVpnRuntimeMode,
  resolveDelayTestUrl,
  RoutingRule,
  XrayConfigType
} from './Profile';
import { shouldExposeLocalHttpProxy } from './LocalProxy';
import {
  DEFAULT_SOCKS_HOST,
  LOCAL_HTTP_PROXY_LAN_HOST,
  LOCAL_HTTP_PROXY_PORT,
  VPN_DATA_SOCKS_HOST,
  VPN_DATA_SOCKS_PORT
} from './XrayConfig';
import { coerceRealitySafeFingerprint } from './RealityFingerprint';

/**
 * sing-box 运行时配置生成器（对齐 sing-box 1.13/1.14+ schema）。
 *
 * 支持全部运行形态：
 * - 单节点 outbound（VLESS / VMess / Trojan / Shadowsocks / SOCKS / HTTP / WireGuard / AnyTLS / TUIC / Hysteria2）
 * - 代理链（configType === 'proxy-chain'，通过 outbound.detour 逐跳串接）
 * - 策略组（configType === 'policy-group'：leastPing/leastLoad -> urltest 或 selector；roundRobin/random -> hey-balance）
 * - 原生完整配置（configType === 'full'，按运行模式最小化注入日志路径、VPN 数据面入站与 IPv6 防护）
 * - VPN 模式（127.0.0.1:18082 mixed 入站对接 tun2socks/hev + 可选本地代理入站）与仅代理模式（本地 SOCKS/HTTP 入站）
 */

type JsonField = Object | string | number | boolean | undefined;
type JsonObject = Record<string, JsonField>;

export interface GeneratedSingboxConfig {
  ok: boolean;
  message: string;
  configJson: string;
  socksHost?: string;
  socksPort?: number;
  httpProxyHost?: string;
  httpProxyPort?: number;
}

// sing-box 分级日志文件名（落在 filesDir，与 Xray 的 xray-core.log 对齐）。
export const SINGBOX_CORE_LOG_FILE: string = 'singbox-core.log';

// ---- sing-box 1.13/1.14+ 输出 schema ----

interface SbUtls {
  enabled: boolean;
  fingerprint: string;
}

interface SbReality {
  enabled: boolean;
  public_key: string;
  short_id: string;
}

interface SbTls {
  enabled: boolean;
  server_name?: string;
  insecure?: boolean;
  alpn?: Array<string>;
  utls?: SbUtls;
  reality?: SbReality;
}

interface SbTransport {
  type: string;
  path?: string;
  headers?: Record<string, string>;
  service_name?: string;
  host?: Array<string>;
}

interface SbHysteria2Obfs {
  type: string;
  password: string;
}

interface SbOutbound {
  type: string;
  tag: string;
  server?: string;
  server_port?: number;
  uuid?: string;
  flow?: string;
  security?: string;
  alter_id?: number;
  username?: string;
  password?: string;
  method?: string;
  network?: string;
  packet_encoding?: string;
  congestion_control?: string;
  udp_relay_mode?: string;
  up_mbps?: number;
  down_mbps?: number;
  obfs?: SbHysteria2Obfs;
  tls?: SbTls;
  transport?: SbTransport;
  detour?: string;
  // 策略组字段（urltest / selector / hey-balance）
  outbounds?: Array<string>;
  default?: string;
  url?: string;
  interval?: string;
  tolerance?: number;
  strategy?: string;
}

interface SbWireguardPeer {
  address: string;
  port: number;
  public_key: string;
  pre_shared_key?: string;
  allowed_ips?: Array<string>;
  reserved?: Array<number>;
}

interface SbEndpoint {
  type: string;
  tag: string;
  address: Array<string>;
  private_key: string;
  mtu?: number;
  peers: Array<SbWireguardPeer>;
  detour?: string;
}

interface SbInboundUser {
  username: string;
  password: string;
}

interface SbInbound {
  type: string;
  tag: string;
  listen?: string;
  listen_port?: number;
  users?: Array<SbInboundUser>;
}

interface SbDnsServer {
  tag: string;
  type: string;
  server?: string;
  server_port?: number;
  path?: string;
  detour?: string;
}

interface SbDnsRule {
  domain?: Array<string>;
  server: string;
}

interface SbDns {
  servers: Array<SbDnsServer>;
  rules?: Array<SbDnsRule>;
  final?: string;
  strategy?: string;
}

interface SbRouteRule {
  action?: string;
  protocol?: string | Array<string>;
  outbound?: string;
  ip_is_private?: boolean;
  ip_cidr?: Array<string>;
  domain?: Array<string>;
  domain_suffix?: Array<string>;
  domain_keyword?: Array<string>;
  domain_regex?: Array<string>;
  port?: Array<number>;
  port_range?: Array<string>;
  network?: Array<string>;
  inbound?: Array<string>;
}

interface SbRoute {
  rules: Array<SbRouteRule>;
  final: string;
  auto_detect_interface?: boolean;
  default_domain_resolver?: string;
}

interface SbLog {
  disabled?: boolean;
  level?: string;
  timestamp?: boolean;
  output?: string;
}

interface SbConfig {
  log: SbLog;
  dns: SbDns;
  inbounds: Array<SbInbound>;
  endpoints?: Array<SbEndpoint>;
  outbounds: Array<SbOutbound>;
  route: SbRoute;
}

interface ConvertedNode {
  outbound?: SbOutbound;
  endpoint?: SbEndpoint;
  serverHost: string;
  error?: string;
}

interface InboundBuildResult {
  inbounds: Array<SbInbound>;
  socksHost?: string;
  socksPort?: number;
  httpProxyHost?: string;
  httpProxyPort?: number;
}

// ---- JSON 读取辅助 ----

function asObject(value: JsonField): JsonObject | undefined {
  if (value === undefined || value === null) {
    return undefined;
  }
  if (typeof value !== 'object' || Array.isArray(value)) {
    return undefined;
  }
  return value as JsonObject;
}

function asString(value: JsonField): string {
  return typeof value === 'string' ? value : '';
}

function asNumber(value: JsonField): number {
  if (typeof value === 'number') {
    return value;
  }
  if (typeof value === 'string') {
    const parsed = Number(value);
    return Number.isNaN(parsed) ? 0 : parsed;
  }
  return 0;
}

function asStringArray(value: JsonField): Array<string> {
  if (!Array.isArray(value)) {
    return [];
  }
  const result = new Array<string>();
  for (let index = 0; index < value.length; index++) {
    const item = value[index] as JsonField;
    if (typeof item === 'string' && item.length > 0) {
      result.push(item);
    }
  }
  return result;
}

function asNumberArray(value: JsonField): Array<number> {
  if (!Array.isArray(value)) {
    return [];
  }
  const result = new Array<number>();
  for (let index = 0; index < value.length; index++) {
    const item = value[index] as JsonField;
    if (typeof item === 'number' && !Number.isNaN(item)) {
      result.push(Math.floor(item));
    }
  }
  return result;
}

function firstObject(value: JsonField): JsonObject | undefined {
  if (!Array.isArray(value) || value.length === 0) {
    return undefined;
  }
  return asObject(value[0] as JsonField);
}

export function isSingboxFullConfigJson(configJson: string): boolean {
  try {
    const parsed = asObject(JSON.parse(configJson) as JsonField);
    if (parsed === undefined) {
      return false;
    }
    return isSingboxFullConfigObject(parsed);
  } catch (error) {
    return false;
  }
}

function isSingboxFullConfigObject(parsed: JsonObject): boolean {
  if (parsed['route'] !== undefined || Array.isArray(parsed['endpoints'])) {
    return true;
  }
  const outbounds = parsed['outbounds'];
  if (Array.isArray(outbounds) && outbounds.length > 0) {
    const first = asObject(outbounds[0] as JsonField);
    if (first !== undefined && asString(first['type']).length > 0 && asString(first['protocol']).length === 0) {
      return true;
    }
  }
  return false;
}

// ---- TLS / 传输转换 ----

function buildTls(stream: JsonObject): SbTls | undefined {
  const security = asString(stream['security']);
  if (security === 'tls' || security === 'xtls') {
    const tlsSettings = asObject(stream['tlsSettings']) ?? asObject(stream['xtlsSettings']) ?? {};
    const tls: SbTls = { enabled: true };
    const sni = asString(tlsSettings['serverName']);
    if (sni.length > 0) {
      tls.server_name = sni;
    }
    if (tlsSettings['allowInsecure'] === true) {
      tls.insecure = true;
    }
    const alpn = asStringArray(tlsSettings['alpn']);
    if (alpn.length > 0) {
      tls.alpn = alpn;
    }
    const fingerprint = asString(tlsSettings['fingerprint']);
    if (fingerprint.length > 0) {
      tls.utls = { enabled: true, fingerprint };
    }
    return tls;
  }
  if (security === 'reality') {
    const realitySettings = asObject(stream['realitySettings']) ?? {};
    const tls: SbTls = { enabled: true };
    const sni = asString(realitySettings['serverName']);
    if (sni.length > 0) {
      tls.server_name = sni;
    }
    tls.utls = { enabled: true, fingerprint: coerceRealitySafeFingerprint(asString(realitySettings['fingerprint'])) };
    tls.reality = {
      enabled: true,
      public_key: asString(realitySettings['publicKey']),
      short_id: asString(realitySettings['shortId'])
    };
    return tls;
  }
  return undefined;
}

function buildServerTls(server: JsonObject): SbTls {
  const tls: SbTls = { enabled: true };
  const sni = asString(server['sni']);
  if (sni.length > 0) {
    tls.server_name = sni;
  }
  if (server['insecure'] === true) {
    tls.insecure = true;
  }
  const alpn = splitCsv(asString(server['alpn']));
  if (alpn.length > 0) {
    tls.alpn = alpn;
  }
  const fingerprint = asString(server['fingerprint']);
  if (fingerprint.length > 0) {
    tls.utls = { enabled: true, fingerprint };
  }
  return tls;
}

function splitCsv(value: string): Array<string> {
  const result = new Array<string>();
  if (value.length === 0) {
    return result;
  }
  const parts = value.split(',');
  for (let index = 0; index < parts.length; index++) {
    const item = parts[index].trim();
    if (item.length > 0) {
      result.push(item);
    }
  }
  return result;
}

function stripEarlyData(path: string): string {
  const queryIndex = path.indexOf('?');
  return queryIndex >= 0 ? path.substring(0, queryIndex) : path;
}

function buildTransport(stream: JsonObject): SbTransport | undefined {
  const network = asString(stream['network']).toLowerCase();
  if (network === 'ws' || network === 'websocket') {
    const ws = asObject(stream['wsSettings']) ?? {};
    const transport: SbTransport = { type: 'ws' };
    const path = asString(ws['path']);
    transport.path = path.length > 0 ? stripEarlyData(path) : '/';
    const headers = asObject(ws['headers']);
    const host = headers !== undefined ? asString(headers['Host']) : asString(ws['host']);
    if (host.length > 0) {
      transport.headers = { 'Host': host };
    }
    return transport;
  }
  if (network === 'grpc') {
    const grpc = asObject(stream['grpcSettings']) ?? {};
    const transport: SbTransport = { type: 'grpc' };
    const serviceName = asString(grpc['serviceName']);
    if (serviceName.length > 0) {
      transport.service_name = serviceName;
    }
    return transport;
  }
  if (network === 'h2' || network === 'http') {
    const http = asObject(stream['httpSettings']) ?? {};
    const transport: SbTransport = { type: 'http' };
    const path = asString(http['path']);
    if (path.length > 0) {
      transport.path = path;
    }
    const hosts = asStringArray(http['host']);
    if (hosts.length > 0) {
      transport.host = hosts;
    }
    return transport;
  }
  if (network === 'httpupgrade') {
    const hu = asObject(stream['httpupgradeSettings']) ?? {};
    const transport: SbTransport = { type: 'httpupgrade' };
    const path = asString(hu['path']);
    if (path.length > 0) {
      transport.path = path;
    }
    const host = asString(hu['host']);
    if (host.length > 0) {
      transport.host = [host];
    }
    return transport;
  }
  return undefined;
}

// ---- 各协议 outbound / endpoint 转换 ----

function parseEndpointHostPort(endpoint: string): Array<string> {
  const trimmed = endpoint.trim();
  if (trimmed.length === 0) {
    return ['', '0'];
  }
  if (trimmed.startsWith('[')) {
    const closeIdx = trimmed.indexOf(']');
    if (closeIdx > 1 && closeIdx + 2 <= trimmed.length && trimmed.charAt(closeIdx + 1) === ':') {
      return [trimmed.substring(1, closeIdx), trimmed.substring(closeIdx + 2)];
    }
  }
  const colonIdx = trimmed.lastIndexOf(':');
  if (colonIdx > 0 && colonIdx < trimmed.length - 1) {
    return [trimmed.substring(0, colonIdx), trimmed.substring(colonIdx + 1)];
  }
  return [trimmed, '0'];
}

function convertNodeOutbound(outbound: JsonObject, tag: string, ipv6Enabled: boolean): ConvertedNode {
  const protocol = asString(outbound['protocol']).toLowerCase();
  const settings = asObject(outbound['settings']) ?? {};
  const stream = asObject(outbound['streamSettings']) ?? {};
  const network = asString(stream['network']).toLowerCase();

  if (network === 'kcp' || network === 'mkcp') {
    return { serverHost: '', error: 'sing-box 不支持 mKCP 传输协议，请切换为 Xray 内核使用该节点。' };
  }

  const tls = buildTls(stream);
  const transport = buildTransport(stream);

  if (protocol === 'vless') {
    const server = firstObject(settings['vnext']);
    const user = server !== undefined ? firstObject(server['users']) : undefined;
    if (server === undefined || user === undefined) {
      return { serverHost: '', error: 'sing-box: VLESS 节点缺少服务器或用户信息。' };
    }
    const address = asString(server['address']);
    const port = asNumber(server['port']);
    const out: SbOutbound = {
      type: 'vless',
      tag,
      server: address,
      server_port: port,
      uuid: asString(user['id']),
      packet_encoding: 'xudp'
    };
    const flow = asString(user['flow']);
    if (flow.length > 0) {
      out.flow = flow;
    }
    if (tls !== undefined) {
      out.tls = tls;
    }
    if (transport !== undefined) {
      out.transport = transport;
    }
    return { outbound: out, serverHost: address };
  }

  if (protocol === 'vmess') {
    const server = firstObject(settings['vnext']);
    const user = server !== undefined ? firstObject(server['users']) : undefined;
    if (server === undefined || user === undefined) {
      return { serverHost: '', error: 'sing-box: VMess 节点缺少服务器或用户信息。' };
    }
    const address = asString(server['address']);
    const port = asNumber(server['port']);
    const security = asString(user['security']);
    const out: SbOutbound = {
      type: 'vmess',
      tag,
      server: address,
      server_port: port,
      uuid: asString(user['id']),
      security: security.length > 0 ? security : 'auto',
      alter_id: asNumber(user['alterId'])
    };
    if (tls !== undefined) {
      out.tls = tls;
    }
    if (transport !== undefined) {
      out.transport = transport;
    }
    return { outbound: out, serverHost: address };
  }

  if (protocol === 'trojan') {
    const server = firstObject(settings['servers']);
    if (server === undefined) {
      return { serverHost: '', error: 'sing-box: Trojan 节点缺少服务器信息。' };
    }
    const address = asString(server['address']);
    const port = asNumber(server['port']);
    const out: SbOutbound = {
      type: 'trojan',
      tag,
      server: address,
      server_port: port,
      password: asString(server['password'])
    };
    if (tls !== undefined) {
      out.tls = tls;
    }
    if (transport !== undefined) {
      out.transport = transport;
    }
    return { outbound: out, serverHost: address };
  }

  if (protocol === 'shadowsocks') {
    const server = firstObject(settings['servers']);
    if (server === undefined) {
      return { serverHost: '', error: 'sing-box: Shadowsocks 节点缺少服务器信息。' };
    }
    const address = asString(server['address']);
    const port = asNumber(server['port']);
    const out: SbOutbound = {
      type: 'shadowsocks',
      tag,
      server: address,
      server_port: port,
      method: asString(server['method']),
      password: asString(server['password'])
    };
    return { outbound: out, serverHost: address };
  }

  if (protocol === 'socks') {
    const server = firstObject(settings['servers']);
    if (server === undefined) {
      return { serverHost: '', error: 'sing-box: SOCKS 节点缺少服务器信息。' };
    }
    const address = asString(server['address']);
    const port = asNumber(server['port']);
    const out: SbOutbound = {
      type: 'socks',
      tag,
      server: address,
      server_port: port
    };
    const user = firstObject(server['users']);
    if (user !== undefined) {
      const username = asString(user['user']);
      const password = asString(user['pass']);
      if (username.length > 0) {
        out.username = username;
      }
      if (password.length > 0) {
        out.password = password;
      }
    }
    return { outbound: out, serverHost: address };
  }

  if (protocol === 'http') {
    const server = firstObject(settings['servers']);
    if (server === undefined) {
      return { serverHost: '', error: 'sing-box: HTTP 节点缺少服务器信息。' };
    }
    const address = asString(server['address']);
    const port = asNumber(server['port']);
    const out: SbOutbound = {
      type: 'http',
      tag,
      server: address,
      server_port: port
    };
    const user = firstObject(server['users']);
    if (user !== undefined) {
      const username = asString(user['user']);
      const password = asString(user['pass']);
      if (username.length > 0) {
        out.username = username;
      }
      if (password.length > 0) {
        out.password = password;
      }
    }
    if (tls !== undefined) {
      out.tls = tls;
    }
    return { outbound: out, serverHost: address };
  }

  if (protocol === 'wireguard') {
    const peer = firstObject(settings['peers']);
    const secretKey = asString(settings['secretKey']);
    if (peer === undefined || secretKey.length === 0) {
      return { serverHost: '', error: 'sing-box: WireGuard 节点缺少密钥或对端配置。' };
    }
    const endpointParts = parseEndpointHostPort(asString(peer['endpoint']));
    const address = endpointParts[0];
    const port = asNumber(endpointParts[1]);
    if (address.length === 0 || port <= 0) {
      return { serverHost: '', error: 'sing-box: WireGuard 节点缺少有效的对端地址或端口。' };
    }
    let localAddresses = asStringArray(settings['address']);
    if (!ipv6Enabled) {
      const ipv4Only = localAddresses.filter((item: string) => item.indexOf(':') < 0);
      localAddresses = ipv4Only.length > 0 ? ipv4Only : ['172.16.0.2/32'];
    }
    if (localAddresses.length === 0) {
      localAddresses = ['172.16.0.2/32'];
    }
    const wgPeer: SbWireguardPeer = {
      address,
      port,
      public_key: asString(peer['publicKey']),
      allowed_ips: ipv6Enabled ? ['0.0.0.0/0', '::/0'] : ['0.0.0.0/0']
    };
    const psk = asString(peer['preSharedKey']);
    if (psk.length > 0) {
      wgPeer.pre_shared_key = psk;
    }
    const reserved = asNumberArray(settings['reserved']);
    if (reserved.length === 3) {
      wgPeer.reserved = reserved;
    }
    const ep: SbEndpoint = {
      type: 'wireguard',
      tag,
      address: localAddresses,
      private_key: secretKey,
      peers: [wgPeer]
    };
    const mtu = asNumber(settings['mtu']);
    if (mtu > 0) {
      ep.mtu = mtu;
    }
    return { endpoint: ep, serverHost: address };
  }

  if (protocol === 'anytls') {
    const server = firstObject(settings['servers']);
    if (server === undefined) {
      return { serverHost: '', error: 'sing-box: AnyTLS 节点缺少服务器信息。' };
    }
    const address = asString(server['address']);
    const port = asNumber(server['port']);
    const out: SbOutbound = {
      type: 'anytls',
      tag,
      server: address,
      server_port: port,
      password: asString(server['password']),
      tls: buildServerTls(server)
    };
    return { outbound: out, serverHost: address };
  }

  if (protocol === 'tuic') {
    const server = firstObject(settings['servers']);
    if (server === undefined) {
      return { serverHost: '', error: 'sing-box: TUIC 节点缺少服务器信息。' };
    }
    const address = asString(server['address']);
    const port = asNumber(server['port']);
    const out: SbOutbound = {
      type: 'tuic',
      tag,
      server: address,
      server_port: port,
      uuid: asString(server['uuid']),
      password: asString(server['password']),
      tls: buildServerTls(server)
    };
    const congestionControl = asString(server['congestionControl']);
    if (congestionControl.length > 0) {
      out.congestion_control = congestionControl;
    }
    const udpRelayMode = asString(server['udpRelayMode']);
    if (udpRelayMode.length > 0) {
      out.udp_relay_mode = udpRelayMode;
    }
    return { outbound: out, serverHost: address };
  }

  if (protocol === 'hysteria2' || protocol === 'hysteria') {
    const server = firstObject(settings['servers']);
    if (server === undefined) {
      return { serverHost: '', error: 'sing-box: Hysteria2 节点缺少服务器信息。' };
    }
    const address = asString(server['address']);
    const port = asNumber(server['port']);
    const tlsCfg = buildServerTls(server);
    if (tlsCfg.alpn === undefined || tlsCfg.alpn.length === 0) {
      tlsCfg.alpn = ['h3'];
    }
    const out: SbOutbound = {
      type: 'hysteria2',
      tag,
      server: address,
      server_port: port,
      password: asString(server['password']),
      tls: tlsCfg
    };
    const obfsPassword = asString(server['obfsPassword']);
    if (obfsPassword.length > 0) {
      out.obfs = { type: 'salamander', password: obfsPassword };
    }
    const upMbps = parseLeadingMbps(asString(server['bandwidthUp']));
    if (upMbps > 0) {
      out.up_mbps = upMbps;
    }
    const downMbps = parseLeadingMbps(asString(server['bandwidthDown']));
    if (downMbps > 0) {
      out.down_mbps = downMbps;
    }
    return { outbound: out, serverHost: address };
  }

  return {
    serverHost: '',
    error: `sing-box 暂不支持该节点（协议: ${protocol.length > 0 ? protocol : '未知'}）。`
  };
}

function parseLeadingMbps(value: string): number {
  const match = value.trim().match(/^\d+/);
  if (match === null) {
    return 0;
  }
  const parsed = parseInt(match[0], 10);
  return Number.isFinite(parsed) && parsed > 0 ? parsed : 0;
}

// ---- 入站、DNS 与路由组装 ----

function resolveLocalProxyListenHost(settings: AppSettings): string {
  return settings.proxySharingEnabled ? LOCAL_HTTP_PROXY_LAN_HOST : DEFAULT_SOCKS_HOST;
}

function buildInbounds(settings?: AppSettings): InboundBuildResult {
  const vpnMode = settings === undefined || isVpnRuntimeMode(settings.mode);
  const proxyOnlyMode = settings !== undefined && isProxyOnlyRuntimeMode(settings.mode);
  const localSocksEnabled = settings !== undefined && (settings.localSocksEnabled || proxyOnlyMode);
  const appendHttpProxy = shouldExposeLocalHttpProxy(settings);

  const inbounds = new Array<SbInbound>();
  if (vpnMode) {
    inbounds.push({
      type: 'mixed',
      tag: 'tun-in',
      listen: VPN_DATA_SOCKS_HOST,
      listen_port: VPN_DATA_SOCKS_PORT
    });
  }

  let socksHost: string | undefined;
  let socksPort: number | undefined;
  if (localSocksEnabled && settings !== undefined) {
    socksHost = resolveLocalProxyListenHost(settings);
    socksPort = settings.localSocksPort;
    const socksIn: SbInbound = {
      type: 'socks',
      tag: 'socks-in',
      listen: socksHost,
      listen_port: socksPort
    };
    const username = settings.localSocksUsername.trim();
    const password = settings.localSocksPassword.trim();
    if (username.length > 0 && password.length > 0) {
      socksIn.users = [{ username, password }];
    }
    inbounds.push(socksIn);
  }

  let httpProxyHost: string | undefined;
  let httpProxyPort: number | undefined;
  if (appendHttpProxy && settings !== undefined) {
    httpProxyHost = resolveLocalProxyListenHost(settings);
    httpProxyPort = LOCAL_HTTP_PROXY_PORT;
    inbounds.push({
      type: 'http',
      tag: 'http-in',
      listen: httpProxyHost,
      listen_port: httpProxyPort
    });
  }

  return { inbounds, socksHost, socksPort, httpProxyHost, httpProxyPort };
}

function buildDnsServerEntry(tag: string, rawAddress: string, detour?: string): SbDnsServer {
  const trimmed = rawAddress.trim();
  if (trimmed.length === 0 || trimmed.toLowerCase() === 'local' || trimmed.toLowerCase() === 'localhost') {
    const entry: SbDnsServer = { tag, type: 'local' };
    return entry;
  }

  let scheme = '';
  let remainder = trimmed;
  const schemeMatch = trimmed.match(/^([a-z0-9+.-]+):\/\/(.*)$/i);
  if (schemeMatch !== null) {
    scheme = schemeMatch[1].toLowerCase();
    remainder = schemeMatch[2];
  }

  let type = 'udp';
  let path: string | undefined;
  if (scheme === 'https' || scheme === 'https+local') {
    type = 'https';
  } else if (scheme === 'h3') {
    type = 'h3';
  } else if (scheme === 'tls' || scheme === 'dot') {
    type = 'tls';
  } else if (scheme === 'quic' || scheme === 'doq') {
    type = 'quic';
  } else if (scheme === 'tcp' || scheme === 'tcp+local') {
    type = 'tcp';
  } else if (scheme === 'udp' || scheme === '') {
    type = detour !== undefined ? 'https' : 'udp';
  }

  const slashIdx = remainder.indexOf('/');
  let authority = remainder;
  if (slashIdx >= 0) {
    authority = remainder.substring(0, slashIdx);
    path = remainder.substring(slashIdx);
  }

  let server = authority;
  let serverPort: number | undefined;
  if (authority.startsWith('[')) {
    const closeIdx = authority.indexOf(']');
    if (closeIdx > 1) {
      server = authority.substring(1, closeIdx);
      if (closeIdx + 1 < authority.length && authority.charAt(closeIdx + 1) === ':') {
        const parsedPort = Number(authority.substring(closeIdx + 2));
        if (!Number.isNaN(parsedPort) && parsedPort > 0 && parsedPort <= 65535) {
          serverPort = Math.floor(parsedPort);
        }
      }
    }
  } else {
    const colonIdx = authority.lastIndexOf(':');
    if (colonIdx > 0 && authority.indexOf(':') === colonIdx) {
      const parsedPort = Number(authority.substring(colonIdx + 1));
      if (!Number.isNaN(parsedPort) && parsedPort > 0 && parsedPort <= 65535) {
        server = authority.substring(0, colonIdx);
        serverPort = Math.floor(parsedPort);
      }
    }
  }

  const entry: SbDnsServer = { tag, type, server };
  if (serverPort !== undefined) {
    entry.server_port = serverPort;
  }
  if ((type === 'https' || type === 'h3') && path !== undefined && path.length > 0 && path !== '/dns-query') {
    entry.path = path;
  }
  if (detour !== undefined && detour.length > 0) {
    entry.detour = detour;
  }
  return entry;
}

function buildDnsConfig(settings: AppSettings | undefined, directDomains: Array<string>): SbDns {
  const remoteRaw = (settings?.remoteDns ?? '').trim();
  // 经代理的远程 DNS：用户未填时用 1.1.1.1 DoH（纯 UDP DNS 经部分代理易超时），
  // 用户已填则按其指定协议/地址解析。
  const proxyDnsServer = buildDnsServerEntry('proxy-dns', remoteRaw.length > 0 ? remoteRaw : 'https://1.1.1.1/dns-query', 'proxy');
  // 直连 DNS：未填时用系统 local，不预置任何具体服务商。
  const directRaw = (settings?.domesticDns ?? '').trim();
  const directDnsServer = buildDnsServerEntry('direct-dns', directRaw.length > 0 ? directRaw : 'local');
  const ipv6Enabled = settings?.ipv6Enabled === true;

  const dns: SbDns = {
    servers: [proxyDnsServer, directDnsServer],
    final: 'proxy-dns',
    strategy: ipv6Enabled ? 'prefer_ipv4' : 'ipv4_only'
  };

  if (directDomains.length > 0) {
    dns.rules = [{ domain: directDomains, server: 'direct-dns' }];
  }
  return dns;
}

function mapUserRoutingRule(rule: RoutingRule): SbRouteRule | null {
  if (!rule.enabled) {
    return null;
  }
  const sbRule: SbRouteRule = {};
  let hasMatcher = false;

  const domainExact = new Array<string>();
  const domainSuffix = new Array<string>();
  const domainKeyword = new Array<string>();
  const domainRegex = new Array<string>();
  for (let i = 0; i < rule.domain.length; i++) {
    const raw = rule.domain[i].trim();
    if (raw.length === 0 || raw.startsWith('geosite:')) {
      continue;
    }
    if (raw.startsWith('full:')) {
      domainExact.push(raw.substring('full:'.length));
    } else if (raw.startsWith('domain:')) {
      domainSuffix.push(raw.substring('domain:'.length));
    } else if (raw.startsWith('regexp:')) {
      domainRegex.push(raw.substring('regexp:'.length));
    } else if (raw.startsWith('keyword:')) {
      domainKeyword.push(raw.substring('keyword:'.length));
    } else {
      domainKeyword.push(raw);
    }
  }
  if (domainExact.length > 0) {
    sbRule.domain = domainExact;
    hasMatcher = true;
  }
  if (domainSuffix.length > 0) {
    sbRule.domain_suffix = domainSuffix;
    hasMatcher = true;
  }
  if (domainKeyword.length > 0) {
    sbRule.domain_keyword = domainKeyword;
    hasMatcher = true;
  }
  if (domainRegex.length > 0) {
    sbRule.domain_regex = domainRegex;
    hasMatcher = true;
  }

  const ipCidrs = new Array<string>();
  for (let i = 0; i < rule.ip.length; i++) {
    const raw = rule.ip[i].trim();
    if (raw.length === 0) {
      continue;
    }
    if (raw === 'geoip:private') {
      sbRule.ip_is_private = true;
      hasMatcher = true;
      continue;
    }
    if (raw.startsWith('geoip:')) {
      continue;
    }
    ipCidrs.push(raw);
  }
  if (ipCidrs.length > 0) {
    sbRule.ip_cidr = ipCidrs;
    hasMatcher = true;
  }

  if (rule.port.trim().length > 0) {
    const ports = new Array<number>();
    const ranges = new Array<string>();
    const parts = rule.port.split(',');
    for (let i = 0; i < parts.length; i++) {
      const part = parts[i].trim();
      if (part.length === 0) {
        continue;
      }
      if (part.indexOf('-') > 0) {
        ranges.push(part.replace('-', ':'));
      } else {
        const parsed = Number(part);
        if (!Number.isNaN(parsed) && parsed >= 1 && parsed <= 65535) {
          ports.push(Math.floor(parsed));
        }
      }
    }
    if (ports.length > 0) {
      sbRule.port = ports;
      hasMatcher = true;
    }
    if (ranges.length > 0) {
      sbRule.port_range = ranges;
      hasMatcher = true;
    }
  }

  const net = rule.network.trim().toLowerCase();
  if (net === 'tcp' || net === 'udp') {
    sbRule.network = [net];
    hasMatcher = true;
  } else if (net === 'tcp,udp' || net === 'udp,tcp') {
    sbRule.network = ['tcp', 'udp'];
    hasMatcher = true;
  }

  const protocols = new Array<string>();
  for (let i = 0; i < rule.protocol.length; i++) {
    const proto = rule.protocol[i].trim().toLowerCase();
    if (proto === 'http' || proto === 'tls' || proto === 'quic' || proto === 'bittorrent' || proto === 'dns') {
      protocols.push(proto);
    }
  }
  if (protocols.length > 0) {
    sbRule.protocol = protocols;
    hasMatcher = true;
  }

  if (!hasMatcher) {
    return null;
  }

  const tag = rule.outboundTag.trim().toLowerCase();
  if (tag === 'block') {
    sbRule.action = 'reject';
  } else if (tag === 'direct') {
    sbRule.outbound = 'direct';
  } else {
    sbRule.outbound = 'proxy';
  }
  return sbRule;
}

function buildRouteConfig(settings: AppSettings | undefined, vpnMode: boolean): SbRoute {
  const ipv6Enabled = settings?.ipv6Enabled === true;
  const rules = new Array<SbRouteRule>();
  rules.push({ action: 'sniff' });
  if (vpnMode) {
    rules.push({ protocol: 'dns', action: 'hijack-dns' });
  }
  if (!ipv6Enabled) {
    rules.push({ ip_cidr: ['::/0'], action: 'reject' });
  }

  const trafficMode = settings?.trafficMode ?? 'rules';
  if (trafficMode === 'direct') {
    return {
      rules,
      final: 'direct',
      default_domain_resolver: 'direct-dns'
    };
  }

  if (trafficMode === 'rules') {
    const userRules = settings?.routingRules ?? [];
    for (let index = 0; index < userRules.length; index++) {
      const mapped = mapUserRoutingRule(userRules[index]);
      if (mapped !== null) {
        rules.push(mapped);
      }
    }
    rules.push({ ip_is_private: true, outbound: 'direct' });
  }

  return {
    rules,
    final: 'proxy',
    default_domain_resolver: 'direct-dns'
  };
}

function buildLogConfig(settings?: AppSettings, filesDir?: string): SbLog {
  const rawLevel = (settings?.logLevel ?? '').trim().toLowerCase();
  if (rawLevel === 'none') {
    return { disabled: true };
  }
  const level = rawLevel.length > 0 ? (rawLevel === 'warning' ? 'warn' : rawLevel) : 'warn';
  const log: SbLog = { level, timestamp: true };
  if (filesDir !== undefined && filesDir.length > 0) {
    log.output = `${filesDir}/${SINGBOX_CORE_LOG_FILE}`;
  }
  return log;
}

function collectDirectDomains(hosts: Array<string>): Array<string> {
  const result = new Array<string>();
  for (let i = 0; i < hosts.length; i++) {
    const host = hosts[i].trim();
    if (host.length > 0 && !isIpLiteralHost(host) && result.indexOf(host) < 0) {
      result.push(host);
    }
  }
  return result;
}

function assembleGeneratedConfig(
  outbounds: Array<SbOutbound>,
  endpoints: Array<SbEndpoint>,
  serverHosts: Array<string>,
  settings?: AppSettings,
  filesDir?: string
): GeneratedSingboxConfig {
  const vpnMode = settings === undefined || isVpnRuntimeMode(settings.mode);
  const inboundResult = buildInbounds(settings);
  const directDomains = collectDirectDomains(serverHosts);
  const dns = buildDnsConfig(settings, directDomains);
  const route = buildRouteConfig(settings, vpnMode);
  const log = buildLogConfig(settings, filesDir);

  const allOutbounds = outbounds.slice();
  allOutbounds.push({ type: 'direct', tag: 'direct' });

  const config: SbConfig = {
    log,
    dns,
    inbounds: inboundResult.inbounds,
    outbounds: allOutbounds,
    route
  };
  if (endpoints.length > 0) {
    config.endpoints = endpoints;
  }

  return {
    ok: true,
    message: 'ok',
    configJson: JSON.stringify(config),
    socksHost: inboundResult.socksHost,
    socksPort: inboundResult.socksPort,
    httpProxyHost: inboundResult.httpProxyHost,
    httpProxyPort: inboundResult.httpProxyPort
  };
}

// ---- 四种配置入口：outbound / proxy-chain / policy-group / full ----

export function buildSingboxConfig(
  configJson: string,
  settings?: AppSettings,
  filesDir?: string,
  configType?: XrayConfigType
): GeneratedSingboxConfig {
  let parsed: JsonObject | undefined;
  try {
    parsed = asObject(JSON.parse(configJson) as JsonField);
  } catch (error) {
    return { ok: false, message: 'sing-box: 配置 JSON 解析失败。', configJson: '' };
  }
  if (parsed === undefined) {
    return { ok: false, message: 'sing-box: 配置不是有效 JSON 对象。', configJson: '' };
  }

  if (configType === 'full') {
    return buildSingboxFullConfig(parsed, settings, filesDir);
  }
  if (configType === 'proxy-chain') {
    return buildSingboxProxyChainConfig(parsed, settings, filesDir);
  }
  if (configType === 'policy-group') {
    return buildSingboxPolicyGroupConfig(parsed, settings, filesDir);
  }
  return buildSingboxSingleOutboundConfig(parsed, settings, filesDir);
}

function buildSingboxSingleOutboundConfig(
  parsed: JsonObject,
  settings?: AppSettings,
  filesDir?: string
): GeneratedSingboxConfig {
  const ipv6Enabled = settings?.ipv6Enabled === true;
  const converted = convertNodeOutbound(parsed, 'proxy', ipv6Enabled);
  if (converted.error !== undefined) {
    return { ok: false, message: converted.error, configJson: '' };
  }
  const outbounds = new Array<SbOutbound>();
  const endpoints = new Array<SbEndpoint>();
  if (converted.outbound !== undefined) {
    if ((converted.outbound.server ?? '').length === 0 || (converted.outbound.server_port ?? 0) <= 0) {
      return { ok: false, message: 'sing-box: 节点缺少有效的地址或端口。', configJson: '' };
    }
    outbounds.push(converted.outbound);
  } else if (converted.endpoint !== undefined) {
    endpoints.push(converted.endpoint);
  } else {
    return { ok: false, message: 'sing-box: 节点转换结果为空。', configJson: '' };
  }

  return assembleGeneratedConfig(outbounds, endpoints, [converted.serverHost], settings, filesDir);
}

function buildSingboxProxyChainConfig(
  parsed: JsonObject,
  settings?: AppSettings,
  filesDir?: string
): GeneratedSingboxConfig {
  const rawOutbounds = parsed['outbounds'];
  if (!Array.isArray(rawOutbounds) || rawOutbounds.length < 2) {
    return { ok: false, message: 'sing-box: 代理链至少需要两个节点。', configJson: '' };
  }
  const ipv6Enabled = settings?.ipv6Enabled === true;
  const outbounds = new Array<SbOutbound>();
  const endpoints = new Array<SbEndpoint>();
  const hopTags = new Array<string>();
  const hopIsEndpoint = new Array<boolean>();
  const serverHosts = new Array<string>();

  for (let index = 0; index < rawOutbounds.length; index++) {
    const item = asObject(rawOutbounds[index] as JsonField);
    if (item === undefined) {
      return { ok: false, message: `sing-box: 代理链第 ${index + 1} 跳配置无效。`, configJson: '' };
    }
    const tag = index === 0 ? 'proxy' : `proxy-chain-${index}`;
    const converted = convertNodeOutbound(item, tag, ipv6Enabled);
    if (converted.error !== undefined) {
      return { ok: false, message: `sing-box: 代理链第 ${index + 1} 跳转换失败：${converted.error}`, configJson: '' };
    }
    hopTags.push(tag);
    serverHosts.push(converted.serverHost);
    if (converted.outbound !== undefined) {
      if ((converted.outbound.server ?? '').length === 0 || (converted.outbound.server_port ?? 0) <= 0) {
        return { ok: false, message: `sing-box: 代理链第 ${index + 1} 跳缺少有效的地址或端口。`, configJson: '' };
      }
      outbounds.push(converted.outbound);
      hopIsEndpoint.push(false);
    } else if (converted.endpoint !== undefined) {
      endpoints.push(converted.endpoint);
      hopIsEndpoint.push(true);
    }
  }

  // 与 Xray dialerProxy 对齐：第 i 跳通过第 i+1 跳拨号（detour = hopTags[i+1]）。
  let outIdx = 0;
  let epIdx = 0;
  for (let index = 0; index < hopTags.length; index++) {
    const nextTag = index + 1 < hopTags.length ? hopTags[index + 1] : undefined;
    if (hopIsEndpoint[index]) {
      if (nextTag !== undefined) {
        endpoints[epIdx].detour = nextTag;
      }
      epIdx++;
    } else {
      if (nextTag !== undefined) {
        outbounds[outIdx].detour = nextTag;
      }
      outIdx++;
    }
  }

  return assembleGeneratedConfig(outbounds, endpoints, serverHosts, settings, filesDir);
}

function buildSingboxPolicyGroupConfig(
  parsed: JsonObject,
  settings?: AppSettings,
  filesDir?: string
): GeneratedSingboxConfig {
  const rawOutbounds = parsed['outbounds'];
  if (!Array.isArray(rawOutbounds) || rawOutbounds.length === 0) {
    return { ok: false, message: 'sing-box: 策略组缺少成员节点。', configJson: '' };
  }
  const ipv6Enabled = settings?.ipv6Enabled === true;
  const memberOutbounds = new Array<SbOutbound>();
  const endpoints = new Array<SbEndpoint>();
  const memberTags = new Array<string>();
  const serverHosts = new Array<string>();

  for (let index = 0; index < rawOutbounds.length; index++) {
    const item = asObject(rawOutbounds[index] as JsonField);
    if (item === undefined) {
      return { ok: false, message: `sing-box: 策略组第 ${index + 1} 个成员无效。`, configJson: '' };
    }
    const tag = `proxy-policy-group-${index + 1}`;
    const converted = convertNodeOutbound(item, tag, ipv6Enabled);
    if (converted.error !== undefined) {
      return { ok: false, message: `sing-box: 策略组第 ${index + 1} 个成员转换失败：${converted.error}`, configJson: '' };
    }
    memberTags.push(tag);
    serverHosts.push(converted.serverHost);
    if (converted.outbound !== undefined) {
      if ((converted.outbound.server ?? '').length === 0 || (converted.outbound.server_port ?? 0) <= 0) {
        return { ok: false, message: `sing-box: 策略组第 ${index + 1} 个成员缺少有效的地址或端口。`, configJson: '' };
      }
      memberOutbounds.push(converted.outbound);
    } else if (converted.endpoint !== undefined) {
      endpoints.push(converted.endpoint);
    }
  }

  const rawStrategy = asString(parsed['strategy']).trim() || asString(parsed['policyGroupType']).trim();
  const groupOutbound = buildPolicyGroupSelectorOutbound(rawStrategy, memberTags, settings);
  const allOutbounds = [groupOutbound].concat(memberOutbounds);

  return assembleGeneratedConfig(allOutbounds, endpoints, serverHosts, settings, filesDir);
}

function buildPolicyGroupSelectorOutbound(
  rawStrategy: string,
  memberTags: Array<string>,
  settings?: AppSettings
): SbOutbound {
  const normalized = rawStrategy.trim();
  if (normalized === 'roundRobin' || normalized === '3') {
    return {
      type: 'hey-balance',
      tag: 'proxy',
      strategy: 'roundRobin',
      outbounds: memberTags
    };
  }
  if (normalized === 'random' || normalized === '2') {
    return {
      type: 'hey-balance',
      tag: 'proxy',
      strategy: 'random',
      outbounds: memberTags
    };
  }
  // leastPing / leastLoad：若用户配置了测速地址，走原生 urltest；
  // 若留空，遵守不内置默认第三方探测端点原则，回退为 selector。
  const testUrl = resolveDelayTestUrl(settings?.delayTestUrl);
  if (testUrl.length > 0) {
    return {
      type: 'urltest',
      tag: 'proxy',
      outbounds: memberTags,
      url: testUrl,
      interval: normalized === 'leastLoad' || normalized === '1' ? '5m' : '3m',
      tolerance: 50
    };
  }
  return {
    type: 'selector',
    tag: 'proxy',
    outbounds: memberTags,
    default: memberTags[0]
  };
}

function buildSingboxFullConfig(
  parsed: JsonObject,
  settings?: AppSettings,
  filesDir?: string
): GeneratedSingboxConfig {
  if (!isSingboxFullConfigObject(parsed)) {
    return {
      ok: false,
      message: '当前完整配置为 Xray JSON 格式；使用 sing-box 内核请导入原生 sing-box 完整配置，或切换回 Xray 内核。',
      configJson: ''
    };
  }

  const root = JSON.parse(JSON.stringify(parsed)) as JsonObject;
  const vpnMode = settings === undefined || isVpnRuntimeMode(settings.mode);
  const ipv6Enabled = settings?.ipv6Enabled === true;

  // 1. 注入日志文件输出（尊重用户显式 disabled 或自定义 output）
  if (filesDir !== undefined && filesDir.length > 0) {
    const existingLog = asObject(root['log']) ?? {};
    if (existingLog['disabled'] !== true && asString(existingLog['output']).length === 0) {
      existingLog['output'] = `${filesDir}/${SINGBOX_CORE_LOG_FILE}`;
      if (asString(existingLog['level']).length === 0) {
        const cfgLevel = (settings?.logLevel ?? '').trim().toLowerCase();
        existingLog['level'] = cfgLevel.length > 0 && cfgLevel !== 'none'
          ? (cfgLevel === 'warning' ? 'warn' : cfgLevel)
          : 'warn';
      }
      if (existingLog['timestamp'] === undefined) {
        existingLog['timestamp'] = true;
      }
      root['log'] = existingLog as Object;
    }
  }

  // 2. 适配入站：剥离不兼容的 tun 入站；VPN 模式确保存在 127.0.0.1:18082 mixed 入站
  const rawInbounds = Array.isArray(root['inbounds']) ? (root['inbounds'] as Array<JsonField>) : [];
  const filteredInbounds = new Array<JsonObject>();
  let hasVpnDataPort = false;
  let socksHost: string | undefined;
  let socksPort: number | undefined;
  let httpProxyHost: string | undefined;
  let httpProxyPort: number | undefined;

  for (let i = 0; i < rawInbounds.length; i++) {
    const ib = asObject(rawInbounds[i]);
    if (ib === undefined) {
      continue;
    }
    const ibType = asString(ib['type']).toLowerCase();
    if (ibType === 'tun') {
      continue;
    }
    const listenPort = asNumber(ib['listen_port']);
    const listenHost = asString(ib['listen']) || DEFAULT_SOCKS_HOST;
    if (listenPort === VPN_DATA_SOCKS_PORT) {
      hasVpnDataPort = true;
    }
    if ((ibType === 'socks' || ibType === 'mixed') && listenPort > 0 && listenPort !== VPN_DATA_SOCKS_PORT && socksPort === undefined) {
      socksHost = listenHost;
      socksPort = listenPort;
    }
    if ((ibType === 'http' || ibType === 'mixed') && listenPort > 0 && listenPort !== VPN_DATA_SOCKS_PORT && httpProxyPort === undefined) {
      httpProxyHost = listenHost;
      httpProxyPort = listenPort;
    }
    filteredInbounds.push(ib);
  }

  if (vpnMode && !hasVpnDataPort) {
    const vpnIn: SbInbound = {
      type: 'mixed',
      tag: 'hey-vpn-in',
      listen: VPN_DATA_SOCKS_HOST,
      listen_port: VPN_DATA_SOCKS_PORT
    };
    filteredInbounds.unshift(vpnIn as Object as JsonObject);
  } else if (!vpnMode && filteredInbounds.length === 0 && settings !== undefined) {
    const fallbackInbounds = buildInbounds(settings);
    for (let i = 0; i < fallbackInbounds.inbounds.length; i++) {
      filteredInbounds.push(fallbackInbounds.inbounds[i] as Object as JsonObject);
    }
    socksHost = fallbackInbounds.socksHost;
    socksPort = fallbackInbounds.socksPort;
    httpProxyHost = fallbackInbounds.httpProxyHost;
    httpProxyPort = fallbackInbounds.httpProxyPort;
  }
  root['inbounds'] = filteredInbounds as Object;

  // 3. 关闭 IPv6 时补齐防泄漏抑制（与 Xray suppressIpv6InFullConfig 对齐）
  if (!ipv6Enabled) {
    const dnsObj = asObject(root['dns']);
    if (dnsObj !== undefined) {
      dnsObj['strategy'] = 'ipv4_only';
      root['dns'] = dnsObj as Object;
    }
    const routeObj = asObject(root['route']) ?? {};
    const routeRules = Array.isArray(routeObj['rules']) ? (routeObj['rules'] as Array<JsonField>) : [];
    const blockV6: SbRouteRule = { ip_cidr: ['::/0'], action: 'reject' };
    routeRules.unshift(blockV6 as Object);
    routeObj['rules'] = routeRules as Object;
    root['route'] = routeObj as Object;
  }

  return {
    ok: true,
    message: 'ok',
    configJson: JSON.stringify(root),
    socksHost,
    socksPort,
    httpProxyHost,
    httpProxyPort
  };
}

function isIpLiteralHost(host: string): boolean {
  const trimmed = host.trim();
  if (trimmed.indexOf(':') >= 0) {
    return true;
  }
  return /^[0-9.]+$/.test(trimmed);
}

// 构造隔离测速用的极简 sing-box 配置：复用正常配置转换逻辑（完整支持 Hysteria2 / TUIC / AnyTLS /
// 代理链 / 策略组 / 原生 full 配置），清空 inbounds 且禁用日志落盘，避免占端口与并发冲突。
export function buildSingboxDelayTestConfig(
  configJson: string,
  configType?: XrayConfigType
): GeneratedSingboxConfig {
  const generated = buildSingboxConfig(configJson, undefined, undefined, configType);
  if (!generated.ok) {
    return generated;
  }
  try {
    const parsed = asObject(JSON.parse(generated.configJson) as JsonField);
    if (parsed === undefined) {
      return { ok: false, message: 'sing-box: 测速配置不是有效 JSON 对象。', configJson: '' };
    }
    const disabledLog: SbLog = { disabled: true };
    parsed['log'] = disabledLog as Object;
    parsed['inbounds'] = new Array<SbInbound>() as Object;
    return {
      ok: true,
      message: 'ok',
      configJson: JSON.stringify(parsed)
    };
  } catch (_error) {
    return { ok: false, message: 'sing-box: 测速配置序列化失败。', configJson: '' };
  }
}

// 兼容导出：供外部判断运行模式标签
export function singboxSupportsRuntimeMode(mode: string | undefined): boolean {
  return mode === undefined || mode === APP_MODE_VPN || mode === APP_MODE_PROXY_ONLY;
}
