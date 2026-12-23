// Background task lifecycle contract: variant, foreground requests, cancellation and ownership.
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
  const calls = { start: 0, stop: 0, publish: 0, cancelNotification: 0, updateBackgroundRunning: 0, requestPermission: 0, notificationSettings: 0 };
  const requests = [];
  const events = {};
  const diagnostics = [];
  let traffic = { up: 100, down: 200 };
  let taskId = 10;
  let nextStartError = null;
  const bg = {
    ContinuousTaskRequest: class {
      isModeSupported() { return options.taskKeepingSupported !== false; }
    },
    BackgroundTaskMode: { MODE_DATA_TRANSFER: 1, MODE_TASK_KEEPING: 9 },
    BackgroundTaskSubmode: { SUBMODE_LIVE_VIEW_NOTIFICATION: 1, SUBMODE_NORMAL_NOTIFICATION: 2 },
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
    BuildProfile: { __esModule: true, default: { TASK_KEEPING_ACL: options.acl === true } },
    '@kit.BackgroundTasksKit': { backgroundTaskManager: bg },
    '@kit.AbilityKit': { wantAgent: {
      getWantAgent: async () => ({}), OperationType: { START_ABILITY: 1 }, WantAgentFlags: { UPDATE_PRESENT_FLAG: 8 }
    } },
    '@kit.NotificationKit': { notificationManager: {
      ContentType: { NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW: 1 },
      SlotType: { LIVE_VIEW: 2 },
      isNotificationEnabled: async () => options.notifications !== false,
      requestEnableNotification: async () => {
        calls.requestPermission++;
        if (options.denyPermission) throw { code: 1600004 };
        options.notifications = true;
      },
      openNotificationSettingsWithResult: async () => {
        calls.notificationSettings++;
        options.notifications = true;
      },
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
  keeper.setForeground(true);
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
  assert.equal(f.requests[0].backgroundTaskModes.includes(9), false, 'compatibility package cannot request taskKeeping');
  assert.equal(f.keeper.state().task, 'active');
  assert.equal(f.keeper.state().notification, 'ready');
  assert.ok(f.calls.publish >= 1);
  f.setTraffic({ up: 1300, down: 2500 });
  await f.fireTimer(5 * 60 * 1000);
  assert.ok(f.calls.publish >= 2, 'periodic traffic update publishes even without screen power state');
  assert.equal(f.calls.updateBackgroundRunning, 0, 'dataTransfer uses notification publish, never updateBackgroundRunning');
  const codeOnly = source.replace(/\/\*[\s\S]*?\*\/|\/\/.*$/gm, '');
  assert.ok(!/updateBackgroundRunning|reapplyTimer/.test(codeOnly));

  // 2. reason=1(USER_CANCEL), detailedReason=12(DATA_TRANSFER_NOT_UPDATE) is a system revoke that recovers.
  f.events.continuousTaskCancel({ id: 10, reason: 1, detailedReason: 12 });
  await flush();
  assert.equal(f.keeper.state().task, 'revoked');
  assert.ok(f.diagnostics.some(e => e.stage === 'task_cancel' && e.reason === 'system_revoked'));
  assert.equal(f.timers.size, 0, 'no background task reapply timer');
  f.keeper.setForeground(false);
  f.keeper.ensure(f.uiCtx);
  assert.equal(await f.keeper.start(f.uiCtx), false, 'background connection cannot create a task');
  f.keeper.setForeground(true);
  f.keeper.ensure(f.uiCtx);
  await flush();
  assert.equal(f.calls.start, 2, 'foreground ensure recreates a revoked task');
  assert.equal(f.keeper.state().task, 'active');

  // Explicit dismissal, including legacy events, never auto-restores in foreground.
  for (const detailedReason of [3, undefined]) {
    const id = f.calls.start + 9;
    f.events.continuousTaskCancel({ id, reason: 1, detailedReason });
    await flush();
    assert.equal(f.keeper.state().task, 'user-stopped');
    assert.equal(f.timers.size, 0);
    const starts = f.calls.start;
    f.keeper.ensure(f.uiCtx);
    await flush();
    assert.equal(f.calls.start, starts);
    assert.equal(await f.keeper.retry(f.uiCtx), true);
  }

  // ACL path uses the system notification without live view updates, including after suspend/resume.
  const a = fixture({ acl: true });
  assert.equal(await a.keeper.start(a.uiCtx), true);
  assert.deepEqual(Array.from(a.requests[0].backgroundTaskModes), [9]);
  assert.equal(a.keeper.state().notification, 'ready');
  a.events.continuousTaskSuspend({ continuousTaskId: 10, suspendState: true, suspendReason: 4 });
  a.events.continuousTaskActive({ id: 10 });
  await flush();
  assert.equal(await a.keeper.retry(a.uiCtx), true);
  assert.equal(a.calls.publish, 0);
  assert.equal(a.timers.size, 0);
  const silent = fixture({ acl: true, notifications: false });
  assert.equal(await silent.keeper.start(silent.uiCtx), true);
  assert.equal(silent.keeper.state().mode, 'taskKeeping');
  assert.equal(silent.keeper.state().notification, 'disabled');
  assert.equal(await silent.keeper.requestNotificationPermission(silent.uiCtx), true);
  assert.equal(silent.keeper.state().notification, 'ready', 'Re-read system permission immediately after first grant');
  assert.equal(silent.calls.start, 1);
  assert.equal(silent.calls.publish, 0);
  const refused = fixture({ acl: true, notifications: false, denyPermission: true });
  assert.equal(await refused.keeper.start(refused.uiCtx), true);
  assert.equal(await refused.keeper.requestNotificationPermission(refused.uiCtx), false);
  assert.equal(refused.keeper.state().notification, 'disabled');
  assert.equal(refused.calls.notificationSettings, 0, 'Denial never sends user to system settings');
  assert.equal(await refused.keeper.openNotificationSettings(refused.uiCtx), true);
  assert.equal(refused.calls.notificationSettings, 1);
  assert.equal(refused.keeper.state().notification, 'ready', 'Re-read after the settings window closes');
  const denied = fixture({ acl: true });
  denied.failNextStart({ code: 201 });
  assert.equal(await denied.keeper.start(denied.uiCtx), true);
  assert.deepEqual(denied.requests.slice(0, 2).map(r => r.backgroundTaskModes[0]), [9, 1]);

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
  console.log('PASS: foreground-only background tasks, ACL notification/fallback, cancel/suspend and denial handling');
})().catch(error => { console.error(error); process.exitCode = 1; });
