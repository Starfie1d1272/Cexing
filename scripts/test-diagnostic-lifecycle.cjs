// Actual production phase/owner methods for Wave 1B; no SDK rendering or physical VPN claim.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require('./ci/transpile-arkts.cjs');
const { load: controllerFixture } = require('./test-vpn-recovery.cjs');
const flush = () => new Promise(resolve => setImmediate(resolve));

function compile(name) {
  return ts.transpileModule(fs.readFileSync(path.join(__dirname,
    '../cexing/entry/src/main/ets/lib', name + '.ets'), 'utf8')).outputText;
}

function runtimeFixture() {
  const events = [], phaseListeners = [], statusListeners = [];
  let phaseOff = 0, observeOff = 0, fail = false;
  const controller = {
    status: 0,
    lastDisconnectReason: 'none',
    wantsConnected: () => false,
    cancelRecovery() {},
    bindManagedRouting() {},
    stopUnconfirmed: () => false,
    verify: async () => {},
    trafficSession: () => '',
    onChanged: fn => statusListeners.push(fn),
    onPhase: fn => { phaseListeners.push(fn); return () => { phaseOff++; phaseListeners.splice(phaseListeners.indexOf(fn), 1); }; },
    recover: fn => { events.push('recover'); fn(false); }
  };
  const diagnostics = {
    initialize: ctx => { events.push('initialize'); if (fail) throw Error('synthetic collector'); return Promise.resolve(true); },
    observe: ctx => { events.push('observe'); if (fail) throw Error('synthetic collector'); return () => observeOff++; },
    record: (ctx, event) => { events.push({ ctx, event }); if (fail) throw Error('synthetic collector'); return Promise.resolve(true); }
  };
  const modules = {
    '@kit.NetworkKit': { connection: { hasDefaultNetSync: () => true } },
    './VpnController': { VpnController: controller, VpnStatus: { Disconnected: 0, Connecting: 1, Connected: 2, Disconnecting: 3 } },
    './DiagnosticsService': { DiagnosticsService: diagnostics },
    './TrafficLedger': { TrafficLedger: { sample: async () => null } },
    './ConnectionCards': { ConnectionCards: { publish() {} } },
    './LiveViewKeeper': { LiveViewKeeper: { rebindContext() {}, setForeground() {}, start: async () => true, stop: async () => {}, ensure() {} } },
    './AutoUpdater': { AutoUpdater: { rebindContext() {}, start() {}, stop() {}, checkAndRun: async () => {} } },
    './Settings': { Settings: { load: () => ({ autoRestore: false, vpnWasConnected: false }) } },
    './ProfileStore': { ProfileStore: { getActiveFile: () => '' } },
    './Logger': { Logger: { warn() {}, info() {} } }
  };
  const host = {
    exports: {},
    require: name => { assert.ok(name in modules, name); return modules[name]; },
    setTimeout: () => 1,
    clearTimeout() {},
    setInterval: () => 2,
    clearInterval() {}
  };
  vm.runInNewContext(compile('AppRuntime'), host);
  return {
    runtime: host.exports.AppRuntime, controller, events, phaseListeners, statusListeners,
    counts: () => ({ phaseOff, observeOff }), fail: value => { fail = value; },
    emit: s => { controller.status = s; statusListeners.forEach(fn => fn(s)); }
  };
}

(async () => {
  const actual = controllerFixture({ throwStart: true });
  actual.options.throwStart = { code: 201, message: 'https://private.example/secret' };
  const phases = [];
  const detach = actual.VpnController.onPhase(event => phases.push(event));
  actual.VpnController.onPhase(() => { throw Error('synthetic recorder failure'); });
  assert.equal(actual.VpnController.start(actual.context), true);
  await flush();
  assert.equal(actual.VpnController.status, actual.VpnStatus.Disconnected);
  assert.equal(phases.find(e => e.stage === 'authorization' && e.outcome === 'failed').code, '201');
  assert.equal(phases[0].object, phases[1].object, 'phase records retain the same opaque VPN session association');
  assert.ok(!JSON.stringify(phases).includes('private.example'));
  detach();
  const count = phases.length;
  actual.VpnController.start(actual.context);
  await flush();
  assert.equal(phases.length, count);

  const owner = runtimeFixture(), first = {}, second = {};
  owner.runtime.initialize(first);
  assert.deepEqual(owner.events.slice(0, 3), ['initialize', 'observe', 'recover']);
  owner.runtime.initialize(second);
  assert.deepEqual(owner.counts(), { phaseOff: 1, observeOff: 1 });
  owner.runtime.abilityDestroyed(first);
  assert.deepEqual(owner.counts(), { phaseOff: 1, observeOff: 1 }, 'old Ability cannot dispose the current observer');
  owner.emit(2);
  owner.runtime.abilityDestroyed(second);
  assert.equal(owner.phaseListeners.length, 1, 'runtime keeps diagnostics while VPN survives window closure');
  owner.emit(0);
  assert.deepEqual(owner.counts(), { phaseOff: 2, observeOff: 2 });

  const broken = runtimeFixture();
  broken.fail(true);
  let ready = 0;
  broken.runtime.initialize({}, () => ready++);
  assert.equal(ready, 1, 'collector initialization failure cannot gate recovery');
  broken.phaseListeners[0]({ operation: 'vpn', stage: 'authorization', outcome: 'failed', code: '201' });
  assert.equal(broken.controller.status, 0);

  // Old Go journals/probes/vocabularies are removed; remaining diagnostics are bounded.
  for (const removed of ['core/diagnostics_store.go', 'core/diagnostics_kernel.go', 'core/diagnostics_fields.go']) {
    assert.equal(fs.existsSync(path.join(__dirname, '..', removed)), false, `${removed} must stay removed`);
  }
  const checkSource = fs.readFileSync(path.join(__dirname, '../core/diagnostics_check.go'), 'utf8');
  assert.ok(checkSource.includes('input.Kind != "dns"'));
  for (const removed of ['diagnosticStages', 'diagnosticReasons', 'bandwidth', 'connection', 'delay']) {
    assert.ok(!checkSource.includes(removed), `diagnostics_check.go must not retain ${removed}`);
  }
  const bounded = /^[0-9a-zA-Z_:-]{1,64}$/;
  for (const e of phases) {
    assert.match(e.operation, bounded);
    assert.match(e.stage, bounded);
    assert.match(e.outcome, /^[a-z]{1,16}$/);
    if (e.reason) assert.match(e.reason, bounded);
    if (e.code) assert.ok(bounded.test(e.code) || /^[-0-9]{1,20}$/.test(e.code), e.code);
  }
  await flush();
  console.log('PASS: Wave 1B lifecycle phases, runtime observer ownership, fixed-code redaction and collector failure isolation');
})().catch(e => { console.error(e); process.exitCode = 1; });
