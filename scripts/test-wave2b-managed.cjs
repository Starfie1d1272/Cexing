// Smart managed routing contract:
// - ProfileStore.aiPolicy isolation, Settings cexing_settings_v1 directDns
// - ManagedRouting serial transactions with expectedSession + expectedRevision verification
// - error recovery PUT with revision, controlled single reconnect, late original request rejection
// - profile delete/rename through the same queue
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

// 1. Static checks for removed/dead APIs and new list/transport contracts.
const homeSrc = fs.readFileSync(path.join(etsRoot, 'pages/HomePage.ets'), 'utf8');
const settingsPageSrc = fs.readFileSync(path.join(etsRoot, 'pages/SettingsPage.ets'), 'utf8');
const coreApiSrc = fs.readFileSync(path.join(etsRoot, 'lib/CoreApi.ets'), 'utf8');
const managedSrc = fs.readFileSync(path.join(etsRoot, 'lib/ManagedRouting.ets'), 'utf8');
assert.ok(homeSrc.includes('TrafficWatcher'), 'HomePage uses fixed TrafficWatcher');
assert.ok(!homeSrc.includes('loadAiNodes') || !homeSrc.includes('CoreApi.getProxies'), 'online AI node list uses managed status');
assert.ok(!homeSrc.includes('preparingSmart'));
assert.ok(!homeSrc.includes('stopUnknown'));
assert.ok(!settingsPageSrc.includes("dest: 'smart'"));
assert.ok(!settingsPageSrc.includes("dest: 'override'"));
assert.ok(!coreApiSrc.includes('getVersion'));
assert.ok(!coreApiSrc.includes('ManagedStrategy'));
assert.ok(!coreApiSrc.includes('serviceTargets'));
assert.ok(!coreApiSrc.includes('StreamWatcher'));
assert.ok(!managedSrc.includes('reloadActiveProfile'));
for (const dead of ['SmartModelStatus', 'SmartGroupStatus', 'SmartStatus', 'SmartModelImport', 'getSmartStatus', 'importSmartModel', 'force=true', 'getControllerSession', 'isAlive']) {
  assert.ok(!coreApiSrc.includes(dead), `CoreApi must not contain removed symbol ${dead}`);
}

// 2. Real ProfileStore routing persistence and isolation.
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
assert.equal(routingA.aiPolicy.mode, 'fixed');
assert.equal(routingA.aiPolicy.fixedProxy, 'JP-1');
assert.equal(routingA.aiPolicy.serviceOverrides.claude, 'US-Manual');
assert.equal('manualOnlyProxies' in routingA, false);
assert.equal(ProfileStore.getProfileRouting(ctx, fileB).aiPolicy.mode, 'auto');

const idxPath = '/wave2b/profiles-v2/index-v3.json';
const idxObj = JSON.parse(files.get(idxPath).toString('utf8'));
idxObj.profiles[fileB].strategy = 'original';
idxObj.profiles[fileB].manualOnlyProxies = ['Legacy'];
files.set(idxPath, Buffer.from(JSON.stringify(idxObj), 'utf8'));
assert.equal(ProfileStore.getProfileRouting(ctx, fileB).aiPolicy.mode, 'auto');
assert.equal('manualOnlyProxies' in ProfileStore.getProfileRouting(ctx, fileB), false);

// 3. Settings.directDns persistence/restartKey under cexing_settings_v1.
const prefCache = new Map();
let prefName = '';
const settingsSandbox = {
  exports: {},
  require: id => id === '@kit.ArkData'
    ? { preferences: { getPreferencesSync: (_ctx, options) => { prefName = options.name; return {
        getSync: (k, fb) => prefCache.has(k) ? prefCache.get(k) : fb,
        putSync: (k, v) => prefCache.set(k, v),
        flush: async () => {},
      }; } } }
    : { Logger: { info() {}, warn() {}, error() {} } },
  JSON, Object, Array, Set, Number, Error, Promise,
};
vm.runInNewContext(compile('lib/Settings.ets'), settingsSandbox);
const { Settings } = settingsSandbox.exports;
const s0 = Settings.load(ctx);
assert.equal(prefName, 'cexing_settings_v1');
assert.deepEqual(Array.from(s0.directDns), []);
const keyDefault = Settings.restartKey(s0);
s0.directDns = ['https://dns.alidns.com/dns-query'];
await Settings.save(ctx, s0, ['directDns']);
assert.deepEqual(Array.from(Settings.load(ctx).directDns), ['https://dns.alidns.com/dns-query']);
assert.notEqual(Settings.restartKey(Settings.load(ctx)), keyDefault);
await Settings.resetDirectDns(ctx);
assert.deepEqual(Array.from(Settings.load(ctx).directDns), []);
assert.equal(Settings.restartKey(Settings.load(ctx)), keyDefault);

