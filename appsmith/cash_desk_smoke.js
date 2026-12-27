'use strict';
// The cash dialog of Product Fulfillment and Delivery and Completion, with the delivery page around it. Synthetic only.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const load = name => Function('return (' + fs.readFileSync(path.join(__dirname, name), 'utf8')
  .replace('export default', '').replace(/;\s*$/, '') + ')')();
const app = require('./MushroomProcess.json');

const defaults = () => {
  Object.assign(global, {inpWooCashAmount: {text: ''}, inpWooCashDay: {text: ''}, inpWooCashEvidence: {text: ''}, inpShipNote: {text: ''},
    chkWooCashReceived: {isChecked: false}, chkWooCashChange: {isChecked: false}, chkWooCashEarlier: {isChecked: false}});
};
const unpaid = {status: 'processing', collection: 'due', accounting: 'not_started', total: '19.97', amount_due: '19.97', preparation_released: true, receipt: null};
const paid = {...unpaid, collection: 'collected', accounting: 'pending', amount_due: '0.00',
  receipt: {receipt_id: 'r-1', amount: '19.97', tendered: '20.00', change_given: '0.03', received_at: '2026-12-27T18:00:00Z', operator: 'driver@example.invalid'}};

async function main() {
  const desk = global.CashDesk = load('cash_desk.js');
  const alerts = [], packets = [];
  global.showAlert = (...args) => alerts.push(args);
  global.resetWidget = async name => { const w = global[name]; if ('text' in w) w.text = ''; else w.isChecked = false; };
  defaults();

  // Exact cents: every amount that binary fractions get wrong is right here.
  for (const [text, cents] of [['20', 2000], ['19.97', 1997], ['0.1', 10], ['0.07', 7], ['4.35', 435], ['1.15', 115], [' 20.00 ', 2000],
    ['', null], ['20.001', null], ['-1', null], ['1e3', null], ['$20', null], ['20,00', null], [undefined, null]]) assert.equal(desk.cents(text), cents, String(text));
  for (let c = 0; c < 3000; c++) assert.equal(desk.cents(desk.money(c)), c);

  // Too little, change, and a refusal to keep the change.
  assert.match(desk.issue(unpaid), /Enter the cash/);
  inpWooCashAmount.text = '19.96';
  assert.match(desk.issue(unpaid), /\$0\.01 is missing/);
  inpWooCashAmount.text = '20.00';
  assert.match(desk.preview(unpaid), /Order total \$19\.97 · Outstanding \$19\.97[\s\S]*CHANGE DUE \$0\.03 · Applied to the order \$19\.97/);
  assert.match(desk.issue(unpaid), /in hand/);
  chkWooCashReceived.isChecked = true;
  assert.match(desk.issue(unpaid), /\$0\.03 change.*tip/);
  chkWooCashChange.isChecked = true;
  assert.equal(desk.issue(unpaid), '');
  chkWooCashEarlier.isChecked = true;
  for (const day of ['', '12/24/2026', '2026-02-31', '2999-01-01']) { inpWooCashDay.text = day; assert.notEqual(desk.issue(unpaid), '', day); }
  inpWooCashDay.text = '2026-12-24';
  assert.match(desk.issue(unpaid), /how you know/);
  inpWooCashEvidence.text = 'Signed delivery sheet';
  assert.equal(desk.issue(unpaid), '');
  global.qWooCashCollect = {run: async ({payload}) => { packets.push(JSON.parse(payload)); return [{result: {ok: true, status: 'cash_received', message: 'Cash recorded.'}}]; }};
  await desk.collect('danks.store', 114001, unpaid);
  assert.deepEqual(packets.pop(), {site_key: 'danks.store', external_order_id: '114001', expected_due: '19.97', tendered: '20.00', cash_received: true,
    change_returned: true, entry_kind: 'historical', occurred_on: '2026-12-24', evidence: 'Signed delivery sheet'});
  assert.equal(inpWooCashAmount.text, '');

  // An answer that got lost is neither success nor an invitation to collect twice; no SQL reaches the page.
  defaults(); inpWooCashAmount.text = '19.97'; chkWooCashReceived.isChecked = true;
  qWooCashCollect.run = async () => { throw new Error('ERROR: canceling statement due to statement timeout\n  Where: PL/pgSQL function mp_commerce_collect_cash(jsonb)'); };
  assert.deepEqual(await desk.collect('danks.store', '114001', unpaid), {ok: false, unknown: true});
  assert.match(alerts.at(-1)[0], /do not collect the cash twice/);
  assert.doesNotMatch(alerts.at(-1)[0], /SQL|statement/);
  for (const raw of ['ERROR: relation "public.x" does not exist', 'permission denied for function mp_commerce_collect_cash', 'ERROR: null value in column "a"', '', 'Connection refused']) {
    assert.match(desk.problem(new Error(raw)), /could not be confirmed/, raw);
  }
  assert.equal(desk.problem(new Error('ERROR: Record the full cash payment before confirming delivery or collection.\n  Where: PL/pgSQL function mp_shipping_guard_cash() line 14 at RAISE')),
    'Record the full cash payment before confirming delivery or collection.');

  // Collection and accounting are two facts. Whatever ERPNext does, collected cash is not asked for again.
  for (const accounting of ['pending', 'retrying', 'erp_posted', 'complete', 'needs_administrator']) {
    const cash = {...paid, accounting, receipt: {...paid.receipt, last_error: 'erp:permission:sales_invoice:submit'}};
    assert.match(desk.summary(cash), /^CASH COLLECTED: \$19\.97 \(given \$20\.00, change \$0\.03\)[\s\S]*driver@example\.invalid/);
    assert.equal(desk.due(cash), false);
    assert.equal(desk.blocker(cash), '');
    assert.match(desk.issue(cash), /already recorded/);
    assert.equal(desk.canResume(cash), ['retrying', 'needs_administrator'].includes(accounting));
  }
  assert.match(desk.summary({...paid, accounting: 'needs_administrator', receipt: {...paid.receipt, last_error: 'erp:permission'}}), /administrator must repair it \(erp:permission\)/);
  assert.equal(desk.summary(null), '');

  // The delivery page, as one employee sees it.
  const ops = global.ShippingOps = load('shipping_delivery_ops.js');
  global.appsmith = {URL: {pathname: '/delivery'}, store: {shipping_context: {site_key: 'danks.store', order_id: '114001'}}};
  global.storeValue = async (key, value) => { appsmith.store[key] = value; };
  global.removeValue = async key => { delete appsmith.store[key]; };
  const box = {id: 'b1', reference: 'Box 1', external_order_id: '114001', method: 'local_delivery', preparation: 'ready', postage: 'none',
    units: [{product_code: 'P1'}], cash: unpaid, handover_at: null, delivered_at: null};
  const actions = [];
  global.qShippingList = {run: async () => [{result: {boxes: [box]}}]};
  global.qOrderCompletion = {run: async () => [{result: []}]};
  global.qShippingAction = {run: async ({payload}) => { const p = JSON.parse(payload); actions.push(p); if (p.action === 'start_local_delivery') box.handover_at = '2026-12-27T17:00:00Z'; return [{result: {ok: true}}]; }};
  await ops.refresh(); await ops.selectBox(box, 'delivery');
  defaults(); inpShipNote.text = 'Left with the driver';
  assert.match(ops.deliveryGuidance(), /NOT PAID: the driver collects \$19\.97/);
  assert.equal(ops.cashOpen(), false, 'The customer pays at the door');
  assert.equal(ops.issue('handover'), '', 'A local delivery leaves unpaid');
  await ops.run('handover', 'delivery');
  inpShipNote.text = 'Handed to the customer';
  assert.equal(ops.cashOpen(), true);
  assert.match(ops.issue('delivered'), /Collect and record \$19\.97/);
  inpWooCashAmount.text = '20'; chkWooCashReceived.isChecked = true; chkWooCashChange.isChecked = true;
  qWooCashCollect.run = async ({payload}) => { packets.push(JSON.parse(payload)); box.cash = paid; return [{result: {ok: true, status: 'cash_received', message: 'Cash recorded.'}}]; };
  await ops.run('cash', 'delivery');
  assert.equal(packets.at(-1).external_order_id, '114001');
  assert.equal(ops.issue('delivered'), '', 'Paid, and accounting still pending');
  chkWooCashEarlier.isChecked = true; inpWooCashDay.text = '2026-12-24';
  await ops.run('delivered', 'delivery');
  assert.deepEqual([actions.at(-1).action, actions.at(-1).time_precision, actions.at(-1).occurred_date], ['delivered', 'date_only', '2026-12-24']);
  assert.equal(chkWooCashEarlier.isChecked, false);
  // Pickup pays before the goods change hands.
  Object.assign(box, {method: 'pickup', handover_at: null, cash: unpaid}); await ops.refresh();
  inpShipNote.text = 'Customer';
  assert.equal(ops.cashOpen(), true);
  assert.match(ops.issue('handover'), /Collect and record/);
  // A cash order never goes to a carrier unpaid.
  const carrier = load('shipping_carrier_ops.js');
  assert.match(carrier.pickupIssue({...box, method: 'shipping', postage: 'manual'}), /not paid/);
  // The facility queue: units of every order, one order in a box, and the method of its units.
  const prep = load('shipping_ops.js');
  global.selOperationalMethod = {selectedOptionValue: ''};
  appsmith.store.shipping_context = {site_key: 'danks.store', order_id: ''};
  const unit = (reference, external_order_id, delivery_method) => ({reference, external_order_id, delivery_method, line_id: '1', product_code: reference});
  prep.listRows = () => [{result: {boxes: [], assignments: [unit('u1', '1', 'local_delivery'), unit('u2', '1', 'local_delivery'), unit('u3', '2', 'pickup')]}}];
  prep.formDirty = () => false;
  assert.equal(prep.unboxedUnits().length, 3);
  assert.equal(prep.proposedMethod(), '');
  await prep.selectUnits('all');
  assert.match(prep.issue('create', 'preparation'), /one order/);
  await prep.selectUnits('toggle', 'u3');
  assert.equal(prep.issue('create', 'preparation'), '');
  assert.deepEqual([prep.activeOrder(), prep.proposedMethod()], ['1', 'local_delivery']);

  // The export offers the dialog on both pages, in the editor and published, and always asks the database who is signed in.
  for (const [name, source] of [['Fulfillment', 'WooFulfillment.cash()'], ['Delivery and Completion', 'ShippingOps.box().cash']]) {
    const page = app.pageList.find(p => p.unpublishedPage.name === name);
    for (const side of ['publishedPage', 'unpublishedPage']) {
      const widgets = new Map(page[side].layouts[0].dsl.children.map(w => [w.widgetName, w]));
      for (const id of ['txtWooCash', 'inpWooCashAmount', 'txtWooCashPreview', 'chkWooCashReceived', 'chkWooCashChange', 'btnWooCashRecord', 'btnWooCashResume',
        'chkWooCashEarlier', 'inpWooCashDay', 'inpWooCashEvidence']) assert(widgets.has(id), name + ' ' + id);
      assert(widgets.get('txtWooCashPreview').text.includes(source));
      assert.match(widgets.get('btnWooCashRecord').onClick, name === 'Fulfillment' ? /WooFulfillment\.recordCash/ : /ShippingOps\.run\("cash"/);
    }
    for (const side of ['publishedAction', 'unpublishedAction']) {
      const query = app.actionList.find(a => a.id === name + '_qWooCashCollect')[side];
      assert.equal(query.datasource.name, name === 'Fulfillment' ? 'mushroomprocess-postgres' : 'mushroomprocess-shipping');
      assert.match(query.actionConfiguration.body, /mp_commerce_collect_cash\([\s\S]*\|\| jsonb_build_object\(\s*'operator',\{\{ String\(appsmith\.user\.email/);
      assert.equal(query.runBehaviour, 'MANUAL');
    }
  }
  console.log('Cash dialog: exact change, refusals, earlier entries, lost answers, separate accounting, delivery, pickup, carrier and facility queue passed.');
}

main().catch(error => { console.error(error); process.exitCode = 1; });
