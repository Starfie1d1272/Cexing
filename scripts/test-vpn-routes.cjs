// Wave 1B route contract: default full-TUN routes with optional A/B fixtures removed.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const ts = require('./ci/transpile-arkts.cjs');
const sandbox = {exports:{},require:name=>name==='./ManagedRouting'?{ManagedRouting:{bindVpnState(){}}}:{}};
vm.runInNewContext(ts.transpileModule(fs.readFileSync('cexing/entry/src/main/ets/lib/VpnController.ets','utf8')).outputText,sandbox);
const {buildVpnRoutes}=sandbox.exports;
assert.equal('vpnRouteExceptions' in sandbox.exports,false,'route exception list is removed');
for(const ipv6 of [false,true]) {
 const baseline=buildVpnRoutes(ipv6);
 assert.equal(baseline.length,ipv6?2:1);
 assert.equal(baseline.filter(r=>r.isDefaultRoute).length,ipv6?2:1);
 assert.equal(baseline.filter(r=>r.isExcludedRoute).length,0);
}
console.log('PASS: full-TUN default routes and no route exception list');
