// Usage: source scripts/env.sh && node scripts/test-controller-client.cjs
// Exercise the actual ArkTS client with synthetic credentials and mocked kits.
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require('./ci/transpile-arkts.cjs');
const source = fs.readFileSync(path.join(__dirname, '../cexing/entry/src/main/ets/lib/CoreApi.ets'), 'utf8');
const output = ts.transpileModule(source, { compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 } }).outputText;
const secret = 'a'.repeat(64);
let stored = secret;
const logs = [];
const requests = [];
const sockets = [];
const timers = new Map();
let nextTimer = 1;
let destroys = 0;
let totals = null;
let sessionResponse = { responseCode: 200, result: JSON.stringify({ active: true, session: '1'.repeat(32), configDigest: '2'.repeat(64) }) };
let versionResponse = { responseCode: 200, result: '{"version":"1.2.3"}' };
let configResponse = { responseCode: 204, result: '' };
let configTransportFailure = false;

const modules = {
  '@kit.AbilityKit': { application: { getApplicationContext: () => ({ createModuleContext: () => ({ filesDir: '/private/entry/files' }) }) } },
  '@kit.CoreFileKit': { fileIo: { readTextSync: file => {
    assert.equal(file, '/private/entry/files/controller-security/secret');
    if (stored === null) throw new Error('unavailable');
    return stored;
  } } },
  '@kit.ArkTS': { util: {
    TextEncoder: { create: () => ({ encodeInto: text => new Uint8Array(Buffer.from(text, 'utf8')) }) },
    TextDecoder: { create: () => ({ decodeToString: bytes => Buffer.from(bytes).toString('utf8') }) }
  } },
  '@kit.CryptoArchitectureKit': { cryptoFramework: { createMd: () => {
    const md = crypto.createHash('sha256');
    return { update: async blob => { md.update(blob.data); }, digest: async () => ({ data: new Uint8Array(md.digest()) }) };
  } } },
  './Logger': { Logger: { info: (...args) => logs.push(args), warn: (...args) => logs.push(args) } },
  '@kit.NetworkKit': {
    http: { RequestMethod: { GET: 'GET', PUT: 'PUT' }, createHttp: () => ({
      request: async (url, options) => {
        requests.push({ url, options });
        if (url.endsWith('/version')) return versionResponse;
        if (url.endsWith('/ohos/session')) return sessionResponse;
        if (url.endsWith('/ohos/traffic-total')) return { responseCode: 200, result: JSON.stringify(totals) };
        if (url.endsWith('/configs') && options.method === 'PUT') {
          if (configTransportFailure) throw new Error(`timeout Authorization: ${options.header.Authorization}`);
          return configResponse;
        }
        // An exception can contain the sensitive header. Client must not log it.
        throw new Error(`transport failed Authorization: ${options.header.Authorization}`);
      }, destroy: () => { destroys++; }
    }) },
    webSocket: { createWebSocket: () => {
      const events = {};
      const ws = {
        events, on: (name, callback) => { events[name] = callback; }, off: name => { delete events[name]; },
        close: async () => { ws.closed = true; },
        connect: async (url, options) => { ws.url = url; ws.options = options; }
      };
      sockets.push(ws);
      return ws;
    } }
  }
};
const context = { exports: {}, require: name => { assert.ok(name in modules, name); return modules[name]; },
  setTimeout: (fn, delay) => { const id = nextTimer++; timers.set(id, { fn, delay }); return id; },
  clearTimeout: id => timers.delete(id), Uint8Array, ArrayBuffer, JSON, Object, Promise, Math, Buffer };
