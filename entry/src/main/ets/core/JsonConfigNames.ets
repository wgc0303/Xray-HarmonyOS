import { XrayConfigType } from './Profile';
import { formatProtocolEndpointName, isGenericNodeTag } from './ImportedNodeNames';

export function defaultJsonConfigNodeName(configType?: XrayConfigType): string {
  if (configType === 'full') {
    return '完整配置导入';
  }
  if (configType === 'proxy-chain') {
    return '代理链导入';
  }
  if (configType === 'policy-group') {
    return '策略组导入';
  }
  return 'JSON导入';
}

export function resolveJsonConfigNodeName(configJson: string, configType?: XrayConfigType, fallback: string = ''): string {
  const trimmedFallback = fallback.trim();
  try {
    const obj = JSON.parse(configJson) as Record<string, Object>;
    const tag = stringField(obj, 'tag');
    if (!isGenericNodeTag(tag)) {
      return tag;
    }
    if (configType === 'full' || configType === 'proxy-chain' || configType === 'policy-group') {
      const remarks = stringField(obj, 'remarks');
      if (!isGenericNodeTag(remarks)) {
        return remarks;
      }
      const name = stringField(obj, 'name');
      if (!isGenericNodeTag(name)) {
        return name;
      }
    }
  } catch (_error) {
  }
  if (configType === undefined || configType === 'outbound' || configType === 'full') {
    const endpointName = formatProtocolEndpointName(configJson);
    if (endpointName.length > 0) {
      return endpointName;
    }
  }
  return !isGenericNodeTag(trimmedFallback) ? trimmedFallback : defaultJsonConfigNodeName(configType);
}

function stringField(obj: Record<string, Object>, key: string): string {
  const value = obj[key];
  return typeof value === 'string' ? value.trim() : '';
}
