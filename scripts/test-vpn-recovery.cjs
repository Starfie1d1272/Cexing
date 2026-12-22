// Execute the production VpnController with synthetic platform/Controller replies.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require('./ci/transpile-arkts.cjs');
const flush = async () => { for (let i = 0; i < 12; i++) await new Promise(resolve => setImmediate(resolve)); };
const SESSION = '0123456789abcdef0123456789abcdef';
const DIGEST = 'a'.repeat(64);
const active = (session = SESSION, digest = DIGEST) => ({ status: 'active', session, configDigest: digest, configRevision: 1 });
const inactive = () => ({ status: 'inactive', session: '', configDigest: '' });
const unreachable = () => ({ status: 'unreachable', session: '', configDigest: '' });

function load(options = {}) {
  const probes = [], timers = [];
  const calls = { bind: 0, start: 0, stop: 0, disconnect: [], startWants: [], stopWants: [], identity: [], verified: [] };
  const saveCalls = [];
  const settings = { accessMode: 'all', accessList: [], ipv6: false, vpnWasConnected: false,
    mixedPort: 7890, logLevel: 'warning', allowLan: false, mode: 'rule', logToFile: false };
  const remote = { sendMessageRequest: async () => { throw Error('HostBinding carries no IPC'); } };
  let callbacks = null;
  let lastError = '';
  let resolveAuth;
  const auth = options.delayedAuth ? new Promise(r => { resolveAuth = r; }) : Promise.resolve();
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
        stopVpnExtensionAbility: async (want) => {
          calls.stop++;
          calls.stopWants.push(want);
          if (options.failStop) throw Error('synthetic stop failure');
        }
      }
    },
    '@kit.CoreFileKit': { fileIo: { accessSync: () => lastError.length > 0, readTextSync: () => lastError } },
    './Logger': { Logger: { info() {}, warn() {}, error() {} } },
    './CoreApi': {
      CoreApi: {
        bindContext() {},
        getSessionState: () => new Promise(resolve => probes.push(resolve)),
        configurationIdentity: async (content, overrides) => {
          calls.identity.push({ content, overrides });
          return options.identity ? options.identity(content, overrides) : '';
        }
      }
    },
    './Settings': {
      Settings: {
        isLanPersistenceUncertain: () => false,
        idle: async () => {},
        load: () => ({ ...settings }),
        save: async (_ctx, next, fields) => { saveCalls.push({ fields: fields.slice(), vpnWasConnected: next.vpnWasConnected }); },
        restartKey: () => 'key'
      }
    },
    './ProfileStore': {
      ProfileStore: {
        getActiveFile: () => options.activeFile ?? '',
        getProfileRouting: () => ({ aiPolicy: { mode: 'auto' } }),
        getSnapshotRefs: () => options.activeFile
          ? { currentId: 'snap-current', lkgId: 'snap-lkg' } : { currentId: '', lkgId: '' },
        getSnapshotContent: (_ctx, id) =>
          id === 'snap-current' ? (options.currentContent === undefined ? 'current:\n' : options.currentContent) :
          id === 'snap-lkg' ? (options.lkgContent === undefined ? 'lkg:\n' : options.lkgContent) : null,
        markVerifiedContent: (_ctx, file, snapshotId) => { calls.verified.push({ file, snapshotId }); return true; }
      }
    },
    './ManagedRouting': {
      ManagedRouting: {
        bindVpnState() {},
        buildStartupHostSettings: s => JSON.stringify({
          mixedPort: s.mixedPort, logLevel: s.logLevel, allowLan: s.allowLan, mode: s.mode, logToFile: s.logToFile,
          ipv6: s.ipv6, aiPolicy: { mode: 'auto' }, directDns: s.directDns ?? []
        })
      }
    },
    '@kit.IPCKit': { rpc: {} },
    './ConnectionFailure': {
      ConnectionFailures: {
        classify: (phase, msg) => ({ phase, category: 'unknown', code: msg === '2203002' ? 2203002 : 0 }),
        decode: (value) => {
          if (typeof value !== 'string' || value.length === 0) return null;
          try {
            const parsed = JSON.parse(value);
            if (parsed && parsed.failure && typeof parsed.failure.phase === 'string') return parsed.failure;
          } catch (_) {}
          return null;
        },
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
    disconnectServiceExtensionAbility: async id => { calls.disconnect.push(id); }
  };
  const host = {
    AppStorage: { setOrCreate() {} },
    exports: {},
    require: name => { assert.ok(name in modules, name); return modules[name]; },
    setTimeout: (fn, delay) => { timers.push({ fn, delay }); return timers.length; },
    clearTimeout() {},
    Date, JSON, Object, Array, Number, Promise, Error
  };
  vm.runInNewContext(ts.transpileModule(fs.readFileSync(
    path.join(__dirname, '../cexing/entry/src/main/ets/lib/VpnController.ets'), 'utf8')).outputText, host);
  return {
    ...host.exports, context, probes, calls, timers, settings, options, saveCalls, resolveAuth,
    setLastError: value => { lastError = value; },
    connected: () => callbacks.onConnect({}, remote),
    lost: () => callbacks.onDisconnect(),
  };
}

