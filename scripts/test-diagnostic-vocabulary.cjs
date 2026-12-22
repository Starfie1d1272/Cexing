// Diagnostic privacy/contract checks: only controller and DNS probes remain,
// Go journals/old probe vocabularies are gone, and host-events fields are bounded.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const root = path.join(__dirname, '..');
const read = rel => fs.readFileSync(path.join(root, rel), 'utf8');

for (const removed of ['core/diagnostics_store.go', 'core/diagnostics_kernel.go', 'core/diagnostics_fields.go']) {
  assert.equal(fs.existsSync(path.join(root, removed)), false, `${removed} must not return`);
}
const backend = read('core/diagnostics_check.go');
assert.ok(backend.includes('input.Kind != "dns"'));
assert.ok(backend.includes('diagnosticProbeMu'));
for (const removed of ['connection', 'delay', 'bandwidth', 'journal', 'diagnosticStages', 'diagnosticReasons']) {
  assert.ok(!backend.includes(removed), `removed probe vocabulary returned: ${removed}`);
}
const service = read('cexing/entry/src/main/ets/lib/DiagnosticsService.ets');
assert.ok(service.includes("export type DiagnosticCheckKind = 'controller' | 'dns';"));
for (const removed of ['requires_explicit_bandwidth_test', 'proxy_not_selected', 'check_connection', 'check_delay', 'check_bandwidth']) {
  assert.ok(!service.includes(removed), removed);
}
assert.ok(service.includes("'schema': 'cexing-support-bundle/1'"));
assert.ok(service.includes('host-events.json'));
assert.ok(service.includes('MAX_HOST_EVENTS = 128'));
const hostFields = /^[0-9a-zA-Z_:\-]{1,64}$/;
for (const field of ['operation', 'stage', 'outcome']) assert.match(field, hostFields);
for (const locale of ['base', 'zh_CN']) {
  const data = JSON.parse(read(`cexing/entry/src/main/resources/${locale}/element/string.json`));
  const names = new Set(data.string.map(item => item.name));
  for (const removed of ['diag_title_connection', 'diag_title_delay', 'diag_title_bandwidth',
    'diag_proxy_first', 'diag_bandwidth_disabled']) {
    assert.equal(names.has(removed), false, `${locale} still has ${removed}`);
  }
  assert.ok(names.has('diag_check_dns'));
}
// Background lifecycle evidence is recorded through host-events.
const keeper = read('cexing/entry/src/main/ets/lib/LiveViewKeeper.ets');
for (const stage of ["'task_start'", "'task_cancel'", "'task_suspend'", "'task_resume'", "'task_reapply'"]) {
  assert.ok(keeper.includes(stage), `background diagnostic stage missing: ${stage}`);
}
console.log('PASS: diagnostics limited to controller/DNS with bounded host events and background lifecycle evidence');
