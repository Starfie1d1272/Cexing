// Lightweight native traffic ledger tests: delta math, session rollover, counter reset, day/month rollover, persistence.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require('./ci/transpile-arkts.cjs');

const root = path.resolve(__dirname, '..');
const etsRoot = path.join(root, 'cexing/entry/src/main/ets/lib');

function compile(file) {
  return ts.transpileModule(fs.readFileSync(path.join(etsRoot, file), 'utf8'), {
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 }
  }).outputText;
}

const prefStore = new Map();
let flushCount = 0;
let mockTraffic = { up: 0, down: 0 };
let trafficHook = null;

const sandbox = {
  exports: {},
  require: id => {
    if (id === '@kit.ArkData') {
      return {
        preferences: {
          getPreferencesSync: () => ({
            getSync: (k, fb) => prefStore.has(k) ? prefStore.get(k) : fb,
            putSync: (k, v) => prefStore.set(k, v),
            flush: async () => { flushCount++; }
          })
        }
      };
    }
    if (id === './CoreApi') {
      return {
        CoreApi: { getTraffic: async () => trafficHook !== null ? trafficHook() : mockTraffic },
        validTraffic: s => s !== null && typeof s === 'object' &&
          typeof s.up === 'number' && Number.isFinite(s.up) && s.up >= 0 &&
          typeof s.down === 'number' && Number.isFinite(s.down) && s.down >= 0
      };
    }
    if (id === './Logger') {
      return { Logger: { info() {}, warn() {}, error() {} } };
    }
    throw new Error(`Unexpected require: ${id}`);
  },
  JSON, Object, Array, Number, Math, Date, Promise
};

vm.runInNewContext(compile('TrafficLedger.ets'), sandbox);
const {
  TrafficLedger,
  emptyLedgerState,
  applyTrafficSample,
  toSnapshot,
  formatBytes
} = sandbox.exports;

// 1. formatBytes
assert.equal(formatBytes(0), '0 B');
assert.equal(formatBytes(512), '512 B');
assert.equal(formatBytes(1536), '1.5 KB');
assert.equal(formatBytes(1024 * 1024 * 2.5), '2.50 MB');
assert.equal(formatBytes(1024 * 1024 * 1024 * 1.25), '1.25 GB');
assert.equal(formatBytes(-1), '—');

// 2. Pure delta accumulation within same session, counter reset, and new session
const t1 = new Date(2026, 11, 22, 10, 0, 0).getTime();
let s = emptyLedgerState(t1);
s = applyTrafficSample(s, { up: 1000, down: 5000 }, 'sess-1', t1);
assert.equal(s.lastSessionUp, 1000);
assert.equal(s.lastSessionDown, 5000);
assert.equal(s.todayUp, 1000);
assert.equal(s.todayDown, 5000);

// Monotonic tick in same session
s = applyTrafficSample(s, { up: 1400, down: 9000 }, 'sess-1', t1 + 15000);
assert.equal(s.lastSessionUp, 1400);
assert.equal(s.lastSessionDown, 9000);
assert.equal(s.todayUp, 1400);
assert.equal(s.todayDown, 9000);

// Counter reset inside same session (e.g. core reload)
s = applyTrafficSample(s, { up: 200, down: 300 }, 'sess-1', t1 + 30000);
assert.equal(s.lastSessionUp, 1600);
assert.equal(s.lastSessionDown, 9300);
assert.equal(s.todayUp, 1600);
assert.equal(s.todayDown, 9300);

// New session resets session bucket but keeps today/month cumulative
s = applyTrafficSample(s, { up: 500, down: 1000 }, 'sess-2', t1 + 60000);
assert.equal(s.lastSessionUp, 500);
assert.equal(s.lastSessionDown, 1000);
assert.equal(s.todayUp, 2100);
assert.equal(s.todayDown, 10300);
assert.equal(s.monthUp, 2100);
assert.equal(s.monthDown, 10300);

