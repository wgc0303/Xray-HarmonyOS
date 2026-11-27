export interface KcpShareParams {
  headerType: string;
  host: string;
  seed: string;
}

interface KcpFinalMaskSettings {
  header?: string;
  value?: string;
  domain?: string;
  password?: string;
}

interface KcpFinalMaskEntry {
  type: string;
  settings?: KcpFinalMaskSettings;
}

interface KcpFinalMask {
  udp: Array<KcpFinalMaskEntry>;
}

export function normalizeKcpHeaderType(headerType: string): string {
  const normalized = headerType.trim().toLowerCase();
  if (normalized === 'wechat') {
    return 'wechat-video';
  }
  if (normalized === 'srtp' ||
    normalized === 'utp' ||
    normalized === 'wechat-video' ||
    normalized === 'dtls' ||
    normalized === 'wireguard' ||
    normalized === 'dns') {
    return normalized;
  }
  return 'none';
}

// Xray-core v26.6+（PR #6201 / #6754）：
// 1. 原先的 mkcp-original / mkcp-aes128gcm / header-* 已全部移除，统一合并为 "mkcp-legacy"：
//    - 加密层：settings={} 表示 mkcp-original，settings={ value: seed } 表示 mkcp-aes128gcm；
//    - 伪装头：settings={ header: "wechat"|"srtp"|"utp"|"dtls"|"wireguard"|"dns", value?: domain }。
// 2. NewFinalMask 会对 udpMasks 执行 slices.Reverse，WriteTo 逆序包装、ReadFrom 正序解包，
//    因此 JSON 数组中索引 0 为内层加密（靠近 KCP 净荷），索引 1 为外层包头伪装（靠近 UDP 报头）。
export function buildKcpFinalMask(headerType: string, host: string, seed: string): Object {
  const normalizedHeader = normalizeKcpHeaderType(headerType);
  const udp = new Array<KcpFinalMaskEntry>();
  const trimmedHost = host.trim();
  const trimmedSeed = seed.trim();

  if (trimmedSeed.length === 0) {
    udp.push({
      type: 'mkcp-legacy',
      settings: {}
    });
  } else {
    udp.push({
      type: 'mkcp-legacy',
      settings: {
        value: trimmedSeed
      }
    });
  }

  if (normalizedHeader !== 'none') {
    const headerSettings: KcpFinalMaskSettings = {
      header: normalizedHeader === 'wechat-video' ? 'wechat' : normalizedHeader
    };
    if (normalizedHeader === 'dns' && trimmedHost.length > 0) {
      headerSettings.value = trimmedHost;
    }
    udp.push({
      type: 'mkcp-legacy',
      settings: headerSettings
    });
  }

  const finalMask: KcpFinalMask = {
    udp
  };
  return finalMask as Object;
}

export function readKcpShareParamsFromFinalMask(finalMask?: Object): KcpShareParams {
  const params: KcpShareParams = {
    headerType: 'none',
    host: '',
    seed: ''
  };
  if (finalMask === undefined) {
    return params;
  }

  const record = finalMask as Record<string, Object>;
  const rawUdp = record['udp'];
  if (!Array.isArray(rawUdp)) {
    return params;
  }

  const entries = rawUdp as Array<KcpFinalMaskEntry>;
  for (let index = 0; index < entries.length; index++) {
    const entry = entries[index];
    const type = typeof entry.type === 'string' ? entry.type : '';
    if (type === 'mkcp-legacy') {
      const header = typeof entry.settings?.header === 'string' ? entry.settings.header.trim() : '';
      const value = typeof entry.settings?.value === 'string' ? entry.settings.value.trim() : '';
      if (header.length > 0) {
        params.headerType = normalizeKcpHeaderType(header);
        if (params.headerType === 'dns' && value.length > 0) {
          params.host = value;
        }
      } else if (value.length > 0) {
        params.seed = value;
      }
      continue;
    }
    // 兼容历史已保存节点中的旧版 finalmask 类型名
    if (type === 'header-wechat') {
      params.headerType = 'wechat-video';
    } else if (type.startsWith('header-')) {
      params.headerType = normalizeKcpHeaderType(type.substring('header-'.length));
    } else if (type === 'mkcp-aes128gcm') {
      const password = entry.settings?.password ?? '';
      if (password.length > 0) {
        params.seed = password;
      }
    }

    if (params.headerType === 'dns') {
      const domain = entry.settings?.domain ?? '';
      if (domain.length > 0) {
        params.host = domain;
      }
    }
  }
  return params;
}

