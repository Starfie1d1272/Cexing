// Wave 2B contract & unit tests:
// - Per-profile strategy / aiPolicy / manualOnlyProxies persistence & cross-profile isolation
// - Legacy index record compatibility (missing strategy -> 'original', new import -> 'auto')
// - lockResolvedStrategy only locks 'auto' profiles
// - Settings.directDns persistence, restartKey inclusion, and resetDirectDns()
// - CoreApi.getManagedStatus() parsing & validation + applyConfigText overrides
// - ManagedRouting startup/reload overrides serialization & reloadActiveProfile verification gate
// - Removal of Wave 1A dead routes/APIs
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require('./ci/transpile-arkts.cjs');

const root = path.resolve(__dirname, '..');
const etsRoot = path.join(root, 'cexing/entry/src/main/ets');

function compile(relPath) {
  const src = fs.readFileSync(path.join(etsRoot, relPath), 'utf8');
  return ts.transpileModule(src, {
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 }
  }).outputText;
}

// 1. Static checks: Wave 1A dead routes and LightGBM APIs removed.
const homeSrc = fs.readFileSync(path.join(etsRoot, 'pages/HomePage.ets'), 'utf8');
const settingsPageSrc = fs.readFileSync(path.join(etsRoot, 'pages/SettingsPage.ets'), 'utf8');
const coreApiSrc = fs.readFileSync(path.join(etsRoot, 'lib/CoreApi.ets'), 'utf8');
assert.ok(!homeSrc.includes("name: 'traffic'"), 'HomePage must not push removed traffic route');
assert.ok(!homeSrc.includes('preparingSmart'), 'HomePage must not keep dead preparingSmart field');
assert.ok(!homeSrc.includes('stopUnknown'), 'HomePage must not keep legacy stopUnknown field');
assert.ok(!settingsPageSrc.includes("dest: 'smart'"), 'SettingsPage must not push removed smart route');
assert.ok(!settingsPageSrc.includes("dest: 'override'"), 'SettingsPage must not push removed override route');
for (const dead of ['SmartModelStatus', 'SmartGroupStatus', 'SmartStatus', 'SmartModelImport', 'getSmartStatus', 'importSmartModel']) {
  assert.ok(!coreApiSrc.includes(dead), `CoreApi must not contain removed symbol ${dead}`);
}

// 2. ProfileStore routing persistence, isolation, legacy default, and auto-strategy locking.
const files = new Map();
const dirs = new Set();
const fds = new Map();
let nextFd = 1;
let uuid = 0;

const io = {
  OpenMode: { READ_WRITE: 1, CREATE: 2, TRUNC: 4 },
  accessSync: p => files.has(p) || dirs.has(p),
  mkdirSync: p => dirs.add(p),
  openSync: p => { const fd = nextFd++; fds.set(fd, { path: p, chunks: [] }); return { fd }; },
  writeSync: (fd, buf) => { const entry = fds.get(fd); entry.chunks.push(Buffer.from(buf)); return buf.byteLength; },
  fsyncSync: () => {},
  closeSync: f => { const entry = fds.get(f.fd); fds.delete(f.fd); files.set(entry.path, Buffer.concat(entry.chunks)); },
  moveFileSync: (from, to) => { files.set(to, files.get(from)); files.delete(from); },
  readTextSync: p => files.get(p).toString('utf8'),
  unlinkSync: p => files.delete(p),
  unlink: async p => files.delete(p),
};

