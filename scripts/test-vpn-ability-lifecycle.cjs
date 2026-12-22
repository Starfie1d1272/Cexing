// VPN extension startup cancellation and cleanup ownership regression; host mocks only.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { transpileModule } = require('./ci/transpile-arkts.cjs');

const root = path.resolve(__dirname, '..');
const flush = async () => { for (let i = 0; i < 30; i++) await new Promise(resolve => setImmediate(resolve)); };
const deferred = () => { let resolve; const promise = new Promise(r => { resolve = r; }); return { promise, resolve }; };
const validSettings = JSON.stringify({
  ipv6: false, mixedPort: 7890, logLevel: 'warning', allowLan: false, mode: 'rule', logToFile: false,
  aiPolicy: { mode: 'auto' }, directDns: []
});

function fixture(options = {}) {
  const calls = { destroy: 0, stopCore: 0, startTun: 0, stopAbility: 0 };
  const core = {
    initCore: options.init || (async () => ''),
    startTun: async (...args) => { calls.startTun++; return options.start ? options.start(...args) : ''; },
    stopCore: async () => { calls.stopCore++; }
  };
  const connection = {
    create: options.create || (async () => 7),
    protectProcessNet: async () => {},
    destroy: async () => { calls.destroy++; }
  };
  const io = { OpenMode: { READ_WRITE: 1, CREATE: 2, TRUNC: 4 },
    openSync: () => ({ fd: 1 }), writeSync: () => 0, closeSync: () => {} };
  const modules = {
    'libentry.so': core,
    '@kit.NetworkKit': {
      vpnExtension: {
        createVpnConnection: () => connection,
        stopVpnExtensionAbility: async () => { calls.stopAbility++; }
      },
      VpnExtensionAbility: class {}
    },
    '@kit.IPCKit': { rpc: { RemoteObject: class { constructor(_descriptor) {} } } },
    '@kit.BasicServicesKit': { deviceInfo: { sdkApiVersion: 22 } },
    '@kit.AbilityKit': { AbilityConstant: {}, Configuration: {}, EnvironmentCallback: {}, Want: {} },
    '@kit.ArkTS': { process: { ProcessManager: class { exit() {} } } },
    '@kit.CoreFileKit': { fileIo: io },
    '../lib/ZashboardAssets': { ZashboardAssets: { prepare: async () => ({ directory: '', version: '' }) } },
    '../lib/GeoDataAssets': { GeoDataAssets: { inspect: async () => 'ready', restore: async () => {} } },
    '../lib/Logger': { Logger: { info() {}, warn() {}, error() {} } },
    '../lib/ProfileStore': { ProfileStore: { getSnapshotContent: () => 'proxies:\n  - {name: n, type: direct}\n' } },
    '../lib/CoreApi': { CoreApi: { bindContext() {}, freeMemory: async () => true } },
    '../lib/ConnectionFailure': {
      ConnectionFailures: { encode: () => '', classify: () => ({}), decode: () => null }
    }
  };
  const sandbox = { exports: {}, require: id => { assert.ok(id in modules, `Missing mock ${id}`); return modules[id]; },
    setTimeout: () => 1, clearTimeout() {}, Date, JSON, Object, Array, Number, Promise, Error, Math };
  const source = fs.readFileSync(path.join(root, 'cexing/entry/src/main/ets/vpnability/CexingVpnAbility.ets'), 'utf8');
  vm.runInNewContext(transpileModule(source).outputText, sandbox);
  const Ability = sandbox.exports.default;
  const ability = new Ability();
  const appContext = { on: () => 1, off: () => ({ catch() {} }) };
  ability.context = { filesDir: '/synthetic', applicationInfo: { name: 'test.bundle' }, getApplicationContext: () => appContext };
  const want = { parameters: {
    EXPLICIT_START: true, SESSION_ID: 'session-1',
    VPN_CONFIG: { isIPv6Accepted: false },
    HOST_SETTINGS: validSettings,
    SNAPSHOT_CURRENT: 'snapshot-current', SNAPSHOT_LKG: ''
  } };
  return { ability, want, calls };
}

(async () => {
  {
    const init = deferred();
    const f = fixture({ init: () => init.promise });
    f.ability.onCreate(f.want);
    await flush();
    f.ability.onDestroy();
    await flush();
    assert.equal(f.calls.destroy, 1, 'cancelled startup destroys acquired TUN before waiting for init');
    assert.equal(f.calls.stopCore, 0, 'stopCore waits for in-flight init to settle');
    init.resolve('');
    await flush();
    assert.equal(f.calls.stopCore, 1, 'late init success is stopped exactly once during cleanup');
    assert.equal(f.calls.startTun, 0, 'cancelled startup never starts TUN core');
    assert.equal(f.calls.destroy, 1, 'original TUN is still destroyed only once');
    f.ability.onDestroy();
    await flush();
    assert.equal(f.calls.stopCore, 1, 'repeated destroy cleanup is idempotent');
  }
  {
    const create = deferred();
    const f = fixture({ create: () => create.promise });
    f.ability.onCreate(f.want);
    await flush();
    f.ability.onDestroy();
    await flush();
    assert.equal(f.calls.destroy, 0, 'no TUN existed when destroy began');
    create.resolve(9);
    await flush();
    assert.equal(f.calls.destroy, 1, 'late TUN creation is reclaimed after cancellation');
    assert.equal(f.calls.stopCore, 0, 'core was never initialized');
  }
  {
    const start = deferred();
    const f = fixture({ start: () => start.promise });
    f.ability.onCreate(f.want);
    await flush();
    assert.equal(f.calls.startTun, 1, 'startup reached core start');
    f.ability.onDestroy();
    await flush();
    assert.equal(f.calls.destroy, 1, 'cancelled startup destroys assigned TUN immediately');
    start.resolve('');
    await flush();
    assert.equal(f.calls.stopCore, 1, 'late core start still stops core once');
    assert.equal(f.calls.destroy, 1, 'assigned TUN is not destroyed twice');
  }
  console.log('PASS: VPN extension startup cancellation destroys original/late TUN and stops late init/start once');
})().catch(error => { console.error(error); process.exitCode = 1; });
