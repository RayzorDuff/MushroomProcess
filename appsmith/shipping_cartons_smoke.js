'use strict';
// Carton suggestion and stock on Shipment Preparation (#196): behavior and the committed bindings.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const cartons = Function('return (' + fs.readFileSync(path.join(__dirname, 'shipping_cartons.js'), 'utf8')
  .replace('export default', '').replace(/;\s*$/, '') + ')')();
const app = require('./MushroomProcess.json');

async function main() {
  const box = {id: 'box-a', preparation: 'draft', postage: 'none'};
  let current = box;
  global.Cartons = cartons;
  global.ShippingOps = {box: () => current, busy: () => false, context: () => ({site_key: 'synthetic'}),
    result: rows => rows[0].result, problem: error => error.message};
  global.appsmith = {store: {}};
  global.storeValue = async (key, value) => { appsmith.store[key] = value; };
  global.removeValue = async key => { delete appsmith.store[key]; };
  const alerts = [];
  global.showAlert = (...args) => alerts.push(args);
  const resets = [];
  global.resetWidget = async name => resets.push(name);
  for (const name of ['CartonCode', 'CartonDescription', 'CartonWeight', 'CartonInnerLength', 'CartonInnerWidth', 'CartonInnerHeight',
    'CartonOuterLength', 'CartonOuterWidth', 'CartonOuterHeight', 'CartonQuantity', 'CartonReason', 'PackedLength', 'PackedWidth',
    'PackedHeight', 'PackedPadding']) global['inp' + name] = {text: ''};
  global.chkCartonActive = {isChecked: true};
  global.chkPackedUpright = {isChecked: true};
  global.selCarton = {selectedOptionValue: ''};
  global.selPackedProduct = {selectedOptionValue: ''};

  const carton = (id, code, size, on_hand, more) => ({id, stock_code: code, description: '', on_hand, active: true, version: 3,
    inner_length: size, inner_width: size, inner_height: size, outer_length: size + 0.25, outer_width: size + 0.25,
    outer_height: size + 0.5, empty_weight_oz: 11.5, ...more});
  const unit = {item_id: 7, item_name: 'Synthetic kit', package_size: '5 lb', quantity: 1, packed: null};
  const answer = {suggestion: {reason: 'fits', carton_id: 'm', units: [{...unit, packed: {length: 11, width: 7, height: 8, padding: '0.25', keep_upright: true}}]},
    confirmed: null, cartons: [carton('m', 'M-12', 12, 9), carton('l', 'L-18', 18, 0), carton('x', 'OLD', 20, 4, {active: false})]};
  const calls = [];
  let failure;
  global.qShippingCarton = {run: async ({payload}) => {
    const packet = JSON.parse(payload);
    calls.push(packet);
    if (packet.action === 'list') return [{result: answer}];
    if (failure) throw new Error(failure);
    return [{result: {ok: true, carton_id: packet.carton_id || 'new'}}];
  }};

  // Before loading: an invitation, no stale data, nothing required.
  assert.match(cartons.summary(), /^Optional/);
  assert.equal(cartons.issue('use'), 'Use Suggest carton first.');
  await cartons.run('load');
  assert.deepEqual(calls.pop(), {site_key: 'synthetic', id: 'box-a', action: 'list'});
  assert.match(cartons.summary(), /Suggested carton: M-12 · outside 12\.25 × 12\.25 × 12\.5 in · empty 11\.5 oz · 9 in stock/);
  assert.match(cartons.summary(), /measure the filled package/);
  assert.equal(cartons.proposed(), 'm');
  // Every active carton can be chosen, also one without stock. Retired ones cannot.
  assert.deepEqual(cartons.options().map(option => option.value), ['m', 'l']);
  assert.match(cartons.options()[1].label, /none in stock/);

  // Each reason is explained and leaves the manual path open.
  for (const reason of ['missing_sizes', 'too_many_units', 'no_stock', 'no_fit']) {
    appsmith.store.shipping_cartons.data = {...answer, suggestion: {reason, units: [unit]}};
    assert.match(cartons.suggestion(), /^No suggestion: .* or continue without one\.$/, reason);
  }
  appsmith.store.shipping_cartons.data = {...answer, suggestion: {reason: 'missing_sizes', units: [unit]}};
  assert.match(cartons.suggestion(), /Synthetic kit \(5 lb\)/);
  assert.equal(cartons.firstProduct(), '[7,"5 lb"]');
  appsmith.store.shipping_cartons.data = answer;

  // Another box never shows the first box's suggestion.
  current = {...box, id: 'box-b'};
  assert.deepEqual(cartons.data(), {});
  assert.match(cartons.summary(), /^Optional/);
  current = box;

  selCarton.selectedOptionValue = 'l';
  await cartons.run('use');
  assert.deepEqual(calls.at(-2), {site_key: 'synthetic', id: 'box-a', carton_id: 'l', action: 'use'});
  assert.equal(calls.at(-1).action, 'list');
  for (const change of [{preparation: 'ready'}, {postage: 'quoted'}, {postage: 'purchased'}, {handover_at: 'x'}]) {
    current = {...box, ...change};
    assert.match(cartons.issue('use'), /Reopen the package/);
    assert.match(cartons.issue('return'), /Reopen the package/);
  }
  current = box;
  assert.equal(cartons.issue('return'), 'No carton is recorded for this box.');
  answer.confirmed = {carton_id: 'l'};
  assert.equal(cartons.issue('return'), '');
  assert.equal(cartons.issue('use'), 'This carton is already recorded.');
  answer.cartons[1].on_hand = -1;
  assert.match(cartons.summary(), /below zero\. Count this carton/);

  // Packed size of a product in the box.
  selPackedProduct.selectedOptionValue = '[7,"5 lb"]';
  assert.equal(cartons.packed('length'), '11');
  assert.equal(cartons.packed('keep_upright'), true);
  assert.match(cartons.issue('packed_size'), /Enter the packed length/);
  Object.assign(inpPackedLength, {text: '11'}); inpPackedWidth.text = '7'; inpPackedHeight.text = '8';
  await cartons.run('packed_size');
  assert.deepEqual(calls.at(-2), {site_key: 'synthetic', id: 'box-a', item_id: 7, package_size: '5 lb', length: '11', width: '7',
    height: '8', padding: '0', keep_upright: true, action: 'packed_size'});

  // Stock entries keep one reference until the database has answered.
  await cartons.edit('m');
  assert.equal(cartons.field('inner_length'), '12');
  assert.equal(cartons.field('empty_weight_oz'), '11.5');
  for (const bad of ['', '0', '-2', '1.5', 'ten']) { inpCartonQuantity.text = bad; assert.match(cartons.issue('receive'), /whole number/, bad); }
  inpCartonQuantity.text = '10';
  failure = 'Connection lost';
  await cartons.run('receive');
  const first = calls.at(-1);
  assert.deepEqual(alerts.at(-1), ['Connection lost', 'error']);
  assert.equal(cartons.busy(), false);
  failure = undefined;
  await cartons.run('receive');
  assert.equal(calls.at(-2).reference, first.reference);
  await cartons.run('receive');
  assert.notEqual(calls.at(-2).reference, first.reference);
  assert.match(cartons.issue('count'), /reason/);
  inpCartonReason.text = 'Shelf count';
  await cartons.run('count');
  assert.deepEqual([calls.at(-2).expected_on_hand, calls.at(-2).reason, calls.at(-2).quantity], [9, 'Shelf count', '10']);

  // Changing a carton sends the version on screen; a new one sends none.
  assert.match(cartons.issue('save'), /Enter the stock code/);
  inpCartonCode.text = ' M-12 ';
  for (const side of ['Inner', 'Outer']) for (const axis of ['Length', 'Width', 'Height']) global['inpCarton' + side + axis].text = '12';
  inpCartonWeight.text = '11.5';
  await cartons.run('save');
  assert.deepEqual([calls.at(-2).carton_id, calls.at(-2).version, calls.at(-2).stock_code], ['m', 3, 'M-12']);
  await cartons.run('new');
  assert.equal(cartons.editing().id, undefined);
  await cartons.run('save');
  assert.deepEqual([calls.at(-2).carton_id, calls.at(-2).version], ['', undefined]);
  assert(!calls.some(call => 'operator' in call), 'The operator comes from the session, not the page');

  // A list that cannot load is a warning, not a stop.
  qShippingCarton.run = async () => { throw new Error('function does not exist'); };
  await cartons.run('load');
  assert.equal(alerts.at(-1)[1], 'warning');
  assert.match(alerts.at(-1)[0], /You can pack without it/);

  // Committed export: every Cartons reference exists, and packing controls never depend on a carton.
  const page = app.pageList.find(item => item.unpublishedPage.name === 'Shipment Preparation');
  for (const state of ['unpublishedPage', 'publishedPage']) {
    const widgets = page[state].layouts[0].dsl.children;
    const names = new Set(widgets.map(widget => widget.widgetName));
    const source = fs.readFileSync(path.join(__dirname, 'shipping_cartons.js'), 'utf8');
    for (const [name] of source.matchAll(/\b(?:inp|sel|chk|tbl)(?:Carton|Packed)\w*/g)) assert(names.has(name), name);
    for (const widget of widgets) {
      const text = JSON.stringify(widget);
      for (const [, method] of text.matchAll(/Cartons\.(\w+)\(/g)) assert.equal(typeof cartons[method], 'function', method);
      if (/^(btnShip|inpShip|selShip|chkShip)/.test(widget.widgetName)) assert(!text.includes('Cartons.'), widget.widgetName);
    }
    // Widgets that can be seen together do not overlap.
    for (const a of widgets) for (const b of widgets) {
      if (a.widgetId < b.widgetId && /Carton|Packed/.test(a.widgetName + b.widgetName)) {
        assert(a.bottomRow <= b.topRow || b.bottomRow <= a.topRow || a.rightColumn <= b.leftColumn || b.rightColumn <= a.leftColumn,
          a.widgetName + ' overlaps ' + b.widgetName);
      }
    }
  }
  console.log('shipping cartons smoke: ok');
}
main().catch(error => { console.error(error); process.exit(1); });
