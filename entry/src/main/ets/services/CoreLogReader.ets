import { fileIo as fs } from '@kit.CoreFileKit';
import { LogEntry, normalizeLogLevel } from '../features/logs/LogModel';
import { XRAY_CORE_LOG_FILE } from '../core/XrayConfig';
import { SINGBOX_CORE_LOG_FILE } from '../core/SingboxConfig';
import { CORE_TYPE_XRAY, CoreType, isSingboxCore } from '../core/CoreSelection';

const MAX_READ_BYTES: number = 128 * 1024;
const DEFAULT_LIMIT: number = 200;

// Xray 核心日志行格式：`2024/01/15 10:30:45 [Warning] app/dns: message`（时间可带小数秒）。
const XRAY_LINE_RE: RegExp = /^(\d{4})\/(\d{2})\/(\d{2}) (\d{2}):(\d{2}):(\d{2})(?:\.\d+)? \[([A-Za-z]+)\] (.*)$/;
// sing-box 核心日志行格式：`+0800 2026-11-26 17:30:45 INFO [123 0ms] message` 或 `2026-11-26 17:30:45 WARN message`。
const SINGBOX_LINE_RE: RegExp = /^(?:[+-]\d{4}\s+)?(\d{4})-(\d{2})-(\d{2})[ T](\d{2}):(\d{2}):(\d{2})(?:\.\d+)?\s+([A-Za-z]+)\s+(.*)$/;
// 无时间戳的 sing-box 日志：`INFO message` / `WARN message` / `ERROR message`。
const SINGBOX_SHORT_RE: RegExp = /^(TRACE|DEBUG|INFO|WARN|WARNING|ERROR|FATAL|PANIC)\s+(.*)$/i;

/**
 * 核心运行日志读取器（同时支持 Xray 与 sing-box）。
 *
 * 核心把分级日志写到 filesDir/xray-core.log 或 filesDir/singbox-core.log。
 * 这里读取尾部并解析成 LogEntry，让 Logcat 页的分级过滤在两个内核下都有真实数据。
 */
export function parseCoreLog(raw: string, limit: number = DEFAULT_LIMIT): Array<LogEntry> {
  const lines = raw.split('\n');
  const entries = new Array<LogEntry>();
  for (let index = 0; index < lines.length; index++) {
    const line = lines[index];
    if (line.trim().length === 0) {
      continue;
    }
    const parsed = parseSingleCoreLogLine(line);
    if (parsed === null) {
      // 续行：附加到最近一条核心日志，保持多行错误完整
      if (entries.length > 0) {
        const last = entries[entries.length - 1];
        last.message = `${last.message}\n${line}`;
        last.raw = `${last.raw}\n${line}`;
      }
      continue;
    }
    entries.push(parsed);
  }
  if (entries.length > limit) {
    return entries.slice(entries.length - limit);
  }
  return entries;
}

function parseSingleCoreLogLine(line: string): LogEntry | null {
  const xrayMatch = line.match(XRAY_LINE_RE);
  if (xrayMatch !== null) {
    const at = buildTimestamp(xrayMatch[1], xrayMatch[2], xrayMatch[3], xrayMatch[4], xrayMatch[5], xrayMatch[6]);
    return {
      at,
      time: `${xrayMatch[4]}:${xrayMatch[5]}:${xrayMatch[6]}`,
      level: normalizeLogLevel(xrayMatch[7]),
      source: 'core',
      message: xrayMatch[8],
      raw: line
    };
  }

  const sbMatch = line.match(SINGBOX_LINE_RE);
  if (sbMatch !== null) {
    const at = buildTimestamp(sbMatch[1], sbMatch[2], sbMatch[3], sbMatch[4], sbMatch[5], sbMatch[6]);
    return {
      at,
      time: `${sbMatch[4]}:${sbMatch[5]}:${sbMatch[6]}`,
      level: normalizeLogLevel(sbMatch[7]),
      source: 'core',
      message: sbMatch[8],
      raw: line
    };
  }

  const shortMatch = line.match(SINGBOX_SHORT_RE);
  if (shortMatch !== null) {
    const now = Date.now();
    const d = new Date(now);
    const hh = String(d.getHours()).padStart(2, '0');
    const mm = String(d.getMinutes()).padStart(2, '0');
    const ss = String(d.getSeconds()).padStart(2, '0');
    return {
      at: now,
      time: `${hh}:${mm}:${ss}`,
      level: normalizeLogLevel(shortMatch[1]),
      source: 'core',
      message: shortMatch[2],
      raw: line
    };
  }

  return null;
}

function buildTimestamp(y: string, mo: string, d: string, h: string, mi: string, s: string): number {
  return new Date(
    parseInt(y, 10),
    parseInt(mo, 10) - 1,
    parseInt(d, 10),
    parseInt(h, 10),
    parseInt(mi, 10),
    parseInt(s, 10)
  ).getTime();
}

// 读取核心日志文件尾部并解析。按 coreType 自动选择 xray-core.log 或 singbox-core.log。
export function readCoreLogEntries(
  filesDir: string,
  limit: number = DEFAULT_LIMIT,
  coreType: CoreType = CORE_TYPE_XRAY
): Array<LogEntry> {
  const fileName = isSingboxCore(coreType) ? SINGBOX_CORE_LOG_FILE : XRAY_CORE_LOG_FILE;
  const path = `${filesDir}/${fileName}`;
  try {
    if (!fs.accessSync(path)) {
      return [];
    }
    const stat = fs.statSync(path);
    if (stat.size <= 0) {
      return [];
    }
    const start = stat.size > MAX_READ_BYTES ? stat.size - MAX_READ_BYTES : 0;
    const length = stat.size - start;
    const raw = fs.readTextSync(path, { offset: start, length: length });
    const text = start > 0 ? raw.slice(raw.indexOf('\n') + 1) : raw;
    return parseCoreLog(text, limit);
  } catch (error) {
    return [];
  }
}

export function clearCoreLog(filesDir: string): void {
  prepareGroupReadableLog(`${filesDir}/${XRAY_CORE_LOG_FILE}`);
}

export function clearSingboxLog(filesDir: string): void {
  prepareGroupReadableLog(`${filesDir}/${SINGBOX_CORE_LOG_FILE}`);
}

function prepareGroupReadableLog(path: string): void {
  try {
    if (fs.accessSync(path)) {
      fs.unlinkSync(path);
    }
  } catch (error) {
    // 文件可能不存在或被占用，忽略
  }
  try {
    const file = fs.openSync(path, fs.OpenMode.WRITE_ONLY | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    fs.closeSync(file);
  } catch (error) {
    // 创建失败忽略，核心仍会自建
  }
}
