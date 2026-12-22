// Wave 1B route contract: default excludes are empty; all traffic enters TUN.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const ts = require('./ci/transpile-arkts.cjs');
const sandbox = {exports:{},require:name=>name==='./ManagedRouting'?{ManagedRouting:{bindVpnState(){}}}:{}};
vm.runInNewContext(ts.transpileModule(fs.readFileSync('cexing/entry/src/main/ets/lib/VpnController.ets','utf8')).outputText,sandbox);
const {buildVpnRoutes,vpnRouteExceptions}=sandbox.exports;
assert.deepEqual(Array.from(vpnRouteExceptions()),[],'Wave 1B removes default HTTPDNS route exceptions');
const legacy=['139.9.98.98/32','139.9.99.99/32','139.9.0.0/16','49.4.0.0/16','121.36.0.0/16','125.88.0.0/16','119.147.0.0/16','183.61.0.0/16'];
const fixtures=[];
for(const ipv6 of [false,true]) {
 const baseline=buildVpnRoutes(ipv6);
 assert.equal(baseline.length,ipv6?2:1);
 assert.equal(baseline.filter(r=>r.isDefaultRoute).length,ipv6?2:1);
 assert.equal(baseline.filter(r=>r.isExcludedRoute).length,0);
 for(const cidr of legacy) {
  const routes=buildVpnRoutes(ipv6,[cidr]);
  assert.equal(routes.length,baseline.length+1);
  assert.equal(routes.filter(r=>r.isDefaultRoute).length,ipv6?2:1);
  assert.equal(routes.filter(r=>r.isExcludedRoute).length,1);
  fixtures.push({ipv6,added:cidr,baseline,candidate:routes,deviceValidated:false});
 }
}
if(process.argv.includes('--fixtures')) process.stdout.write(JSON.stringify(fixtures,null,2)+'\n');
else console.log('PASS: Wave 1B empty default route exceptions, full-TUN default routes, and optional A/B fixtures');
