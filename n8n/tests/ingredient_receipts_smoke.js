#!/usr/bin/env node
'use strict';
// Runs the Ingredient Receipts workflow graph with a synthetic ERPNext answer (#84). No network.
// Default: the database calls are stand-ins that check statement and parameters.
// With --database: the same graph uses the real functions in an isolated database named mp_receipts_e2e*.
const assert = require('assert');
const { execFileSync } = require('child_process');
const fs = require('fs');
const path = require('path');
const root = path.resolve(__dirname, '../..');
const flow = JSON.parse(fs.readFileSync(path.join(root, 'n8n/workflows/MushroomProcess - Ingredient Receipts - PGSQL.json'), 'utf8'));
const example = JSON.parse(fs.readFileSync(path.join(root, 'schema/pgsql/tests/fixtures/purchase_receipt_lines.json'), 'utf8'));
const nodes = Object.fromEntries(flow.nodes.map(n => [n.name, n]));
const live = process.argv.includes('--database');

const scope = ['$json', '$env', '$'];
const expression = (text, values) => new Function(...scope, 'return (' + text.replace(/^=\{\{/, '').replace(/\}\}$/, '') + ')')(...values);

function execute(body, { erp, database }) {
  const outputs = {};
  const requests = [];
  let current = 'Refresh ingredient receipts';
  let item = { body };
  for (let step = 0; step < 20; step++) {
    const node = nodes[current];
    const values = [item, { MP_PURCHASING_ERP_BASE_URL: 'https://erp.invalid' }, name => ({ first: () => ({ json: outputs[name] }) })];
    let branch = 0;
    try {
      switch (node.type.split('.').pop()) {
        case 'webhook': break;
        case 'code': item = new Function(...scope, node.parameters.jsCode)(...values)[0].json; break;
        case 'if': branch = expression(node.parameters.conditions.conditions[0].leftValue, values) ? 0 : 1; break;
        case 'postgres': item = database(node.parameters.query, expression(node.parameters.options.queryReplacement, values)); break;
        case 'httpRequest': {
          const request = { url: expression(node.parameters.url, values), body: expression(node.parameters.jsonBody, values),
            id: expression(node.parameters.headerParameters.parameters[0].value, values) };
          for (let n = 1; ; n++) {
            requests.push(request);
            try { item = { message: erp(request.body.payload, n) }; break; } catch (error) { if (n === node.maxTries) throw error; }
          }
          break;
        }
        case 'respondToWebhook':
          return { code: node.parameters.options.responseCode, body: expression(node.parameters.responseBody, values), requests };
        default: assert.fail('Unexpected node type ' + node.type);
      }
    } catch (error) {
      if (node.onError !== 'continueErrorOutput') throw error;
      item = { error: { message: error.message, httpCode: error.httpCode } };
      branch = 1;
    }
    outputs[current] = item;
    current = flow.connections[current].main[branch][0].node;
  }
  assert.fail('The workflow did not respond');
}

