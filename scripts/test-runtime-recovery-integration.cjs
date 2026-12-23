const uiFixture = require('./ci/ui-fixtures.cjs');
// Automatic runtime/controller cancellation and backoff regression; executed by Quick and Full.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require('./ci/transpile-arkts.cjs');
const root = process.argv[2] || path.join(__dirname, '..');
const flush = async () => { for (let i = 0; i < 8; i++) await new Promise(resolve => setImmediate(resolve)); };
const SESSION = '0123456789abcdef0123456789abcdef';
const DIGEST = 'a'.repeat(64);
const active = () => ({ status: 'active', session: SESSION, configDigest: DIGEST, configRevision: 1 });
const inactive = () => ({ status: 'inactive', session: '', configDigest: '', configRevision: 0 });

function load(name, modules, timers) {
  const source = fs.readFileSync(path.join(root, 'cexing/entry/src/main/ets/lib', name + '.ets'), 'utf8');
  const code = ts.transpileModule(source, {
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 }
  }).outputText;
  let id = 0;
  const sandbox = {
    exports: {}, ...uiFixture.globals,
    require: key => { if (key.endsWith('/UiText')) return uiFixture.module; assert.ok(key in modules, `Missing mock ${key}`); return modules[key]; },
    setTimeout: (fn, delay) => { timers.set(++id, { fn, delay }); return id; },
    clearTimeout: key => timers.delete(key),
    setInterval: () => -1,
    clearInterval() {},
    Promise, Date, JSON
  };
  vm.runInNewContext(code, sandbox);
  return sandbox.exports;
}

function fixture(options = {}) {
  const timers = new Map(), probes = [];
  const calls = { backgroundStart: 0, backgroundStop: 0, updatesStart: 0, updatesStop: 0 };
  const settings = { autoRestore: true, vpnWasConnected: true, mixedPort: 7890, logLevel: 'info', allowLan: false,
    mode: 'rule', logToFile: false, ipv6: false, directDns: [] };
  const profileStore = { ProfileStore: {
    getActiveFile: () => options.activeFile ?? 'active-profile',
    getProfileRouting: () => ({ aiPolicy: { mode: 'auto' } }),
    getSnapshotRefs: () => ({ currentId: 'current-snapshot', lkgId: '' }),
    getSnapshotContent: () => 'proxies: []\n',
    markVerifiedContent: () => true
  } };
  const logger = { Logger: { info() {}, warn() {}, error() {} } };
  const failure = load('ConnectionFailure', {}, timers);
  const phases = load('VpnPhases', {}, timers);
  const controller = load('VpnController', {
    '@kit.NetworkKit': { vpnExtension: {} },
    '@kit.CoreFileKit': { fileIo: {} },
    '@kit.IPCKit': { rpc: {} },
    './CoreApi': {
      CoreApi: {
        bindContext() {},
        getSessionState: () => new Promise(resolve => probes.push(resolve))
      }
    },
    './ProfileStore': profileStore,
    './ManagedRouting': {
      ManagedRouting: {
        bindVpnState() {},
        bindReconnect() {},
        buildStartupHostSettings: s => JSON.stringify({
          mixedPort: s.mixedPort, logLevel: s.logLevel, allowLan: s.allowLan, mode: s.mode, logToFile: s.logToFile,
          ipv6: s.ipv6, aiPolicy: { mode: 'auto' }, directDns: s.directDns
        })
      }
    },
    './Settings': { Settings: { load: () => settings } },
    './Logger': logger,
    './ConnectionFailure': failure,
    './VpnPhases': phases
  }, timers);
  const runtime = load('AppRuntime', {
    '@kit.NetworkKit': { connection: { hasDefaultNetSync: () => true } },
    './ConnectionCards': { ConnectionCards: { publish() {} } },
    './DiagnosticsService': { DiagnosticsService: { initialize: async () => true, observe: () => () => {}, record: async () => true } },
    './TrafficLedger': { TrafficLedger: { sample: async () => null } },
    './VpnController': controller,
    './ProfileStore': profileStore,
    './ManagedRouting': {
      ManagedRouting: {
        bindVpnState() {},
        bindReconnect() {},
        buildStartupHostSettings: s => JSON.stringify({
          mixedPort: s.mixedPort, logLevel: s.logLevel, allowLan: s.allowLan, mode: s.mode, logToFile: s.logToFile,
          ipv6: s.ipv6, aiPolicy: { mode: 'auto' }, directDns: s.directDns
        })
      }
    },
    './Settings': { Settings: { load: () => settings } },
    './Logger': logger,
    './LiveViewKeeper': { LiveViewKeeper: { rebindContext() {}, setForeground() {}, ensure: () => { calls.backgroundStart++; }, stop: async () => { calls.backgroundStop++; } } },
    './AutoUpdater': { AutoUpdater: { rebindContext() {}, checkAndRun: async () => {},
      start: () => { calls.updatesStart++; }, stop: () => { calls.updatesStop++; } } }
  }, timers);
  const context = {
    applicationInfo: { name: 'test.bundle' },
    connectServiceExtensionAbility: (_want, options) => {
      Promise.resolve().then(() => options.onConnect({}, {}));
      return 0;
    }
  };
  return { runtime: runtime.AppRuntime, backoff: runtime.RECOVERY_BACKOFF_MS, ...controller, timers, probes, calls, context };
}

