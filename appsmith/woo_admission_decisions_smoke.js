#!/usr/bin/env node
'use strict';
/**
 * Smoke & security tests for MushroomProcess #170:
 * Guided admission decisions, 5 operational states, role-aware UI guards,
 * stale/duplicate/unauthorized handling, and zero-secret browser boundary.
 */
const fs = require('fs');
const path = require('path');
const vm = require('vm');
const assert = require('assert');

const ROOT = path.resolve(__dirname, '..');
const jsSource = fs.readFileSync(path.join(ROOT, 'appsmith/woo_fulfillment_ui.js'), 'utf8');
const appJson = JSON.parse(fs.readFileSync(path.join(ROOT, 'appsmith/MushroomProcess.json'), 'utf8'));

// 1. Canonical Appsmith export structural & security checks
const page = appJson.pageList.find(p => p.unpublishedPage?.name === 'Fulfillment');
assert(page, 'Fulfillment page must exist');
for (const side of ['publishedPage', 'unpublishedPage']) {
  const widgets = Object.fromEntries(
    page[side].layouts[0].dsl.children.map(w => [w.widgetName, w])
  );
  for (const name of [
    'txtWooDecisionDetail',
    'selWooDecision',
    'inpWooDecisionReason',
    'inpWooDecisionRef',
    'btnWooDecisionSubmit',
    'txtWooDecisionHint',
  ]) {
    assert(widgets[name], `${side} missing widget ${name}`);
  }
  assert(widgets.btnWooDecisionSubmit.onClick.includes('WooFulfillment.submitDecision()'));
  assert(widgets.btnWooDecisionSubmit.isDisabled.includes('!WooFulfillment.canSubmitDecision()'));
  assert(widgets.btnWooAdmissionRefresh.tooltip, 'Admission buttons should include accessible tooltips');
  // Prevent cyclic evaluator dependency: selWooDecision MUST NOT bind to selectedDecisionTooltip/selectedDecisionOption
  assert(!String(widgets.selWooDecision.tooltip || '').includes('{{'), `${side} selWooDecision.tooltip must be static (no cycle)`);
  assert(!String(widgets.selWooDecision.tooltip || '').includes('selectedDecision'), `${side} selWooDecision.tooltip must not depend on selectedDecisionOption`);
  assert(!(widgets.selWooDecision.dynamicBindingPathList || []).some(b => b.key === 'tooltip'), `${side} selWooDecision tooltip must not be dynamic`);
  // Separate widgets preserve selection-specific explanations without feeding back into selWooDecision
  assert(widgets.btnWooDecisionSubmit.tooltip.includes('WooFulfillment.selectedDecisionTooltip()'));
  assert(widgets.txtWooDecisionHint.text.includes('WooFulfillment.decisionActionHint()'));
  // #144/#170 table projection checks: hide internal erp_item_code and raw order payloads
  const erpCol = widgets.tblWooLines.primaryColumns.erp_item_code;
  assert.strictEqual(erpCol.isVisible, false, `${side} tblWooLines.erp_item_code must be hidden by default`);
  assert.strictEqual(erpCol.isCellVisible, false, `${side} tblWooLines.erp_item_code cell must be hidden by default`);
  assert(widgets.tblWooLines.tableData.includes('erp_item_code'), `${side} tblWooLines must retain backing erp_item_code identity`);
  for (const rawField of ['lines', 'assigned_units', 'shipping_address']) {
    assert(!(rawField in widgets.tblWooOrders.primaryColumns), `${side} tblWooOrders must hide raw ${rawField}`);
    assert(!widgets.tblWooOrders.tableData.includes(`${rawField}:`), `${side} tblWooOrders tableData must omit raw ${rawField}`);
  }
}