// Structure: inactive, authenticated, no schedule, no stored secret, one owner of every write.
assert.strictEqual(flow.active, false);
assert(!('id' in flow), 'A new workflow has no installed identity yet');
const hook = nodes['Refresh ingredient receipts'];
assert.strictEqual(hook.parameters.authentication, 'headerAuth');
assert(!flow.nodes.some(n => /schedule|cron|executeCommand|ssh/i.test(n.type)));
assert(flow.nodes.flatMap(n => Object.values(n.credentials || {})).every(c => c.id.startsWith('CONFIGURE_PRIVATE_')));
assert(!/Bearer |Basic |token [a-z0-9]/i.test(JSON.stringify(flow)));
assert.strictEqual(flow.nodes.filter(n => n.type.endsWith('httpRequest')).length, 1);
for (const n of flow.nodes.filter(n => n.type.endsWith('postgres'))) assert(/^SELECT public\.mp_ingredient_receipt\w+\(\$1/.test(n.parameters.query), n.name);

const request = key => ({ request_key: key, erp_company: 'Synthetic Farm', operator: 'e2e122@example.test', posted_from: '2026-11-01', posted_to: '2026-11-20' });
const answer = (payload, changes) => ({ ...example, query: payload, ...changes });
const failure = (message, httpCode) => Object.assign(new Error(message), { httpCode });

if (!live) {
  const run = { replayed: false, run_id: '84000000-0000-4000-8000-00000000000a', attempt: 2, correlation_id: '8400000000004000800000000000000a', request: example.query };
  const calls = [];
  const database = (query, args) => {
    calls.push([query.match(/mp_ingredient_\w+/)[0], args]);
    if (query.includes('run_begin')) {
      if (JSON.parse(args[0]).operator.startsWith('stranger')) throw new Error('Operator is not permitted to manage ingredient purchasing');
      return { run: JSON.parse(args[0]).request_key === 'done' ? { replayed: true, result: { ok: true, status: 'succeeded' } } : run };
    }
    if (query.includes('run_fail')) return { result: { ok: false, status: 'failed', error: args[2] } };
    if (JSON.parse(args[2]).version !== 1) throw new Error('The answer is not a complete version 1 purchase receipt snapshot');
    return { result: { ok: true, status: 'succeeded' } };
  };
  let result = execute(request('ok'), { database, erp: p => answer(p) });
  assert.strictEqual(result.code, 200);
  assert.deepStrictEqual(result.requests, [{ url: 'https://erp.invalid/api/method/rootedops_commerce.purchase_receipts.list_lines', body: { payload: example.query }, id: run.correlation_id }]);
  assert.deepStrictEqual(calls.map(c => c[0]), ['mp_ingredient_receipt_run_begin', 'mp_ingredient_receipts_project']);
  assert.deepStrictEqual([calls[1][1][0], calls[1][1][1], JSON.parse(calls[1][1][2])], [run.run_id, 2, example]);

  result = execute(request('flaky'), { database, erp: (p, n) => { if (n < 3) throw failure('reset'); return answer(p); } });
  assert.deepStrictEqual([result.code, result.requests.length], [200, 3]);
  calls.length = 0;
  result = execute(request('down'), { database, erp: () => { throw failure('Bad\n gateway ' + 'x'.repeat(900), 502); } });
  assert.strictEqual(result.code, 502);
  assert.deepStrictEqual([calls[1][0], calls[1][1][0], calls[1][1][1]], ['mp_ingredient_receipt_run_fail', run.run_id, 2]);
  assert(calls[1][1][2].startsWith('HTTP 502: Bad gateway x') && calls[1][1][2].length === 300);
  result = execute(request('old'), { database, erp: p => answer(p, { version: 2 }) });
  assert.strictEqual(result.code, 502);
  result = execute(request('done'), { database, erp: () => assert.fail('A finished request must not read ERPNext again') });
  assert.deepStrictEqual([result.code, result.body.replayed, result.requests.length], [200, true, 0]);
  for (const bad of [{}, { ...request('x'), posted_from: '11/01/2026' }, { ...request('x'), operator: ' ' }, { ...request('x'), operator: 'stranger@example.test' }]) {
    result = execute(bad, { database, erp: () => assert.fail('A refused request must not read ERPNext') });
    assert.deepStrictEqual([result.code, result.body.status], [422, 'refused']);
  }
  console.log('Ingredient receipts workflow: OK');
} else {
  assert(/^mp_receipts_e2e/.test(process.env.PGDATABASE || ''), 'PGDATABASE must name an isolated mp_receipts_e2e* database');
  const sql = (query, args = []) => {
    const literal = a => a === null ? 'NULL' : "'" + String(a).replace(/'/g, "''") + "'";
    const text = query.replace(/\$(\d)/g, (_, n) => literal(args[n - 1]));
    try {
      return execFileSync('psql', ['-X', '-q', '-At', '-v', 'ON_ERROR_STOP=1'], { input: text, encoding: 'utf8', stdio: ['pipe', 'pipe', 'pipe'] }).trim();
    } catch (error) {
      throw new Error(String(error.stderr).split('\n')[0].replace(/^.*ERROR: +/, ''));
    }
  };
  const database = (query, args) => ({ [/AS (\w+);/.exec(query)[1]]: JSON.parse(sql(query, args)) });
  sql("SELECT public.mp_setting_grant_admin('e2e122@example.test', 'test', 'synthetic')");
  for (const [code, item, unit] of [['SOY', 'SYN-SOY', 'g'], ['MALT', 'SYN-MALT', 'g'], ['TWEEN', 'SYN-TWEEN', 'mL'], ['BAG', 'SYN-BAGGED', 'g']]) {
    sql(`INSERT INTO public.ingredients (ingredient_id, name) VALUES ('ING-E2E-${code}', 'Synthetic ${code}');
      SELECT public.mp_ingredient_link_item(jsonb_build_object('action', 'link', 'erp_item_code', '${item}', 'canonical_uom', '${unit}',
        'operator', 'e2e122@example.test', 'reason', 'test', 'ingredient_id', (SELECT nocopk FROM public.ingredients WHERE ingredient_id = 'ING-E2E-${code}')))`);
  }
  const status = key => sql("SELECT concat_ws('|', status, attempts, last_error) FROM public.mp_ingredient_receipt_runs WHERE request_key = $1", [key]);
  const stock = () => sql("SELECT count(*) || '|' || count(*) FILTER (WHERE available) FROM public.v_mp_ingredient_inventory");

  let result = execute(request('outage'), { database, erp: () => { throw failure('Service unavailable', 503); } });
  assert.strictEqual(result.code, 502);
  assert.strictEqual(status('outage'), 'failed|1|HTTP 503: Service unavailable');
  result = execute(request('outage'), { database, erp: p => answer(p) });
  assert.deepStrictEqual([result.code, result.body.status, result.body.new], [200, 'attention', 4]);
  assert.strictEqual(result.body.held[0].code, 'uom_conversion_missing');
  assert.strictEqual(status('outage'), 'attention|2');
  assert.strictEqual(stock(), '4|4');
  result = execute(request('outage'), { database, erp: () => assert.fail('finished') });
  assert.strictEqual(result.body.replayed, true);
  result = execute(request('cancelled'), { database, erp: p => answer(p, { observed_at: '2026-11-20T19:00:00Z', lines: example.lines.map(l => ({ ...l, docstatus: 2 })) }) });
  assert.strictEqual(result.body.held.length, 4);
  assert.strictEqual(stock(), '4|0');
  result = execute(request('old'), { database, erp: p => answer(p, { version: 2 }) });
  assert.strictEqual(result.code, 502);
  assert.match(status('old'), /^failed\|1\|The answer is not a complete version 1/);
  result = execute({ ...request('x'), operator: 'stranger@example.test' }, { database, erp: () => assert.fail('refused') });
  assert.deepStrictEqual([result.code, result.body.error], [422, 'Operator is not permitted to manage ingredient purchasing']);
  console.log('Ingredient receipts workflow with PostgreSQL: OK');
}
