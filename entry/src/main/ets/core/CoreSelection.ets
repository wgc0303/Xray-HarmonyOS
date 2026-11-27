import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';

/**
 * 内核选择（全局开关，预览功能）。
 *
 * 用独立的轻量 preferences 存储，而不是塞进庞大的 AppSettings 管线 —— 把 sing-box
 * 这个预览特性隔离开，便于以后正式化或回退。当前是 Xray / sing-box 二选一的全局开关。
 */
export type CoreType = 'xray' | 'singbox';

export const CORE_TYPE_XRAY: CoreType = 'xray';
export const CORE_TYPE_SINGBOX: CoreType = 'singbox';
export const DEFAULT_CORE_TYPE: CoreType = CORE_TYPE_XRAY;

const PREFERENCES_NAME: string = 'hey_core_selection';
const CORE_TYPE_KEY: string = 'core_type';

export function normalizeCoreType(value: string | undefined): CoreType {
  return value === CORE_TYPE_SINGBOX ? CORE_TYPE_SINGBOX : CORE_TYPE_XRAY;
}

export function isSingboxCore(value: CoreType | string | undefined): boolean {
  return normalizeCoreType(value as string | undefined) === CORE_TYPE_SINGBOX;
}

// 仅 sing-box 内核支持的协议：Xray-core 没有对应 outbound（如 anytls / tuic / hysteria2）。
// 命中这些协议的节点必须用 sing-box 跑，无论全局内核开关选的是什么——否则丢给
// Xray 会因找不到 outbound handler 而启动失败。
const SINGBOX_ONLY_PROTOCOLS: Array<string> = ['anytls', 'tuic', 'hysteria2'];

// 仅 Xray 内核支持的传输层：sing-box 端未实现或已移除（如 mKCP / XHTTP / SplitHTTP / QUIC）。
// 即使全局内核选了 sing-box，遇到这些传输层也自动切回 Xray 无感连接。
const XRAY_ONLY_NETWORKS: Array<string> = ['kcp', 'mkcp', 'xhttp', 'splithttp', 'quic'];

export function isSingboxOnlyProtocol(protocol: string | undefined): boolean {
  if (protocol === undefined) {
    return false;
  }
  return SINGBOX_ONLY_PROTOCOLS.indexOf(protocol.trim().toLowerCase()) >= 0;
}

export function isXrayOnlyNetwork(network: string | undefined): boolean {
  if (network === undefined) {
    return false;
  }
  return XRAY_ONLY_NETWORKS.indexOf(network.trim().toLowerCase()) >= 0;
}

// 为跑 protocol 需要临时切换到的内核；currentCore 已能支持则返回 null。
export function requiredCoreForProtocol(currentCore: CoreType | string | undefined, protocol: string | undefined): CoreType | null {
  if (!isSingboxCore(currentCore) && isSingboxOnlyProtocol(protocol)) {
    return CORE_TYPE_SINGBOX;
  }
  return null;
}

interface CoreProbeStream {
  network?: string;
}

interface CoreProbeItem {
  protocol?: string;
  type?: string;
  streamSettings?: CoreProbeStream;
}

interface CoreProbeDoc {
  protocol?: string;
  streamSettings?: CoreProbeStream;
  outbounds?: Array<CoreProbeItem>;
  route?: Object;
  endpoints?: Array<Object>;
  routing?: Object;
}

function isSingboxFullDoc(doc: CoreProbeDoc): boolean {
  if (doc.route !== undefined || (Array.isArray(doc.endpoints) && doc.endpoints.length > 0)) {
    return true;
  }
  if (Array.isArray(doc.outbounds) && doc.outbounds.length > 0) {
    const first = doc.outbounds[0];
    if (first !== undefined && typeof first.type === 'string' && first.type.length > 0 &&
      (first.protocol === undefined || first.protocol.length === 0)) {
      return true;
    }
  }
  return false;
}

function collectProbeItems(doc: CoreProbeDoc, configType?: string): Array<CoreProbeItem> {
  if (configType === 'proxy-chain' || configType === 'policy-group') {
    return Array.isArray(doc.outbounds) ? doc.outbounds : [];
  }
  if (typeof doc.protocol === 'string' && doc.protocol.length > 0) {
    return [{ protocol: doc.protocol, streamSettings: doc.streamSettings }];
  }
  if (Array.isArray(doc.outbounds)) {
    return doc.outbounds;
  }
  return [];
}

// 判断给定配置是否必须由 sing-box 内核运行（用于连接分流与测速分流保持同一口径）。
export function configRequiresSingbox(configJson: string, configType?: string): boolean {
  let doc: CoreProbeDoc;
  try {
    doc = JSON.parse(configJson) as CoreProbeDoc;
  } catch (_error) {
    return false;
  }
  if (doc === undefined || doc === null) {
    return false;
  }
  if (configType === 'full') {
    return isSingboxFullDoc(doc);
  }
  const items = collectProbeItems(doc, configType);
  for (let index = 0; index < items.length; index++) {
    if (isSingboxOnlyProtocol(items[index].protocol)) {
      return true;
    }
  }
  return false;
}

// 双向自动内核判定（无感切换，不改用户全局偏好）：
// 1. 原生 full 配置按 JSON schema 自动归属 sing-box 或 Xray；
// 2. 含 anytls / tuic / hysteria2 等 sing-box 独有协议 → 自动切 sing-box；
// 3. 含 mKCP / XHTTP / QUIC 等仅 Xray 支持的传输层 → 自动切 Xray；
// 4. 其余双核通用协议 → 遵循用户的全局内核偏好。
export function resolveEffectiveCoreType(
  preferredCore: CoreType | string | undefined,
  configJson: string,
  configType?: string
): CoreType {
  const preferred = normalizeCoreType(preferredCore as string | undefined);
  let doc: CoreProbeDoc;
  try {
    doc = JSON.parse(configJson) as CoreProbeDoc;
  } catch (_error) {
    return preferred;
  }
  if (doc === undefined || doc === null) {
    return preferred;
  }
  if (configType === 'full') {
    return isSingboxFullDoc(doc) ? CORE_TYPE_SINGBOX : CORE_TYPE_XRAY;
  }
  const items = collectProbeItems(doc, configType);
  let needsSingbox = false;
  let needsXray = false;
  for (let index = 0; index < items.length; index++) {
    const item = items[index];
    if (isSingboxOnlyProtocol(item.protocol)) {
      needsSingbox = true;
    }
    if (isXrayOnlyNetwork(item.streamSettings?.network)) {
      needsXray = true;
    }
  }
  if (needsSingbox && !needsXray) {
    return CORE_TYPE_SINGBOX;
  }
  if (needsXray && !needsSingbox) {
    return CORE_TYPE_XRAY;
  }
  return preferred;
}

export class CoreSelectionStore {
  static async load(context: common.Context): Promise<CoreType> {
    try {
      const store = await preferences.getPreferences(context, PREFERENCES_NAME);
      const raw = (await store.get(CORE_TYPE_KEY, DEFAULT_CORE_TYPE)).toString();
      return normalizeCoreType(raw);
    } catch (error) {
      return DEFAULT_CORE_TYPE;
    }
  }

  static async save(context: common.Context, coreType: CoreType): Promise<CoreType> {
    const normalized = normalizeCoreType(coreType);
    try {
      const store = await preferences.getPreferences(context, PREFERENCES_NAME);
      await store.put(CORE_TYPE_KEY, normalized);
      await store.flush();
    } catch (error) {
      // ignore
    }
    return normalized;
  }
}
