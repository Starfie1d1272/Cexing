// Execute the production Wave 1B VpnController with synthetic platform/Controller replies.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require('./ci/transpile-arkts.cjs');
const flush = () => new Promise(resolve => setImmediate(resolve));

function load(options = {}) {
  const probes = [], timers = [], calls = { bind: 0, start: 0, stop: 0, disconnect: [], startWants: [] };
  let callbacks, lastError = '';
  let resolveAuth;
  const auth = options.delayedAuth ? new Promise(r => { resolveAuth = r; }) : Promise.resolve();
  const settings = { accessMode: 'all', accessList: [], ipv6: false, vpnWasConnected: false,
    mixedPort: 7890, logLevel: 'info', allowLan: false, mode: 'rule', logToFile: false };
  const remote = { sendMessageRequest: async () => { throw Error('HostBinding carries no IPC'); } };
  const phaseModule = { exports: {} };
  vm.runInNewContext(ts.transpileModule(fs.readFileSync(
    path.join(__dirname, '../cexing/entry/src/main/ets/lib/VpnPhases.ets'), 'utf8')).outputText, phaseModule);
  const modules = {
    './VpnPhases': phaseModule.exports,
    '@kit.NetworkKit': {
      vpnExtension: {
        startVpnExtensionAbility: (want) => {
          calls.start++;
          calls.startWants.push(want);
          if (options.throwStart) throw (typeof options.throwStart === 'object' ? options.throwStart : Error('synthetic authorization failure'));
          return auth;
        },
        stopVpnExtensionAbility: async () => {
          calls.stop++;
          if (options.failStop) throw Error('synthetic stop failure');
        }
      }
    },
    '@kit.CoreFileKit': { fileIo: { accessSync: () => lastError.length > 0, readTextSync: () => lastError } },
    './Logger': { Logger: { info() {}, warn() {}, error() {} } },
    './CoreApi': {
      CoreApi: {
        bindContext() {},
        isAlive: () => new Promise(resolve => probes.push(resolve)),
        getControllerSession: async () => options.controllerSession ?? '0123456789abcdef0123456789abcdef'
      }
    },
    './Settings': {
      Settings: {
        isLanPersistenceUncertain: () => false,
        idle: async () => {},
        load: () => settings,
        save: async () => {},
        restartKey: () => 'key'
      }
    },
    './ProfileStore': {
      ProfileStore: {
        getActiveFile: () => '',
        getProfileRouting: () => ({ strategy: 'original', aiPolicy: { mode: 'auto' }, manualOnlyProxies: [] })
      }
    },
    './ManagedRouting': {
      ManagedRouting: {
        buildStartupHostSettings: s => JSON.stringify({
          mixedPort: s.mixedPort, logLevel: s.logLevel, allowLan: s.allowLan, mode: s.mode, logToFile: s.logToFile
        }),
        lockAutoStrategyIfNeeded: async () => null
      }
    },
    '@kit.IPCKit': { rpc: {} },
    './ConnectionFailure': {
      ConnectionFailures: {
        classify: (phase, msg) => ({ phase, code: msg === '2203002' ? '2203002' : '' }),
        decode: () => null,
        label: () => '连接服务不可用，请重试'
      }
    }
  };
  const context = {
    filesDir: '/synthetic',
    applicationInfo: { name: 'test.bundle' },
    connectServiceExtensionAbility: (want, value) => {
      calls.bind++;
      assert.equal(want.parameters, undefined, 'HostBinding observation bind must not pass EXPLICIT_START or VPN_CONFIG');
      if (options.throwBind) throw Error('synthetic binding failure');
      callbacks = value;
      if (options.autoBind) Promise.resolve().then(() => value.onConnect({}, remote));
      return options.id ?? 0;
    },
    disconnectServiceExtensionAbility: async id => {
      calls.disconnect.push(id);
    }
  };
  const host = {
    AppStorage: { setOrCreate() {} },
    exports: {},
    require: name => { assert.ok(name in modules, name); return modules[name]; },
    setTimeout: fn => { timers.push(fn); return timers.length; },
    clearTimeout() {},
    Date
  };
  vm.runInNewContext(ts.transpileModule(fs.readFileSync(
    path.join(__dirname, '../cexing/entry/src/main/ets/lib/VpnController.ets'), 'utf8')).outputText, host);
  return {
    ...host.exports, context, probes, calls, timers, settings, resolveAuth, options,
    connected: () => callbacks.onConnect({}, remote),
    lost: () => callbacks.onDisconnect()
  };
}