(async () => {
  for (const cancel of ['explicit', 'currentAbility']) {
    const f = fixture(), context = f.context;
    f.runtime.initialize(context);
    if (cancel === 'explicit') f.runtime.cancelRestore();
    else f.runtime.abilityDestroyed(context);
    f.probes[0](active());
    await flush();
    assert.equal(f.VpnController.status, f.VpnStatus.Disconnected, `${cancel}: late alive must not commit Connected`);
    assert.equal(f.calls.backgroundStart, 0, `${cancel}: old probe must not start services`);
    assert.equal(f.calls.updatesStart, 0, `${cancel}: old probe must not start subscription scheduler`);
    assert.equal(f.timers.size, 0, `${cancel}: old completion must not schedule restore`);
  }
  {
    const f = fixture(), old = { ...f.context }, fresh = { ...f.context };
    f.runtime.initialize(old);
    let ready = 0;
    f.runtime.initialize(fresh, () => ready++);
    f.runtime.abilityDestroyed(old);
    f.probes[0](active());
    await flush();
    assert.equal(f.VpnController.status, f.VpnStatus.Disconnected, 'Old initialization result must be suppressed');
    f.probes[1](active());
    await flush();
    assert.equal(f.VpnController.status, f.VpnStatus.Connected, 'Old Ability destruction must preserve fresh probe');
    assert.equal(ready, 1, 'Connected recovery must still complete runtime initialization');
    assert.equal(f.calls.backgroundStart, 0, 'VPN recovery before onForeground cannot start a long task');
    f.runtime.foreground();
    assert.equal(f.calls.backgroundStart, 1, 'onForeground applies the long task for a recovered VPN');
    assert.equal(f.calls.updatesStart, 1);
    f.runtime.abilityDestroyed(fresh);
    assert.equal(f.VpnController.status, f.VpnStatus.Connected, 'Cancel recovery must not stop established VPN');
    assert.equal(f.calls.backgroundStop, 0);
    assert.equal(f.calls.updatesStop, 0);
  }
  {
    const f = fixture();
    assert.deepEqual(Array.from(f.backoff), [2000, 15000, 60000, 300000], 'Wave 1B backoff schedule');
    f.runtime.initialize({});
    f.runtime.initialize({});
    f.probes[1](inactive());
    await flush();
    assert.equal(f.timers.size, 1, 'Fresh disconnected result must schedule 2s backoff restore');
    assert.equal(Array.from(f.timers.values())[0].delay, 2000);
    f.probes[0](active());
    await flush();
    assert.equal(f.VpnController.status, f.VpnStatus.Disconnected);
    assert.equal(f.timers.size, 1, 'Older alive result must not cancel newer restore');
    f.runtime.cancelRestore();
    assert.equal(f.timers.size, 0);
  }
  {
    const timers = new Map();
    let timerId = 0;
    const statuses = { Disconnected: 0, Connecting: 1, Connected: 2 };
    let status = statuses.Disconnected;
    let starts = 0;
    const listeners = [];
    const controller = { VpnStatus: statuses, VpnController: {
      get status() { return status; },
      lastDisconnectReason: 'abnormal',
      wantsConnected: () => true,
      bindManagedRouting() {},
      cancelRecovery() {},
      onPhase: () => () => {},
      recover: (done) => done(false),
      onChanged: (listener) => { listeners.push(listener); return () => {}; },
      start: () => { starts++; status = statuses.Connecting; listeners.slice().forEach(fn => fn(status)); },
      trafficSession: () => ''
    } };
    const setStatus = (next) => { status = next; listeners.slice().forEach(fn => fn(status)); };
    const settings = { autoRestore: true, vpnWasConnected: true, keepAlive: false };
    const runtime = load('AppRuntime', {
      '@kit.NetworkKit': { connection: { hasDefaultNetSync: () => true } },
      './ConnectionCards': { ConnectionCards: { publish() {} } },
      './DiagnosticsService': { DiagnosticsService: { initialize: async () => true, observe: () => () => {}, record: async () => true } },
      './TrafficLedger': { TrafficLedger: { sample: async () => null } },
      './VpnController': controller,
      './ProfileStore': { ProfileStore: { getActiveFile: () => 'active-profile' } },
      './ManagedRouting': { ManagedRouting: { bindVpnState() {}, bindReconnect() {} } },
      './Settings': { Settings: { load: () => settings } },
      './Logger': { Logger: { info() {}, warn() {}, error() {} } },
      './LiveViewKeeper': { LiveViewKeeper: { rebindContext() {}, setForeground() {}, ensure() {}, start: async () => true, stop: async () => {} } },
      './AutoUpdater': { AutoUpdater: { rebindContext() {}, checkAndRun: async () => {}, start() {}, stop() {} } }
    }, timers);
    runtime.AppRuntime.initialize({});
    assert.equal(timers.size, 1, 'initial disconnected state schedules first recovery');
    let first = timers.entries().next().value;
    timers.delete(first[0]); first[1].fn(); await flush();
    assert.equal(starts, 1, 'first automatic start runs');
    assert.equal(status, statuses.Connecting);
    setStatus(statuses.Disconnected); await flush();
    assert.equal(timers.size, 1, 'automatic Connecting -> Disconnected timeout schedules next tier');
    const second = timers.entries().next().value;
    assert.equal(second[1].delay, 15000, 'second automatic start uses next backoff tier');
    timers.delete(second[0]); second[1].fn(); await flush();
    assert.equal(starts, 2, 'second automatic start runs after timeout');
    runtime.AppRuntime.cancelRestore();
  }
  console.log('PASS: Wave 1B runtime/controller cancellation, Ability ownership, fresh recovery, and 2s->15s->1m->5m backoff');
})().catch(error => { console.error(error); process.exitCode = 1; });
