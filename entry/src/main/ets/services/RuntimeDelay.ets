import { DEFAULT_DELAY_TEST_URL, ProxyProfile, XrayConfigType, resolveDelayTestUrls } from '../core/Profile';
import { DELAY_STATUS_UDP_ONLY, DelayTester, DelayTestResult } from './DelayTester';

export interface RuntimeDelayResult extends DelayTestResult {
  url: string;
  fallbackUsed: boolean;
  attemptedUrls: Array<string>;
}

export function canMeasureRuntimeDelayProfile(profile: ProxyProfile): boolean {
  const configType = profile.configType ?? 'outbound';
  return configType === 'outbound' || configType === 'full' || configType === 'proxy-chain' || configType === 'policy-group';
}

// 支持逗号、分号或换行分隔多个测速地址并按顺序自动回退；未填时回退至默认预置地址列表。
export function resolveRuntimeDelayTestUrls(delayTestUrl: string | undefined): Array<string> {
  const urls = resolveDelayTestUrls(delayTestUrl, DEFAULT_DELAY_TEST_URL);
  return urls.length > 0 ? urls : [''];
}

export async function measureRuntimeProfileDelay(
  profile: ProxyProfile,
  datDir: string,
  delayTestUrl: string,
  timeoutMs: number = 8000
): Promise<RuntimeDelayResult> {
  if (!canMeasureRuntimeDelayProfile(profile)) {
    return failedRuntimeDelay('unsupported-config', [], '', false);
  }
  return measureRuntimeOutboundDelay(profile.outboundJson, datDir, delayTestUrl, timeoutMs, profile.configType);
}

export async function measureRuntimeOutboundDelay(
  outboundJson: string,
  datDir: string,
  delayTestUrl: string,
  timeoutMs: number = 8000,
  configType?: XrayConfigType,
  socksPort?: number
): Promise<RuntimeDelayResult> {
  const urls = resolveRuntimeDelayTestUrls(delayTestUrl);
  let lastResult: DelayTestResult = {
    ok: false,
    delayMs: -1,
    status: 'not-tested'
  };
  let attemptedCount = 0;
  for (let index = 0; index < urls.length; index++) {
    const url = urls[index];
    attemptedCount = index + 1;
    lastResult = socksPort !== undefined
      ? await DelayTester.measureNodeOutbound(outboundJson, datDir, url, timeoutMs, configType, socksPort)
      : await DelayTester.measureNodeOutbound(outboundJson, datDir, url, timeoutMs, configType);
    if (lastResult.ok) {
      return {
        ok: true,
        delayMs: lastResult.delayMs,
        status: lastResult.status,
        url,
        fallbackUsed: index > 0,
        attemptedUrls: urls.slice(0, attemptedCount)
      };
    }
    if (lastResult.status === DELAY_STATUS_UDP_ONLY || lastResult.status === 'invalid-config') {
      break;
    }
  }
  const attemptedUrls = urls.slice(0, attemptedCount);
  const fallbackUsed = attemptedUrls.length > 1;
  const lastUrl = attemptedUrls.length > 0 ? attemptedUrls[attemptedUrls.length - 1] : '';
  return failedRuntimeDelay(lastResult.status, attemptedUrls, lastUrl, fallbackUsed);
}

function failedRuntimeDelay(status: string, attemptedUrls: Array<string>, url: string, fallbackUsed: boolean): RuntimeDelayResult {
  return {
    ok: false,
    delayMs: -1,
    status,
    url,
    fallbackUsed,
    attemptedUrls
  };
}