const storeModules = {
  '@kit.CoreFileKit': { fileIo: io },
  '@kit.NetworkKit': { http: { createHttp: () => { throw new Error('unused'); } } },
  '@kit.AbilityKit': { bundleManager: { BundleFlag: { GET_BUNDLE_INFO_DEFAULT: 0 }, getBundleInfoForSelfSync: () => ({ versionName: '0.0.0' }) } },
  '@kit.ArkTS': {
    util: {
      generateRandomUUID: () => `uuid-${++uuid}`,
      TextEncoder: { create: () => ({ encodeInto: s => new Uint8Array(Buffer.from(s, 'utf8')) }) },
      TextDecoder: { create: () => ({ decodeToString: b => Buffer.from(b).toString('utf8') }) },
    },
  },
  './Logger': { Logger: { info: () => {}, warn: () => {}, error: () => {} } },
  './SubscriptionInfo': { SubscriptionInfo: { parse: () => ({ upload: 0, download: 0, total: 0, expire: 0 }) } },
  './ImportFailure': { ImportFailure: class extends Error {}, ImportFailures: { from: e => e, http: c => new Error(`HTTP ${c}`) } },
  './ProfileName': { suggestProfileName: (_h, f) => f, profileNameFromUrl: (_u, f) => f },
  './BoundedFileReader': {
    IMPORT_CONFIG_BYTES: 16 * 1024 * 1024,
    CORE_CONFIG_BYTES: 16 * 1024 * 1024,
    BoundedFileReader: { checkConfigSize: () => {} },
  },
};

const storeSandbox = { exports: {}, require: id => storeModules[id], console, Buffer, Uint8Array, Date, JSON, Object, Number, Error, Array };
vm.runInNewContext(compile('lib/ProfileStore.ets'), storeSandbox);
const { ProfileStore } = storeSandbox.exports;

const ctx = { filesDir: '/wave2b' };
const sampleYaml = 'proxies:\n  - {name: JP-1, type: direct}\n';
const fileA = ProfileStore.importContent(ctx, 'subA', sampleYaml);
const fileB = ProfileStore.importContent(ctx, 'subB', sampleYaml);

// New imports default to 'auto'
assert.equal(ProfileStore.getProfileRouting(ctx, fileA).strategy, 'auto');
assert.equal(ProfileStore.getProfileRouting(ctx, fileB).strategy, 'auto');

// Updating A's fixed AI node and manualOnlyProxies must not leak to B
ProfileStore.updateProfileRouting(ctx, fileA, {
  aiPolicy: { mode: 'fixed', fixedProxy: 'JP-1', serviceOverrides: { claude: 'US-Manual' } },
  manualOnlyProxies: ['US-Manual'],
});
const routingA = ProfileStore.getProfileRouting(ctx, fileA);
const routingB = ProfileStore.getProfileRouting(ctx, fileB);
assert.equal(routingA.aiPolicy.mode, 'fixed');
assert.equal(routingA.aiPolicy.fixedProxy, 'JP-1');
assert.equal(routingA.aiPolicy.serviceOverrides.claude, 'US-Manual');
assert.deepEqual(Array.from(routingA.manualOnlyProxies), ['US-Manual']);
assert.equal(routingB.aiPolicy.mode, 'auto');
assert.equal(routingB.aiPolicy.fixedProxy, undefined);
assert.deepEqual(Array.from(routingB.manualOnlyProxies), []);

// lockResolvedStrategy only locks 'auto' profiles and never overwrites explicit choices
assert.equal(ProfileStore.lockResolvedStrategy(ctx, fileA, 'smart'), true);
assert.equal(ProfileStore.getProfileRouting(ctx, fileA).strategy, 'smart');
assert.equal(ProfileStore.lockResolvedStrategy(ctx, fileA, 'original'), false);
assert.equal(ProfileStore.getProfileRouting(ctx, fileA).strategy, 'smart');

// Legacy record without strategy field reads as 'original'
const idxPath = '/wave2b/profiles-v2/index.json';
const idxObj = JSON.parse(files.get(idxPath).toString('utf8'));
delete idxObj.profiles[fileB].strategy;
files.set(idxPath, Buffer.from(JSON.stringify(idxObj), 'utf8'));
assert.equal(ProfileStore.getProfileRouting(ctx, fileB).strategy, 'original');
assert.equal(ProfileStore.lockResolvedStrategy(ctx, fileB, 'smart'), false);

