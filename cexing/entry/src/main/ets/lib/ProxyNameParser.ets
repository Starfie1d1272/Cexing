/*
 * ProxyNameParser.ets - 纯 ArkTS 只读 YAML 节点名提取器（零 libentry.so 依赖）
 * 用于 VPN 未连接时从本地订阅 YAML 的顶层 `proxies:` 块提取可选节点名，
 * 让 AI 出口策略在首次导入后即可直接浏览和指定节点，无需先连接。
 */

const BUILTIN_NAMES: string[] = [
  'GLOBAL',
  'DIRECT',
  'REJECT',
  'REJECT-DROP',
  'PASS',
  'COMPATIBLE'
];

function stripInlineComment(raw: string): string {
  let inSingle = false;
  let inDouble = false;
  for (let i = 0; i < raw.length; i++) {
    const ch = raw.charAt(i);
    if (ch === '\'' && !inDouble) {
      if (inSingle && i + 1 < raw.length && raw.charAt(i + 1) === '\'') {
        i++;
        continue;
      }
      inSingle = !inSingle;
    } else if (ch === '"' && !inSingle) {
      inDouble = !inDouble;
    } else if (ch === '\\' && inDouble && i + 1 < raw.length) {
      i++;
    } else if (ch === '#' && !inSingle && !inDouble) {
      if (i === 0 || raw.charAt(i - 1) === ' ' || raw.charAt(i - 1) === '\t') {
        return raw.substring(0, i).trim();
      }
    }
  }
  return raw.trim();
}

function unquoteYamlScalar(raw: string): string {
  const trimmed = stripInlineComment(raw);
  if (trimmed.length === 0) {
    return '';
  }
  if (trimmed.length >= 2 && trimmed.startsWith('\'') && trimmed.endsWith('\'')) {
    return trimmed.substring(1, trimmed.length - 1).replace(/''/g, '\'').trim();
  }
  if (trimmed.length >= 2 && trimmed.startsWith('"') && trimmed.endsWith('"')) {
    const inner = trimmed.substring(1, trimmed.length - 1);
    let out = '';
    for (let i = 0; i < inner.length; i++) {
      const ch = inner.charAt(i);
      if (ch === '\\' && i + 1 < inner.length) {
        const next = inner.charAt(i + 1);
        if (next === '"' || next === '\\' || next === '/') {
          out += next;
          i++;
        } else if (next === 'n') {
          out += ' ';
          i++;
        } else if (next === 't') {
          out += ' ';
          i++;
        } else if (next === 'u' && i + 5 < inner.length) {
          const hex = inner.substring(i + 2, i + 6);
          if (/^[0-9a-fA-F]{4}$/.test(hex)) {
            out += String.fromCharCode(parseInt(hex, 16));
            i += 5;
          } else {
            out += next;
            i++;
          }
        } else {
          out += next;
          i++;
        }
      } else {
        out += ch;
      }
    }
    return out.trim();
  }
  return trimmed;
}

function extractNameFromFlowMapping(flow: string): string {
  const openIdx = flow.indexOf('{');
  if (openIdx < 0) {
    return '';
  }
  let i = openIdx + 1;
  const len = flow.length;
  let depth = 1;
  while (i < len && depth > 0) {
    while (i < len && (flow.charAt(i) === ' ' || flow.charAt(i) === '\t' || flow.charAt(i) === ',')) {
      i++;
    }
    if (i >= len || flow.charAt(i) === '}') {
      break;
    }
    const keyStart = i;
    let keyQuote = '';
    if (flow.charAt(i) === '\'' || flow.charAt(i) === '"') {
      keyQuote = flow.charAt(i);
      i++;
      while (i < len) {
        const ch = flow.charAt(i);
        if (keyQuote === '"' && ch === '\\' && i + 1 < len) {
          i += 2;
          continue;
        }
        if (keyQuote === '\'' && ch === '\'' && i + 1 < len && flow.charAt(i + 1) === '\'') {
          i += 2;
          continue;
        }
        if (ch === keyQuote) {
          i++;
          break;
        }
        i++;
      }
    } else {
      while (i < len && flow.charAt(i) !== ':' && flow.charAt(i) !== ',' && flow.charAt(i) !== '}') {
        i++;
      }
    }
    const rawKey = flow.substring(keyStart, i).trim();
    const key = unquoteYamlScalar(rawKey);

    while (i < len && (flow.charAt(i) === ' ' || flow.charAt(i) === '\t')) {
      i++;
    }
    if (i >= len || flow.charAt(i) !== ':') {
      while (i < len && flow.charAt(i) !== ',' && flow.charAt(i) !== '}') {
        i++;
      }
      continue;
    }
    i++;
    while (i < len && (flow.charAt(i) === ' ' || flow.charAt(i) === '\t')) {
      i++;
    }

    const valStart = i;
    let inSingle = false;
    let inDouble = false;
    let nested = 0;
    while (i < len) {
      const ch = flow.charAt(i);
      if (inDouble) {
        if (ch === '\\' && i + 1 < len) {
          i += 2;
          continue;
        }
        if (ch === '"') {
          inDouble = false;
        }
        i++;
        continue;
      }
      if (inSingle) {
        if (ch === '\'' && i + 1 < len && flow.charAt(i + 1) === '\'') {
          i += 2;
          continue;
        }
        if (ch === '\'') {
          inSingle = false;
        }
        i++;
        continue;
      }
      if (ch === '"') {
        inDouble = true;
      } else if (ch === '\'') {
        inSingle = true;
      } else if (ch === '{' || ch === '[') {
        nested++;
      } else if (ch === '}' || ch === ']') {
        if (nested === 0) {
          if (ch === '}') {
            depth = 0;
          }
          break;
        }
        nested--;
      } else if (ch === ',' && nested === 0) {
        break;
      }
      i++;
    }
    if (key === 'name') {
      return unquoteYamlScalar(flow.substring(valStart, i));
    }
  }
  return '';
}