export function isCanonicalKcpFinalMask(finalMask?: Object): boolean {
  if (finalMask === undefined) {
    return false;
  }
  const params = readKcpShareParamsFromFinalMask(finalMask);
  const canonical = buildKcpFinalMask(params.headerType, params.host, params.seed);
  return JSON.stringify(finalMask) === JSON.stringify(canonical);
}

function isLegacyRemovedKcpMaskType(type: string): boolean {
  return type === 'mkcp-original' ||
    type === 'mkcp-aes128gcm' ||
    type === 'header-srtp' ||
    type === 'header-utp' ||
    type === 'header-wechat' ||
    type === 'header-dtls' ||
    type === 'header-wireguard' ||
    type === 'header-dns';
}

// 运行期兼容迁移：
// 1. 旧版节点在 kcpSettings 中携带 header / seed → 迁移到 finalmask.udp (mkcp-legacy) 并清理旧字段；
// 2. 历史 Hey 保存的节点在 finalmask.udp 中含已移除的 mkcp-original / mkcp-aes128gcm / header-*
//    → 统一转换为 Xray-core v26.6+ 要求的 mkcp-legacy（且修正内层加密、外层包头顺序）。
export function migrateKcpStreamSettingsForRuntime(
  streamSettings: Record<string, Object | string | number | boolean | undefined>
): void {
  const network = typeof streamSettings['network'] === 'string'
    ? (streamSettings['network'] as string).trim().toLowerCase()
    : '';
  if (network !== 'kcp' && network !== 'mkcp') {
    return;
  }

  const rawFinalMask = streamSettings['finalmask'];
  if (rawFinalMask !== undefined && rawFinalMask !== null && typeof rawFinalMask === 'object' && !Array.isArray(rawFinalMask)) {
    const fmRecord = rawFinalMask as Record<string, Object>;
    const rawUdp = fmRecord['udp'];
    if (Array.isArray(rawUdp)) {
      let hasLegacyRemoved = false;
      const entries = rawUdp as Array<KcpFinalMaskEntry>;
      for (let index = 0; index < entries.length; index++) {
        const type = typeof entries[index]?.type === 'string' ? entries[index].type : '';
        if (isLegacyRemovedKcpMaskType(type)) {
          hasLegacyRemoved = true;
          break;
        }
      }
      if (hasLegacyRemoved) {
        const params = readKcpShareParamsFromFinalMask(rawFinalMask as Object);
        const migrated = buildKcpFinalMask(params.headerType, params.host, params.seed) as KcpFinalMask;
        // 保留其它非旧版 mKCP 的自定义 UDP mask（例如 udphop / noise）
        const preserved = new Array<KcpFinalMaskEntry>();
        for (let index = 0; index < entries.length; index++) {
          const type = typeof entries[index]?.type === 'string' ? entries[index].type : '';
          if (!isLegacyRemovedKcpMaskType(type)) {
            preserved.push(entries[index]);
          }
        }
        fmRecord['udp'] = migrated.udp.concat(preserved) as Object;
        streamSettings['finalmask'] = fmRecord as Object;
      }
    }
  }

  const rawKcp = streamSettings['kcpSettings'];
  if (rawKcp !== undefined && rawKcp !== null && typeof rawKcp === 'object' && !Array.isArray(rawKcp)) {
    const kcpRecord = rawKcp as Record<string, Object | string | number | boolean | undefined>;
    const legacySeed = typeof kcpRecord['seed'] === 'string' ? (kcpRecord['seed'] as string).trim() : '';
    let legacyHeaderType = 'none';
    let legacyHost = '';
    const rawHeader = kcpRecord['header'];
    if (rawHeader !== undefined && rawHeader !== null && typeof rawHeader === 'object' && !Array.isArray(rawHeader)) {
      const headerObj = rawHeader as Record<string, Object | string | number | boolean | undefined>;
      if (typeof headerObj['type'] === 'string') {
        legacyHeaderType = normalizeKcpHeaderType(headerObj['type'] as string);
      }
      if (typeof headerObj['domain'] === 'string') {
        legacyHost = (headerObj['domain'] as string).trim();
      }
    }
    const hadLegacyFields = kcpRecord['header'] !== undefined || kcpRecord['seed'] !== undefined;
    if (hadLegacyFields) {
      kcpRecord['header'] = undefined;
      kcpRecord['seed'] = undefined;
      if (streamSettings['finalmask'] === undefined) {
        streamSettings['finalmask'] = buildKcpFinalMask(legacyHeaderType, legacyHost, legacySeed);
      }
    }
  }
}