// 4. ManagedRouting serial queue and revisioned transaction contract.
const digestOf = (content, overrides) => crypto.createHash('sha256').update(content + '\n--cexing-overrides--\n' + overrides).digest('hex');
const fileAContent = sampleYaml.replace('JP-1', 'A1');
const fileBContent = sampleYaml.replace('JP-1', 'B1');
let snapCounter = 0;
function makeRecord(content) {
  const id = `snap-${++snapCounter}`;
  return { currentId: id, lkgId: '', verifiedSnapshot: '', contents: new Map([[id, content]]) };
}
const store = {
  active: fileA,
  records: new Map([[fileA, makeRecord(fileAContent)], [fileB, makeRecord(fileBContent)]]),
  routing: new Map([[fileA, { aiPolicy: { mode: 'auto' } }], [fileB, { aiPolicy: { mode: 'auto' } }]]),
  origins: new Map([[fileA, ''], [fileB, 'https://example.invalid/sub']]),
  names: new Map([[fileA, 'subA'], [fileB, 'subB']]),
  verified: new Set(),
  failActive: false,
  failRouting: false,
  getActiveFile: () => store.active,
  getOrigin: (_c, file) => store.origins.get(file) ?? '',
  list: () => Array.from(store.records.keys()).map(file => ({ file, name: store.names.get(file) ?? file })),
  renameProfile: (_c, file, newName) => {
    const target = newName.trim().replace(/\.(yaml|yml)$/i, '');
    store.names.set(file, target);
    return file;
  },
  deleteProfile: async (_c, file) => {
    store.records.delete(file);
    store.routing.delete(file);
    if (store.active === file) store.active = '';
  },
  setActive: (_c, file) => { if (store.failActive) throw new Error('disk'); store.active = file; },
  getSnapshotRefs: (_c, file) => {
    const rec = store.records.get(file);
    return rec ? { currentId: rec.currentId, lkgId: rec.lkgId } : { currentId: '', lkgId: '' };
  },
  getSnapshotContent: (_c, id) => {
    for (const rec of store.records.values()) {
      if (rec.contents.has(id)) return rec.contents.get(id);
    }
    return null;
  },
  getCurrentContent: (_c, file) => {
    const rec = store.records.get(file);
    return rec ? rec.contents.get(rec.currentId) : null;
  },
  getProfileRouting: (_c, file) => JSON.parse(JSON.stringify(store.routing.get(file))),
  updateProfileRouting: (_c, file, patch) => {
    if (store.failRouting) throw new Error('disk');
    const cur = store.routing.get(file);
    if (patch.aiPolicy !== undefined) cur.aiPolicy = JSON.parse(JSON.stringify(patch.aiPolicy));
    return JSON.parse(JSON.stringify(cur));
  },
  markVerifiedContent: (_c, file, snapshotId) => {
    const rec = store.records.get(file);
    if (!rec || !rec.contents.has(snapshotId)) return false;
    rec.verifiedSnapshot = snapshotId;
    if (!rec.lkgId) rec.lkgId = snapshotId;
    if (rec.verifiedSnapshot === rec.currentId) store.verified.add(file); else store.verified.delete(file);
    return true;
  },
  commitDownloaded: (_c, file, candidate) => {
    const rec = store.records.get(file);
    const id = `snap-${++snapCounter}`;
    rec.contents.set(id, candidate.content);
    rec.currentId = id;
    rec.verifiedSnapshot = '';
    store.verified.delete(file);
  },
  commitVerifiedCandidate: (_c, file, candidate, expectedCurrent) => {
    const rec = store.records.get(file);
    if (!rec || rec.currentId !== expectedCurrent) return false;
    const id = `snap-${++snapCounter}`;
    rec.contents.set(id, candidate.content);
    const previous = rec.verifiedSnapshot !== '' ? rec.verifiedSnapshot : '';
    rec.lkgId = previous !== '' ? previous : id;
    rec.currentId = id;
    rec.verifiedSnapshot = id;
    store.verified.add(file);
    return true;
  },
  downloadResult: { content: 'proxies:\n  - {name: JP-2, type: direct}\n', meta: { origin: 'https://example.invalid/sub', sub: { upload: 0, download: 0, total: 0, expire: 0 }, updatedAt: 5 } },
  downloadFromOrigin: async () => JSON.parse(JSON.stringify(store.downloadResult)),
};