// Verify zero credentials/secrets or untrusted browser actor headers in Fulfillment actions
assert(!/Bearer\s+[A-Za-z0-9_-]{20,}/.test(jsSource), 'No bearer tokens in browser JS');
assert(!/COMMERCE_ORDER_OPERATOR_TOKEN|COMMERCE_ORDER_DECISION_TOKEN/.test(jsSource), 'No secret env names in browser JS');
for (const aid of ['Fulfillment_apiWooAdmission', 'Fulfillment_apiWooAdmissionDecision']) {
  const act = appJson.actionList.find(a => a.id === aid);
  assert(act, `${aid} action must exist`);
  for (const side of ['publishedAction', 'unpublishedAction']) {
    const headers = act[side].actionConfiguration.headers || [];
    assert(!JSON.stringify(headers).toLowerCase().includes('authorization'), `No Authorization header in ${aid}`);
    assert(!JSON.stringify(headers).toLowerCase().includes('x-operator-actor'), `No untrusted browser X-Operator-Actor header in ${aid}`);
  }
}
const decisionAction = appJson.actionList.find(a => a.id === 'Fulfillment_apiWooAdmissionDecision');
for (const side of ['publishedAction', 'unpublishedAction']) {
  const cfg = decisionAction[side].actionConfiguration;
  assert.strictEqual(cfg.httpMethod, 'POST');
  assert.strictEqual(decisionAction[side].confirmBeforeExecute, true);
  assert.strictEqual(decisionAction[side].datasource.name, 'mushroomprocess-commerce-admission');
}

// 2. Interactive WooFulfillment JS behavior tests
function makeHarness(userEmail) {
  const alerts = [];
  const store = {
    woo_order: {
      order_id: '401',
      site_key: 'danks.store',
      confirmed: false,
      review_required: true,
      review_reasons: ['No matching MP intake order'],
      lines: [{ line_id: '5001', name: 'Dried Lions Mane 1 oz', quantity: 1 }],
      assigned_units: [],
    },
    woo_orders: [],
    woo_line_id: '',
  };
  let decisionPayload = null;
  let ordersLoaded = 0;
  let currentStatus = null;
  const intervals = new Map();

  const context = {
    appsmith: { store, user: { email: userEmail, name: 'Test Operator' } },
    storeValue: async (k, v) => { store[k] = v; },
    removeValue: async k => { delete store[k]; },
    resetWidget: async () => {},
    showAlert: (msg, level) => alerts.push({ msg, level }),
    setInterval: (fn, ms, id) => { intervals.set(id, { fn, ms }); },
    clearInterval: id => { intervals.delete(id); },
    selWooDecision: { selectedOptionValue: '' },
    inpWooDecisionReason: { text: '' },
    inpWooDecisionRef: { text: '' },
    inpWooScan: { text: '' },
    selWooMethod: { selectedOptionValue: 'shipping' },
    tblWooCandidates: { selectedRow: null },
    apiWooAdmission: { run: async () => currentStatus },
    apiWooAdmissionDecision: {
      run: async params => {
        decisionPayload = params;
        return { status: 'accepted', idempotent: false, resumption: { queued: true } };
      },
    },
    apiWooAdmissionRetry: { run: async () => ({ state: 'pending' }) },
    apiWooOrders: {
      run: async () => {
        ordersLoaded++;
        return {
          orders: [{
            ...store.woo_order,
            confirmed: !!currentStatus?.fulfillment_prerequisites_verified,
            review_required: !currentStatus?.fulfillment_prerequisites_verified,
            review_reasons: currentStatus?.fulfillment_prerequisites_verified ? [] : ['No matching MP intake order'],
          }],
        };
      },
    },
    qWooInventorySearch: { run: async () => [{ result: { ok: true, products: [] } }] },
    qWooAssign: { run: async () => [{ result: { ok: true } }] },
    qFulfillmentStage: { run: async () => [{ result: { boxes: [], assignments: [] } }] },
    navigateTo: async () => {},
  };
  vm.createContext(context);
  const ui = vm.runInContext(
    '(' + jsSource.replace('export default', '').replace(/;\s*$/, '') + ')',
    context
  );
  context.WooFulfillment = ui;
  return {
    ui, store, context, alerts, intervals,
    setStatus: s => { currentStatus = s; },
    getDecisionPayload: () => decisionPayload,
    getOrdersLoaded: () => ordersLoaded,
  };
}