async function recover(f, alive = true) {
  let result;
  f.VpnController.recover(v => { result = v; }, f.context);
  f.probes.shift()(alive);
  await flush();
  if (alive && !f.options.throwBind && !f.options.autoBind) {
    f.connected();
    await flush();
  }
  return result;
}

module.exports = { load, recover };

if (require.main === module) {
  (async () => {
    // 1. Cold recovery uses Controller probe + lightweight HostBinding, never starts TUN
    const f = load();
    assert.equal(await recover(f, true), true);
    assert.equal(f.VpnController.status, f.VpnStatus.Connected);
    assert.equal(f.VpnController.getTunCreateObserved(), true);
    assert.equal(f.calls.start, 0, 'cold recovery never authorizes or starts another TUN');
    assert.equal(await f.VpnController.stop(f.context), true);
    assert.deepEqual(f.calls.disconnect, [0], 'zero is a legal binding identity');
    assert.equal(f.VpnController.wantsConnected(), false, 'explicit stop revokes intent');
    assert.equal(f.VpnController.needsStop(), false, 'no persistent unknown lock state');

    // 2. Repeated recover() supersedes earlier callback
    const repeated = load();
    let old = 0, newest;
    repeated.VpnController.recover(() => old++, repeated.context);
    repeated.VpnController.recover(v => { newest = v; }, repeated.context);
    repeated.probes[0](true);
    repeated.probes[1](true);
    await flush();
    repeated.connected();
    await flush();
    assert.equal(old, 0);
    assert.equal(newest, true);
    assert.equal(repeated.calls.bind, 1);

    // 3. Explicit start sends EXPLICIT_START + MTU 1400 + empty excluded routes, coalesces duplicates
    const starter = load({ autoBind: true });
    assert.equal(starter.VpnController.start(starter.context), true);
    assert.equal(starter.VpnController.start(starter.context), true, 'duplicate start coalesced');
    await flush();
    assert.equal(starter.calls.start, 1);
    const startWant = starter.calls.startWants[0];
    assert.equal(startWant.parameters.EXPLICIT_START, true);
    assert.equal(startWant.parameters.VPN_CONFIG.mtu, 1400);
    assert.equal(startWant.parameters.VPN_CONFIG.routes.filter(r => r.isExcludedRoute).length, 0);
    starter.probes.shift()(true);
    await flush();
    assert.equal(starter.VpnController.status, starter.VpnStatus.Connected);
    assert.equal(starter.VpnController.wantsConnected(), true);

    // 4. Service disconnect sets Disconnected with abnormal reason, does NOT lock next start
    starter.lost();
    assert.equal(starter.VpnController.status, starter.VpnStatus.Disconnected);
    assert.equal(starter.VpnController.lastDisconnectReason, 'abnormal');
    assert.equal(starter.VpnController.needsStop(), false);

    // 5. Cancel recovery prevents late probe from binding or committing Connected
    const late = load();
    let completed = 0;
    late.VpnController.recover(() => completed++, late.context);
    late.VpnController.cancelRecovery();
    late.probes[0](true);
    await flush();
    assert.equal(late.calls.bind, 0);
    assert.equal(completed, 0);

    // 6. Stop while start is awaiting authorization cancels start and revokes intent
    const cancel = load({ delayedAuth: true });
    cancel.VpnController.start(cancel.context);
    const stop = cancel.VpnController.stop(cancel.context);
    await flush();
    assert.equal(cancel.VpnController.wantsConnected(), false);
    cancel.resolveAuth();
    assert.equal(await stop, true);
    assert.equal(cancel.calls.bind, 0);
    assert.equal(cancel.calls.stop, 1);

    // 7. Synchronous authorization failure revokes intent and returns Disconnected
    const syncFailure = load({ throwStart: true });
    syncFailure.VpnController.start(syncFailure.context);
    await flush();
    assert.equal(syncFailure.VpnController.status, syncFailure.VpnStatus.Disconnected);
    assert.equal(syncFailure.VpnController.wantsConnected(), false);
    assert.equal(syncFailure.VpnController.lastDisconnectReason, 'revoked');

    // 8. verify() checks Controller liveness and disconnects when dead
    const verifyCase = load({ autoBind: true });
    await recover(verifyCase, true);
    const checking = verifyCase.VpnController.verify(verifyCase.context);
    verifyCase.probes.shift()(false);
    await checking;
    assert.equal(verifyCase.VpnController.status, verifyCase.VpnStatus.Disconnected);
    assert.equal(verifyCase.VpnController.lastDisconnectReason, 'abnormal');

    console.log('PASS: Wave 1B single-queue VpnController, explicit start MTU 1400, HostBinding, no unknown lock, recovery cancellation');
  })().catch(e => { console.error(e); process.exitCode = 1; });
}
