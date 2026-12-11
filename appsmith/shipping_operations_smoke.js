'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const load = name => Function('return (' + fs.readFileSync(path.join(__dirname, name), 'utf8')
  .replace('export default', '').replace(/;\s*$/, '') + ')')();
const app = require('./MushroomProcess.json');

async function main() {
  const shipping = load('shipping_ops.js');
  const box = {id: 'synthetic-box', reference: 'Box A', external_order_id: '680', method: 'shipping',
    postage: 'none', preparation: 'draft', units: [{product_code: 'PROD-680', item_name: 'Synthetic item'}]};
  const selected = [{reference: 'synthetic-unit', product_code: 'PROD-680', line_id: '1'}];
  const response = {boxes: [box], assignments: selected, carrier_enabled: false};
  global.appsmith = {store: {shipping_context: {
    site_key: 'synthetic', order_id: '680', method: 'shipping',
    order: {checkout_service: 'Standard', shipping_charge: '7.50', lines: [{line_id: '1', name: 'Synthetic item'}]}
  }}};
  global.tblShippingBoxes = {selectedRow: box};
  global.tblShippingUnits = {selectedRows: selected};
  global.selOperationalMethod = {selectedOptionValue: 'shipping'};
  global.inpShipNote = {text: 'Synthetic reason'};
  global.storeValue = async (key, value) => { appsmith.store[key] = value; };
  global.removeValue = async key => { delete appsmith.store[key]; };
  const alerts = [];
  const calls = [];
  global.showAlert = (...args) => alerts.push(args);
  global.qShippingList = {data: [{result: response}], run: async () => {}};
  global.qShippingAction = {run: async ({payload}) => {
    calls.push(JSON.parse(payload));
    return [{result: {ok: true}}];
  }};

  assert.equal(shipping.assignments()[0].item_name, 'Synthetic item');
  assert.match(shipping.summary(), /Standard.*7.50/);
  assert.match(shipping.issue('quote'), /disabled/);
  await shipping.run('quote', 'preparation');
  assert.equal(calls.length, 0);
  await shipping.run('create', 'preparation');
  assert.deepEqual(calls[0].references, ['synthetic-unit']);
  await shipping.run('add_units', 'preparation');
  assert.equal(calls[1].action, 'add_units');
  selOperationalMethod.selectedOptionValue = 'pickup';
  await shipping.run('change_method', 'preparation');
  assert.equal(calls[2].method, 'pickup');
  assert.equal(calls[2].reason, 'Synthetic reason');
  qShippingList.isLoading = true;
  assert.match(shipping.issue('create'), /Wait/);
  qShippingList.isLoading = false;
  const details = {pounds: '1', ounces: '0.25', weight_oz: '16.25', length: '8', width: '6.25', height: '4',
    mailing_date: '2026-12-10', to_address: {firstName: 'Synthetic', lastName: 'Recipient',
      streetAddress: '100 Example Street', city: 'Example', state: 'CO', ZIPCode: '80000'}};
  assert.equal(shipping.packageIssue(details, 'shipping'), '');
  for (const ZIPCode of ['01234', '01234-0056']) {
    const to_address = {...details.to_address, ZIPCode};
    assert.equal(shipping.packageIssue({to_address}, 'local_delivery'), '');
    assert.equal(shipping.packageIssue({...details, to_address}, 'shipping'), '');
  }
  for (const ZIPCode of ['0123', '01234-005', '012340056', 12345, '01234 0056']) {
    assert.match(shipping.packageIssue({to_address: {...details.to_address, ZIPCode}}, 'local_delivery'), /ZIP\+4/);
  }
  assert.match(shipping.packageIssue({...details, mailing_date: '2026-02-30'}, 'shipping'), /date/);
  assert.match(shipping.packageIssue({...details, height: '0'}, 'shipping'), /dimensions/);
  assert.match(shipping.packageIssue({...details, to_address: {}}, 'local_delivery'), /recipient/);
  assert.equal(shipping.packageIssue({}, 'pickup'), '');
  qShippingAction.run = async () => { throw new Error('Selected unit already belongs to another box'); };
  await assert.rejects(shipping.run('add_units', 'preparation'), /another box/);
  assert.deepEqual(alerts.at(-1), ['Selected unit already belongs to another box','error']);

  const queue = load('shipping_print_queue.js');
  const attempt = {queue_id: 1, status: 'Printing', label: 'test', current: true};
  global.tblShippingAttempts = {selectedRow: attempt};
  global.qShippingAttempts = {data: [{result: {id: box.id, site_key: 'synthetic', attempts: [attempt]}}]};
  global.qShippingManage = {};
  global.inpPQStatusReason = {text: 'Checked synthetic output'};
  global.chkShippingInspected = {isChecked: false};
  assert.match(queue.issue('recover'), /Inspect/);
  chkShippingInspected.isChecked = true;
  assert.equal(queue.issue('recover'), '');
  assert.match(queue.issue('reprint'), /Printed or Error/);

  for (const page of ['Shipment Preparation', 'Carrier Pickup', 'Delivery and Completion']) {
    const native = app.pageList.find(entry => entry.unpublishedPage.name === page);
    for (const state of ['unpublishedPage', 'publishedPage']) {
      const widgets = native[state].layouts[0].dsl.children;
      const table = widgets.find(widget => widget.widgetName === 'tblShippingBoxes');
      assert.equal(table.primaryColumns.id.isVisible, false);
      assert.equal(table.primaryColumns.reference.label, 'Box');
      assert.equal(table.primaryColumns.internal_print_status.label, 'Internal label');
      assert(widgets.some(widget => widget.widgetName === 'navMainNavigation'));
      assert(!widgets.some(widget => ['btnShipRecover', 'btnShipReprint'].includes(widget.widgetName)));
      if (page === 'Shipment Preparation') {
        assert.equal(widgets.find(widget => widget.widgetName === 'inpShipDate').type, 'DATE_PICKER_WIDGET2');
        assert.equal(widgets.find(widget => widget.widgetName === 'inpShipOunces').inputType, 'NUMBER');
      }
    }
  }
  const nativeQueue = app.pageList.find(entry => entry.unpublishedPage.name === 'Print Queue');
  const nativeQuery = app.actionList.find(entry => entry.id === 'Print Queue_qPrintQueue');
  const widgetsIn = widget => [widget, ...(widget.children || []).flatMap(widgetsIn)];
  for (const state of ['published', 'unpublished']) {
    const target = widgetsIn(nativeQueue[state + 'Page'].layouts[0].dsl)
      .find(widget => widget.widgetName === 'selPQTarget');
    assert(JSON.parse(target.sourceData).some(({code, name}) => code === 'SHIPPING' && name === 'Shipping (JADENS)'));
    const query = nativeQuery[state + 'Action'].actionConfiguration.body;
    assert.match(query, /WHEN 'SHIPPING' THEN 'Shipping \(JADENS\)'/);
    assert.match(query, /v\.print_target = .*selPQTarget/);
  }
  console.log('Shipping eligibility, mutations, feedback and native widget contracts passed.');
}

main().catch(error => { console.error(error); process.exitCode = 1; });