const GIFT_STATUS = (authorized, actor) => ({
  event_id: 'a'.repeat(64),
  revision: 1797260460,
  delivery: 'dead',
  next_step: 'owner_distribution_decision_required',
  admission_stage: 'operator_decision',
  operational_state: 'decision_required',
  operational_label: 'Decision required',
  summary: 'Personal gift from owner confirmation required: Is this order a personal gift from the owner?',
  order_identity: {
    provider: 'woocommerce',
    site_key: 'danks.store',
    external_order_id: '401',
    revision: 1797260460,
    event_id: 'a'.repeat(64),
    commercial_sha256: 'b'.repeat(64),
  },
  amounts: {
    currency: 'USD',
    subtotal: '48.00',
    discount_total: '48.00',
    shipping_total: '0.00',
    tax_total: '0.00',
    total: '0.00',
    coupon_codes: ['ownergift'],
  },
  inventory: { reservation_confirmed: false },
  erp_links: { sales_order: false, sales_invoice: false, payment_entry: false },
  fulfillment_prerequisites_verified: false,
  blocker: {
    code: 'owner_gift_confirmation_required',
    category: 'guided_decision',
    title: 'Personal gift from owner confirmation required',
    question: 'Is this order a personal gift from the owner?',
    explanation: 'This $0.00 order matches owner-distribution policy owner-gift-2026.',
    next_action: 'Choose a decision below.',
    policy: {
      policy_id: 'owner-gift-2026',
      version: 1,
      treatment: 'owner_distribution',
      review_reference: 'REV-OWNER-GIFT-2026',
      max_discount: '250.00',
    },
    required_evidence: ['Authenticated $0.00 receipt', 'Brief reason'],
    proposed_accounting_consequences: ['Submit $0.00 Sales Order & Invoice', 'No Payment Entry'],
    authorization: {
      required_roles: ['owner', 'accounting'],
      actor,
      actor_roles: authorized ? ['owner'] : [],
      actor_authorized: authorized,
      denial_reason: authorized ? null : 'Requires owner or accounting delegated authority.',
    },
    allowed_decisions: [
      {
        decision: 'approve_owner_gift',
        label: 'Confirm personal gift from owner',
        tooltip: 'Applies owner-distribution policy without Payment Entry.',
        treatment: 'owner_distribution',
        policy_id: 'owner-gift-2026',
        policy_version: 1,
        confirm_text: 'Confirm personal owner gift (no Payment Entry)',
        required_roles: ['owner', 'accounting'],
        actor_authorized: authorized,
      },
    ],
  },
  active_decision: null,
});