// 3. Day rollover keeps month total, resets today
const tNextDay = new Date(2026, 11, 23, 9, 0, 0).getTime();
s = applyTrafficSample(s, { up: 700, down: 1500 }, 'sess-2', tNextDay);
assert.equal(s.todayUp, 200);
assert.equal(s.todayDown, 500);
assert.equal(s.monthUp, 2300);
assert.equal(s.monthDown, 10800);

// 4. Month rollover resets both today and month
const tNextMonth = new Date(2027, 0, 1, 0, 5, 0).getTime();
const snapNextMonth = toSnapshot(s, tNextMonth);
assert.equal(snapNextMonth.todayUp, 0);
assert.equal(snapNextMonth.monthUp, 0);
assert.equal(snapNextMonth.monthKey, '2027-01');

// 5. Preferences persistence + reset preserves lastObserved so next tick doesn't re-add old session bytes
(async () => {
  const ctx = {};
  mockTraffic = { up: 4000, down: 8000, session: 'live-1' };
  const s1 = await TrafficLedger.sample(ctx, 'live-1');
  assert.equal(s1.sessionUp, 4000);
  assert.equal(s1.todayDown, 8000);
  assert.ok(prefStore.has('ledger_v1'));

  const cleared = await TrafficLedger.reset(ctx);
  assert.equal(cleared.sessionUp, 0);
  assert.equal(cleared.todayDown, 0);

  // Next tick on same active session adds only the delta (+100 up, +200 down)
  mockTraffic = { up: 4100, down: 8200, session: 'live-1' };
  const s2 = await TrafficLedger.sample(ctx, 'live-1');
  assert.equal(s2.sessionUp, 100);
  assert.equal(s2.sessionDown, 200);
  assert.equal(s2.todayUp, 100);
  assert.equal(s2.todayDown, 200);

  // Identical zero-delta tick in same session/day must skip disk flush
  const flushesBefore = flushCount;
  const s3 = await TrafficLedger.sample(ctx, 'live-1');
  assert.equal(s3.sessionUp, 100);
  assert.equal(s3.sessionDown, 200);
  assert.equal(flushCount, flushesBefore, 'zero-delta tick should skip Preferences flush');

  // Late sample after session change is rejected by the guard.
  let currentSession = 'live-1';
  trafficHook = () => new Promise(resolve => {
    setImmediate(() => resolve({ up: 9000, down: 9000, session: 'live-1' }));
  });
  const stale = TrafficLedger.sample(ctx, 'live-1', () => currentSession === 'live-1');
  currentSession = 'live-2';
  assert.equal(await stale, null, 'late sample for replaced session must be ignored');
  assert.equal(TrafficLedger.load(ctx).todayUp, 100, 'stale bytes never enter ledger');

  // A sample started before reset cannot re-add bytes afterward.
  let release;
  trafficHook = () => new Promise(resolve => { release = resolve; });
  const beforeReset = TrafficLedger.sample(ctx, 'live-1');
  await new Promise(resolve => setImmediate(resolve));
  await TrafficLedger.reset(ctx);
  release({ up: 5000, down: 6000, session: 'live-1' });
  assert.equal(await beforeReset, null, 'pre-reset sample completes without commit/notify');
  assert.equal(TrafficLedger.load(ctx).sessionUp, 0);
  assert.equal(TrafficLedger.load(ctx).todayUp, 0);
  trafficHook = null;
  mockTraffic = { up: 9999, down: 9999, session: 'live-2' };
  assert.equal(await TrafficLedger.sample(ctx, 'live-1'), null, 'session mismatch response is rejected');
  assert.equal(TrafficLedger.load(ctx).todayUp, 0, 'mismatched session bytes never enter ledger');
  assert.equal(await TrafficLedger.sample(ctx, ''), null, 'empty session token is never accounted');

  console.log('PASS: TrafficLedger late/reset sample isolation, guard, baseline preservation, rollover & persistence');
})().catch(err => {
  console.error(err);
  process.exitCode = 1;
});
