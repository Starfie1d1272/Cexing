// Wave 1A contract checks for isolated profiles-v2 storage and zero UI libentry.so dependency.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { transpileModule } = require('./ci/transpile-arkts.cjs');

const root = path.resolve(__dirname, '..');

// 1. UI layer must have zero libentry.so imports; only VPN extension may import it.
function walkEts(dir) {
  const out = [];
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) out.push(...walkEts(full));
    else if (entry.name.endsWith('.ets')) out.push(full);
  }
  return out;
}
const etsRoot = path.join(root, 'cexing/entry/src/main/ets');
const libentryImports = walkEts(etsRoot)
  .filter(f => /^import\s+.*['"]libentry\.so['"]/m.test(fs.readFileSync(f, 'utf8')))
  .map(f => path.relative(root, f));
assert.deepEqual(libentryImports, ['cexing/entry/src/main/ets/vpnability/CexingVpnAbility.ets']);

// 2. ProfileStore v2 stores exclusively under filesDir/profiles-v2/, never reads legacy profiles/.
const files = new Map();
const dirs = new Set();
const fds = new Map();
let nextFd = 1;
let uuid = 0;
const exactBytes = s => {
  const b = Buffer.from(s, 'utf8');
  const out = new Uint8Array(b.length);
  out.set(b);
  return out;
};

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

const modules = {
  '@kit.CoreFileKit': { fileIo: io },
  '@kit.NetworkKit': { http: { createHttp: () => { throw new Error('unused'); } } },
  '@kit.AbilityKit': { bundleManager: { BundleFlag: { GET_BUNDLE_INFO_DEFAULT: 0 }, getBundleInfoForSelfSync: () => ({ versionName: '0.0.0' }) } },
  '@kit.ArkTS': {
    util: {
      generateRandomUUID: () => `uuid-${++uuid}`,
      TextEncoder: { create: () => ({ encodeInto: exactBytes }) },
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

const src = fs.readFileSync(path.join(etsRoot, 'lib/ProfileStore.ets'), 'utf8');
const compiled = transpileModule(src).outputText;
const sandbox = { exports: {}, require: id => modules[id], console, Buffer, Uint8Array, Date, JSON, Object, Number, Error };
vm.runInNewContext(compiled, sandbox);
const { ProfileStore } = sandbox.exports;

(async () => {
const ctx = { filesDir: '/sandbox' };
// Seed legacy v1 directory to ensure v2 ignores it completely.
dirs.add('/sandbox/profiles');
files.set('/sandbox/profiles/legacy.yaml', Buffer.from('proxies: [{name: old}]\n'));
assert.equal(ProfileStore.list(ctx).length, 0);

const v1 = 'proxies:\n  - {name: n1, type: direct}\n';
const v2 = 'proxies:\n  - {name: n2, type: direct}\n';
const name = await ProfileStore.importContentAsync(ctx, 'test', v1);
assert.equal(name, 'test.yaml');
assert.equal(ProfileStore.getActiveFile(ctx), 'test.yaml');
assert.ok(files.has('/sandbox/profiles-v2/items/test.yaml'));
assert.ok(files.has('/sandbox/profiles-v2/index.json'));
assert.equal(files.has('/sandbox/profiles/legacy.yaml'), true, 'legacy v1 file must never be deleted');

// Mark verified -> saves LKG; update -> keeps verified LKG while candidate is unverified.
ProfileStore.markVerified(ctx, 'test.yaml');
assert.equal(files.get('/sandbox/profiles-v2/items/test.yaml.lkg').toString('utf8'), v1);
ProfileStore.commitDownloaded(ctx, 'test.yaml', {
  content: v2,
  meta: { origin: '', sub: { upload: 0, download: 0, total: 0, expire: 0 }, updatedAt: 1 }
});
assert.equal(ProfileStore.list(ctx)[0].verified, false);
assert.equal(files.get('/sandbox/profiles-v2/items/test.yaml').toString('utf8'), v2);
assert.equal(files.get('/sandbox/profiles-v2/items/test.yaml.lkg').toString('utf8'), v1);

// Startup/reload verified snapshot must not mark a newer current snapshot or overwrite it late.
const v3 = 'proxies:\n  - {name: n3, type: direct}\n';
assert.equal(ProfileStore.markVerifiedContent(ctx, 'test.yaml', v1), true);
assert.equal(ProfileStore.list(ctx)[0].verified, false, 'older verified snapshot must not mark newer current verified');
assert.equal(files.get('/sandbox/profiles-v2/items/test.yaml').toString('utf8'), v2);
assert.equal(files.get('/sandbox/profiles-v2/items/test.yaml.lkg').toString('utf8'), v1);
assert.equal(ProfileStore.markVerifiedContent(ctx, 'test.yaml', v2), true);
assert.equal(ProfileStore.list(ctx)[0].verified, true);
assert.equal(files.get('/sandbox/profiles-v2/items/test.yaml.lkg').toString('utf8'), v2);
const meta = { origin: '', sub: { upload: 0, download: 0, total: 0, expire: 0 }, updatedAt: 2 };
assert.equal(ProfileStore.commitVerifiedCandidate(ctx, 'test.yaml', { content: v3, meta }, v1), false,
  'stale base must not overwrite newer current content');
assert.equal(files.get('/sandbox/profiles-v2/items/test.yaml').toString('utf8'), v2);
assert.equal(ProfileStore.commitVerifiedCandidate(ctx, 'test.yaml', { content: v3, meta }, v2), true);
assert.equal(files.get('/sandbox/profiles-v2/items/test.yaml').toString('utf8'), v3);
assert.equal(files.get('/sandbox/profiles-v2/items/test.yaml.lkg').toString('utf8'), v3);
assert.equal(ProfileStore.list(ctx)[0].verified, true);

console.log('PASS: profiles-v2 isolation, atomic replace, verified snapshot LKG race, and zero UI libentry.so');
})().catch(error => { console.error(error); process.exitCode = 1; });
