// profiles-v2 contract: isolated v3 index, immutable snapshots, LKG/verified commit and failure cleanup.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { transpileModule } = require('./ci/transpile-arkts.cjs');

const root = path.resolve(__dirname, '..');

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

const files = new Map();
const dirs = new Set();
const fds = new Map();
let nextFd = 1;
let uuid = 0;
let failIndexMove = false;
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
  moveFileSync: (from, to) => {
    if (failIndexMove && to.endsWith('/index-v3.json')) { failIndexMove = false; throw new Error('disk full'); }
    files.set(to, files.get(from)); files.delete(from);
  },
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
const sandbox = { exports: {}, require: id => modules[id], console, Buffer, Uint8Array, Date, JSON, Object, Number, Error, Promise, Array };
vm.runInNewContext(transpileModule(src).outputText, sandbox);
const { ProfileStore } = sandbox.exports;

(async () => {
const ctx = { filesDir: '/sandbox' };
dirs.add('/sandbox/profiles');
files.set('/sandbox/profiles/legacy.yaml', Buffer.from('proxies: [{name: old}]\n'));
files.set('/sandbox/profiles-v2/index.json', Buffer.from('{"schema":2,"active":"legacy","profiles":{}}'));
assert.equal(ProfileStore.list(ctx).length, 0);

const v1 = 'proxies:\n  - {name: n1, type: direct}\n';
const v2 = 'proxies:\n  - {name: n2, type: direct}\n';
const id = await ProfileStore.importContentAsync(ctx, 'test', v1);
assert.match(id, /^[A-Za-z0-9-]{1,64}$/);
assert.equal(ProfileStore.getActiveFile(ctx), id);
assert.ok(files.has('/sandbox/profiles-v2/index-v3.json'));
assert.equal(files.has('/sandbox/profiles-v2/index.json'), true, 'old index is never modified');
assert.equal(files.get('/sandbox/profiles-v2/index.json').toString('utf8'), '{"schema":2,"active":"legacy","profiles":{}}');
assert.equal(files.has('/sandbox/profiles-v2/items/test.yaml'), false);
assert.equal(files.has('/sandbox/profiles/legacy.yaml'), true, 'legacy v1 file must never be deleted');
const rec = JSON.parse(files.get('/sandbox/profiles-v2/index-v3.json').toString('utf8'));
assert.equal(rec.schema, 3);
assert.equal(ProfileStore.list(ctx)[0].name, 'test');
assert.equal(ProfileStore.list(ctx)[0].verified, false);
const refs1 = ProfileStore.getSnapshotRefs(ctx, id);
assert.ok(files.has(`/sandbox/profiles-v2/snapshots/${refs1.currentId}.yaml`));
assert.equal(refs1.lkgId, '');
assert.equal(ProfileStore.getCurrentContent(ctx, id), v1);

// First verification may point LKG at current.
assert.equal(ProfileStore.markVerifiedContent(ctx, id, refs1.currentId), true);
assert.equal(ProfileStore.list(ctx)[0].verified, true);
assert.equal(ProfileStore.getSnapshotRefs(ctx, id).lkgId, refs1.currentId);

// Offline update marks candidate unverified and preserves original LKG.
const meta = { origin: 'https://example.invalid/sub', sub: { upload: 0, download: 0, total: 0, expire: 0 }, updatedAt: 1 };
ProfileStore.commitDownloaded(ctx, id, { content: v2, meta });
const refs2 = ProfileStore.getSnapshotRefs(ctx, id);
assert.notEqual(refs2.currentId, refs1.currentId);
assert.equal(refs2.lkgId, refs1.currentId);
assert.equal(ProfileStore.list(ctx)[0].verified, false);
assert.equal(ProfileStore.getCurrentContent(ctx, id), v2);
assert.equal(ProfileStore.getLkgContent(ctx, id), v1);
assert.equal(files.has(`/sandbox/profiles-v2/snapshots/${refs1.currentId}.yaml`), true);

// Older snapshot verification cannot mark newer current verified or drop LKG.
assert.equal(ProfileStore.markVerifiedContent(ctx, id, refs1.currentId), true);
assert.equal(ProfileStore.list(ctx)[0].verified, false);
assert.equal(ProfileStore.getSnapshotRefs(ctx, id).lkgId, refs1.currentId);

// Verifying current commits by snapshot ID.
assert.equal(ProfileStore.markVerifiedContent(ctx, id, refs2.currentId), true);
assert.equal(ProfileStore.list(ctx)[0].verified, true);

// Verified candidate commits only against expected current and moves LKG to previous verified.
const v3 = 'proxies:\n  - {name: n3, type: direct}\n';
const candidateMeta = { ...meta, updatedAt: 2 };
assert.equal(ProfileStore.commitVerifiedCandidate(ctx, id, { content: v3, meta: candidateMeta }, refs1.currentId), false,
  'stale base must not overwrite newer current');
assert.equal(ProfileStore.getCurrentContent(ctx, id), v2);
assert.equal(ProfileStore.commitVerifiedCandidate(ctx, id, { content: v3, meta: candidateMeta }, refs2.currentId), true);
const refs3 = ProfileStore.getSnapshotRefs(ctx, id);
assert.equal(ProfileStore.getCurrentContent(ctx, id), v3);
assert.equal(refs3.lkgId, refs2.currentId);
assert.equal(ProfileStore.list(ctx)[0].verified, true);
assert.equal(files.has(`/sandbox/profiles-v2/snapshots/${refs1.currentId}.yaml`), false, 'unreferenced old snapshot cleaned after commit');
assert.equal(files.has(`/sandbox/profiles-v2/snapshots/${refs2.currentId}.yaml`), true);
assert.ok(files.has(`/sandbox/profiles-v2/snapshots/${refs3.currentId}.yaml`));

// Disk/index publish failure reclaims candidate snapshot and leaves index/content unchanged.
const v4 = 'proxies:\n  - {name: n4, type: direct}\n';
const beforeFailure = files.get('/sandbox/profiles-v2/index-v3.json').toString('utf8');
failIndexMove = true;
assert.throws(() => ProfileStore.commitDownloaded(ctx, id, { content: v4, meta: { ...meta, updatedAt: 3 } }), /保存配置文件失败/);
assert.equal(files.get('/sandbox/profiles-v2/index-v3.json').toString('utf8'), beforeFailure);
assert.equal(ProfileStore.getCurrentContent(ctx, id), v3);
assert.equal(ProfileStore.getSnapshotRefs(ctx, id).currentId, refs3.currentId);
const leftover = fs.readdirSync ? [] : [];
const snapshots = Array.from(files.keys()).filter(p => p.startsWith('/sandbox/profiles-v2/snapshots/'));
assert.equal(snapshots.length, 2, 'failed candidate snapshot is reclaimed');

// Rename only changes display name and keeps stable ID.
assert.equal(ProfileStore.renameProfile(ctx, id, 'new-name.yaml'), id);
assert.equal(ProfileStore.list(ctx)[0].name, 'new-name');
assert.equal(ProfileStore.getActiveFile(ctx), id);

console.log('PASS: profiles-v2 isolation, immutable snapshots, verified LKG, failure cleanup and stable rename');
})().catch(error => { console.error(error); process.exitCode = 1; });
