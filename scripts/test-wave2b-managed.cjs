// Smart managed routing contract:
// - ProfileStore.aiPolicy isolation and removal of manualOnlyProxies
// - Settings.directDns persistence/restartKey
// - ManagedRouting shared startup/reload serialization
// - Online transaction: expectedSession + config digest timeout verification, commit only on applied
// - Activation/AI/subscription update LKG and late-result safety
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require('./ci/transpile-arkts.cjs');

const root = path.resolve(__dirname, '..');
const etsRoot = path.join(root, 'cexing/entry/src/main/ets');

function compile(relPath) {
  const src = fs.readFileSync(path.join(etsRoot, relPath), 'utf8');
  return ts.transpileModule(src, { compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 } }).outputText;
}

// 1. Static checks for removed/dead APIs.
const homeSrc = fs.readFileSync(path.join(etsRoot, 'pages/HomePage.ets'), 'utf8');
const settingsPageSrc = fs.readFileSync(path.join(etsRoot, 'pages/SettingsPage.ets'), 'utf8');
const coreApiSrc = fs.readFileSync(path.join(etsRoot, 'lib/CoreApi.ets'), 'utf8');
assert.ok(homeSrc.includes("name: 'traffic'"), 'HomePage must push restored traffic route');
assert.ok(!homeSrc.includes('preparingSmart'));
assert.ok(!homeSrc.includes('stopUnknown'));
assert.ok(!settingsPageSrc.includes("dest: 'smart'"));
assert.ok(!settingsPageSrc.includes("dest: 'override'"));
for (const dead of ['SmartModelStatus', 'SmartGroupStatus', 'SmartStatus', 'SmartModelImport', 'getSmartStatus', 'importSmartModel', 'force=true', 'getControllerSession', 'isAlive']) {
  assert.ok(!coreApiSrc.includes(dead), `CoreApi must not contain removed symbol ${dead}`);
}

// 2. Real ProfileStore routing persistence and isolation (legacy manualOnly ignored).
const files = new Map(), dirs = new Set(), fds = new Map();
let nextFd = 1, uuid = 0;
const exactBytes = s => { const b = Buffer.from(s, 'utf8'); const out = new Uint8Array(b.length); out.set(b); return out; };
const io = {
  OpenMode: { READ_WRITE: 1, CREATE: 2, TRUNC: 4 },
  accessSync: p => files.has(p) || dirs.has(p),
  mkdirSync: p => dirs.add(p),
  openSync: p => { const fd = nextFd++; fds.set(fd, { path: p, chunks: [] }); return { fd }; },
  writeSync: (fd, buf) => { const entry = fds.get(fd); entry.chunks.push(Buffer.from(buf)); return buf.byteLength; },
  fsyncSync: () => {},
  closeSync: f => { const entry = fds.get(f.fd); fds.delete(f.fd); files.set(entry.path, Buffer.concat(entry.chunks)); },
  open: async p => { const fd = nextFd++; fds.set(fd, { path: p, chunks: [] }); return { fd }; },
  write: async (fd, buf) => { const entry = fds.get(fd); entry.chunks.push(Buffer.from(buf)); return buf.byteLength; },
  fsync: async () => {},
  close: async f => { const entry = fds.get(f.fd); fds.delete(f.fd); files.set(entry.path, Buffer.concat(entry.chunks)); },
  moveFileSync: (from, to) => { files.set(to, files.get(from)); files.delete(from); },
  readTextSync: p => files.get(p).toString('utf8'),
  unlinkSync: p => files.delete(p),
  unlink: async p => files.delete(p),
};
const storeModules = {
  '@kit.CoreFileKit': { fileIo: io },
  '@kit.NetworkKit': { http: { createHttp: () => { throw new Error('unused'); } } },
  '@kit.AbilityKit': { bundleManager: { BundleFlag: { GET_BUNDLE_INFO_DEFAULT: 0 }, getBundleInfoForSelfSync: () => ({ versionName: '0.0.0' }) } },
  '@kit.ArkTS': { util: {
    generateRandomUUID: () => `uuid-${++uuid}`,
    TextEncoder: { create: () => ({ encodeInto: exactBytes }) },
    TextDecoder: { create: () => ({ decodeToString: b => Buffer.from(b).toString('utf8') }) },
  } },
  './Logger': { Logger: { info: () => {}, warn: () => {}, error: () => {} } },
  './SubscriptionInfo': { SubscriptionInfo: { parse: () => ({ upload: 0, download: 0, total: 0, expire: 0 }) } },
  './ImportFailure': { ImportFailure: class extends Error {}, ImportFailures: { from: e => e, http: c => new Error(`HTTP ${c}`) } },
  './ProfileName': { suggestProfileName: (_h, f) => f, profileNameFromUrl: (_u, f) => f },
  './BoundedFileReader': { IMPORT_CONFIG_BYTES: 16 * 1024 * 1024, CORE_CONFIG_BYTES: 16 * 1024 * 1024,
    BoundedFileReader: { checkConfigSize: () => {} } },
};
const storeSandbox = { exports: {}, require: id => storeModules[id], console, Buffer, Uint8Array, Date, JSON, Object, Number, Error, Array, Promise };
vm.runInNewContext(compile('lib/ProfileStore.ets'), storeSandbox);
const { ProfileStore } = storeSandbox.exports;

