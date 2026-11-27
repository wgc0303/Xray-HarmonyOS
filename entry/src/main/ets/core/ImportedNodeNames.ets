const GENERIC_NODE_TAGS: Array<string> = ['proxy', 'outbound', 'out', 'default'];

export function isGenericNodeTag(value: string): boolean {
  const lower = value.trim().toLowerCase();
  return lower.length === 0 || GENERIC_NODE_TAGS.indexOf(lower) >= 0;
}

function displayProtocolName(protocol: string): string {
  switch (protocol.trim().toLowerCase()) {
    case 'vless':
      return 'VLESS';
    case 'vmess':
      return 'VMess';
    case 'trojan':
      return 'Trojan';
    case 'shadowsocks':
      return 'SS';
    case 'hysteria2':
      return 'Hysteria2';
    case 'tuic':
      return 'TUIC';
    case 'anytls':
      return 'AnyTLS';
    case 'wireguard':
      return 'WireGuard';
    case 'socks':
      return 'SOCKS';
    case 'http':
      return 'HTTP';
    default:
      return protocol.trim().toUpperCase();
  }
}

function displayTransportName(network: string, protocol: string): string {
  switch (network.trim().toLowerCase()) {
    case 'raw':
      return 'RAW';
    case 'tcp':
      return 'TCP';
    case 'kcp':
    case 'mkcp':
      return 'mKCP';
    case 'ws':
    case 'websocket':
      return 'WS';
    case 'grpc':
      return 'gRPC';
    case 'xhttp':
      return 'XHTTP';
    case 'splithttp':
      return 'SplitHTTP';
    case 'httpupgrade':
      return 'HTTPUpgrade';
    case 'h2':
    case 'http':
      return 'H2';
    case 'quic':
      return 'QUIC';
    default:
      break;
  }
  const lowerProto = protocol.trim().toLowerCase();
  if (lowerProto === 'hysteria2' || lowerProto === 'tuic') {
    return 'QUIC';
  }
  if (lowerProto === 'wireguard') {
    return 'UDP';
  }
  return 'TCP';
}

function readStringField(obj: Record<string, Object> | undefined, key: string): string {
  if (obj === undefined) {
    return '';
  }
  const value = obj[key];
  if (typeof value === 'string') {
    return value.trim();
  }
  if (typeof value === 'number' && Number.isFinite(value)) {
    return Math.floor(value).toString();
  }
  return '';
}

function readObjectField(obj: Record<string, Object> | undefined, key: string): Record<string, Object> | undefined {
  if (obj === undefined) {
    return undefined;
  }
  const value = obj[key];
  if (typeof value === 'object' && value !== null && !Array.isArray(value)) {
    return value as Record<string, Object>;
  }
  return undefined;
}

function readFirstArrayObject(obj: Record<string, Object> | undefined, key: string): Record<string, Object> | undefined {
  if (obj === undefined) {
    return undefined;
  }
  const value = obj[key];
  if (!Array.isArray(value) || value.length === 0) {
    return undefined;
  }
  const first = value[0] as Object;
  if (typeof first === 'object' && first !== null && !Array.isArray(first)) {
    return first as Record<string, Object>;
  }
  return undefined;
}

function parseWireguardEndpointPort(endpoint: string): string {
  const trimmed = endpoint.trim();
  if (trimmed.length === 0) {
    return '';
  }
  if (trimmed.startsWith('[')) {
    const endBracket = trimmed.indexOf(']');
    if (endBracket > 1 && trimmed.charAt(endBracket + 1) === ':') {
      return trimmed.substring(endBracket + 2).trim();
    }
    return '';
  }
  const colonIdx = trimmed.lastIndexOf(':');
  if (colonIdx > 0 && colonIdx < trimmed.length - 1) {
    return trimmed.substring(colonIdx + 1).trim();
  }
  return '';
}

function formatProtoTransportPort(protocol: string, network: string, port: string): string {
  const proto = displayProtocolName(protocol);
  const transport = displayTransportName(network, protocol);
  const portText = port.trim();
  if (proto.length === 0 || portText.length === 0) {
    return '';
  }
  return `${proto}-${transport}-${portText}`;
}

function extractOutboundEndpointLabel(obj: Record<string, Object>): string {
  const protocol = readStringField(obj, 'protocol') || readStringField(obj, 'type');
  if (protocol.length === 0) {
    return '';
  }
  const lower = protocol.toLowerCase();
  if (lower === 'direct' || lower === 'freedom' || lower === 'block' || lower === 'blackhole' || lower === 'dns') {
    return '';
  }
  // sing-box 原生 outbound 格式：server_port + transport.type
  const sbPort = readStringField(obj, 'server_port');
  if (sbPort.length > 0) {
    const sbTransport = readObjectField(obj, 'transport');
    const sbNet = readStringField(sbTransport, 'type');
    return formatProtoTransportPort(protocol, sbNet, sbPort);
  }
  const settings = readObjectField(obj, 'settings');
  if (settings === undefined) {
    return '';
  }
  const stream = readObjectField(obj, 'streamSettings');
  const network = readStringField(stream, 'network');
  if (lower === 'vless' || lower === 'vmess') {
    const vnext = readFirstArrayObject(settings, 'vnext');
    return formatProtoTransportPort(protocol, network, readStringField(vnext, 'port'));
  }
  if (lower === 'wireguard') {
    const peer = readFirstArrayObject(settings, 'peers');
    const port = parseWireguardEndpointPort(readStringField(peer, 'endpoint'));
    return formatProtoTransportPort(protocol, network, port);
  }
  const server = readFirstArrayObject(settings, 'servers');
  return formatProtoTransportPort(protocol, network, readStringField(server, 'port'));
}

export function formatProtocolEndpointName(configJson: string): string {
  try {
    const obj = JSON.parse(configJson) as Record<string, Object>;
    const directLabel = extractOutboundEndpointLabel(obj);
    if (directLabel.length > 0) {
      return directLabel;
    }
    const firstOutbound = readFirstArrayObject(obj, 'outbounds');
    if (firstOutbound !== undefined) {
      return extractOutboundEndpointLabel(firstOutbound);
    }
  } catch (_err) {
    // ignore
  }
  return '';
}

export function resolveImportedNodeName(outboundJson: string, fallback: string): string {
  let nodeName = '';
  try {
    const obj = JSON.parse(outboundJson) as Record<string, Object>;
    const tag = readStringField(obj, 'tag');
    const remarks = readStringField(obj, 'remarks');
    const name = readStringField(obj, 'name');
    if (!isGenericNodeTag(tag)) {
      nodeName = tag;
    } else if (!isGenericNodeTag(remarks)) {
      nodeName = remarks;
    } else if (!isGenericNodeTag(name)) {
      nodeName = name;
    }
  } catch (_err) {
    // Keep fallback.
  }
  if (nodeName.length > 0) {
    return nodeName;
  }
  const endpointName = formatProtocolEndpointName(outboundJson);
  if (endpointName.length > 0) {
    return endpointName;
  }
  const trimmedFallback = fallback.trim();
  return !isGenericNodeTag(trimmedFallback) ? trimmedFallback : '链接导入';
}
