'use strict';
// Packing slip workflow (#181): the facts it sends, and what it must not send. Synthetic orders only.
const assert = require('node:assert/strict');
const flow = require('../workflows/MushroomProcess - Packing Slips - PGSQL.json');
const node = name => flow.nodes.find(item => item.name === name);
assert.equal(flow.active, false);
assert.equal(flow.settings.saveDataSuccessExecution, 'none');
assert.equal(flow.settings.saveDataErrorExecution, 'none');
for (const name of Object.keys(flow.connections)) assert(node(name), name);

const each = new Function('$json', node('Each order').parameters.jsCode);
const wanted = {provider: 'woocommerce', site_key: 'danks.store', external_order_id: '9001'};
assert.deepEqual(each({result: [wanted, {...wanted, external_order_id: '1/../2'}, {...wanted, site_key: 'other'}]}), [{json: wanted}]);

const code = new Function('$json', '$', node('Facts of the slip').parameters.jsCode);
const facts = (order, id = order.id) => code(order, () => ({item: {json: {external_order_id: String(id)}}})).json;
const order = {id: 9001, number: '9001', currency: 'USD', date_created_gmt: '2026-12-20T18:00:00', date_paid_gmt: '2026-12-20T18:01:00',
  total: '57.16', total_tax: '4.66', shipping_total: '12.50', discount_total: '20.00', transaction_id: 'secret-capture', customer_note: 'private note',
  billing: {first_name: 'Synthetic', last_name: 'Buyer', email: 'buyer@example.test', phone: '555-0100'},
  shipping: {first_name: 'Synthetic', last_name: 'Recipient', company: '', address_1: '100 Main St', address_2: '', city: 'Denver', state: 'CO', postcode: '80202', country: 'US'},
  shipping_lines: [{method_id: 'flat_rate', method_title: 'USPS <b>Ground</b>'}], fee_lines: [], coupon_lines: [{code: 'welcome', discount: '20.00'}],
  line_items: [{id: 1, name: 'Synthetic kit', sku: 'KIT', quantity: 3, subtotal: '40.00', total: '26.67'}, {id: 2, name: 'Synthetic spawn', sku: '', quantity: 1, subtotal: '20.00', total: '13.33'}]};
const sent = facts(order);
assert.deepEqual(sent.facts, {order_number: '9001', ordered_at: '2026-12-20T18:00:00Z', paid_at: '2026-12-20T18:01:00Z', currency: 'USD', method: 'shipping',
  method_title: 'USPS Ground', recipient: 'Synthetic Recipient', address: ['100 Main St', 'Denver, CO 80202', 'US'],
  lines: [{line_id: '1', name: 'Synthetic kit', sku: 'KIT', quantity: 3, subtotal: '40.00'}, {line_id: '2', name: 'Synthetic spawn', sku: '', quantity: 1, subtotal: '20.00'}],
  discounts: [{label: 'welcome', amount: '20.00'}], fees: [], subtotal: '60.00', shipping: '12.50', tax: '4.66', total: '57.16'});
for (const secret of ['secret-capture', 'private note', 'buyer@example.test', '555-0100']) assert(!JSON.stringify(sent).includes(secret), secret);
assert.throws(() => facts(order, 9002), /another order/);

const pickup = facts({...order, shipping_lines: [{method_id: 'pickup_location', method_title: 'Farm'}]}).facts;
assert.deepEqual([pickup.method, pickup.recipient, pickup.address], ['pickup', 'Synthetic Buyer', []]);
assert.equal(facts({...order, shipping_lines: [{method_id: 'szbd-shipping-method', method_title: 'Van'}]}).facts.method, 'local_delivery');
assert.deepEqual(facts({...order, shipping: {}}).facts.address, ['No address recorded']);
const adjusted = facts({...order, coupon_lines: [], fee_lines: [{name: 'Cash', total: '1.50'}, {name: 'Courtesy', total: '-2.00'}]}).facts;
assert.deepEqual([adjusted.discounts, adjusted.fees], [[{label: 'total', amount: '20.00'}, {label: 'Courtesy', amount: '2.00'}], [{label: 'Cash', amount: '1.50'}]]);
console.log('packing slips workflow smoke: ok');
