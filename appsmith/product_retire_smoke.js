'use strict';
// Products: retire any active Product, not only trays, through the guarded function (#82).
const fs = require('fs'), path = require('path'), assert = require('assert');
const app = JSON.parse(fs.readFileSync(path.join(__dirname, 'MushroomProcess.json'), 'utf8'));
const sql = fs.readFileSync(path.join(__dirname, '../schema/pgsql/migrations/119_inventory_transitions.sql'), 'utf8');
const fn = sql.slice(sql.indexOf('FUNCTION public.mp_products_retire('));
const known = [...fn.slice(0, fn.indexOf('r(reason, event_type, names)')).matchAll(/\('(\w+)',\s+'Product\w+'/g)].map((m) => m[1]).sort();
assert.strictEqual(known.length, 5);
const collection = app.actionCollectionList.find((c) => c.id === 'Products_ProductsPage');
const query = app.actionList.find((a) => a.id === 'Products_qRetireTrayProducts');
function widget(node, name) {
  if (node.widgetName === name) return node;
  for (const child of node.children || []) { const found = widget(child, name); if (found) return found; }
}
for (const state of ['unpublished', 'published']) {
  const dsl = app.pageList.find((p) => p[`${state}Page`].name === 'Products')[`${state}Page`].layouts[0].dsl;
  const options = new Function(`return ${widget(dsl, 'selRetireTrayReason').sourceData.replace(/^\{\{|\}\}$/g, '')}`)();
  assert.deepStrictEqual(options.map((o) => o.value).sort(), known);
  assert.match(query[`${state}Action`].actionConfiguration.body, /public\.mp_products_retire\(jsonb_build_object\(/);
  const table = { selectedRows: [] };
  const page = new Function('tblProducts', 'appsmith', collection[`${state}Collection`].body.replace(/^\s*export default/, 'return'))(table, { store: {} });
  const row = { nocopk: 1, storage_location: 'Products Storage' };
  const can = (...rows) => { table.selectedRows = rows; return page.canRetireTray(); };
  assert.strictEqual(can(), false);
  for (const category of ['freeze_dried_mushrooms', 'grain', 'lc_syringe', 'fresh_tray', 'freezer_tray']) {
    assert.strictEqual(can({ ...row, item_category_mat: category }), true, category);
  }
  assert.strictEqual(can(row, { ...row, storage_location: 'Shipped' }), false);
  assert.strictEqual(can({ ...row, tray_state: 'compost' }), false);
}
console.log('Product retirement checks passed');