(async () => {
  // Case A: Unauthorized cultivator sees Operator decision required, business question & denial reason, cannot submit
  const cult = makeHarness('cultivator@danks.store');
  cult.setStatus(GIFT_STATUS(false, 'cultivator@danks.store'));
  await cult.ui.refreshAdmission();
  assert.strictEqual(cult.ui.operationalState(), 'decision_required');
  assert.strictEqual(cult.ui.operationalLabel(), 'Operator decision required');
  assert.strictEqual(cult.ui.showDecisionPanel(), true);
  assert.strictEqual(cult.ui.hasActionableDecision(), true);
  cult.context.inpWooDecisionReason.text = 'Trying anyway';
  assert.strictEqual(cult.ui.canSubmitDecision(), false);
  assert(cult.ui.decisionActionHint().includes('owner or accounting'));
  assert(cult.ui.admissionSummary().includes('Status: Operator decision required'));
  assert(cult.ui.admissionSummary().includes('none (zero balance)'));
  assert(cult.ui.admissionSummary().includes('Last refreshed:'));
  assert(cult.ui.progress().includes('Operator decision required'));
  assert(cult.ui.decisionDetails().includes('Is this order a personal gift from the owner?'));
  assert(!cult.intervals.has('woo-admission-poll'), 'Terminal decision_required stops automatic polling');

  // Case B: Authorized owner approves gift -> submits exact revision/digest/policy -> coherent refresh unlocks order
  const owner = makeHarness('owner@danks.store');
  owner.setStatus(GIFT_STATUS(true, 'owner@danks.store'));
  await owner.ui.refreshAdmission();
  assert.strictEqual(owner.getOrdersLoaded(), 1, 'Initial refreshAdmission coherently refreshes order list');
  assert.strictEqual(owner.ui.canSubmitDecision(), false, 'Reason < 3 chars blocks submit');
  owner.context.inpWooDecisionReason.text = 'Personal holiday gift';
  owner.context.inpWooDecisionRef.text = 'MEMO-401';
  assert.strictEqual(owner.ui.canSubmitDecision(), true);
  assert.strictEqual(owner.ui.decisionSubmitLabel(), 'Confirm personal gift from owner');

  // After decision POST, server returns ready_for_fulfillment on refresh
  let sentBody = null;
  owner.context.apiWooAdmissionDecision.run = async params => {
    sentBody = params.payload;
    owner.setStatus({
      ...GIFT_STATUS(true, 'appsmith-operator@danks.store'),
      delivery: 'done',
      admission_stage: 'fulfillment',
      operational_state: 'ready_for_fulfillment',
      operational_label: 'Ready for fulfillment',
      summary: 'Order admission is complete and inventory reservation is confirmed.',
      inventory: { reservation_confirmed: true },
      erp_links: { sales_order: true, sales_invoice: true, payment_entry: false },
      fulfillment_prerequisites_verified: true,
      blocker: null,
      active_decision: {
        decision: 'approve_owner_gift',
        status: 'approved',
        outcome: 'completed',
        policy_id: 'owner-gift-2026',
        policy_version: 1,
        policy_reference: 'REV-OWNER-GIFT-2026',
        actor: 'appsmith-operator@danks.store',
        reason: 'Personal holiday gift',
        decided_at: '2026-12-14T15:05:00Z',
      },
    });
    return { status: 'accepted', idempotent: false, payload: params };
  };
  await owner.ui.submitDecision();
  assert.strictEqual('actor' in sentBody, false, 'Browser must not submit untrusted actor claim');
  assert.strictEqual(owner.ui.operationalState(), 'ready_for_fulfillment');
  assert.strictEqual(owner.ui.operationalLabel(), 'Ready for fulfillment');
  assert.strictEqual(owner.getOrdersLoaded(), 2, 'submitDecision performs one coherent refresh (no duplicate reload)');
  assert.strictEqual(owner.store.woo_order.confirmed, true, 'Order now unlocked for cultivator assignment');
  assert(!owner.intervals.has('woo-admission-poll'), 'Polling stops once ready for fulfillment');

  // Case C: Administrator review required shows explanation and ZERO approval buttons
  const adminCase = makeHarness('owner@danks.store');
  adminCase.setStatus({
    event_id: 'c'.repeat(64),
    revision: 100,
    delivery: 'dead',
    admission_stage: 'erp_preflight',
    operational_state: 'administrator_review_required',
    operational_label: 'Administrator review required',
    summary: 'Checkout tax amounts do not reconcile.',
    fulfillment_prerequisites_verified: false,
    blocker: {
      code: 'tax_checkout_mismatch_review',
      category: 'administrator_review',
      title: 'Checkout tax mismatch',
      explanation: 'Checkout tax amounts do not reconcile.',
      next_action: 'Inspect tax calculation.',
      allowed_decisions: [],
      authorization: { denial_reason: 'Cannot override tax mismatch.' },
    },
  });
  await adminCase.ui.refreshAdmission();
  assert.strictEqual(adminCase.ui.operationalState(), 'administrator_review_required');
  assert.strictEqual(adminCase.ui.operationalLabel(), 'Administrator review required');
  assert(adminCase.ui.progress().includes('Administrator review required'));
  assert.strictEqual(adminCase.ui.hasActionableDecision(), false);
  assert.strictEqual(adminCase.ui.canSubmitDecision(), false);
  assert(adminCase.ui.decisionDetails().includes('Guided approval is disabled'));
  assert(!adminCase.intervals.has('woo-admission-poll'), 'Terminal administrator_review_required stops polling');

  // Case D: Automatic retry pending renders Processing order intake and bounded polling stops on 60s timeout
  const retryCase = makeHarness('cultivator@danks.store');
  retryCase.setStatus({
    event_id: 'd'.repeat(64),
    revision: 101,
    delivery: 'pending',
    admission_stage: 'financial_review',
    operational_state: 'automatic_retry_pending',
    operational_label: 'Automatic retry pending',
    summary: 'Temporary ERP error; automatic retry scheduled.',
    fulfillment_prerequisites_verified: false,
    blocker: { code: 'routine_financial_retry', category: 'automatic_retry', title: 'Temporary error', explanation: 'Retrying automatically.', allowed_decisions: [] },
  });
  await retryCase.ui.refreshAdmission();
  assert.strictEqual(retryCase.ui.operationalState(), 'automatic_retry_pending');
  assert.strictEqual(retryCase.ui.operationalLabel(), 'Processing order intake');
  assert(retryCase.ui.progress().includes('Processing order intake'));
  assert(retryCase.ui.progress().includes('automatic retry'));
  assert(retryCase.intervals.has('woo-admission-poll'), 'automatic_retry_pending starts bounded polling');
  // Simulate 60s deadline expiry -> pollAdmission stops polling without issuing another API call
  const loadedBeforeTimeout = retryCase.getOrdersLoaded();
  retryCase.store.woo_admission_poll.deadline = Date.now() - 1;
  await retryCase.intervals.get('woo-admission-poll').fn();
  assert(!retryCase.intervals.has('woo-admission-poll'), 'Polling stops cleanly after 60s timeout');
  assert.strictEqual(retryCase.getOrdersLoaded(), loadedBeforeTimeout, 'Expired poll does not fire extra requests');

  // Case E: Stale revision 409 error triggers warning alert and refreshes admission
  const staleCase = makeHarness('owner@danks.store');
  staleCase.setStatus(GIFT_STATUS(true, 'owner@danks.store'));
  await staleCase.ui.refreshAdmission();
  staleCase.context.inpWooDecisionReason.text = 'Approving order';
  let refreshCount = 0;
  staleCase.context.apiWooAdmission.run = async () => { refreshCount++; return GIFT_STATUS(true, 'owner@danks.store'); };
  staleCase.context.apiWooAdmissionDecision.run = async () => { throw new Error('HTTP 409 stale_order_revision'); };
  await staleCase.ui.submitDecision();
  assert.strictEqual(refreshCount, 1, 'Refreshes admission after 409 stale rejection');
  assert(staleCase.alerts.some(a => a.level === 'warning' && a.msg.includes('changed')));

  // Case F: Stale table (confirmed: false, No matching MP intake order) + ready admission panel resolved coherently in ONE refreshAdmission()
  const staleTable = makeHarness('cultivator@danks.store');
  staleTable.store.woo_line_id = '5001';
  assert.strictEqual(staleTable.ui.canAssign(), false, 'Stale unconfirmed table blocks assignment before refresh');
  assert.strictEqual(staleTable.ui.operationalLabel(), 'Awaiting order intake');
  staleTable.setStatus({
    event_id: 'f'.repeat(64),
    revision: 102,
    delivery: 'done',
    admission_stage: 'fulfillment',
    operational_state: 'ready_for_fulfillment',
    summary: 'Order admission is complete and inventory reservation is confirmed.',
    inventory: { reservation_confirmed: true },
    erp_links: { sales_order: true, sales_invoice: true, payment_entry: true },
    fulfillment_prerequisites_verified: true,
    blocker: null,
  });
  await staleTable.ui.refreshAdmission();
  assert.strictEqual(staleTable.getOrdersLoaded(), 1, 'Single refreshAdmission() also refreshes order table');
  assert.strictEqual(staleTable.store.woo_order.confirmed, true);
  assert.strictEqual(staleTable.store.woo_order.review_required, false);
  assert.strictEqual(staleTable.ui.operationalLabel(), 'Ready for fulfillment');
  assert.strictEqual(staleTable.ui.canAssign(), true, 'Assignment unlocks coherently after single refreshAdmission()');
  assert(staleTable.ui.admissionSummary().includes('Status: Ready for fulfillment'));
  assert(staleTable.ui.admissionSummary().includes('Last refreshed:'));

  // Case G: API unavailable renders Status unavailable and stops polling
  const downCase = makeHarness('cultivator@danks.store');
  downCase.context.apiWooAdmission.run = async () => { throw new Error('HTTP 503 Service Unavailable'); };
  await downCase.ui.refreshAdmission();
  assert.strictEqual(downCase.ui.operationalState(), 'status_unavailable');
  assert.strictEqual(downCase.ui.operationalLabel(), 'Status unavailable');
  assert(downCase.ui.admissionSummary().includes('Status: Status unavailable'));
  assert(downCase.ui.admissionSummary().includes('Last refreshed:'));
  assert(downCase.ui.progress().includes('Status unavailable'));
  assert.strictEqual(downCase.ui.canAssign(), false);
  assert(!downCase.intervals.has('woo-admission-poll'), 'Polling stops on Status unavailable');

  // Case H: Selected-order switch mid-refresh discards stale responses for previous order (both admission and orders)
  const switchCase = makeHarness('cultivator@danks.store');
  const order401 = { ...switchCase.store.woo_order, order_id: '401' };
  const order402 = {
    order_id: '402',
    site_key: 'danks.store',
    confirmed: true,
    review_required: false,
    review_reasons: [],
    lines: [{ line_id: '5002', name: 'Dried Blue Oyster 1 oz', quantity: 2 }],
    assigned_units: [],
  };
  switchCase.store.woo_orders = [order401, order402];
  switchCase.store.woo_order = order401;
  let releaseOrdersFor401;
  let ordersCall = 0;
  switchCase.context.apiWooAdmission.run = async ({ orderId }) => ({
    admission_stage: orderId === '401' ? 'operator_decision' : 'fulfillment',
    operational_state: orderId === '401' ? 'decision_required' : 'ready_for_fulfillment',
    summary: `Status for ${orderId}`,
    fulfillment_prerequisites_verified: orderId === '402',
    inventory: { reservation_confirmed: orderId === '402' },
    erp_links: { sales_order: orderId === '402', sales_invoice: orderId === '402', payment_entry: orderId === '402' },
  });
  switchCase.context.apiWooOrders.run = async () => {
    ordersCall++;
    if (ordersCall === 1) {
      return new Promise(resolve => { releaseOrdersFor401 = resolve; });
    }
    return { orders: [order401, order402] };
  };
  const pending401 = switchCase.ui.refreshAdmission();
  await new Promise(r => setImmediate(r));
  await switchCase.ui.selectOrder({ order_id: '402' });
  assert.strictEqual(switchCase.store.woo_order.order_id, '402');
  assert.strictEqual(switchCase.store.woo_admission.orderId, '402');
  // Resolve delayed apiWooOrders response from order 401; must NOT clobber order 402
  releaseOrdersFor401({ orders: [{ ...order401, confirmed: false }] });
  await pending401;
  assert.strictEqual(switchCase.store.woo_order.order_id, '402', 'Delayed apiWooOrders for 401 must not overwrite selected order 402');
  assert.strictEqual(switchCase.store.woo_admission.orderId, '402', 'Delayed admission for 401 must not overwrite order 402');
  assert.strictEqual(switchCase.ui.operationalLabel(), 'Ready for fulfillment');

  // Case I: Static DAG check on all WooFulfillment JSObject methods (Appsmith rejects any JSObject method cycle)
  {
    const uiObj = makeHarness('cultivator@danks.store').ui;
    const methodNames = Object.keys(uiObj).filter(k => typeof uiObj[k] === 'function');
    const adj = new Map();
    for (const name of methodNames) {
      const src = uiObj[name].toString();
      const deps = new Set();
      for (const target of methodNames) {
        if (new RegExp(`(?:this|WooFulfillment)\\.${target}\\b`).test(src)) {
          deps.add(target);
        }
      }
      adj.set(name, [...deps]);
    }
    const state = new Map(); // 0=unvisited, 1=visiting, 2=done
    const stack = [];
    function dfs(node) {
      state.set(node, 1);
      stack.push(node);
      for (const nxt of (adj.get(node) || [])) {
        if (state.get(nxt) === 1) {
          const cycle = [...stack.slice(stack.indexOf(nxt)), nxt].join(' -> ');
          assert.fail(`Cyclic JSObject method dependency detected: ${cycle}`);
        }
        if (!state.get(nxt)) dfs(nxt);
      }
      stack.pop();
      state.set(node, 2);
    }
    for (const name of methodNames) {
      if (!state.get(name)) dfs(name);
    }
  }

  console.log('Guided admission decisions, coherent refresh, 6-state wording & security smoke tests passed.');
})().catch(err => {
  console.error(err);
  process.exitCode = 1;
});