function leadingSpaces(line: string): number {
  let n = 0;
  while (n < line.length && (line.charAt(n) === ' ' || line.charAt(n) === '\t')) {
    n++;
  }
  return n;
}

function isValidProxyName(name: string): boolean {
  if (name.length === 0) {
    return false;
  }
  return BUILTIN_NAMES.indexOf(name.toUpperCase()) < 0;
}

export namespace ProxyNameParser {
  /**
   * 从本地 mihomo YAML 的顶层 `proxies:` 块提取节点名列表（去重，保持原始顺序）。
   * 不解析或执行任何其他字段；遇到畸形或无 `proxies:` 块时安全返回空数组。
   */
  export function extractProxyNames(yaml: string): string[] {
    if (yaml.length === 0) {
      return [];
    }
    const lines = yaml.replace(/\r\n/g, '\n').replace(/\r/g, '\n').split('\n');
    const seen: Record<string, boolean> = {};
    const out: string[] = [];

    let inProxies = false;
    let itemIndent = -1;
    let currentItemHasName = false;

    const pushName = (rawName: string): void => {
      if (!isValidProxyName(rawName)) {
        return;
      }
      if (seen[rawName] !== true) {
        seen[rawName] = true;
        out.push(rawName);
      }
    };

    for (let idx = 0; idx < lines.length; idx++) {
      const line = lines[idx];
      const trimmed = line.trim();
      if (trimmed.length === 0 || trimmed.startsWith('#')) {
        continue;
      }
      const indent = leadingSpaces(line);

      if (!inProxies) {
        if (indent === 0 && /^proxies\s*:/.test(line)) {
          const rest = stripInlineComment(line.substring(line.indexOf(':') + 1));
          if (rest === '[]' || rest === 'null' || rest === '~') {
            return [];
          }
          inProxies = true;
          itemIndent = -1;
          currentItemHasName = false;
        }
        continue;
      }

      if (indent === 0 && !trimmed.startsWith('-')) {
        break;
      }

      if (trimmed.startsWith('-') && (trimmed.length === 1 || trimmed.charAt(1) === ' ' || trimmed.charAt(1) === '\t')) {
        if (itemIndent < 0 || indent <= itemIndent) {
          itemIndent = indent;
          currentItemHasName = false;
          const afterDash = trimmed.substring(1).trim();
          if (afterDash.startsWith('{')) {
            const name = extractNameFromFlowMapping(afterDash);
            if (name.length > 0) {
              pushName(name);
              currentItemHasName = true;
            }
          } else {
            const nameMatch = /^(?:name|'name'|"name")\s*:\s*(.+)$/.exec(afterDash);
            if (nameMatch !== null) {
              const name = unquoteYamlScalar(nameMatch[1]);
              if (name.length > 0) {
                pushName(name);
                currentItemHasName = true;
              }
            }
          }
        }
        continue;
      }

      if (itemIndent >= 0 && !currentItemHasName && indent > itemIndent) {
        if (indent <= itemIndent + 4) {
          const nameMatch = /^(?:name|'name'|"name")\s*:\s*(.+)$/.exec(trimmed);
          if (nameMatch !== null) {
            const name = unquoteYamlScalar(nameMatch[1]);
            if (name.length > 0) {
              pushName(name);
              currentItemHasName = true;
            }
          }
        }
      }
    }

    return out;
  }
}
