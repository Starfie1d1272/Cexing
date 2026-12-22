// Pure-ArkTS local YAML proxy name extractor tests (disconnected AI node picker).
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require('./ci/transpile-arkts.cjs');

const root = path.resolve(__dirname, '..');
const src = fs.readFileSync(path.join(root, 'cexing/entry/src/main/ets/lib/ProxyNameParser.ets'), 'utf8');
const code = ts.transpileModule(src, {
  compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 }
}).outputText;

const sandbox = { exports: {}, Object, Array, String, RegExp, parseInt };
vm.runInNewContext(code, sandbox);
const { ProxyNameParser } = sandbox.exports;

// 1. Mixed flow-style, block-style, quoted, escaped, unicode, and trailing comments.
const mixedYaml = `
mixed-port: 7890
proxies:
  - {name: "🇯🇵 日本 01 | IPLC", type: ss, server: jp1.example.com, port: 443}
  - { type: vmess, name: '🇺🇸 美国 ''专线'' 02', server: us2.example.com, port: 443 }
  - {name: SG-Direct-03, type: trojan, ws-opts: {path: "/ws", headers: {name: "ignored"}}}
  - name: 🇭🇰 香港 01 # inline comment
    type: vless
    reality-opts:
      name: should-not-override
  - type: hysteria2
    name: "🇩🇪 德国 \\"法兰克福\\" 04"
    server: de.example.com
  - name: DIRECT
    type: direct
  - name: 🇯🇵 日本 01 | IPLC
    type: ss

proxy-groups:
  - name: 国外流量
    type: select
    proxies:
      - 🇯🇵 日本 01 | IPLC
`;

const names = ProxyNameParser.extractProxyNames(mixedYaml);
assert.deepEqual(Array.from(names), [
  '🇯🇵 日本 01 | IPLC',
  "🇺🇸 美国 '专线' 02",
  'SG-Direct-03',
  '🇭🇰 香港 01',
  '🇩🇪 德国 "法兰克福" 04',
]);

// 2. Empty or proxy-providers-only YAML returns [] safely.
assert.deepEqual(Array.from(ProxyNameParser.extractProxyNames('proxies: []\n')), []);
assert.deepEqual(Array.from(ProxyNameParser.extractProxyNames('proxy-providers:\n  airport:\n    type: http\n')), []);
assert.deepEqual(Array.from(ProxyNameParser.extractProxyNames('')), []);

// 3. CRLF line endings and zero-indented sequence items under proxies:
const crlfYaml = 'proxies:\r\n- name: Tokyo-A\r\n  type: ss\r\n- {name: Osaka-B, type: ss}\r\nrules:\r\n- MATCH,DIRECT\r\n';
assert.deepEqual(Array.from(ProxyNameParser.extractProxyNames(crlfYaml)), ['Tokyo-A', 'Osaka-B']);

console.log('PASS: ProxyNameParser extracts block/flow/quoted/unicode proxy names safely');