// 3. Settings.directDns persistence, restartKey, and resetDirectDns()
const prefCache = new Map();
const settingsSandbox = {
  exports: {},
  require: id => id === '@kit.ArkData'
    ? { preferences: { getPreferencesSync: () => ({
        getSync: (k, fb) => prefCache.has(k) ? prefCache.get(k) : fb,
        putSync: (k, v) => prefCache.set(k, v),
        flush: async () => {},
      }) } }
    : { Logger: { info() {}, warn() {}, error() {} } },
  JSON, Object, Array, Set, Number, Error, Promise,
};
vm.runInNewContext(compile('lib/Settings.ets'), settingsSandbox);
const { Settings } = settingsSandbox.exports;

(async () => {
  const s0 = Settings.load(ctx);
  assert.deepEqual(Array.from(s0.directDns), []);
  const keyDefault = Settings.restartKey(s0);
  s0.directDns = ['https://dns.alidns.com/dns-query'];
  await Settings.save(ctx, s0, ['directDns']);
  assert.deepEqual(Array.from(Settings.load(ctx).directDns), ['https://dns.alidns.com/dns-query']);
  assert.notEqual(Settings.restartKey(Settings.load(ctx)), keyDefault);
  await Settings.resetDirectDns(ctx);
  assert.deepEqual(Array.from(Settings.load(ctx).directDns), []);
  assert.equal(Settings.restartKey(Settings.load(ctx)), keyDefault);

  // 4. CoreApi.getManagedStatus() parsing & validation + applyConfigText overrides
  const secret = 'c'.repeat(64);
  let nextResp = { responseCode: 200, result: JSON.stringify({
    strategy: 'smart',
    totalProxies: 4,
    normalAutoCount: 3,
    aiAutoCount: 1,
    aiStatus: 'fixed',
    managedGroups: ['国外流量', 'AI 出口'],
    serviceTargets: { openai: 'AI 出口', claude: 'Claude' },
  }) };
  const apiRequests = [];
  const apiSandbox = {
    exports: {},
    require: id => {
      if (id === '@kit.AbilityKit') return { application: { getApplicationContext: () => ({ createModuleContext: () => ({ filesDir: '/f' }) }) } };
      if (id === '@kit.CoreFileKit') return { fileIo: { readTextSync: () => secret } };
      if (id === '@kit.ArkTS') return { util: {} };
      if (id === './Logger') return { Logger: { info() {}, warn() {}, error() {} } };
      if (id === '@kit.NetworkKit') return {
        http: {
          RequestMethod: { GET: 'GET', PUT: 'PUT' },
          createHttp: () => ({
            request: async (url, opts) => { apiRequests.push({ url, opts }); return nextResp; },
            destroy: () => {},
          }),
        },
        webSocket: { createWebSocket: () => { throw new Error('unused'); } },
      };
      throw new Error(`unexpected ${id}`);
    },
    JSON, Object, Array, Number, Error, Promise, Uint8Array, ArrayBuffer, setTimeout, clearTimeout,
  };
  vm.runInNewContext(compile('lib/CoreApi.ets'), apiSandbox);
  const { CoreApi } = apiSandbox.exports;

  const ms = await CoreApi.getManagedStatus();
  assert.equal(ms.strategy, 'smart');
  assert.equal(ms.aiStatus, 'fixed');
  assert.equal(ms.normalAutoCount, 3);
  assert.equal(ms.serviceTargets.claude, 'Claude');
  assert.ok(apiRequests[0].url.endsWith('/ohos/managed-status'));

  nextResp = { responseCode: 200, result: JSON.stringify({ strategy: 'invalid', aiStatus: 'auto' }) };
  assert.equal(await CoreApi.getManagedStatus(), null);

  nextResp = { responseCode: 204, result: '' };
  const applyRes = await CoreApi.applyConfigText('proxies: []', '1'.repeat(32), '{"strategy":"smart"}');
  assert.equal(applyRes, 'applied');
  const sentBody = JSON.parse(apiRequests.at(-1).opts.extraData);
  assert.equal(sentBody.overrides, '{"strategy":"smart"}');
  assert.equal(sentBody.expectedSession, '1'.repeat(32));

  // 5. ManagedRouting serialization & reloadActiveProfile verification gate
  let verifiedCount = 0;
  let lockedTo = null;
  let mockApplyResult = 'applied';
  let mockManagedStatus = { strategy: 'smart', totalProxies: 2, normalAutoCount: 2, aiAutoCount: 1, aiStatus: 'auto', managedGroups: [] };
  const mrSandbox = {
    exports: {},
    require: id => {
      if (id === './CoreApi') return {
        CoreApi: {
          getManagedStatus: async () => mockManagedStatus,
          getControllerSession: async () => '2'.repeat(32),
          applyConfigText: async () => mockApplyResult,
        },
      };
      if (id === './ProfileStore') return {
        ProfileStore: {
          getActiveFile: () => 'subA.yaml',
          getCurrentContent: () => sampleYaml,
          getProfileRouting: () => ({ strategy: 'auto', aiPolicy: { mode: 'auto' }, manualOnlyProxies: ['M1'] }),
          markVerified: () => { verifiedCount++; },
          lockResolvedStrategy: (_c, _f, r) => { lockedTo = r; return true; },
        },
      };
      if (id === './Settings') return {
        Settings: {
          load: () => ({ mixedPort: 7890, logLevel: 'info', allowLan: true, mode: 'rule', logToFile: true, directDns: ['https://dns.alidns.com/dns-query'] }),
        },
      };
      if (id === './Logger') return { Logger: { info() {}, warn() {}, error() {} } };
      return {};
    },
    JSON, Object, Array, Promise,
  };
  vm.runInNewContext(compile('lib/ManagedRouting.ets'), mrSandbox);
  const { ManagedRouting } = mrSandbox.exports;

  const startup = JSON.parse(ManagedRouting.buildStartupHostSettings(
    { mixedPort: 7890, logLevel: 'info', allowLan: true, mode: 'rule', logToFile: true, directDns: ['https://dns.alidns.com/dns-query'] },
    { strategy: 'smart', aiPolicy: { mode: 'fixed', fixedProxy: 'JP-1' }, manualOnlyProxies: ['M1'] }
  ));
  assert.equal(startup.allowLan, true);
  assert.equal(startup.mixedPort, 7890);
  assert.equal(startup.strategy, 'smart');
  assert.equal(startup.aiPolicy.fixedProxy, 'JP-1');
  assert.deepEqual(Array.from(startup.directDns), ['https://dns.alidns.com/dns-query']);

  const reload = JSON.parse(ManagedRouting.buildReloadOverrides(
    { mixedPort: 7890, logLevel: 'info', allowLan: true, mode: 'rule', logToFile: true, directDns: ['https://dns.alidns.com/dns-query'] },
    { strategy: 'smart', aiPolicy: { mode: 'fixed', fixedProxy: 'JP-1' }, manualOnlyProxies: ['M1'] }
  ));
  assert.equal('allowLan' in reload, false, 'hot reload must omit allowLan');
  assert.equal('mixedPort' in reload, false, 'hot reload must omit mixedPort');
  assert.equal(reload.strategy, 'smart');
  assert.deepEqual(Array.from(reload.directDns), ['https://dns.alidns.com/dns-query']);

  // Failed reload must NOT call markVerified or lock strategy
  mockApplyResult = 'rejected';
  assert.equal(await ManagedRouting.reloadActiveProfile(ctx, 'subA.yaml'), false);
  assert.equal(verifiedCount, 0);
  assert.equal(lockedTo, null);

  // Successful reload marks verified and locks auto strategy
  mockApplyResult = 'applied';
  assert.equal(await ManagedRouting.reloadActiveProfile(ctx, 'subA.yaml'), true);
  assert.equal(verifiedCount, 1);
  assert.equal(lockedTo, 'smart');

  console.log('PASS: Wave 2B routing persistence/isolation, auto-lock, directDns, ManagedStatus, overrides & dead-code removal');
})().catch(err => {
  console.error(err);
  process.exitCode = 1;
});
