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
    needsStop: () => false,
    getLastStopCompleted: () => null,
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
    './LiveViewKeeper': { LiveViewKeeper: { rebindContext() {}, start: async () => true, stop: async () => {}, ensure() {} } },
    './AutoUpdater': { AutoUpdater: { rebindContext() {}, start() {}, stop() {}, checkAndRun: async () => {} } },
    './Settings': { Settings: { load: () => ({ autoRestore: false, vpnWasConnected: false }) } },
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

  const helpers = { exports: {} };
  vm.runInNewContext(compile('VpnPhases'), helpers);
  assert.equal(helpers.exports.VpnPhases.code({ code: 201, message: 'secret' }, 'FIXED'), '201');
  assert.equal(helpers.exports.VpnPhases.code({ code: 'https://private.example' }, 'FIXED'), 'FIXED');
  assert.equal(helpers.exports.VpnPhases.valid({ sequence: 1, stage: 'protect', outcome: 'failed', code: '201', durationMs: 4 }), true);
  assert.equal(helpers.exports.VpnPhases.valid({ sequence: 2, stage: 'protect', outcome: 'failed', code: 'https://private.example', durationMs: 4 }), false);
  assert.equal(helpers.exports.VpnPhases.code({ code: 4294967296 }, 'FIXED'), 'FIXED');

  const vocabSource = fs.readFileSync(path.join(__dirname, '../core/diagnostics_fields.go'), 'utf8');
  const vocabulary = name => new Set(vocabSource.match(new RegExp('const ' + name + ' = "([^"]+)"'))[1].split(/\s+/));
  const codes = new Set(vocabSource.match(/const fixed = "([^"]+)"/)[1].split(/\s+/));
  for (const e of phases) {
    assert.ok(vocabulary('diagnosticOperations').has(e.operation), e.operation);
    assert.ok(vocabulary('diagnosticStages').has(e.stage), e.stage);
    assert.ok(vocabulary('diagnosticOutcomes').has(e.outcome), e.outcome);
    if (e.reason) assert.ok(vocabulary('diagnosticReasons').has(e.reason), e.reason);
    if (e.code) assert.ok(codes.has(e.code) || (/^-?\d+$/.test(e.code) && Number(e.code) >= -2147483648 && Number(e.code) <= 4294967295), e.code);
  }
  await flush();
  console.log('PASS: Wave 1B lifecycle phases, runtime observer ownership, fixed-code redaction and collector failure isolation');
})().catch(e => { console.error(e); process.exitCode = 1; });