async function fireTimer(f, delay) {
  const index = f.timers.findIndex(t => t.delay === delay);
  assert.ok(index >= 0, `expected timer ${delay}`);
  const timer = f.timers.splice(index, 1)[0];
  timer.fn();
  await flush();
}
async function resolveProbe(f, state) {
  await flush();
  assert.ok(f.probes.length > 0, 'expected session probe');
  f.probes.shift()(state);
  await flush();
}
async function recover(f, state = active()) {
  let result;
  f.VpnController.recover(v => { result = v; }, f.context);
  await resolveProbe(f, state);
  if (state.status === 'active' && !f.options.throwBind && !f.options.autoBind) {
    await flush();
    f.connected();
    await flush();
  }
  return result;
}

module.exports = { load, recover, resolveProbe, active, inactive, unreachable, flush, SESSION, DIGEST };

if (require.main === module) {
  (async () => {
    // 1. Cold recovery uses authenticated active session + HostBinding, never starts TUN.
    const f = load();
    assert.equal(await recover(f, active()), true);
    assert.equal(f.VpnController.status, f.VpnStatus.Connected);
    assert.equal(f.VpnController.trafficSession(), SESSION);
    assert.equal(f.calls.start, 0, 'cold recovery never authorizes or starts another TUN');
    assert.equal(await f.VpnController.stop(f.context), true);
    assert.deepEqual(f.calls.disconnect, [0], 'zero is a legal binding identity');
    assert.equal(f.VpnController.wantsConnected(), false, 'explicit stop revokes intent');
    assert.equal(f.VpnController.stopUnconfirmed(), false);
    assert.equal(f.VpnController.trafficSession(), '');
    assert.equal(f.saveCalls.at(-1).vpnWasConnected, false);

    // 2. Repeated recover() supersedes earlier callback.
    const repeated = load();
    let old = 0, newest;
    repeated.VpnController.recover(() => old++, repeated.context);
    repeated.VpnController.recover(v => { newest = v; }, repeated.context);
    repeated.probes[0](inactive());
    repeated.probes[1](active());
    await flush(); repeated.connected(); await flush();
    assert.equal(old, 0);
    assert.equal(newest, true);
    assert.equal(repeated.calls.bind, 1);

    // 3. Explicit start sends EXPLICIT_START + MTU 1400, coalesces duplicates, and waits for active session.
    const starter = load({ autoBind: true });
    assert.equal(starter.VpnController.start(starter.context), true);
    assert.equal(starter.VpnController.start(starter.context), true, 'duplicate start coalesced');
    await flush();
    assert.equal(starter.calls.start, 1);
    const startWant = starter.calls.startWants[0];
    assert.equal(startWant.parameters.EXPLICIT_START, true);
    assert.equal(startWant.parameters.VPN_CONFIG.mtu, 1400);
    assert.equal(startWant.parameters.VPN_CONFIG.routes.filter(r => r.isExcludedRoute).length, 0);
    // Listener up but inactive is NOT ready; only active session commits Connected.
    await resolveProbe(starter, inactive());
    assert.equal(starter.VpnController.status, starter.VpnStatus.Connecting);
    assert.ok(starter.timers.some(t => t.delay === 500), 'inactive session keeps polling');
    await fireTimer(starter, 500);
    await resolveProbe(starter, active());
    assert.equal(starter.VpnController.status, starter.VpnStatus.Connected);
    assert.equal(starter.VpnController.wantsConnected(), true);

    // 4. Service disconnect without clean stop is abnormal and does not leave a stop retry lock.
    starter.lost();
    assert.equal(starter.VpnController.status, starter.VpnStatus.Disconnected);
    assert.equal(starter.VpnController.lastDisconnectReason, 'abnormal');
    assert.equal(starter.VpnController.stopUnconfirmed(), false);
    assert.equal(starter.VpnController.trafficSession(), '');

    // 5. Readiness failure writes failure and leaves Disconnected without ever committing from /version.
    const failed = load({ autoBind: true });
    failed.setLastError(JSON.stringify({ session: 'unused', failure: { phase: 'core-start', category: 'configuration', code: 0 } }));
    failed.VpnController.start(failed.context);
    await flush();
    const failWant = failed.calls.startWants[0];
    // Make extension failure belong to the current instance so decode matches.
    failed.setLastError(JSON.stringify({ session: failWant.parameters.SESSION_ID, failure: { phase: 'core-start', category: 'configuration', code: 0 } }));
    await resolveProbe(failed, inactive());
    assert.equal(failed.VpnController.status, failed.VpnStatus.Disconnected);
    assert.equal(failed.VpnController.getLastStartFailure()?.phase, 'core-start');

    // 6. Cancel recovery prevents late probe from binding or committing Connected.
    const late = load();
    let completed = 0;
    late.VpnController.recover(() => completed++, late.context);
    late.VpnController.cancelRecovery();
    await resolveProbe(late, active());
    assert.equal(late.calls.bind, 0);
    assert.equal(completed, 0);

    // 7. Stop while start awaits authorization cancels start and revokes intent.
    const cancel = load({ delayedAuth: true });
    cancel.VpnController.start(cancel.context);
    const stop = cancel.VpnController.stop(cancel.context);
    await flush();
    assert.equal(cancel.VpnController.wantsConnected(), false);
    cancel.resolveAuth();
    assert.equal(await stop, true);
    assert.equal(cancel.calls.bind, 0);
    assert.equal(cancel.calls.stop, 1);

    // 8. Synchronous authorization failure revokes intent and returns Disconnected.
    const syncFailure = load({ throwStart: true });
    syncFailure.VpnController.start(syncFailure.context);
    await flush();
    assert.equal(syncFailure.VpnController.status, syncFailure.VpnStatus.Disconnected);
    assert.equal(syncFailure.VpnController.wantsConnected(), false);
    assert.equal(syncFailure.VpnController.lastDisconnectReason, 'revoked');

    // 9. verify(): transient unreachable does not disconnect until threshold; inactive/replaced disconnect immediately.
    const verifyCase = load({ autoBind: true });
    await recover(verifyCase, active());
    for (let i = 0; i < 2; i++) {
      const checking = verifyCase.VpnController.verify(verifyCase.context);
      await resolveProbe(verifyCase, unreachable());
      await checking;
      assert.equal(verifyCase.VpnController.status, verifyCase.VpnStatus.Connected, 'transient unreachable tolerated');
    }
    const checking = verifyCase.VpnController.verify(verifyCase.context);
    await resolveProbe(verifyCase, unreachable());
    await checking;
    assert.equal(verifyCase.VpnController.status, verifyCase.VpnStatus.Disconnected);
    assert.equal(verifyCase.VpnController.lastDisconnectReason, 'abnormal');

    const inactiveCase = load({ autoBind: true });
    await recover(inactiveCase, active());
    const inactiveCheck = inactiveCase.VpnController.verify(inactiveCase.context);
    await resolveProbe(inactiveCase, inactive());
    await inactiveCheck;
    assert.equal(inactiveCase.VpnController.status, inactiveCase.VpnStatus.Disconnected);

    const replacedCase = load({ autoBind: true });
    await recover(replacedCase, active(SESSION));
    const replacedCheck = replacedCase.VpnController.verify(replacedCase.context);
    await resolveProbe(replacedCase, active('fedcba9876543210fedcba9876543210', DIGEST));
    await replacedCheck;
    assert.equal(replacedCase.VpnController.status, replacedCase.VpnStatus.Disconnected);

    // 10. Stop failure is verified against session; blocks new starts; retry clears unconfirmed state.
    const stopRetry = load({ autoBind: true });
    await recover(stopRetry, active());
    stopRetry.options.failStop = true;
    const failedStop = stopRetry.VpnController.stop(stopRetry.context);
    await resolveProbe(stopRetry, active());
    assert.equal(await failedStop, false);
    assert.equal(stopRetry.VpnController.status, stopRetry.VpnStatus.Disconnected);
    assert.equal(stopRetry.VpnController.stopUnconfirmed(), true);
    assert.equal(stopRetry.VpnController.start(stopRetry.context), false, 'start waits for confirmed disconnect');
    stopRetry.options.failStop = false;
    assert.equal(await stopRetry.VpnController.stop(stopRetry.context), true);
    assert.equal(stopRetry.VpnController.stopUnconfirmed(), false);
    assert.equal(stopRetry.calls.stop, 2, 'one failed stop attempt then one confirmed retry');

    // 11. Startup passes captured snapshot refs and exact HOST_SETTINGS; host verifies current/LKG digest and commits by snapshot ID.
    const startup = load({ autoBind: true, activeFile: 'profile-1',
      identity: async (content) => content === 'current:\n' ? DIGEST : 'b'.repeat(64) });
    startup.settings.ipv6 = true;
    startup.settings.directDns = ['https://dns.example/dns-query'];
    assert.equal(startup.VpnController.start(startup.context), true);
    await resolveProbe(startup, active());
    assert.equal(startup.VpnController.status, startup.VpnStatus.Connected);
    const verifyWant = startup.calls.startWants[0];
    assert.equal(verifyWant.parameters.SNAPSHOT_CURRENT, 'snap-current');
    assert.equal(verifyWant.parameters.SNAPSHOT_LKG, 'snap-lkg');
    const hostSettings = JSON.parse(verifyWant.parameters.HOST_SETTINGS);
    assert.equal(hostSettings.ipv6, true, 'startup HOST_SETTINGS carries this session IPv6 decision');
    assert.equal(verifyWant.parameters.VPN_CONFIG.isIPv6Accepted, true);
    assert.equal(verifyWant.parameters.HOST_SETTINGS, JSON.stringify(hostSettings));
    assert.deepEqual(Array.from(startup.calls.verified), [{ file: 'profile-1', snapshotId: 'snap-current' }]);
    assert.equal(startup.calls.identity[0].content, 'current:\n');
    assert.equal(startup.calls.identity[0].overrides, verifyWant.parameters.HOST_SETTINGS, 'digest uses the same settings text passed to extension');

    const lkgVerify = load({ autoBind: true, activeFile: 'profile-1', currentContent: null,
      identity: async (content) => content === 'lkg:\n' ? DIGEST : 'c'.repeat(64) });
    // Make current read unavailable so the extension-used LKG snapshot is the verified candidate.
    assert.equal(lkgVerify.VpnController.start(lkgVerify.context), true);
    await resolveProbe(lkgVerify, active());
    assert.equal(lkgVerify.VpnController.status, lkgVerify.VpnStatus.Connected);

    assert.deepEqual(Array.from(lkgVerify.calls.verified), [{ file: 'profile-1', snapshotId: 'snap-lkg' }], 'LKG fallback verification commits LKG snapshot ID');

    console.log('PASS: session-authoritative readiness, transient verify threshold, stop verification/retry and recovery cancellation');
  })().catch(e => { console.error(e); process.exitCode = 1; });
}