vm.runInNewContext(output, context);
const { CoreApi } = context.exports;
function fireTimer() { const [id, entry] = timers.entries().next().value; timers.delete(id); if (typeof entry === 'function') entry(); else entry.fn(); }
(async () => {
  // Cold process resolves entry module context without modifying AppRuntime.
  assert.equal(await CoreApi.getVersion(), '1.2.3', '/version is display metadata only');
  assert.equal(requests[0].options.header.Authorization, `Bearer ${secret}`);
  assert.equal(await CoreApi.getConfigs(), null);
  assert.equal(destroys, 2);
  stored = null;
  assert.equal(await CoreApi.getVersion(), null);
  assert.equal((await CoreApi.getSessionState()).status, 'unreachable');
  assert.equal(requests.length, 2, 'Missing credentials must prevent anonymous requests');
  stored = 'bad';
  assert.equal(CoreApi.getControllerAccess(), null);
  stored = secret;

  // Session authority distinguishes active/inactive/unreachable and malformed payloads.
  let state = await CoreApi.getSessionState();
  assert.equal(state.status, 'active');
  assert.equal(state.session, '1'.repeat(32));
  assert.equal(state.configDigest, '2'.repeat(64));
  assert.equal(requests.at(-1).url, 'http://127.0.0.1:9090/ohos/session');
  sessionResponse = { responseCode: 200, result: JSON.stringify({ active: false }) };
  assert.equal((await CoreApi.getSessionState()).status, 'inactive');
  sessionResponse = { responseCode: 200, result: JSON.stringify({ active: true, session: 'bad' }) };
  assert.equal((await CoreApi.getSessionState()).status, 'unreachable');
  sessionResponse = { responseCode: 401, result: '' };
  assert.equal((await CoreApi.getSessionState()).status, 'unreachable');
  sessionResponse = { responseCode: 200, result: JSON.stringify({ active: true, session: '1'.repeat(32), configDigest: '2'.repeat(64) }) };
  versionResponse = { responseCode: 200, result: '{"version":""}' };
  assert.equal(await CoreApi.getVersion(), null);

  // Config apply requires expectedSession and never sends force/path/query compatibility.
  assert.equal(await CoreApi.applyConfigText('synthetic', ''), 'rejected');
  configResponse = { responseCode: 204, result: '' };
  assert.equal(await CoreApi.applyConfigText('proxies: []', '1'.repeat(32), '{"mode":"rule"}'), 'applied');
  const configReq = requests.at(-1);
  assert.equal(configReq.url, 'http://127.0.0.1:9090/configs');
  assert.equal(configReq.options.method, 'PUT');
  const sentBody = JSON.parse(configReq.options.extraData);
  assert.deepEqual(sentBody, { payload: 'proxies: []', expectedSession: '1'.repeat(32), overrides: '{"mode":"rule"}' });
  configResponse = { responseCode: 409, result: '' };
  assert.equal(await CoreApi.applyConfigText('proxies: []', '1'.repeat(32)), 'rejected');
  configTransportFailure = true;
  assert.equal(await CoreApi.applyConfigText('synthetic', 'b'.repeat(32)), 'unknown');
  configTransportFailure = false;
  const expectedDigest = crypto.createHash('sha256').update('body\n--cexing-overrides--\n{"x":1}').digest('hex');
  assert.equal(await CoreApi.configurationIdentity('body', '{"x":1}'), expectedDigest);

  // Native stream subscription is limited to visible /traffic and disables 60s SDK heartbeat disconnect.
  const watcher = new CoreApi.StreamWatcher();
  let received = 0;
  let visible = true;
  watcher.start('/traffic', () => { received++; }, () => visible);
  assert.equal(sockets.length, 1);
  assert.equal(sockets[0].url, 'ws://127.0.0.1:9090/traffic');
  assert.equal(sockets[0].options.header.Authorization, `Bearer ${secret}`);
  assert.equal(sockets[0].options.pingInterval, 0, 'local mihomo writer never reads ping frames');
  sockets[0].events.message({}, JSON.stringify({ up: 1, down: 0, arbitrary: secret }));
  assert.equal(received, 1);
  visible = false;
  const staleError = sockets[0].events.error;
  staleError({ code: 1006, message: secret });
  assert.equal(sockets[0].closed, true, 'Failed sockets must be closed before reconnect');
  assert.ok(JSON.stringify(logs).includes('visibility=hidden'), 'stream logs record visibility');
  const errorLog = logs.filter(item => String(item[1]).includes('ws error')).at(-1);
  assert.ok(String(errorLog[1]).includes('code=1006'), 'error category is bounded');
  assert.ok(!JSON.stringify(logs).includes(secret));
  assert.equal(timers.size, 1);
  stored = 'b'.repeat(64);
  fireTimer();
  assert.equal(sockets.length, 2);
  assert.equal(sockets[1].options.header.Authorization, `Bearer ${stored}`, 'Reconnect must reread shared credential');
  visible = true;
  const staleTimer = timers.values().next().value.fn;
  sockets[1].events.close({}, { code: 1000, reason: 'normal close' });
  assert.ok(JSON.stringify(logs).includes('ws close code=1000 reason=normal close visibility=visible'));
  watcher.stop();
  assert.equal(timers.size, 0, 'Stop must clear pending reconnect');
  watcher.start('/logs?level=info', () => {});
  watcher.start('/traffic?token=secret', () => {});
  assert.equal(sockets.length, 2, 'Only native /traffic may be opened; caller tokens are rejected');
  watcher.stop();
  staleTimer();

  // Traffic validation and stream cleanup.
  totals = { uploadTotal: 0 }; assert.equal(await CoreApi.getTraffic(), null);
  totals = { uploadTotal: -1, downloadTotal: 0 }; assert.equal(await CoreApi.getTraffic(), null);
  totals = { uploadTotal: 0, downloadTotal: 0 };
  assert.equal((await CoreApi.getTraffic()).up, 0);
  const validated = new CoreApi.StreamWatcher();
  let validSamples = 0;
  validated.start('/traffic', () => validSamples++);
  const validSocket = sockets.at(-1);
  validSocket.events.message({}, '{"up":0}'); assert.equal(validSamples, 0);
  validSocket.events.message({}, '{"up":-1,"down":0}'); assert.equal(validSamples, 0);
  validSocket.events.message({}, '{"up":0,"down":0}'); assert.equal(validSamples, 1, 'real zero is valid');
  const lateMessage = validSocket.events.message; validated.stop();
  lateMessage({}, '{"up":9,"down":9}'); assert.equal(validSamples, 1);
  const stalled = new CoreApi.StreamWatcher(); stalled.start('/traffic', () => {});
  const silentSocket = sockets.at(-1); fireTimer();
  assert.equal(silentSocket.closed, true, 'handshake/no-data timeout releases silent socket');
  assert.equal(timers.size, 1, 'bounded silent stream schedules retry'); stalled.stop();
  assert.ok(!JSON.stringify(logs).includes(secret));
  assert.ok(!JSON.stringify(logs).includes(stored));
  console.log('PASS: session authority, mandatory config transaction, redacted visibility-aware traffic stream and loopback heartbeat policy');
})().catch(error => { console.error(error); process.exitCode = 1; });
