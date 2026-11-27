// 跨进程 VPN 启动载荷兜底存储（主进程写，VPN 扩展进程读）。
//
// HarmonyOS 首次弹出系统 VPN 授权框（com.huawei.hmos.vpndialog）并在用户点击「允许」后
// 代为拉起 HeyVpnAbility 时，系统恢复缓存的 Want 会丢失自定义 want.parameters（xrayConfigJson、
// coreType），导致 HeyVpnAbility.onCreate 收到空配置。
// 启动前同步将载荷写入共享沙箱文件，HeyVpnAbility 读不到 Want 参数时自动回退到此文件。

import { fileIo as fs } from '@kit.CoreFileKit';

const LAUNCH_PAYLOAD_FILE: string = 'vpn_launch_payload.json';

export interface VpnLaunchPayload {
  coreType: string;
  configJson: string;
}

function payloadPath(filesDir: string): string {
  return `${filesDir}/${LAUNCH_PAYLOAD_FILE}`;
}

export class VpnLaunchStore {
  static write(filesDir: string, configJson: string, coreType: string): void {
    if (filesDir.length === 0 || configJson.length === 0) {
      return;
    }
    const payload: VpnLaunchPayload = {
      coreType,
      configJson
    };
    try {
      const file = fs.openSync(
        payloadPath(filesDir),
        fs.OpenMode.WRITE_ONLY | fs.OpenMode.CREATE | fs.OpenMode.TRUNC
      );
      fs.writeSync(file.fd, JSON.stringify(payload));
      fs.closeSync(file);
    } catch (_error) {
      // ignore — Want 参数仍是主通道
    }
  }

  static read(filesDir: string): VpnLaunchPayload | null {
    if (filesDir.length === 0) {
      return null;
    }
    try {
      const path = payloadPath(filesDir);
      if (!fs.accessSync(path)) {
        return null;
      }
      const raw = fs.readTextSync(path);
      if (raw.trim().length === 0) {
        return null;
      }
      const parsed = JSON.parse(raw) as Record<string, Object | undefined>;
      const configJson = typeof parsed['configJson'] === 'string' ? (parsed['configJson'] as string) : '';
      const coreType = typeof parsed['coreType'] === 'string' ? (parsed['coreType'] as string) : 'xray';
      if (configJson.length === 0) {
        return null;
      }
      return { coreType, configJson };
    } catch (_error) {
      return null;
    }
  }
}