let activeState = { status: 'active', session: 's'.repeat(32), configDigest: digestOf(fileAContent,
  ManagedRoutingOverrides()), configRevision: 0 };
function ManagedRoutingOverrides() { return ''; }
let applyCalls = [];
let applyMode = 'normal';
let inflight = 0, maxInflight = 0;
let gate = null;
let latePending = null;
let reconnectCalls = 0;
let epoch = 0;
function simulateApply(content, session, revision, overrides) {
  if (activeState.status !== 'active' || session !== activeState.session || revision !== activeState.configRevision) {
    return 'rejected';
  }
  activeState = { ...activeState, configRevision: revision + 1, configDigest: digestOf(content, overrides) };
  return 'applied';
}
const managedCore = {
  getSessionState: async () => ({ ...activeState }),
  configurationIdentity: async (content, overrides) => digestOf(content, overrides),
  applyConfigText: async (content, session, revision, overrides) => {
    applyCalls.push({ content, session, revision, overrides });
    inflight++; maxInflight = Math.max(maxInflight, inflight);
    if (gate !== null) { const current = gate; await current.promise; }
    inflight--;
    if (applyMode === 'reject') return 'rejected';
    if (applyMode === 'defer') {
      applyMode = 'normal';
      latePending = () => simulateApply(content, session, revision, overrides);
      return 'unknown';
    }
    if (applyMode === 'unknown') { applyMode = 'normal'; return 'unknown'; }
    return simulateApply(content, session, revision, overrides);
  },
};
const settingsForRouting = {
  mixedPort: 7890, logLevel: 'info', allowLan: true, mode: 'rule', logToFile: true, ipv6: true,
  directDns: [' https://dns.alidns.com/dns-query ', 'https://dns.alidns.com/dns-query']
};
const mrSandbox = {
  exports: {},
  require: id => {
    if (id === './CoreApi') return { CoreApi: managedCore };
    if (id === './ProfileStore') return { ProfileStore: store };
    if (id === './Settings') return { Settings: { load: () => JSON.parse(JSON.stringify(settingsForRouting)) } };
    if (id === './Logger') return { Logger: { info() {}, warn() {}, error() {} } };
    return {};
  },
  JSON, Object, Array, Promise, Map, Number, Math, Date,
  AppStorage: { setOrCreate: (key) => { if (key === 'managedStatusEpoch') epoch++; } },
};
vm.runInNewContext(compile('lib/ManagedRouting.ets'), mrSandbox);
const { ManagedRouting } = mrSandbox.exports;
ManagedRouting.bindVpnState(() => 2);
ManagedRouting.bindReconnect(() => { reconnectCalls++; });

assert.equal(ManagedRouting.normalizeDirectDnsList(settingsForRouting.directDns).length, 1);
const settings = { mixedPort: 7890, logLevel: 'info', allowLan: true, mode: 'rule', logToFile: true, ipv6: true,
  directDns: ['https://dns.alidns.com/dns-query'] };
const routing = { aiPolicy: { mode: 'fixed', fixedProxy: 'JP-1' } };
const startup = JSON.parse(ManagedRouting.buildStartupHostSettings(settings, routing));
assert.equal(startup.allowLan, true);
assert.equal(startup.mixedPort, 7890);
assert.equal(startup.ipv6, true);
assert.equal(startup.aiPolicy.fixedProxy, 'JP-1');
assert.deepEqual(Array.from(startup.directDns), ['https://dns.alidns.com/dns-query']);
assert.equal('strategy' in startup, false);
const reload = JSON.parse(ManagedRouting.buildReloadOverrides(settings, routing));
assert.equal('allowLan' in reload, false, 'hot reload must omit allowLan');
assert.equal('mixedPort' in reload, false, 'hot reload must omit mixedPort');
assert.equal('ipv6' in reload, false, 'ipv6 is startup-only');
assert.equal('strategy' in reload, false);
assert.deepEqual(Array.from(reload.directDns), ['https://dns.alidns.com/dns-query']);

const settingsSnapshot = { ...settings };
const overridesA = ManagedRouting.buildReloadOverrides(settingsSnapshot, store.routing.get(fileA));
activeState.configDigest = digestOf(fileAContent, overridesA);

// Rejected reload keeps active profile and verification.
applyMode = 'reject';
assert.equal(await ManagedRouting.activateProfile(ctx, fileB), 'rejected');
assert.equal(store.active, fileA);
assert.equal(applyCalls.at(-1).revision, 0);
assert.equal(applyCalls.at(-1).session, 's'.repeat(32));