(async () => {
const ctx = { filesDir: '/wave2b' };
const sampleYaml = 'proxies:\n  - {name: JP-1, type: direct}\n';
const fileA = await ProfileStore.importContentAsync(ctx, 'subA', sampleYaml);
const fileB = await ProfileStore.importContentAsync(ctx, 'subB', sampleYaml);

assert.equal(ProfileStore.getProfileRouting(ctx, fileA).aiPolicy.mode, 'auto');
assert.equal('manualOnlyProxies' in ProfileStore.getProfileRouting(ctx, fileA), false);
ProfileStore.updateProfileRouting(ctx, fileA, {
  aiPolicy: { mode: 'fixed', fixedProxy: 'JP-1', serviceOverrides: { claude: 'US-Manual' } },
});
const routingA = ProfileStore.getProfileRouting(ctx, fileA);
const routingB = ProfileStore.getProfileRouting(ctx, fileB);
assert.equal(routingA.aiPolicy.mode, 'fixed');
assert.equal(routingA.aiPolicy.fixedProxy, 'JP-1');
assert.equal(routingA.aiPolicy.serviceOverrides.claude, 'US-Manual');
assert.equal('manualOnlyProxies' in routingA, false);
assert.equal(routingB.aiPolicy.mode, 'auto');
assert.equal('manualOnlyProxies' in routingB, false);

// Legacy fields in index.json are ignored and never re-emitted.
const idxPath = '/wave2b/profiles-v2/index.json';
const idxObj = JSON.parse(files.get(idxPath).toString('utf8'));
idxObj.profiles[fileB].strategy = 'original';
idxObj.profiles[fileB].manualOnlyProxies = ['Legacy'];
files.set(idxPath, Buffer.from(JSON.stringify(idxObj), 'utf8'));
assert.equal(ProfileStore.getProfileRouting(ctx, fileB).aiPolicy.mode, 'auto');
assert.equal('manualOnlyProxies' in ProfileStore.getProfileRouting(ctx, fileB), false);

// 3. Settings.directDns persistence/restartKey.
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

// 4. ManagedRouting serial queue and transaction contract.
let activeState = { status: 'active', session: 's'.repeat(32), configDigest: 'd'.repeat(64) };
let applyResult = 'applied';
let applyCalls = [];
let digestMap = new Map();
let inflight = 0, maxInflight = 0;
let applyGate = null;
const store = {
  active: fileA,
  files: new Map([[fileA, sampleYaml], [fileB, sampleYaml]]),
  routing: new Map([[fileA, { aiPolicy: { mode: 'auto' } }], [fileB, { aiPolicy: { mode: 'auto' } }]]),
  verified: new Set(), lkg: new Map(),
  getActiveFile: () => store.active,
  setActive: (_c, file) => { store.active = file; },
  getCurrentContent: (_c, file) => store.files.has(file) ? store.files.get(file) : null,
  getProfileRouting: (_c, file) => JSON.parse(JSON.stringify(store.routing.get(file))),
  updateProfileRouting: (_c, file, patch) => {
    const cur = store.routing.get(file);
    if (patch.aiPolicy !== undefined) cur.aiPolicy = JSON.parse(JSON.stringify(patch.aiPolicy));
    return JSON.parse(JSON.stringify(cur));
  },
  markVerifiedContent: (_c, file, content) => {
    store.lkg.set(file, content);
    if (store.files.get(file) === content) store.verified.add(file); else store.verified.delete(file);
    return true;
  },
  updateProfileRoutingRaw: null,
  commitDownloaded: (_c, file, candidate) => {
    if (store.verified.has(file)) store.lkg.set(file, store.files.get(file));
    store.files.set(file, candidate.content);
    store.verified.delete(file);
  },
  commitVerifiedCandidate: (_c, file, candidate, expected) => {
    if (store.files.get(file) !== expected) return false;
    store.files.set(file, candidate.content);
    store.lkg.set(file, candidate.content);
    store.verified.add(file);
    return true;
  },
  downloadFromOrigin: async () => ({ content: 'proxies:\n  - {name: JP-2, type: direct}\n', meta: { origin: '', sub: { upload: 0, download: 0, total: 0, expire: 0 }, updatedAt: 5 } }),
};
const digestOf = (content, overrides) => crypto.createHash('sha256').update(content + '\n--cexing-overrides--\n' + overrides).digest('hex');
const managedCore = {
  getSessionState: async () => activeState,
  configurationIdentity: async (content, overrides) => digestOf(content, overrides),
  applyConfigText: async (content, session, overrides) => {
    applyCalls.push({ content, session, overrides });
    inflight++; maxInflight = Math.max(maxInflight, inflight);
    if (applyGate !== null) await applyGate;
    inflight--;
    const result = applyResult;
    if (result === 'applied') {
      digestMap.set(digestOf(content, overrides), true);
      activeState = { ...activeState, configDigest: digestOf(content, overrides) };
    }
    return result;
  },
};
const mrSandbox = {
  exports: {},
  require: id => {
    if (id === './CoreApi') return { CoreApi: managedCore };
    if (id === './ProfileStore') return { ProfileStore: store };
    if (id === './Settings') return { Settings: { load: () => ({
      mixedPort: 7890, logLevel: 'info', allowLan: true, mode: 'rule', logToFile: true,
      directDns: [' https://dns.alidns.com/dns-query ', 'https://dns.alidns.com/dns-query']
    }) } };
    if (id === './Logger') return { Logger: { info() {}, warn() {}, error() {} } };
    return {};
  },
  JSON, Object, Array, Promise, AppStorage: { setOrCreate() {} }, Map, Number, Math,
};
vm.runInNewContext(compile('lib/ManagedRouting.ets'), mrSandbox);
const { ManagedRouting } = mrSandbox.exports;
ManagedRouting.bindVpnState(() => 2);

const settings = { mixedPort: 7890, logLevel: 'info', allowLan: true, mode: 'rule', logToFile: true,
  directDns: ['https://dns.alidns.com/dns-query'] };
const routing = { aiPolicy: { mode: 'fixed', fixedProxy: 'JP-1' } };
const startup = JSON.parse(ManagedRouting.buildStartupHostSettings(settings, routing));
assert.equal(startup.allowLan, true);
assert.equal(startup.mixedPort, 7890);
assert.equal(startup.aiPolicy.fixedProxy, 'JP-1');
assert.deepEqual(Array.from(startup.directDns), ['https://dns.alidns.com/dns-query']);
assert.equal('strategy' in startup, false);
const reload = JSON.parse(ManagedRouting.buildReloadOverrides(settings, routing));
assert.equal('allowLan' in reload, false, 'hot reload must omit allowLan');
assert.equal('mixedPort' in reload, false, 'hot reload must omit mixedPort');
assert.equal('strategy' in reload, false);
assert.deepEqual(Array.from(reload.directDns), ['https://dns.alidns.com/dns-query']);

// Rejected reload keeps current verification/LKG and active profile.
applyResult = 'rejected';
assert.equal(await ManagedRouting.reloadActiveProfile(ctx, fileA), false);
assert.equal(applyCalls.at(-1).session, 's'.repeat(32));
assert.equal(store.verified.has(fileA), false);

// Applied reload marks actually verified content.
applyResult = 'applied';
assert.equal(await ManagedRouting.reloadActiveProfile(ctx, fileA), true);
assert.equal(store.verified.has(fileA), true);
assert.equal(store.lkg.get(fileA), sampleYaml);

// Timeout (unknown) is verified by active session + config digest without resending.
const contentForVerify = store.files.get(fileA);
const overridesForVerify = ManagedRouting.buildReloadOverrides(settings, store.routing.get(fileA));
const digestForVerify = digestOf(contentForVerify, overridesForVerify);
let sessionCalls = 0;
const originalGetState = managedCore.getSessionState;
managedCore.applyConfigText = async () => 'unknown';
managedCore.getSessionState = async () => {
  sessionCalls++;
  return sessionCalls === 1
    ? { status: 'active', session: 's'.repeat(32), configDigest: 'old' }
    : { status: 'active', session: 's'.repeat(32), configDigest: digestForVerify };
};
assert.equal(await ManagedRouting.reloadActiveProfile(ctx, fileA), true, 'unknown confirmed by matching digest');
// Same timeout but digest mismatch -> rejected, no verification commit.
store.verified.delete(fileA);
managedCore.getSessionState = async () => {
  sessionCalls++;
  return sessionCalls <= 1
    ? { status: 'active', session: 's'.repeat(32), configDigest: 'old' }
    : { status: 'active', session: 's'.repeat(32), configDigest: 'different' };
};
assert.equal(await ManagedRouting.reloadActiveProfile(ctx, fileA), false, 'digest mismatch must not commit');
assert.equal(store.verified.has(fileA), false);
// Restore managed core for serialization tests.
managedCore.getSessionState = originalGetState;
managedCore.applyConfigText = async (content, session, overrides) => {
  applyCalls.push({ content, session, overrides });
  inflight++; maxInflight = Math.max(maxInflight, inflight);
  if (applyGate !== null) await applyGate;
  inflight--;
  if (applyResult === 'applied') {
    activeState = { ...activeState, configDigest: digestOf(content, overrides) };
  }
  return applyResult;
};

// AI policy rejected keeps old; applied commits only after reload; concurrent calls serialize.
applyResult = 'rejected';
assert.equal(await ManagedRouting.updateAiPolicy(ctx, fileA, { mode: 'fixed', fixedProxy: 'Bad' }), 'rejected');
assert.equal(store.routing.get(fileA).aiPolicy.mode, 'auto');
applyResult = 'applied';
assert.equal(await ManagedRouting.updateAiPolicy(ctx, fileA, { mode: 'fixed', fixedProxy: 'JP-1' }), 'applied');
assert.equal(store.routing.get(fileA).aiPolicy.fixedProxy, 'JP-1');

// Activation online: rejected keeps previous active; applied switches both runtime and preference.
applyResult = 'rejected';
assert.equal(await ManagedRouting.activateProfile(ctx, fileB), 'rejected');
assert.equal(store.active, fileA);
applyResult = 'applied';
assert.equal(await ManagedRouting.activateProfile(ctx, fileB), 'applied');
assert.equal(store.active, fileB);
assert.equal(store.verified.has(fileB), true);

// Subscription update success commits candidate and LKG; rejection keeps old snapshot/LKG.
store.files.set(fileB, 'proxies:\n  - {name: OLD, type: direct}\n');
store.lkg.set(fileB, 'proxies:\n  - {name: OLD, type: direct}\n');
store.verified.add(fileB);
applyResult = 'rejected';
assert.equal(await ManagedRouting.updateProfileFromOrigin(ctx, fileB), 'rejected');
assert.ok(store.files.get(fileB).includes('OLD'));
assert.ok(store.lkg.get(fileB).includes('OLD'));
applyResult = 'applied';
assert.equal(await ManagedRouting.updateProfileFromOrigin(ctx, fileB), 'applied');
assert.ok(store.files.get(fileB).includes('JP-2'));
assert.ok(store.lkg.get(fileB).includes('JP-2'));

// Late result cannot overwrite newer content.
let releaseGate;
applyGate = new Promise(resolve => { releaseGate = () => { applyGate = null; resolve(); }; });
applyResult = 'applied';
const pendingUpdate = ManagedRouting.updateProfileFromOrigin(ctx, fileB);
await new Promise(resolve => setImmediate(resolve));
store.files.set(fileB, 'proxies:\n  - {name: NEWER, type: direct}\n');
releaseGate();
assert.equal(await pendingUpdate, 'rejected');
assert.ok(store.files.get(fileB).includes('NEWER'), 'late verified result must not overwrite newer content');

// Serial queue: two operations never run apply concurrently.
applyGate = null;
maxInflight = 0;
const a = ManagedRouting.updateAiPolicy(ctx, fileB, { mode: 'auto' });
const b = ManagedRouting.reloadActiveProfile(ctx, fileB);
await Promise.all([a, b]);
assert.equal(maxInflight, 1, 'ManagedRouting operations are serialized');

// Offline activation records selection without touching runtime.
ManagedRouting.bindVpnState(() => 0);
activeState = { status: 'inactive', session: '', configDigest: '' };
assert.equal(await ManagedRouting.activateProfile(ctx, fileA), 'applied');
assert.equal(store.active, fileA);

console.log('PASS: Smart routing serial transactions, startup/reload merge, digest timeout verification and late-result safety');
})().catch(err => {
  console.error(err);
  process.exitCode = 1;
});
