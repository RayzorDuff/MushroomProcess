'use strict';
const fs = require('fs');
const path = require('path');
const assert = require('assert');
const root = path.resolve(__dirname, '../..');
  const workflow = JSON.parse(fs.readFileSync(path.join(root, 'n8n/workflows/MushroomProcess - Woo Pack and Dispatch - PGSQL.json')));
  // This is the credential-aware export from the active hosted workflow.
  assert.strictEqual(typeof workflow.active, 'boolean');
  const routes=workflow.nodes.filter(n=>n.type==='n8n-nodes-base.webhook').map(n=>n.parameters.path).sort();
  assert.deepStrictEqual(routes,['dispatch','list','open-order','pick','tracking','unpick'].map(x=>'mushroomprocess/fulfillment/woo/'+x).sort());
  const retired=new Set(['Woo search','Validate search','Commerce search','Respond search','Woo assign','Validate assign','Commerce assign','Respond assign']);
  assert(!workflow.nodes.some(n=>retired.has(n.name)));
  assert(!Object.keys(workflow.connections).some(n=>retired.has(n)));
  const names=new Set(workflow.nodes.map(n=>n.name));
  for(const [source,outputs] of Object.entries(workflow.connections)){
    assert(names.has(source));
    for(const groups of Object.values(outputs)) for(const group of groups) for(const target of group) assert(names.has(target.node));
  }
  for (const node of workflow.nodes.filter(n => n.type === 'n8n-nodes-base.webhook')) {
    assert.strictEqual(node.parameters.authentication, 'headerAuth');
  }
  for (const node of workflow.nodes.filter(n => n.type === 'n8n-nodes-base.code')) {
    new Function(node.parameters.jsCode);
  }
  // A webhook node stores every request header, so a route protected by a header credential must keep
  // no execution data in any workflow. The caller receives the error response instead.
  const directory = path.join(root, 'n8n/workflows');
  let guarded = 0;
  for (const file of fs.readdirSync(directory).filter(name => name.endsWith('.json'))) {
    const candidate = JSON.parse(fs.readFileSync(path.join(directory, file)));
    if (!candidate.nodes.some(n => n.type === 'n8n-nodes-base.webhook' && (n.parameters.authentication || 'none') !== 'none')) continue;
    guarded += 1;
    const {saveDataSuccessExecution, saveDataErrorExecution, saveManualExecutions} = candidate.settings;
    assert.deepStrictEqual([saveDataSuccessExecution, saveDataErrorExecution, saveManualExecutions], ['none', 'none', false], file);
  }
  assert(guarded >= 3);
  // n8n may deny all environment-variable reads, including expression previews.
  const blockedEnv = new Proxy({}, {get() { throw new Error('access to env vars denied'); }});
  assert(!JSON.stringify(workflow).includes('$env'));
  const code = name => workflow.nodes.find(n => n.name === name).parameters.jsCode;
  const input = [{json: {order_id: '214'}, pairedItem: {item: 0}}];
  const withOrigin = new Function('$input', '$env', code('Validate Woo origin'))(
    {all: () => input}, blockedEnv);
  assert.deepStrictEqual(withOrigin, [{
    json: {order_id: '214', woo_origin: 'https://dankmushrooms.net'}, pairedItem: {item: 0}
  }]);
  const http = workflow.nodes.find(n => n.name === 'Resolve Woo generated order URL');
  const expression = http.parameters.url.slice(3, -2).trim();
  const url = new Function('$json', '$env', 'return (' + expression + ');')(withOrigin[0].json, blockedEnv);
  assert.strictEqual(url, 'https://dankmushrooms.net/wp-json/rootedops/v1/orders/214/edit-link');
  assert.strictEqual(http.parameters.genericAuthType, 'httpBasicAuth');
  const validateLink = new Function('$json', '$', '$input', '$env', code('Validate generated order link'));
  const lookup = name => {
    assert.strictEqual(name, 'Validate open-order');
    return {first: () => ({json: {order_id: '214'}})};
  };
  const validLink = {id: 214, edit_url: 'https://dankmushrooms.net/wp-admin/admin.php?page=wc-orders&action=edit&id=214'};
  assert.deepStrictEqual(validateLink(validLink, lookup, {all: () => [validLink]}, blockedEnv), [validLink]);
  for (const invalid of [
    {...validLink, id: 215},
    {...validLink, edit_url: 'https://dankmushrooms.net.evil.invalid/wp-admin/'},
    {...validLink, edit_url: 'http://dankmushrooms.net/wp-admin/'},
    {...validLink, edit_url: 'https://danks.store/wp-admin/'}
  ]) {
    assert.throws(() => validateLink(invalid, lookup, {all: () => []}, blockedEnv), /Unexpected/);
  }
  const validateOpen = new Function('$json', '$env', 'Buffer', code('Validate open-order'));
  for (const body of [{}, {external_order_id:''}, {external_order_id:null}, {external_order_id:'undefined'}]) {
    assert.throws(() => validateOpen({body}, blockedEnv, Buffer), /Numeric/);
  }
  const request = validateOpen({body:{external_order_id:'214'}}, blockedEnv, Buffer);
  const routed = new Function('$input', '$env', code('Validate Woo origin'))({all:()=>request}, blockedEnv);
  assert.strictEqual(new Function('$json', 'return (' + expression + ');')(routed[0].json), 'https://dankmushrooms.net/wp-json/rootedops/v1/orders/214/edit-link');
  for (const name of ['list', 'pick', 'tracking', 'dispatch', 'open-order', 'unpick']) {
    const validate = new Function('$json', '$env', 'Buffer', code('Validate ' + name));
    const result = validate({body: {external_order_id: '214', provider: 'untrusted', site_key: 'untrusted'}}, blockedEnv, Buffer);
    const payload = JSON.parse(Buffer.from(result[0].json.payload, 'base64').toString());
    assert.strictEqual(payload.provider, 'woocommerce');
    assert.strictEqual(payload.site_key, 'danks.store');
    assert.strictEqual(result[0].json.order_id, '214');
    assert.throws(() => validate({external_order_id: '214; DROP TABLE orders'}, blockedEnv, Buffer), /Numeric/);
    assert.throws(() => validate({external_order_id:'214', product_code: 'invalid'}, blockedEnv, Buffer), /Scan/);
  }

console.log('Woo workflow configuration passes with environment access blocked; authentication and validation preserved.');
