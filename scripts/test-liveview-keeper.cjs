// Background task lifecycle contract: dataTransfer only, off-screen 5min traffic updates,
// detailedReason classification, 30s/3-per-hour reapply, suspend/resume and permission denial.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require('./ci/transpile-arkts.cjs');
const uiFixture = require('./ci/ui-fixtures.cjs');
const flush = async () => { for (let i = 0; i < 20; i++) await new Promise(resolve => setImmediate(resolve)); };
const source = fs.readFileSync(path.join(__dirname, '../cexing/entry/src/main/ets/lib/LiveViewKeeper.ets'), 'utf8');

function fixture(options = {}) {
  const timers = new Map();
  let nextTimer = 1;
  const calls = { start: 0, stop: 0, publish: 0, cancelNotification: 0, updateBackgroundRunning: 0 };
  const requests = [];
  const events = {};
  const diagnostics = [];
  let traffic = { up: 100, down: 200 };
  let taskId = 10;
  let nextStartError = null;
  const bg = {
    ContinuousTaskRequest: class { constructor() { this.backgroundTaskModes = []; this.backgroundTaskSubmodes = []; this.wantAgent = null; } },
    BackgroundTaskMode: { MODE_DATA_TRANSFER: 1, MODE_TASK_KEEPING: 9 },
    BackgroundTaskSubmode: { SUBMODE_LIVE_VIEW_NOTIFICATION: 2 },
    ContinuousTaskCancelReason: { USER_CANCEL: 1, SYSTEM_CANCEL: 2, USER_CANCEL_REMOVE_NOTIFICATION: 3 },
    ContinuousTaskDetailedCancelReason: { USER_CANCEL_REMOVE_NOTIFICATION: 3, SYSTEM_CANCEL_DATA_TRANSFER_NOT_UPDATE: 12, SYSTEM_CANCEL_USER_UNAUTHORIZED: 14 },
    startBackgroundRunning: async (ctx, request) => {
      calls.start++;
      requests.push(request);
      if (nextStartError !== null) { const error = nextStartError; nextStartError = null; throw error; }
      return { notificationId: 100, continuousTaskId: taskId++ };
    },
    stopBackgroundRunning: async () => { calls.stop++; },
    updateBackgroundRunning: async () => { calls.updateBackgroundRunning++; throw new Error('must not renew dataTransfer'); },
    on: (name, fn) => { events[name] = fn; },
    off: name => { delete events[name]; }
  };
  const modules = {
    '@kit.BackgroundTasksKit': { backgroundTaskManager: bg },
    '@kit.AbilityKit': { wantAgent: {
      getWantAgent: async () => ({}), OperationType: { START_ABILITY: 1 }, WantAgentFlags: { UPDATE_PRESENT_FLAG: 8 }
    } },
    '@kit.NotificationKit': { notificationManager: {
      ContentType: { NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW: 1 },
      SlotType: { LIVE_VIEW: 2 },
      publish: async request => { calls.publish++; requests.push(request); },
      cancel: async () => { calls.cancelNotification++; }
    } },
    './CoreApi': { CoreApi: {
      getSessionState: async () => ({ status: 'active', session: 'a'.repeat(32), configDigest: 'b'.repeat(64), configRevision: 0 }),
      getTraffic: async () => traffic,
      formatRate: v => `${v} B/s`
    } },
    './Settings': { Settings: { load: () => ({ keepAlive: options.keepAlive !== false }) } },
    './VpnController': { VpnController: { status: options.status ?? 2 }, VpnStatus: { Connected: 2, Disconnected: 0 } },
    './Logger': { Logger: { info: () => {}, warn: () => {}, error: () => {} } },
    './DiagnosticsService': { DiagnosticsService: { record: async (_ctx, event) => { diagnostics.push(event); return true; } } }
  };
  const context = {
    exports: {}, require: name => { if (name.endsWith('/UiText')) return uiFixture.module; assert.ok(name in modules, name); return modules[name]; },
    ...uiFixture.globals,
    setTimeout: (fn, delay) => { const id = nextTimer++; timers.set(id, { fn, delay, repeat: false }); return id; },
    clearTimeout: id => timers.delete(id),
    setInterval: (fn, delay) => { const id = nextTimer++; timers.set(id, { fn, delay, repeat: true }); return id; },
    clearInterval: id => timers.delete(id),
    JSON, Object, Array, Number, Error, Promise, Math, Date, Map
  };
  vm.runInNewContext(ts.transpileModule(source, { compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 } }).outputText, context);
  const keeper = context.exports.LiveViewKeeper;
  const uiCtx = { applicationInfo: { name: 'test.bundle' } };
  return {
    keeper, uiCtx, calls, requests, events, diagnostics, timers,
    setTraffic: value => { traffic = value; },
    failNextStart: error => { nextStartError = error; },
    fireTimer: async delay => {
      const entry = Array.from(timers.entries()).find(([, value]) => value.delay === delay);
      assert.ok(entry, `timer ${delay} expected`);
      if (!entry[1].repeat) timers.delete(entry[0]);
      entry[1].fn();
      await flush();
    }
  };
}