// Applied activation commits profile verification by snapshot ID with expectedRevision.
applyMode = 'normal';
assert.equal(await ManagedRouting.activateProfile(ctx, fileB), 'applied');
assert.equal(store.active, fileB);
assert.equal(store.verified.has(fileB), true);
assert.equal(applyCalls.at(-1).revision, activeState.configRevision - 1);
assert.ok(epoch >= 1);

// Unknown transport result triggers one recovery PUT with current revision; no reconnect.
const callsBeforeUnknown = applyCalls.length;
applyMode = 'unknown';
assert.equal(await ManagedRouting.activateProfile(ctx, fileA), 'rejected');
const recoveryCalls = applyCalls.slice(callsBeforeUnknown);
assert.equal(recoveryCalls.length, 2, 'unknown apply performs one recovery PUT');
assert.equal(recoveryCalls[1].content, fileBContent, 'recovery restores last saved snapshot');
assert.equal(recoveryCalls[1].revision, recoveryCalls[0].revision, 'recovery uses current revision after no-op unknown');
assert.equal(store.active, fileB);
assert.equal(reconnectCalls, 0);

// Late original request with stale revision is rejected after recovery advanced revision.
applyMode = 'normal';
const revBeforeDefer = activeState.configRevision;
applyMode = 'defer';
assert.equal(await ManagedRouting.activateProfile(ctx, fileA), 'rejected');
assert.equal(latePending !== null, true);
assert.equal(activeState.configRevision, revBeforeDefer + 1, 'recovery applied saved snapshot');
assert.equal(activeState.configDigest, digestOf(fileBContent, ManagedRouting.buildReloadOverrides(settingsSnapshot, store.routing.get(fileB))));
const staleResult = latePending();
latePending = null;
assert.equal(staleResult, 'rejected', 'late original request cannot apply with stale revision');
assert.equal(store.active, fileB);
assert.equal(activeState.configDigest, digestOf(fileBContent, ManagedRouting.buildReloadOverrides(settingsSnapshot, store.routing.get(fileB))));

// Disk failure on commit restores saved snapshot via recovery PUT and reports rejected.
store.failActive = true;
const revBeforeDiskFail = activeState.configRevision;
assert.equal(await ManagedRouting.activateProfile(ctx, fileA), 'rejected');
store.failActive = false;
assert.equal(store.active, fileB);
assert.equal(activeState.configRevision, revBeforeDiskFail + 2, 'candidate apply + recovery apply');
assert.equal(activeState.configDigest, digestOf(fileBContent, ManagedRouting.buildReloadOverrides(settingsSnapshot, store.routing.get(fileB))));
assert.equal(reconnectCalls, 0);

// Recovery failure triggers exactly one controlled reconnect; subsequent success adds none.
let recoveryAttempts = 0;
const originalApply = managedCore.applyConfigText;
managedCore.applyConfigText = async (...args) => {
  recoveryAttempts++;
  if (recoveryAttempts === 2) return 'rejected';
  return await originalApply(...args);
};
store.failRouting = true;
assert.equal(await ManagedRouting.updateAiPolicy(ctx, fileA, { mode: 'fixed', fixedProxy: 'Bad' }), 'unknown');
store.failRouting = false;
managedCore.applyConfigText = originalApply;
assert.equal(reconnectCalls, 1, 'failed recovery performs one controlled reconnect');
assert.equal(store.routing.get(fileA).aiPolicy.mode, 'auto');
assert.equal(await ManagedRouting.updateAiPolicy(ctx, fileA, { mode: 'fixed', fixedProxy: 'JP-1' }), 'applied');
assert.equal(reconnectCalls, 1, 'successful transaction does not reconnect');
assert.equal(store.routing.get(fileA).aiPolicy.fixedProxy, 'JP-1');

// AI policy reject/apply and serialization.
applyMode = 'reject';
assert.equal(await ManagedRouting.updateAiPolicy(ctx, fileA, { mode: 'fixed', fixedProxy: 'Bad' }), 'rejected');
assert.equal(store.routing.get(fileA).aiPolicy.fixedProxy, 'JP-1');
applyMode = 'normal';
let releaseGate;
gate = { promise: new Promise(resolve => { releaseGate = () => { gate = null; resolve(); }; }) };
const a = ManagedRouting.updateAiPolicy(ctx, fileA, { mode: 'fixed', fixedProxy: 'JP-1' });
const b = ManagedRouting.activateProfile(ctx, fileB);
await new Promise(resolve => setImmediate(resolve));
assert.equal(maxInflight, 1, 'ManagedRouting operations serialize before core apply');
releaseGate();
await Promise.all([a, b]);
assert.equal(maxInflight, 1);
assert.equal(store.active, fileB);

