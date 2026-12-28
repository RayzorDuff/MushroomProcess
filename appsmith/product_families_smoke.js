const assert = require('assert');
const fs = require('fs');
const path = require('path');

function load(file, context) {
  const source = fs.readFileSync(path.join(__dirname, file), 'utf8').replace('export default', '').replace(/;\s*$/, '');
  return Function(...Object.keys(context), `return (${source});`)(...Object.values(context));
}

const store = {};
const alerts = [];
const sent = [];
const common = {
  appsmith: { store, user: { email: 'op@example.test' } },
  storeValue: async (k, v) => { store[k] = v; },
  removeValue: async k => { delete store[k]; },
  showAlert: (msg, level) => alerts.push({ msg, level }),
};
const families = [{ family_key: 'grow-bags', title: 'Grow Bags', state: 'approved', revision: 2,
  attributes: [{ key: 'strain', label: 'Strain', kind: 'choice' }, { key: 'weight', label: 'Weight', kind: 'weight', unit: 'lb' }],
  variations: [{ ecommerce_id: 5, label: 'Reishi · 5 lb', sku: 'R5', state: 'active', available: 0, retired: false }] }];
let selected = { ecommerce_id: 9, item_name: 'Bag' };
let refuse = false;
const query = (name, reply) => ({ run: async ({ payload }) => {
  const body = JSON.parse(payload);
  sent.push([name, body]);
  if (refuse && body.action !== 'list') throw new Error('This combination already exists in the family');
  return [{ result: reply(body) }];
} });

const context = {
  ...common,
  CatalogMapping: { selectedMapping: () => selected },
  qCatalogFamily: query('family', b => b.action === 'list' ? { families } : { ok: true, family_key: 'grow-bags' }),
  qCatalogLc: query('lc', b => b.action === 'list' ? { specs: [] } : { ok: true }),
  inpVariationValues: { text: ' Weight = 2.5 ' }, inpFamilyTitle: { text: 'Grow Bags' }, inpFamilyShort: { text: '' },
  inpFamilyFull: { text: '' }, selFamilyVisibility: { selectedOptionValue: 'visible' },
  inpFamilyAttributes: { text: 'Strain; Weight:LB' },
  inpLcSyringe: { text: '10' }, inpLcLoss: { text: '0.5' }, inpLcResidual: { text: '2' }, inpLcReserve: { text: '10' },
  inpLcShelf: { text: '90' }, inpLcStages: { text: 'Fridge, ColdShock' }, selLcCategory: { selectedOptionValue: 'gourmet' },
  inpLcNote: { text: 'Culinary' }, chkLcEligibility: { isChecked: false },
};
const pf = load('product_families.js', context);

(async () => {
  assert.strictEqual(pf.open(), false);
  await pf.toggle(true);
  await pf.select('grow-bags');
  assert.strictEqual(pf.attributeText(), 'Strain; Weight:lb');
  assert.match(pf.familyText(), /Reishi · 5 lb — R5 — active — available 0/);
  assert.match(pf.memberText(), /not in a family/);
  assert.deepStrictEqual(pf.parseAttributes('Strain; Weight:LB'),
    [{ label: 'Strain' }, { label: 'Weight', kind: 'weight', unit: 'lb' }]);
  assert.throws(() => pf.parseValues('Colour=red'), /no attribute "Colour"/);
  assert.throws(() => pf.parseValues('5'), /has no "="/);

  sent.length = 0;
  await pf.addVariation();
  assert.deepStrictEqual(sent[0], ['family', { action: 'add_variation', family_key: 'grow-bags', ecommerce_id: '9',
    values: { weight: '2.5' } }]);
  assert.strictEqual(store.families_busy, false);

  // A refusal is shown, the page reloads and the controls are released.
  refuse = true;
  await pf.addVariation();
  assert.match(alerts.at(-1).msg, /already exists/);
  assert.strictEqual(store.families_busy, false);
  // What was typed for a refused save stays in the fields until a request succeeds.
  await pf.saveSpec();
  assert.strictEqual(pf.specValue('syringe_ml'), '10');
  assert.strictEqual(pf.specValue('flask_stages'), 'Fridge, ColdShock');
  refuse = false;

  // The specification sends what was typed; nothing is filled in for the operator.
  sent.length = 0;
  await pf.saveSpec();
  assert.strictEqual(sent[0][1].eligibility_confirmed, 'false');
  assert.deepStrictEqual(sent[0][1].flask_stages, ['Fridge', 'ColdShock']);
  assert.match(pf.specText(), /Package-to-order is off/);
  assert.strictEqual(pf.specValue('syringe_ml'), '');
  selected = null;
  assert.match(pf.memberText(), /Select a saved product/);

  // The catalog's automatic refresh would reset these inputs, so it waits while the section is open.
  let refreshed = 0;
  const catalog = load('catalog_mapping.js', { ...common, clearInterval: () => {} });
  catalog.refresh = async () => { refreshed += 1; };
  catalog.outstandingRequests = () => [1];
  Object.assign(store, { catalog_auto_refresh: { running: true, until: Date.now() + 60000 },
    catalog_admin_view: true, families_open: true });
  await catalog.autoRefreshTick();
  assert.strictEqual(refreshed, 0);
  store.families_open = false;
  await catalog.autoRefreshTick();
  assert.strictEqual(refreshed, 1);

  // Preparation: one request identity per run, kept when the outcome is unknown.
  let fail = true;
  const prepared = [];
  const lc = load('lc_preparation.js', {
    ...common,
    qLcLocations: { run: async () => [{ value: '3', label: 'Cooler' }] },
    qLcFulfillment: { run: async ({ payload }) => {
      assert.strictEqual(JSON.parse(payload).action, 'queue');
      return [{ result: { lines: [{ external_order_id: '70', line_id: '1', name: 'Oyster LC', ordered: 2, to_prepare: 2,
        shortage: 1, confirmed: true, finished_in_stock: 0, prepared_units: [],
        flasks: [{ lot_code: 'F1', held_for_line: 2, remaining_ml: 40, problem: null },
                 { lot_code: 'F2', held_for_line: 0, remaining_ml: 9, problem: 'expired' }] }] } }];
    } },
    // Packaging is its own action, which the page confirms before running.
    qLcPrepare: { run: async ({ payload }) => {
      prepared.push(JSON.parse(payload));
      if (fail) { fail = false; throw new Error('timeout'); }
      return [{ result: { status: 'duplicate' } }];
    } },
    selLcFlask: { selectedOptionValue: 'F1' }, inpLcCount: { text: '2' }, selLcLocation: { selectedOptionValue: '3' },
  });
  await lc.load();
  await lc.select('70/1');
  assert.deepStrictEqual(lc.flaskOptions().map(o => o.value), ['F1']);
  assert.strictEqual(lc.defaultFlask(), 'F1');
  assert.match(lc.detail(), /SHORTAGE of 1/);
  await lc.prepare();
  const first = store.lc_request;
  await lc.prepare();
  assert.strictEqual(prepared[0].request_id, prepared[1].request_id);
  assert.match(alerts.at(-1).msg, /Already prepared/);
  assert.notStrictEqual(store.lc_request, first);
  assert.match(first, /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-8[0-9a-f]{3}-[0-9a-f]{12}$/);
  console.log('product_families_smoke: ok');
})().catch(error => { console.error(error); process.exit(1); });
