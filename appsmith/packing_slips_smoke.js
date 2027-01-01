'use strict';
// Packing slip controls on Product Fulfillment (#181): behavior and the committed bindings.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const source = fs.readFileSync(path.join(__dirname, 'packing_slips.js'), 'utf8');
const slips = Function('return (' + source.replace('export default', '').replace(/;\s*$/, '') + ')')();
const app = require('./MushroomProcess.json');

async function main() {
  let order = {};
  global.PackingSlips = slips;
  global.WooFulfillment = {order: () => order};
  global.appsmith = {store: {}};
  global.storeValue = async (key, value) => { appsmith.store[key] = value; };
  global.removeValue = async key => { delete appsmith.store[key]; };
  const alerts = [];
  global.showAlert = (...args) => alerts.push(args);
  const files = [];
  global.download = async (...args) => files.push(args);
  global.selSlipFor = {selectedOptionValue: 'order'};
  global.selSlip = {selectedOptionValue: ''};
  global.inpSlipReason = {text: ''};
  const status = {printing: true, open: true, request: null, boxes: [{id: 'b1', reference: 'A'}],
    slips: [{id: 's2', box_id: null, revision: 2}, {id: 's1', box_id: null, revision: 1}, {id: 's3', box_id: 'b1', box: 'A', revision: 1}], jobs: []};
  const calls = [];
  let failure;
  global.qPackingSlip = {run: async ({payload}) => {
    const packet = JSON.parse(payload);
    calls.push(packet);
    if (failure && packet.action !== 'status') throw new Error(failure);
    return [{result: packet.action === 'status' ? status : packet.action === 'pdf' ? {pdf_base64: 'JVBERg==', name: 'packing-slip-1-r2.pdf'} : {ok: true}}];
  }};

  assert.match(slips.summary(), /Select an order/);
  await slips.run('load');
  assert.equal(calls.length, 0);
  order = {order_id: '992501'};
  assert.match(slips.summary(), /Show packing slips/);
  assert.match(slips.issue('print'), /Show packing slips first/);
  await slips.run('load');
  assert.deepEqual(calls.pop(), {site_key: 'danks.store', external_order_id: '992501', action: 'status'});
  assert.deepEqual(slips.slips().map(slip => slip.label), ['Whole order · revision 2 (current)', 'Whole order · revision 1', 'Package A · revision 1 (current)']);
  assert.deepEqual(slips.targets().map(target => target.value), ['order', 'b1']);

  // Downloading never prints, and an older revision stays available.
  selSlip.selectedOptionValue = 's1';
  await slips.run('download');
  assert.deepEqual(calls.splice(0).map(call => call.action), ['pdf', 'status']);
  assert.deepEqual(files, [['data:application/pdf;base64,JVBERg==', 'packing-slip-1-r2.pdf', 'application/pdf']]);

  // A lost answer and the next click are the same print; a later print is a new one.
  failure = 'Connection lost';
  await slips.run('print');
  const first = calls.find(call => call.action === 'print').reference;
  assert.deepEqual(alerts.at(-1), ['Connection lost', 'error']);
  assert.equal(slips.busy(), false);
  failure = undefined;
  calls.length = 0;
  await slips.run('print');
  await slips.run('print');
  const references = calls.filter(call => call.action === 'print').map(call => call.reference);
  assert.equal(references[0], first);
  assert.notEqual(references[1], first);

  for (const [state, print, confirm] of [['queued', false, false], ['printing', false, true], ['submitted', true, true], ['failed', true, false], ['void', true, false]]) {
    status.jobs = [{id: 9, slip_id: 's1', state, by: 'op', error: null}];
    assert.equal(slips.issue('print') === '', print, state);
    assert.equal(slips.issue('confirm') === '', confirm, state);
  }
  status.jobs[0].state = 'printing';
  assert.match(slips.issue('recover'), /what you found/);
  inpSlipReason.text = 'Nothing came out';
  calls.length = 0;
  await slips.run('recover');
  assert.deepEqual([calls[0].action, calls[0].job_id, calls[0].reason], ['recover', 9, 'Nothing came out']);

  // Package slips, a stopped request, a cancelled order and an installation without printing.
  selSlipFor.selectedOptionValue = 'b1';
  calls.length = 0;
  await slips.run('prepare');
  assert.deepEqual([calls[0].action, calls[0].box_id], ['package', 'b1']);
  status.slips = [];
  assert.match(slips.issue('prepare'), /whole order first/);
  status.request = {stopped: true, error: 'total_differs'};
  assert.match(slips.summary(), /total_differs.*try again/);
  status.open = false;
  assert.match(slips.summary(), /cancelled or refunded/);
  status.printing = false;
  assert.match(slips.summary(), /Download the PDF/);
  assert.match(slips.issue('print') || 'Choose', /Choose|not set up/);
  order = {order_id: '992502'};
  assert.deepEqual(slips.data(), {}, 'another order never shows these documents');
  assert(!calls.some(call => 'operator' in call), 'The operator comes from the session, not the page');

  const page = app.pageList.find(item => item.unpublishedPage.name === 'Fulfillment');
  for (const state of ['unpublishedPage', 'publishedPage']) {
    const widgets = page[state].layouts[0].dsl.children;
    const names = new Set(widgets.map(widget => widget.widgetName));
    for (const [name] of source.matchAll(/\b(?:inp|sel)Slip\w*/g)) assert(names.has(name), name);
    for (const [, method] of JSON.stringify(widgets).matchAll(/PackingSlips\.(\w+)\(/g)) assert.equal(typeof slips[method], 'function', method);
    const first = Math.min(...widgets.filter(widget => /Slip/.test(widget.widgetName)).map(widget => widget.topRow));
    assert(widgets.filter(widget => !/Slip/.test(widget.widgetName)).every(widget => widget.bottomRow <= first), 'The section is below the existing page');
  }
  const query = app.actionList.find(action => action.id === 'Fulfillment_qPackingSlip');
  for (const state of ['unpublishedAction', 'publishedAction']) {
    assert.equal(query[state].datasource.name, 'mushroomprocess-shipping');
    assert.equal(query[state].runBehaviour, 'MANUAL');
  }
  console.log('packing slips smoke: ok');
}
main().catch(error => { console.error(error); process.exit(1); });
