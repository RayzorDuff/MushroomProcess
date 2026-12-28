'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const load = name => Function('return (' + fs.readFileSync(path.join(__dirname, name), 'utf8')
  .replace('export default', '').replace(/;\s*$/, '') + ')')();
const app = require('./MushroomProcess.json');

async function main() {
  const shipping = load('shipping_ops.js');
  global.ShippingOps = shipping;
  let poll;
  global.setInterval = (callback, delay, id) => {
    assert.equal(delay, 4000);
    assert.equal(id, 'shipping-carrier-progress');
    poll = callback;
  };
  global.clearInterval = () => { poll = undefined; };
  const box = {id: 'box-a', reference: 'Box A', external_order_id: '680', method: 'shipping',
    provider: 'woocommerce', postage: 'none', preparation: 'draft', version: 1,
    units: [{product_code: 'PROD-680', item_name: 'Synthetic item'}]};
  const secondBox = {...box, id: 'box-b', reference: 'Box B', units: []};
  const units = ['one', 'two', 'three'].map((reference, i) => ({reference, product_code: 'PROD-' + i, line_id: '1', size: ['1 oz', '5 g', null][i]}));
  const response = {boxes: [box, secondBox], assignments: units, carrier_enabled: false, carrier_readiness: {}};
  global.appsmith = {URL: {pathname: '/shipment-preparation'}, store: {shipping_context: {
    site_key: 'synthetic', order_id: '680', method: 'shipping',
    order: {checkout_service: 'Standard', shipping_charge: '7.50', lines: [{line_id: '1', name: 'Synthetic item'}]}
  }}};
  global.tblShippingBoxes = {selectedRow: box};
  global.tblShippingUnits = {triggeredRow: units[0]};
  global.selOperationalMethod = {selectedOptionValue: 'shipping'};
  global.inpShipNote = {text: 'Synthetic reason'};
  global.chkShipApproval = {isChecked: false};
  global.storeValue = async (key, value) => { appsmith.store[key] = value; };
  global.removeValue = async key => { delete appsmith.store[key]; };
  const fields = {Pounds: 'pounds', Ounces: 'ounces', Length: 'length', Width: 'width', Height: 'height'};
  const address = {First: 'firstName', Last: 'lastName', Street: 'streetAddress', Apt: 'secondaryAddress',
    City: 'city', State: 'state', Zip: 'ZIPCode'};
  for (const label of [...Object.keys(fields), ...Object.keys(address)]) global['inpShip' + label] = {text: ''};
  global.inpShipDate = {formattedDate: ''};
  global.selShipService = {selectedOptionValue: 'MANUAL'};
  global.resetWidget = async name => {
    const field = name.slice('inpShip'.length);
    if (fields[field]) global[name].text = shipping.savedField(fields[field]);
    if (address[field]) global[name].text = shipping.savedAddress()[address[field]];
    if (name === 'inpShipDate') inpShipDate.formattedDate = shipping.savedField('mailing_date');
    if (name === 'selShipService') selShipService.selectedOptionValue = shipping.savedField('service');
    if (name === 'chkShipApproval') chkShipApproval.isChecked = false;
    if (name === 'tblShippingBoxes') tblShippingBoxes.selectedRow = shipping.box();
  };
  const alerts = [];
  const calls = [];
  global.showAlert = (...args) => alerts.push(args);
  global.qShippingList = {run: async () => {
    tblShippingBoxes.selectedRow = {};
    return [{result: response}];
  }};
  global.qShippingAction = {run: async ({payload}) => {
    const packet = JSON.parse(payload);
    calls.push(packet);
    if (packet.action === 'create') return [{result: {ok: true, id: box.id}}];
    if (packet.action === 'prepare') {
      Object.assign(box, {details: packet.details, service: packet.details.service, preparation: 'ready',
        quote: null, quote_requested: false, version: box.version + 1});
    }
    return [{result: {ok: true, id: packet.id}}];
  }};

  await shipping.loadPreparation();
  // A row that is chosen while the list refreshes is selected; while a change runs it is not.
  appsmith.store.shipping_busy = true;
  await shipping.selectBox(box, 'preparation');
  assert.equal(shipping.selectedBoxId(), '');
  delete appsmith.store.shipping_busy;
  appsmith.store.shipping_preparation_loading = {scope: shipping.scope(), token: 'refresh'};
  await shipping.selectBox(box, 'preparation');
  assert.equal(shipping.selectedBoxId(), box.id);
  delete appsmith.store.shipping_preparation_loading;
  assert.equal(shipping.assignments()[0].item_name, 'Synthetic item');
  assert.match(shipping.summary(), /Standard[\s\S]*7.50/);
  assert.match(shipping.issue('quote', 'preparation'), /disabled/);
  await shipping.run('quote', 'preparation');
  assert.equal(calls.length, 0);

  // Simulate selection from different table pages. The widget's visible rows do not feed the packet.
  const prep = app.pageList.find(page => page.publishedPage.name === 'Shipment Preparation');
  const unitTable = prep.publishedPage.layouts[0].dsl.children.find(widget => widget.widgetName === 'tblShippingUnits');
  const evaluate = binding => Function('return (' + binding.slice(2, -2) + ')')();
  tblShippingUnits.processedTableData = evaluate(unitTable.tableData);
  assert.deepEqual(evaluate(unitTable.primaryColumns.size.computedValue), ['1 oz', '5 g', 'Unavailable']);
  assert.deepEqual(evaluate(unitTable.primaryColumns.selection.buttonLabel), ['Select unit', 'Select unit', 'Select unit']);
  await evaluate(unitTable.primaryColumns.selection.onClick);
  tblShippingUnits.triggeredRow = units[2];
  await evaluate(unitTable.primaryColumns.selection.onClick);
  assert.deepEqual(evaluate(unitTable.primaryColumns.selection.buttonLabel), ['Deselect unit', 'Select unit', 'Deselect unit']);
  assert.deepEqual(shipping.selectedUnits(), ['one', 'three']);
  await shipping.selectUnits('all');
  assert.match(shipping.unitSelectionSummary(), /3 selected/);
  await shipping.run('create', 'preparation');
  assert.deepEqual(calls[0].references, ['one', 'three', 'two']);
  assert.equal(shipping.box().id, box.id);
  assert.deepEqual(shipping.selectedUnits(), []);
  units[0].box_id = box.id;
  units[2].box_id = secondBox.id;
  await shipping.selectUnits('all');
  assert.deepEqual(shipping.selectedUnits(), ['two']);
  assert.deepEqual(shipping.assignments().map(unit => unit.box_reference), ['Box A', 'Unboxed', 'Box B']);
  await shipping.run('add_units', 'preparation');
  assert.equal(calls[1].action, 'add_units');
  assert.deepEqual(calls[1].references, ['two']);
  selOperationalMethod.selectedOptionValue = 'pickup';
  await shipping.run('change_method', 'preparation');
  assert.equal(calls.length, 2);
  selOperationalMethod.selectedOptionValue = 'shipping';  // Appsmith resets the selector after the prompt
  assert.equal(shipping.issue('change_method', 'preparation'), '');
  await shipping.run('change_method', 'preparation');
  assert.equal(calls[2].method, 'pickup');
  selOperationalMethod.selectedOptionValue = shipping.box().method;
  assert.match(shipping.issue('change_method', 'preparation'), /different operational method/);
  assert.equal(calls[2].expected_method, 'shipping');
  assert.equal(calls[2].id, shipping.box().id);
  assert.equal(calls[2].reason, 'Synthetic reason');
  appsmith.store.shipping_preparation_loading = {scope: shipping.scope(), token: 'busy'};
  assert.match(shipping.issue('create', 'preparation'), /Wait/);
  delete appsmith.store.shipping_preparation_loading;

  const details = {pounds: '1', ounces: '0.25', weight_oz: '16.25', length: '8', width: '6.25', height: '4',
    service: 'USPS_GROUND_ADVANTAGE', mailing_date: '2026-12-10',
    to_address: {firstName: 'Synthetic', lastName: 'Recipient', streetAddress: '100 Example Street',
      secondaryAddress: '', city: 'Example', state: 'CO', ZIPCode: '01234-0056'}};
  for (const [label, key] of Object.entries(fields)) global['inpShip' + label].text = details[key];
  for (const [label, key] of Object.entries(address)) global['inpShip' + label].text = details.to_address[key];
  inpShipDate.formattedDate = details.mailing_date;
  selShipService.selectedOptionValue = details.service;
  assert.match(shipping.issue('refresh', 'preparation'), /Save or discard/);
  await shipping.selectBox(secondBox, 'preparation');
  assert.equal(shipping.box().id, box.id);
  assert.equal(inpShipWidth.text, details.width);
  await shipping.run('prepare', 'preparation');
  assert.equal(calls[3].action, 'prepare');
  assert.equal(shipping.box().id, box.id);
  assert.equal(shipping.formDirty(), false);
  await shipping.run('refresh', 'preparation');
  for (const [label, key] of Object.entries(fields)) assert.equal(global['inpShip' + label].text, details[key]);
  assert.equal(inpShipDate.formattedDate, details.mailing_date);
  assert.equal(inpShipZip.text, details.to_address.ZIPCode);
  assert.equal(selShipService.selectedOptionValue, details.service);
  assert.equal(inpShipNote.text, 'Synthetic reason');

  response.carrier_readiness = {configured: true, environment: 'production'};
  assert.match(shipping.guidance(), /authorized production scope/);
  response.carrier_readiness.policy_mode = 'ordinary_production';
  assert.match(shipping.guidance(), /production shipping policy/);
  response.carrier_readiness.paused = true;
  response.carrier_readiness.pause_reason = 'Maintenance window';
  assert.match(shipping.guidance(), /Maintenance window/);
  response.carrier_readiness.paused = false;
  delete response.carrier_readiness.pause_reason;
  box.carrier_scope_allowed = true;
  assert.match(shipping.guidance(), /heartbeat is missing/);
  response.carrier_readiness.worker_heartbeat_at = new Date(Date.now() - 181000).toISOString();
  assert.match(shipping.guidance(), /heartbeat is stale/);
  response.carrier_enabled = true;
  response.carrier_readiness.worker_heartbeat_at = new Date().toISOString();
  box.preparation = 'draft';
  assert.match(shipping.guidance(), /save the package measurements/);
  box.preparation = 'ready';
  assert.equal(shipping.issue('quote', 'preparation'), '');
  box.quote_requested = true;
  assert.match(shipping.guidance(), /Quote queued/);
  box.quote_requested = false;
  box.quote_processing = true;
  assert.match(shipping.guidance(), /Retrieving quote/);
  let readCount = 0;
  const originalRead = qShippingList.run;
  qShippingList.run = async () => {
    readCount++;
    return originalRead();
  };
  await shipping.startCarrierRefresh();
  assert.match(shipping.carrierProgress(), /up to one minute/);
  await poll();
  assert.equal(readCount, 1);
  assert(poll);
  appsmith.store.shipping_carrier_refresh.deadline = Date.now() - 1;
  await poll();
  assert.equal(readCount, 1);
  assert.equal(poll, undefined);
  await shipping.startCarrierRefresh();
  qShippingList.run = async () => {
    box.quote_processing = false;
    box.quote = {id: 'quote', version: box.version, service: box.service, amount: '6.25',
      expires_at: new Date(Date.now() + 60000).toISOString(), carrier_environment: 'production'};
    return originalRead();
  };
  const mutationsBeforePolling = calls.length;
  await poll();
  assert.equal(calls.length, mutationsBeforePolling);
  assert.equal(poll, undefined);
  qShippingList.run = originalRead;
  assert.match(shipping.quoteDetails(), /USPS Ground Advantage.*Quoted postage \$6.25.*Expires/);
  assert.match(shipping.quoteDetails(), /shipping charge minus this box quote: \$1.25/);
  assert.match(shipping.guidance(), /quote ready/);
  assert.match(shipping.issue('approve', 'preparation'), /acknowledge/);
  chkShipApproval.isChecked = true;
  await shipping.acknowledgeQuote();
  assert.equal(shipping.issue('approve', 'preparation'), '');
  box.quote.id = 'replacement';
  assert.match(shipping.issue('approve', 'preparation'), /acknowledge/);
  await shipping.acknowledgeQuote();
  await shipping.run('approve', 'preparation');
  assert.equal(calls.at(-1).quote_id, 'replacement');
  inpShipWidth.text = '9';
  assert.match(shipping.guidance(), /Saving clears/);
  await shipping.run('discard', 'preparation');
  assert.equal(inpShipWidth.text, details.width);

  Object.assign(box, {carrier_environment: 'production', postage: 'approved'});
  assert.match(shipping.guidance(), /Purchase queued/);
  box.postage = 'purchasing';
  assert.match(shipping.guidance(), /purchase in progress/);
  box.postage = 'uncertain';
  assert.match(shipping.guidance(), /reconcile the original purchase/);
  assert.notEqual(shipping.issue('quote', 'preparation'), '');
  assert.notEqual(shipping.issue('print', 'preparation'), '');
  Object.assign(box, {postage: 'purchased', postage_amount: '6.25', print_state: 'unqueued', carrier_artifact: true,
    costs: [{kind: 'postage', amount: '6.25', carrier_environment: 'production'}]});
  assert.match(shipping.guidance(), /label available/);
  assert.equal(shipping.issue('print', 'preparation'), '');
  assert.match(shipping.summary(), /Customer charge minus actual postage: \$1\.25/);
  box.print_state = 'submitted';
  const carrierOps = load('shipping_carrier_ops.js');
  global.ShippingOps = carrierOps;
  global.CarrierPickup = {refresh: async () => ({})};
  await carrierOps.loadCarrier();
  assert.equal(carrierOps.boxes('carrier').length, 2);
  assert.match(carrierOps.pickupIssue(box), /confirm the physical label/);
  box.print_state = 'confirmed';
  assert.equal(carrierOps.pickupIssue(box), '');
  global.inpManualPickupDate = {formattedDate: '2026-12-14', selectedDate: '2026-12-13T10:00:00.000Z'};
  global.inpManualPickupConfirmation = {text: 'Synthetic pickup confirmation'};
  assert.equal(carrierOps.issue('manual_pickup', 'carrier'), '');
  await carrierOps.run('manual_pickup', 'carrier');
  assert.equal(calls.at(-1).action, 'note');
  assert.equal(calls.at(-1).reason, '2026-12-14 · Synthetic pickup confirmation');
  box.pickup_note = calls.at(-1).reason;
  assert.equal(carrierOps.savedPickupDate(), '2026-12-14T00:00:00');
  assert.equal(carrierOps.savedPickupConfirmation(), 'Synthetic pickup confirmation');
  inpManualPickupDate.formattedDate = '2026-02-30';
  assert.match(carrierOps.issue('manual_pickup', 'carrier'), /date/);
  assert.match(carrierOps.summary(), /Awaiting ledger acknowledgment/);
  box.costs[0].acknowledged_at = '2026-12-12T00:00:00Z';
  assert.match(carrierOps.summary(), /Postage accounting: Acknowledged/);

  // C4/C1: Facility tooltips, accessible scope indicator, tracking URLs, and bulk manual custody across orders
  assert.match(carrierOps.facilityTooltip('carrier'), /Show all packages awaiting this fulfillment stage/);
  assert.match(carrierOps.scopeSummary(), /Order #680 only/);
  box.tracking = '9400SYNTHETIC169';
  box.tracking_status = 'pickup_scheduled';
  assert.equal(carrierOps.trackingUrl(box), 'https://tools.usps.com/go/TrackConfirmAction?tLabels=9400SYNTHETIC169');
  assert.equal(carrierOps.issue('open_tracking', 'carrier'), '');
  const boxOrder2 = {
    ...box, id: 'box-order-2', reference: 'Box-242', external_order_id: '242',
    tracking: '9400SYNTHETIC242', handover_at: null,
  };
  response.boxes.push(boxOrder2);
  await carrierOps.run('facility', 'carrier');
  assert.equal(appsmith.store.shipping_context.order_id, '');
  assert.equal(appsmith.store.shipping_context.last_order_id, '680');
  assert.match(carrierOps.scopeSummary(), /Facility queue \(all orders/);
  assert.match(carrierOps.facilityTooltip('carrier'), /Return to order #680/);

  // Select eligible boxes across orders (secondBox has no postage -> excluded from eligible bulk selection)
  assert.deepEqual(carrierOps.eligibleBulkBoxes().map(b => b.id), ['box-a', 'box-order-2']);
  await carrierOps.selectBulk('all');
  assert.deepEqual(carrierOps.bulkSelectedIds(), ['box-a', 'box-order-2']);
  assert.match(carrierOps.bulkSummary(), /2 of 2 eligible box\(es\) selected.*2 order\(s\)/);

  // Verify MST timezone conversion (no invented midnight; exact offset -07:00 in December)
  assert.equal(carrierOps.localDateTimeToIso('2026-12-14', '15:13', 'America/Denver'), '2026-12-14T15:13:00-07:00');
  global.selBulkPrecision = {selectedOptionValue: 'exact'};
  global.inpBulkDate = {formattedDate: '2026-12-14'};
  global.inpBulkTime = {text: '15:13'};
  global.selBulkTimezone = {selectedOptionValue: 'America/Denver'};
  global.selBulkSource = {selectedOptionValue: 'carrier_tracking'};
  global.inpBulkRef = {text: ''}; // Optional reference NOT required for carrier_tracking!
  assert.equal(carrierOps.issue('bulk_handover', 'carrier'), '');
  const origActionRun = qShippingAction.run;
  qShippingAction.run = async ({payload}) => {
    const packet = JSON.parse(payload);
    calls.push(packet);
    if (packet.action === 'bulk_handover') {
      return [{result: {
        ok: true, confirmed_count: 2, duplicate_count: 0, rejected_count: 0,
        results: packet.box_ids.map(id => ({id, status: 'confirmed'})),
      }}];
    }
    return origActionRun({payload});
  };
  await carrierOps.run('bulk_handover', 'carrier');
  const bulkCall = calls.at(-1);
  assert.equal(bulkCall.action, 'bulk_handover');
  assert.deepEqual(bulkCall.box_ids, ['box-a', 'box-order-2']);
  assert.equal(bulkCall.time_precision, 'exact');
  assert.equal(bulkCall.occurred_at, '2026-12-14T15:13:00-07:00');
  assert.equal(bulkCall.evidence_source, 'carrier_tracking');
  assert.equal(bulkCall.evidence_ref, undefined);
  // Date-only precision omits occurred_at cleanly
  await carrierOps.selectBulk('toggle', 'box-order-2');
  selBulkPrecision.selectedOptionValue = 'date_only';
  inpBulkTime.text = '';
  assert.equal(carrierOps.issue('bulk_handover', 'carrier'), '');
  await carrierOps.run('bulk_handover', 'carrier');
  assert.equal(calls.at(-1).time_precision, 'date_only');
  assert.equal(calls.at(-1).occurred_date, '2026-12-14');
  assert.equal(calls.at(-1).occurred_at, undefined);
  // Stale selection pruned when a box becomes handed over on refresh
  await carrierOps.selectBulk('all');
  boxOrder2.handover_at = '2026-12-14T15:13:00-07:00';
  boxOrder2.handover_occurred_at = '2026-12-14T15:13:00-07:00';
  boxOrder2.handover_recorded_at = '2026-12-15T01:00:00Z';
  boxOrder2.handover_time_precision = 'exact';
  boxOrder2.handover_timezone = 'America/Denver';
  boxOrder2.handover_source = 'manual_operator';
  await carrierOps.refresh();
  assert.deepEqual(carrierOps.bulkSelectedIds(), ['box-a']);
  qShippingAction.run = origActionRun;

  // Delivery & Completion retains facility scope and distinguishes carrier event time vs recorded-at time
  global.CashDesk = load('cash_desk.js');
  global.chkWooCashEarlier = {isChecked: false};
  global.inpWooCashDay = {text: ''};
  const deliveryOps = load('shipping_delivery_ops.js');
  global.ShippingOps = deliveryOps;
  // Completion status is read-only administrator information. A missing function never stops shipping.
  global.qOrderCompletion = {run: async () => { throw new Error('function does not exist'); }};
  await deliveryOps.loadDelivery();
  assert.match(deliveryOps.completionSummary(), /status is unavailable. Shipping is not affected/);
  assert.deepEqual(deliveryOps.completionRows(), []);
  qOrderCompletion.run = async () => [{result: [
    {order_id: '44', state: 'waiting', reason: 'delivery_or_collection', updated_at: '2026-12-23T10:00:00Z'},
    {order_id: '45', state: 'review', reason: 'a_new_reason', updated_at: '2026-12-23T10:00:00Z'}]}];
  await deliveryOps.loadDelivery();
  assert.match(deliveryOps.completionSummary(), /need no action unless a review is shown/);
  assert.deepEqual(deliveryOps.completionRows().map(row => [row.order_id, row.state, row.reason]), [
    ['44', 'Waiting', 'Waiting for every unit to be delivered or collected.'], ['45', 'Needs review', 'A new reason']]);
  assert.match(deliveryOps.scopeSummary(), /Facility queue \(all orders/);
  assert.equal(deliveryOps.boxes('delivery').some(b => b.id === 'box-order-2'), true);
  appsmith.store.shipping_preparation_loading = {scope: deliveryOps.scope(), token: 'refresh'};
  await deliveryOps.selectBox(boxOrder2, 'delivery');
  delete appsmith.store.shipping_preparation_loading;
  assert.equal(deliveryOps.box().id, boxOrder2.id);
  // The same while the operator's own refresh or facility queue is still loading its last part.
  for (const action of ['refresh', 'facility']) {
    const load = deliveryOps.loadCompletions;
    let chosen;
    deliveryOps.loadCompletions = async () => {
      delete appsmith.store.shipping_selected_box;
      await deliveryOps.selectBox(boxOrder2, 'delivery');
      chosen = deliveryOps.box().id;
    };
    await deliveryOps.run(action, 'delivery');
    deliveryOps.loadCompletions = load;
    assert.equal(chosen, boxOrder2.id, action);
  }
  assert.match(deliveryOps.summary(), /Handed over \(carrier event\):.*America\/Denver/);
  assert.match(deliveryOps.summary(), /Custody recorded in MushroomProcess:/);
  assert.equal(deliveryOps.trackingUrl(boxOrder2), 'https://tools.usps.com/go/TrackConfirmAction?tLabels=9400SYNTHETIC242');

  // MP #175: Method-specific milestones for local_delivery and customer pickup in mixed-method queue
  const boxLocal = {
    id: 'box-local-1', reference: 'LOC-BOX-1', external_order_id: '701', method: 'local_delivery',
    preparation: 'ready', postage: 'none', carrier_environment: 'unknown', print_state: 'unqueued',
    handover_at: null, delivered_at: null, units: [{item_name: 'Oyster', product_code: 'P-LOC-1'}],
    details: {to_address: {firstName: 'Local', lastName: 'Buyer'}}
  };
  const boxPickup = {
    id: 'box-pickup-1', reference: 'PKP-BOX-1', external_order_id: '702', method: 'pickup',
    preparation: 'ready', postage: 'none', carrier_environment: 'unknown', print_state: 'unqueued',
    handover_at: null, delivered_at: null, units: [{item_name: 'Lions Mane', product_code: 'P-PKP-1'}],
    details: {}
  };
  response.boxes.push(boxLocal, boxPickup);
  await deliveryOps.refresh();
  // Carrier Pickup queue must exclude local_delivery and pickup
  assert.equal(deliveryOps.boxes('carrier').some(b => b.id === 'box-local-1' || b.id === 'box-pickup-1'), false);
  // Delivery & Completion includes ready local_delivery, ready pickup, and handed-over carrier shipment
  assert.equal(deliveryOps.boxes('delivery').some(b => b.id === 'box-local-1'), true);
  assert.equal(deliveryOps.boxes('delivery').some(b => b.id === 'box-pickup-1'), true);

  // Local delivery: facility departure -> delivery completion (zero carrier wording)
  await deliveryOps.selectBox(boxLocal, 'delivery');
  assert.equal(deliveryOps.primaryActionLabel(), 'Start local delivery (departed facility)');
  assert.equal(deliveryOps.deliveryActionLabel(), 'Confirm local delivery completed');
  assert.match(deliveryOps.deliveryGuidance(), /Start local delivery/);
  assert.match(deliveryOps.issue('open_tracking'), /commercial shipping/);
  assert.match(deliveryOps.issue('delivered'), /Start local delivery before confirming/);
  global.inpShipNote = {text: 'Departed Johnstown facility'};
  const methodCalls = [];
  qShippingAction.run = async ({payload}) => { methodCalls.push(JSON.parse(payload)); return [{result: {ok: true}}]; };
  await deliveryOps.run('handover', 'delivery');
  assert.equal(methodCalls.at(-1).action, 'start_local_delivery');
  boxLocal.handover_at = '2026-12-14T10:15:00-07:00';
  boxLocal.handover_recorded_at = '2026-12-14T10:16:00-07:00';
  assert.match(deliveryOps.summary(), /Local delivery started \(departed facility\):/);
  assert.doesNotMatch(deliveryOps.summary(), /Handed over \(carrier event\)/);
  assert.doesNotMatch(deliveryOps.summary(), /Carrier:/);
  global.inpShipNote = {text: 'Handed to recipient at porch'};
  await deliveryOps.run('delivered', 'delivery');
  assert.equal(methodCalls.at(-1).action, 'delivered');
  boxLocal.delivered_at = '2026-12-14T11:05:00-07:00';
  assert.match(deliveryOps.summary(), /Local delivery completed:/);
  assert.equal(deliveryOps.primaryActionLabel(), '✓ Out for local delivery');
  assert.equal(deliveryOps.deliveryActionLabel(), '✓ Local delivery completed');

  // Customer pickup: single atomic collection action completes fulfillment without second delivery step
  await deliveryOps.selectBox(boxPickup, 'delivery');
  assert.equal(deliveryOps.primaryActionLabel(), 'Confirm customer collection');
  assert.match(deliveryOps.deliveryGuidance(), /Confirm customer collection.*one step/);
  assert.match(deliveryOps.issue('delivered'), /one step via Confirm customer collection/);
  assert.match(deliveryOps.issue('open_tracking'), /commercial shipping/);
  global.inpShipNote = {text: 'Customer collected at pickup counter'};
  await deliveryOps.run('handover', 'delivery');
  assert.equal(methodCalls.at(-1).action, 'confirm_customer_collection');
  boxPickup.handover_at = '2026-12-14T13:30:00-07:00';
  boxPickup.delivered_at = '2026-12-14T13:30:00-07:00';
  assert.match(deliveryOps.summary(), /Customer collected:/);
  assert.equal(deliveryOps.primaryActionLabel(), '✓ Collected by customer');

  // A finished preparation is marked as finished and leads to the page where the package continues.
  {
    const dirty = shipping.formDirty;
    shipping.formDirty = () => false;
    const ready = extra => ({id: 'x', preparation: 'ready', postage: 'none', units: [{}], ...extra});
    const cases = [
      [ready({method: 'pickup'}), '✓ Ready for customer pickup', 'Delivery and Completion'],
      [ready({method: 'local_delivery'}), '✓ Ready for local delivery', 'Delivery and Completion'],
      [ready({method: 'shipping'}), '✓ Package saved', undefined],
      [ready({method: 'shipping', postage: 'purchased', print_state: 'queued'}), '✓ Package saved', undefined],
      [ready({method: 'shipping', postage: 'purchased', print_state: 'confirmed'}), '✓ Package saved', 'Carrier Pickup'],
      [ready({method: 'shipping', postage: 'manual'}), '✓ Package saved', 'Carrier Pickup'],
      [{...ready({method: 'pickup'}), preparation: 'draft'}, 'Mark ready for customer pickup', undefined],
    ];
    for (const [pack, label, page] of cases) {
      assert.equal(shipping.prepareLabel(pack), label);
      assert.equal(shipping.nextStep(pack)?.page, page, label);
    }
    // Saving again is how an unfinished or failed quote is cleared, so it stays possible.
    assert.equal(shipping.prepared(ready({method: 'shipping', last_error: 'synthetic'})), false);
    assert.equal(shipping.prepared(ready({method: 'shipping', quote_requested: true})), false);
    shipping.formDirty = () => true;
    assert.equal(shipping.prepareLabel(ready({method: 'pickup'})), 'Mark ready for customer pickup');
    assert.equal(shipping.nextStep(ready({method: 'pickup'})), null);
    shipping.formDirty = dirty;
  }
  assert.doesNotMatch(deliveryOps.summary(), /Handed over \(carrier event\)/);
  assert.doesNotMatch(deliveryOps.summary(), /Carrier:/);
  assert.match(deliveryOps.issue('handover'), /already recorded/);
  assert.match(deliveryOps.issue('delivered'), /already completed/);

  // Restore state for subsequent existing assertions
  qShippingAction.run = origActionRun;
  response.boxes.splice(response.boxes.length - 3, 3);
  appsmith.store.shipping_context.order_id = '680';
  appsmith.store.shipping_selected_box = {scope: shipping.scope(), id: box.id};
  global.ShippingOps = carrierOps;

  // $0 manual postage, supported carriers only, and the audited correction (migration 102).
  const manualBox = {id: 'box-manual', reference: 'Manual', external_order_id: '680', method: 'shipping', postage: 'none',
    preparation: 'ready', version: 2, units: box.units, details: {service: 'MANUAL'}, service: 'MANUAL'};
  response.boxes.push(manualBox);
  global.ShippingOps = shipping;
  await shipping.refresh();
  appsmith.store.shipping_selected_box = {scope: shipping.scope(), id: manualBox.id};
  await shipping.resetPackage();
  const evaluateManual = (page, name, key) => {
    const target = app.pageList.find(entry => entry.publishedPage.name === page).publishedPage.layouts[0].dsl.children
      .find(widget => widget.widgetName === name);
    return Function('return (' + target[key].slice(2, -2) + ')')();
  };
  global.inpManualService = {text: ''};
  global.inpManualReceipt = {text: 'PREPAID-1'};
  global.inpManualAmount = {text: ''};
  global.inpManualTracking = {text: '9400 1000 0000 0000 0000 01'};
  global.selManualCarrier = {selectedOptionValue: ''};
  global.inpShipNote = {text: ''};
  assert.deepEqual(evaluateManual('Shipment Preparation', 'selManualCarrier', 'sourceData').map(row => row.value), ['USPS', 'UPS', 'FEDEX']);
  assert.match(shipping.issue('manual', 'preparation'), /Choose USPS, UPS or FedEx/);
  selManualCarrier.selectedOptionValue = 'UPS';
  assert.match(shipping.issue('manual', 'preparation'), /1Z/);
  selManualCarrier.selectedOptionValue = 'USPS';
  for (const blank of ['', null, undefined, NaN, -1, 1.234]) {
    inpManualAmount.text = blank;
    assert.match(shipping.issue('manual', 'preparation'), /Enter the amount paid/);
  }
  inpManualAmount.text = 6.5; // Appsmith number inputs return numbers.
  assert.equal(shipping.issue('manual', 'preparation'), '');
  inpManualAmount.text = 0;
  assert.match(shipping.issue('manual', 'preparation'), /reason for \$0 postage/);
  inpShipNote.text = 'Prepaid label';
  assert.equal(shipping.issue('manual', 'preparation'), '');
  await shipping.run('manual', 'preparation');
  assert.deepEqual([calls.at(-1).action, calls.at(-1).amount, calls.at(-1).tracking, calls.at(-1).carrier, calls.at(-1).reason],
    ['manual', '0', '9400100000000000000001', 'USPS', 'Prepaid label']);
  assert.match(shipping.issue('correct_manual', 'preparation'), /manually recorded postage/);
  Object.assign(manualBox, {postage: 'manual', carrier: 'Local courier', tracking: 'LC-1', postage_amount: '0.00'});
  await shipping.refresh();
  assert.match(shipping.guidance(), /cannot be notified.*Choose USPS/);
  const corrections = [];
  let refuse = false;
  global.qShippingCorrect = {run: async ({payload}) => {
    if (refuse) throw new Error('Shipment changed. Reload and review the correction again');
    corrections.push(JSON.parse(payload));
    return [{result: {ok: true, id: manualBox.id, woo_updates_queued: manualBox.handover_at ? 1 : 0}}];
  }};
  for (const [ops, stage, page] of [[shipping, 'preparation', 'Shipment Preparation'], [deliveryOps, 'delivery', 'Delivery and Completion']]) {
    global.ShippingOps = ops;
    if (stage === 'delivery') Object.assign(manualBox, {handover_at: '2026-12-14T10:00:00Z', delivered_at: '2026-12-15T10:00:00Z'});
    await ops.refresh();
    appsmith.store.shipping_selected_box = {scope: ops.scope(), id: manualBox.id};
    assert.equal(evaluateManual(page, 'btnShipCorrect', 'isVisible'), true);
    Object.assign(selManualCarrier, {selectedOptionValue: 'FEDEX'});
    inpManualTracking.text = '123456789012';
    inpShipNote.text = '';
    assert.match(ops.issue('correct_manual', stage), /reason for the correction/);
    inpShipNote.text = 'Carrier was FedEx';
    const before = corrections.length;
    await ops.run('correct_manual', stage);
    assert.equal(corrections.length, before);
    assert.match(alerts.at(-1)[0], /Local courier LC-1 to FEDEX 123456789012/);
    inpManualTracking.text = '123456789013'; // A changed value needs its own confirmation.
    await ops.run('correct_manual', stage);
    assert.equal(corrections.length, before);
    await ops.run('correct_manual', stage);
    assert.equal(corrections.length, before + 1);
    assert.deepEqual(corrections.at(-1), {site_key: 'synthetic', id: 'box-manual', expected_carrier: 'Local courier', expected_tracking: 'LC-1',
      carrier: 'FEDEX', tracking: '123456789013', reason: 'Carrier was FedEx'});
  }
  assert.match(deliveryOps.deliveryGuidance(), /cannot be notified/);
  assert.match(alerts.at(-1)[0], /WooCommerce will show the new tracking/);
  refuse = true;
  await deliveryOps.run('correct_manual', 'delivery');
  await assert.rejects(deliveryOps.run('correct_manual', 'delivery'), /Shipment changed/);
  assert.equal(appsmith.store.shipping_busy, undefined);
  response.boxes.pop();
  inpShipNote.text = 'Synthetic reason';
  global.ShippingOps = shipping;
  await shipping.refresh();
  await carrierOps.refresh();
  appsmith.store.shipping_selected_box = {scope: shipping.scope(), id: box.id};
  await shipping.resetPackage();
  global.ShippingOps = carrierOps;

  box.carrier_environment = 'tem';
  assert.match(carrierOps.pickupIssue(box), /production carrier label/);
  global.ShippingOps = shipping;
  assert.match(shipping.guidance(), /USPS TEM \(test\)/);
  box.carrier_environment = 'production';
  box.print_state = 'unqueued';
  box.print_pending = true;
  assert.match(shipping.guidance(), /Open Print Queue/);
  assert.notEqual(shipping.issue('print', 'preparation'), '');
  assert.match(shipping.issue('local_label', 'preparation'), /pending printing/);
  Object.assign(box, {print_pending: false, method: 'local_delivery', postage: 'none'});
  assert.match(shipping.guidance(), /Ready for local delivery/);
  assert.equal(shipping.issue('local_label', 'preparation'), '');
  box.method = 'shipping';
  assert.match(shipping.issue('local_label', 'preparation'), /local delivery box/);
  box.preparation = 'draft';
  await shipping.selectUnits('all');
  qShippingAction.run = async () => { throw new Error('Selected unit already belongs to another box'); };
  await assert.rejects(shipping.run('add_units', 'preparation'), /another box/);
  assert.deepEqual(alerts.at(-1), ['Selected unit already belongs to another box','error']);

  assert.equal(shipping.packageIssue(details, 'shipping'), '');
  for (const ZIPCode of ['01234', '01234-0056']) {
    const to_address = {...details.to_address, ZIPCode};
    assert.equal(shipping.packageIssue({to_address}, 'local_delivery'), '');
    assert.equal(shipping.packageIssue({...details, to_address}, 'shipping'), '');
  }
  for (const ZIPCode of ['0123', '012340056', 12345]) {
    assert.match(shipping.packageIssue({to_address: {...details.to_address, ZIPCode}}, 'local_delivery'), /ZIP\+4/);
  }
  assert.match(shipping.packageIssue({...details, mailing_date: '2026-02-30'}, 'shipping'), /date/);
  assert.match(shipping.packageIssue({...details, height: '0'}, 'shipping'), /dimensions/);
  assert.match(shipping.packageIssue({...details, to_address: {}}, 'local_delivery'), /recipient/);
  assert.equal(shipping.packageIssue({}, 'pickup'), '');

  const queue = load('shipping_print_queue.js');
  const attempt = {queue_id: 1, status: 'Printing', label: 'test', current: true};
  global.tblShippingAttempts = {selectedRow: attempt};
  global.qShippingAttempts = {run: async () => [{result: {id: box.id, site_key: 'synthetic', attempts: [attempt]}}]};
  global.qShippingManage = {run: async () => [{result: {ok: true}}]};
  global.inpShippingReason = {text: 'Checked synthetic output'};
  global.chkShippingInspected = {isChecked: false};
  await queue.refresh();
  assert.match(queue.issue('recover'), /Inspect/);
  chkShippingInspected.isChecked = true;
  assert.equal(queue.issue('recover'), '');
  assert.match(queue.issue('reprint'), /Printed or Error/);
  assert.equal(queue.defaultAttemptIndex(), 0);
  assert.equal(queue.displayStatus('Printed'), 'Submitted');
  attempt.status = 'Printed';
  assert.match(queue.status(), /Submitted to the printer/);
  assert.equal(queue.issue('confirm'), '');
  attempt.confirmed = true;
  assert.match(queue.status(), /Physical output confirmed/);
  assert.match(queue.issue('confirm'), /Select a submitted attempt/);
  appsmith.URL.queryParams = {box_id: 'other-box'};
  assert.deepEqual(queue.attempts(), []);
  delete appsmith.URL.queryParams;
  assert.equal(queue.labelName('test'), 'Internal test label (no postage)');
  assert.equal(queue.shortPath('/tmp/' + 'synthetic/'.repeat(10) + 'label.pdf').length, 36);
  global.tblPrintQueue = {selectedRows: [{pdf_path: '/tmp/synthetic/label.pdf'}]};
  assert.equal(queue.selectedPath(), '/tmp/synthetic/label.pdf');

  for (const page of ['Shipment Preparation', 'Carrier Pickup', 'Delivery and Completion']) {
    const native = app.pageList.find(entry => entry.unpublishedPage.name === page);
    for (const state of ['unpublishedPage', 'publishedPage']) {
      const widgets = native[state].layouts[0].dsl.children;
      const table = widgets.find(widget => widget.widgetName === 'tblShippingBoxes');
      assert.equal(table.primaryColumns.id.isVisible, false);
      assert.equal(table.primaryColumns.reference.label, 'Box');
      assert.equal(table.primaryColumns.internal_print_status.label, 'Internal label');
      assert.equal(table.primaryColumns.tracking_status.label, 'Carrier tracking');
      assert(widgets.some(widget => widget.widgetName === 'txtShipScope'));
      assert(widgets.some(widget => widget.widgetName === 'btnOpenTracking'));
      assert.match(widgets.find(widget => widget.widgetName === 'btnShipFacility').tooltip, /facilityTooltip/);
      assert(widgets.some(widget => widget.widgetName === 'navMainNavigation'));
      assert(!widgets.some(widget => ['btnShipRecover', 'btnShipReprint'].includes(widget.widgetName)));
      if (page === 'Carrier Pickup') {
        assert.equal(table.primaryColumns.bulk_select.columnType, 'button');
        assert.match(table.primaryColumns.bulk_select.onClick, /selectBulk\("toggle"/);
        for (const wName of ['txtBulkSummary', 'btnBulkSelectAll', 'btnBulkClear', 'selBulkPrecision',
          'inpBulkDate', 'inpBulkTime', 'selBulkTimezone', 'selBulkSource', 'inpBulkRef', 'btnBulkHandover']) {
          assert(widgets.some(widget => widget.widgetName === wName), 'Missing Carrier Pickup widget ' + wName);
        }
      }
      if (page === 'Delivery and Completion') {
        assert.match(widgets.find(widget => widget.widgetName === 'btnShipLocal').text, /primaryActionLabel/);
        assert.match(widgets.find(widget => widget.widgetName === 'btnShipLocal').isVisible, /method !== "shipping"/);
        assert.match(widgets.find(widget => widget.widgetName === 'btnShipDelivered').text, /deliveryActionLabel/);
        assert.match(widgets.find(widget => widget.widgetName === 'btnShipDelivered').isVisible, /method !== "pickup"/);
        assert.match(widgets.find(widget => widget.widgetName === 'txtActionEligibility').text, /deliveryGuidance/);
      }
      if (page === 'Shipment Preparation') {
        const unitsTable = widgets.find(widget => widget.widgetName === 'tblShippingUnits');
        assert(unitsTable.bottomRow - unitsTable.topRow >= 36);
        assert.equal(unitsTable.primaryColumns.item_name.allowCellWrapping, true);
        assert.equal(unitsTable.primaryColumns.strain.allowCellWrapping, true);
        assert.equal(unitsTable.primaryColumns.selection.allowCellWrapping, false);
        assert.equal(unitsTable.primaryColumnId, 'reference');
        assert.match(unitsTable.primaryColumns.selection.onClick, /triggeredRow.reference/);
        assert.equal(unitsTable.primaryColumns.reference.isVisible, false);
        assert.match(widgets.find(widget => widget.widgetName === 'btnShipSelectAll').onClick, /selectUnits\("all"\)/);
        assert.match(table.defaultSelectedRowIndex, /selectedBoxId/);
        assert.equal(table.primaryColumnId, 'id');
        assert.match(widgets.find(widget => widget.widgetName === 'btnShipLocalLabel').isVisible, /local_delivery/);
        assert.match(widgets.find(widget => widget.widgetName === 'btnShipNext').isVisible, /nextStep/);
        assert.match(widgets.find(widget => widget.widgetName === 'btnShipNext').onClick, /run\("next"/);
        const operationalMethod = widgets.find(widget => widget.widgetName === 'selOperationalMethod');
        assert.equal(operationalMethod.isVisible, true);
        assert(!operationalMethod.dynamicBindingPathList.some(binding => binding.key === 'isVisible'));
        assert.doesNotMatch(operationalMethod.isDisabled, /postage/);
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