(async () => {
  // 1. Start uses only dataTransfer, publishes via notificationManager, and updates on 5min interval without screen checks.
  const f = fixture();
  assert.equal(await f.keeper.start(f.uiCtx), true);
  assert.equal(f.calls.start, 1);
  assert.deepEqual(Array.from(f.requests[0].backgroundTaskModes), [1]);
  assert.equal(f.requests[0].backgroundTaskModes.includes(9), false, 'taskKeeping is removed');
  assert.equal(f.keeper.state().task, 'active');
  assert.equal(f.keeper.state().notification, 'ready');
  assert.ok(f.calls.publish >= 1);
  f.setTraffic({ up: 1300, down: 2500 });
  await f.fireTimer(5 * 60 * 1000);
  assert.ok(f.calls.publish >= 2, 'periodic traffic update publishes even without screen power state');
  assert.equal(f.calls.updateBackgroundRunning, 0, 'dataTransfer uses notification publish, never updateBackgroundRunning');
  const codeOnly = source.replace(/\/\*[\s\S]*?\*\/|\/\/.*$/gm, '');
  assert.ok(!/updateBackgroundRunning|TASK_KEEPING|MODE_TASK_KEEPING/.test(codeOnly));

  // 2. reason=1(USER_CANCEL), detailedReason=12(DATA_TRANSFER_NOT_UPDATE) is a system revoke that recovers.
  f.events.continuousTaskCancel({ id: 10, reason: 1, detailedReason: 12 });
  await flush();
  assert.equal(f.keeper.state().task, 'revoked');
  assert.ok(f.diagnostics.some(e => e.stage === 'task_cancel' && e.reason === 'system_revoked'));
  assert.ok(f.timers.has([...f.timers.entries()].find(([, t]) => t.delay === 30000)?.[0]), 'reapply scheduled in 30s');
  await f.fireTimer(30000);
  assert.equal(f.calls.start, 2, 'system revoke re-applies after 30s');
  assert.equal(f.keeper.state().task, 'active');

  // 3. True user removal (detailedReason=3) is respected; foreground ensure does not recreate; explicit retry does.
  f.events.continuousTaskCancel({ id: 11, reason: 1, detailedReason: 3 });
  await flush();
  assert.equal(f.keeper.state().task, 'user-stopped');
  assert.equal(f.timers.has([...f.timers.entries()].find(([, t]) => t.delay === 30000)?.[0]), false, 'user removal must not reapply');
  f.keeper.ensure(f.uiCtx);
  await flush();
  assert.equal(f.calls.start, 2, 'ensure respects user dismissal');
  assert.equal(await f.keeper.retry(f.uiCtx), true);
  assert.equal(f.calls.start, 3, 'explicit retry restores user-dismissed task');

  // 4. Missing detailedReason falls back to reason: USER_CANCEL is user-stopped; system cancel recovers.
  f.events.continuousTaskCancel({ id: 12, reason: 1 });
  await flush();
  assert.equal(f.keeper.state().task, 'user-stopped');
  assert.equal(await f.keeper.retry(f.uiCtx), true);
  f.events.continuousTaskCancel({ id: 13, reason: 2 });
  await flush();
  assert.equal(f.keeper.state().task, 'revoked');
  assert.ok(f.timers.has([...f.timers.entries()].find(([, t]) => t.delay === 30000)?.[0]), 'system cancel schedules reapply');

  // 5. Rate limit: at most 3 automatic reapplications per hour.
  await f.fireTimer(30000); // second automatic reapply
  f.events.continuousTaskCancel({ id: 14, reason: 2 });
  await flush();
  await f.fireTimer(30000); // third automatic reapply
  const startsBeforeLimit = f.calls.start;
  f.events.continuousTaskCancel({ id: 15, reason: 2 });
  await flush();
  assert.equal(f.keeper.state().task, 'revoked');
  assert.equal(f.calls.start, startsBeforeLimit, 'fourth system cancel within an hour does not auto reapply');
  assert.equal(f.timers.has([...f.timers.entries()].find(([, t]) => t.delay === 30000)?.[0]), false);

  // 6. Suspended task records suspendReason; system active recovers; ensure is not short-circuited by running.
  const s = fixture();
  assert.equal(await s.keeper.start(s.uiCtx), true);
  s.events.continuousTaskSuspend({ continuousTaskId: 10, suspendState: true, suspendReason: 4 });
  await flush();
  assert.equal(s.keeper.state().task, 'suspended');
  assert.equal(s.keeper.state().suspendReason, 4);
  assert.ok(s.diagnostics.some(e => e.stage === 'task_suspend' && e.code === '4'));
  s.events.continuousTaskActive({ id: 10 });
  await flush();
  assert.equal(s.keeper.state().task, 'active');
  assert.equal(s.keeper.state().suspendReason, 0);
  assert.ok(s.diagnostics.some(e => e.stage === 'task_resume'));
  s.events.continuousTaskSuspend({ continuousTaskId: 10, suspendState: true, suspendReason: 4 });
  await flush();
  const startsBeforeEnsure = s.calls.start;
  s.keeper.ensure(s.uiCtx);
  await flush();
  assert.equal(s.calls.start, startsBeforeEnsure, 'foreground ensure does not rebuild a suspended task');
  assert.equal(await s.keeper.retry(s.uiCtx), true, 'explicit retry rebuilds a suspended task');
  assert.equal(s.calls.start, startsBeforeEnsure + 1);

  // 7. Unauthorized cancel/start stops automatic applications; explicit retry may try again.
  const u = fixture();
  assert.equal(await u.keeper.start(u.uiCtx), true);
  u.events.continuousTaskCancel({ id: 10, reason: 2, detailedReason: 14 });
  await flush();
  assert.equal(u.keeper.state().task, 'permission-denied');
  u.keeper.ensure(u.uiCtx);
  await flush();
  assert.equal(u.calls.start, 1, 'unauthorized system cancel disables automatic requests');
  assert.equal(await u.keeper.retry(u.uiCtx), true);
  assert.equal(u.calls.start, 2, 'explicit retry resets denial');
  const p = fixture();
  p.failNextStart({ code: 201, message: 'denied' });
  assert.equal(await p.keeper.start(p.uiCtx), false);
  assert.equal(p.keeper.state().task, 'permission-denied');
  p.keeper.ensure(p.uiCtx);
  await flush();
  assert.equal(p.calls.start, 1, 'permission denial stops automatic ensure retries');
  assert.equal(await p.keeper.retry(p.uiCtx), true, 'explicit retry can request again after permission change');

  assert.ok(!/power\.isActive|TASK_KEEPING_ENABLED|LiveViewStrategy|getProxies|getConfigs|refreshDisplayGroup|refreshMeta/.test(codeOnly), 'background must not query proxies/configs or strategy');
  console.log('PASS: dataTransfer background lifecycle, off-screen updates, detailed 12 recovery, user removal, suspend/active and denial handling');
})().catch(error => { console.error(error); process.exitCode = 1; });