// Subscription update success commits candidate and moves LKG to previous verified snapshot.
store.records.set(fileB, makeRecord('proxies:\n  - {name: OLD, type: direct}\n'));
const bRec = store.records.get(fileB);
store.markVerifiedContent(ctx, fileB, bRec.currentId);
const oldSnapshotId = bRec.currentId;
const overridesB = ManagedRouting.buildReloadOverrides(settingsSnapshot, store.routing.get(fileB));
activeState = { status: 'active', session: 's'.repeat(32), configDigest: digestOf(store.getCurrentContent(ctx, fileB), overridesB), configRevision: activeState.configRevision };
applyMode = 'reject';
assert.equal(await ManagedRouting.updateProfileFromOrigin(ctx, fileB), 'rejected');
assert.ok(store.getCurrentContent(ctx, fileB).includes('OLD'));
applyMode = 'normal';
assert.equal(await ManagedRouting.updateProfileFromOrigin(ctx, fileB), 'applied');
assert.ok(store.getCurrentContent(ctx, fileB).includes('JP-2'));
const newRec = store.records.get(fileB);
assert.equal(newRec.lkgId, oldSnapshotId, 'LKG points to previous verified snapshot');
assert.equal(store.verified.has(fileB), true);

// Late subscription commit conflict restores saved snapshot and rejects.
applyMode = 'normal';
store.downloadResult = { content: 'proxies:\n  - {name: NEWER, type: direct}\n', meta: { origin: 'https://example.invalid/sub', sub: { upload: 0, download: 0, total: 0, expire: 0 }, updatedAt: 6 } };
const originalCommitVerified = store.commitVerifiedCandidate;
store.commitVerifiedCandidate = () => false;
const currentBeforeLate = store.getCurrentContent(ctx, fileB);
assert.equal(await ManagedRouting.updateProfileFromOrigin(ctx, fileB), 'rejected');
store.commitVerifiedCandidate = originalCommitVerified;
assert.equal(store.getCurrentContent(ctx, fileB), currentBeforeLate, 'late commit conflict does not overwrite newer content');
assert.equal(activeState.configDigest, digestOf(currentBeforeLate, ManagedRouting.buildReloadOverrides(settingsSnapshot, store.routing.get(fileB))));

// Offline activation updates selection without runtime; offline subscription update unverified.
ManagedRouting.bindVpnState(() => 0);
activeState = { status: 'inactive', session: '', configDigest: '', configRevision: 0 };
assert.equal(await ManagedRouting.activateProfile(ctx, fileA), 'applied');
assert.equal(store.active, fileA);
const preOfflineB = store.records.get(fileB);
const lkgBeforeOffline = preOfflineB.lkgId;
store.downloadResult = { content: 'proxies:\n  - {name: OFF, type: direct}\n', meta: { origin: 'https://example.invalid/sub', sub: { upload: 0, download: 0, total: 0, expire: 0 }, updatedAt: 7 } };
assert.equal(await ManagedRouting.updateProfileFromOrigin(ctx, fileB), 'applied');
assert.ok(store.getCurrentContent(ctx, fileB).includes('OFF'));
assert.equal(store.records.get(fileB).lkgId, lkgBeforeOffline, 'offline update keeps original LKG');
assert.equal(store.verified.has(fileB), false);
store.downloadResult = { content: 'proxies:\n  - {name: OFF2, type: direct}\n', meta: { origin: 'https://example.invalid/sub', sub: { upload: 0, download: 0, total: 0, expire: 0 }, updatedAt: 8 } };
assert.equal(await ManagedRouting.updateProfileFromOrigin(ctx, fileB, undefined, false), 'rejected');
assert.ok(store.getCurrentContent(ctx, fileB).includes('OFF'));

// Delete and rename route through the shared queue; stable ID preserved.
const renamed = await ManagedRouting.renameProfile(ctx, fileB, 'renamed.yaml');
assert.equal(renamed, 'renamed');
assert.equal(store.active, fileA);
assert.equal(await ManagedRouting.deleteProfile(ctx, fileA), true);
assert.equal(store.active, '');
assert.equal(await ManagedRouting.renameProfile(ctx, fileB, 'again'), 'again');

console.log('PASS: revisioned serial transactions, recovery PUT, controlled reconnect, late-request safety and queued profile edits');
})().catch(err => {
  console.error(err);
  process.exitCode = 1;
});
