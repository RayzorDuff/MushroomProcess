const assert = require('assert');
const fs = require('fs');
const path = require('path');

const source = fs.readFileSync(path.join(__dirname, 'catalog_mapping.js'), 'utf8')
  .replace('export default', '')
  .replace(/;\s*$/, '');

const store = {};
const alerts = [];
const navigated = [];
const actionCalls = [];
const visibilityCalls = [];
const copied = [];
const intervals = {};
const readinessById = {
  62: { stage: 'active', next_action: 'Monitor stock publication and storefront visibility.', ready_to_activate: false,
        can_request_creation: false, can_request_link: false, can_abandon: false, blockers: [], warnings: [], identity: { sku: 'SKU-62' } },
  99: { stage: 'remote_review', next_action: 'Resolve the outstanding requirements listed below.', ready_to_activate: false,
        can_request_creation: false, can_request_link: true, can_abandon: false,
        blockers: [{ code: 'tax_readback_required', message: 'Commerce tax readiness: no ERP/Woo tax readback yet.' }],
        warnings: [], identity: { sku: 'SKU-99' } },
};
let failNextCreate = false;
let publishReply = null;
let taxOptionState = { available: false, options: [], message: 'The classifications have not been loaded from ERPNext yet. Choose Refresh Lists.' };
let failNextRequest = null;
let categoryState = null;  // null: a database without migration 106
let itemGroupState = { available: false, groups: [], stale: true,
  message: 'ERPNext Item Groups have not been loaded yet. Choose Refresh Item Groups; they also refresh automatically every 12 hours.' };
let previewResult = { eligible_products: 4, eligible_lots: 0, gross_eligible: 4, overlapping_active_ids: [], overlapping_draft_ids: [],
  evaluated_at: '2026-12-19T10:00:00Z', specification: { item_id: 12, item_code: 'DRIED-2OZ', strain_name: 'Lions Mane', status: '', semantics: 'Products only (no lots)' } };
const listMappings = [];
let listRequests = [];
const visibilityRows = [
  {
    ecommerce_id: 62, woo_product_id: '2000', woo_variation_id: '2025', visibility_scope: 'parent_product',
    parent_scope_ecommerce_ids: [63], intended_visibility: 'hidden', visibility_revision: 2,
    remote_visibility: 'hidden', visibility_status: 'in_sync',
    purchase_url: 'https://dankmushrooms.net/?add-to-cart=2025&quantity=1', purchase_url_issue: null,
    purchase_url_warning: null,
  },
  {
    ecommerce_id: 99, woo_product_id: '2099', woo_variation_id: null, visibility_scope: 'product',
    parent_scope_ecommerce_ids: [], intended_visibility: null, visibility_revision: 0,
    remote_visibility: null, visibility_status: 'undeclared', purchase_url: null,
    purchase_url_issue: 'Activate the reviewed mapping before sharing a purchase link.', purchase_url_warning: null,
  },
];

let resetHook = null;
// The webhook datasource is not configured unless a test answers for it (#217).
let lookupReply = () => { throw new Error('Datasource is not configured'); };
const ctx = {
  apiCatalogLookup: { run: async (...args) => lookupReply(...args) },
  appsmith: { store, user: { email: 'op@example.test' } },
  ProductFamilies: { open: () => false, membership: () => null, families: () => [], reload: async () => {},
    parseValues: () => ({}) },
  storeValue: async (k, v) => { store[k] = v; },
  removeValue: async (k) => { delete store[k]; },
  showAlert: (msg, level) => { alerts.push({ msg, level }); },
  navigateTo: (url, params, target) => { navigated.push({ url, target }); },
  // The module binds its globals once, so a test observes the resets through this hook.
  resetWidget: async name => resetHook?.(name),
  copyToClipboard: async (value) => { copied.push(value); },
  setInterval: (callback, ms, id) => { intervals[id] = { callback, ms }; },
  clearInterval: (id) => { delete intervals[id]; },
  qCatalogVisibility: {
    run: async (params) => {
      const packet = JSON.parse(params.payload);
      visibilityCalls.push(packet);
      if (packet.action === 'list') return [{ result: { visibility: visibilityRows, requests: [] } }];
      return [{ result: { ok: true } }];
    },
  },
  selEditVisibility: { selectedOptionValue: 'hidden' },
  chkConfirmVisibility: { isChecked: false },
  qCatalogList: {
    run: async () => JSON.parse(JSON.stringify([{
      result: {
        summary: { total_mappings: 2, active_mappings: 1, paused_mappings: 0, disabled_mappings: 1, draft_or_incomplete: 0, unmapped_specs: 1, editorial_drift_count: 1 },
        mappings: [
          ...listMappings,
          {
            ecommerce_id: 62, item_id: 10, item_name: 'Grain Bag', item_code: 'GRN-3LB',
            strain_name: 'Lions Mane', size_display: '3 lb', lot_status: 'Sterilized', recipe_spec: 'REC-A',
            erp_public_title: 'Canonical Grain Bag', erp_publication_status: 'Published', erp_content_name: 'ERP-62',
            woo_title: 'Storefront Grain Bag', woo_status: 'publish', external_sku: 'SKU-62',
            external_product_id: '2000', external_variation_id: '2025', erp_item_code: 'ERP-62',
            provider: 'woocommerce', site_key: 'danks.store', display_status: 'active', lifecycle_state: 'active',
            is_pool_owner: true, eligible_products: 1, eligible_lots: 2, reserved_qty: 1, legacy_hold_qty: 0,
            net_sellable_qty: 2, last_verified_stock: 2, last_synced_at: '2026-12-11T18:30:00Z',
            editorial_drift_status: 'drift_detected', editorial_drift_detail: 'Title differs',
            revision: 3, open_order_count: 1, source_key: 'src:62',
            links: {
              erp_item_url: 'https://erp.danks.store/app/item/ERP-62',
              erp_content_url: 'https://erp.danks.store/app/commercial-product-content/ERP-62',
              erp_channel_mapping_url: 'https://erp.danks.store/app/commerce-channel-mapping/CCM-62',
              woo_admin_edit_url: 'https://dankmushrooms.net/wp-admin/post.php?post=2000&action=edit',
              woo_variation_note: 'Parent product #2000 · Variation #2025',
              woo_public_url: 'https://dankmushrooms.net/?p=2000',
              editorial_sync_mode: 'staging_draft_only',
            },
          },
          {
            ecommerce_id: 99, item_id: 11, item_name: 'Old Substrate', item_code: 'SUB-OLD',
            strain_name: '', size_display: '5 lb', lot_status: 'Pasteurized', recipe_spec: '',
            erp_public_title: '', woo_title: '', external_sku: 'SKU-99',
            external_product_id: '2099', external_variation_id: '', erp_item_code: 'ERP-99',
            provider: 'woocommerce', site_key: 'danks.store', display_status: 'disabled', lifecycle_state: 'disabled',
            is_pool_owner: false, eligible_products: 0, eligible_lots: 0, reserved_qty: 0, legacy_hold_qty: 0,
            net_sellable_qty: 0, last_verified_stock: 0, last_synced_at: null,
            editorial_drift_status: 'unknown', revision: 5, open_order_count: 0, source_key: 'src:99', links: {},
          },
        ],
        unmapped: [{
          item_id: 12, item_code: 'DRIED-2OZ', item_name: 'Dried Lion Mane', strain_id: 2, strain_name: 'Lions Mane',
          lot_status: '', default_size: '2 oz', elig_products: 4, elig_lots: 0, total_products: 5, total_lots: 0,
          discovery_status: 'unmapped',
        }],
        activity: [{ id: 1, created_at: '2026-12-11T18:35:00Z', mapping_name: 'Grain Bag', revision: 3, action: 'activate', actor: 'op@example.test', reason: 'Reviewed', receipt_id: null }],
        requests: listRequests,
      },
    }])),
  },
  qCatalogDrilldown: { run: async () => [{ result: { units: [{ kind: 'lot', code: 'LOT-1', eligible: true, exclusion_reason: 'eligible', location: 'Cooler' }] } }] },
  qCatalogTaxStatus: { run: async () => [{ result: {} }] },
  qCatalogAction: {
    run: async (params) => {
      const packet = JSON.parse(params.payload);
      actionCalls.push(packet);
      if (failNextRequest && packet.action === failNextRequest) { failNextRequest = null; throw new Error('Stale mapping revision: expected 1, current 2. Refresh and review the mapping.'); }
      if (packet.action === 'readiness') return [{ result: { ecommerce_id: packet.ecommerce_id, ...(readinessById[packet.ecommerce_id] || {}) } }];
      if (packet.action === 'preview') return [{ result: previewResult }];
      if (packet.action === 'create_draft') {
        const exists = listMappings.some(m => m.ecommerce_id === 100);
        if (!exists) listMappings.push({
          ecommerce_id: 100, item_id: 12, item_name: 'Dried Lion Mane', item_code: 'DRIED-2OZ', strain_name: 'Lions Mane',
          lot_status: '', provider: 'woocommerce', site_key: 'danks.store', display_status: 'draft', lifecycle_state: 'draft',
          revision: 1, external_sku: '', external_product_id: '', erp_item_code: '', links: {}, identity_verified: false,
        });
        if (failNextCreate) { failNextCreate = false; throw new Error('Network timeout (response lost)'); }
        return [{ result: { ok: true, ecommerce_id: 100, revision: 1, duplicate: exists } }];
      }
      if (packet.action === 'request_creation') return [{ result: { ok: true, request_id: 'r-1', sku: 'MP-DRIED-2OZ-LM-100', duplicate: false } }];
      if (packet.action === 'request_link_verification' && packet.ecommerce_id === 101) {
        return [{ result: { ok: true, duplicate: true, unchanged: true, verified: true, request_id: 'r-c', status: 'completed' } }];
      }
      if (packet.action === 'request_link_verification') return [{ result: { ok: true, request_id: 'r-2', saved_locally: true, verified: false, status: 'pending' } }];
      if (packet.action === 'request_publication') return [{ result: { ok: true, request_id: 'p-1', status: 'pending', attempt: 1, duplicate: false } }];
      if (packet.action === 'retry_request') return [{ result: { ok: true, request_id: 'r-3', attempt: 2 } }];
      if (packet.action === 'storefront_categories') {
        if (!categoryState) throw new Error('Unsupported action: storefront_categories');
        return [{ result: categoryState }];
      }
      if (packet.action === 'tax_options') return [{ result: taxOptionState }];
      if (packet.action === 'publish_and_activate') {
        if (publishReply instanceof Error) throw publishReply;
        return [{ result: publishReply }];
      }
      if (packet.action === 'item_groups') return [{ result: itemGroupState }];
      if (packet.action === 'reconcile_local_disable') return [{ result: { ok: true, ecommerce_id: packet.ecommerce_id, revision: 3, disable_pending: false, cancelled_requests: ['sd-1'] } }];
      if (packet.action === 'abandon_draft') return [{ result: { ok: true, ecommerce_id: packet.ecommerce_id, abandoned: true } }];
      return [{ result: { ok: true, revision: 4 } }];
    },
  },
  inpCatSearch: { text: '' },
  selCatStatusFilter: { selectedOptionValue: 'ALL' },
  selCatProviderFilter: { selectedOptionValue: 'ALL' },
  selCatDriftFilter: { selectedOptionValue: 'ALL' },
  selCatStockFilter: { selectedOptionValue: 'ALL' },
  tblUnmappedSpecs: { selectedRow: { item_id: 12, strain_id: 2, item_name: 'Dried Lion Mane', strain_name: 'Lions Mane', lot_status: '—' } },
  selEditProvider: { selectedOptionValue: 'woocommerce' },
  inpEditSiteKey: { text: 'danks.store' },
  inpEditSku: { text: 'SKU-NEW' },
  inpEditWooProductId: { text: '' },
  inpEditWooVariationId: { text: '' },
  inpEditErpItem: { text: 'ERP-NEW' },
  inpEditSourceKey: { text: 'src:new' },
  chkConfirmLocalOnly: { isChecked: false },
  inpNewSku: { text: '' },
  inpNewErpItem: { text: '' },
  chkAllowDuplicateDraft: { isChecked: false },
  chkConfirmAbandon: { isChecked: false },
  chkConfirmRemoteReviewed: { isChecked: false },
  chkConfirmSourceKeyWrite: { isChecked: false },
  inpCatReason: { text: '' },
  selPubFamily: { selectedOptionValue: '' }, inpPubValues: { text: '' },
  selPubItem: { selectedOptionValue: 12 }, selPubStrain: { selectedOptionValue: 2 }, selPubStatus: { selectedOptionValue: '' },
  selPubRecipe: { selectedOptionValue: '' }, inpPubTitle: { text: '' }, selPubItemGroup: { selectedOptionValue: '' },
  inpPubSeoTitle: { text: '' }, inpPubSeoDescription: { text: '' }, selPubCategories: { selectedOptionValues: [] },
  inpPubShort: { text: '' }, inpPubFull: { text: '' }, inpPubWeight: { text: '' }, inpPubPrice: { text: '' },
  selPubVisibility: { selectedOptionValue: '' }, selPubTax: { selectedOptionValue: '' },
  chkPubApprove: { isChecked: false }, chkPubAcknowledge: { isChecked: false },
  chkConfirmLiveImpact: { isChecked: false },
  chkAckAdvisories: { isChecked: false },
  chkConfirmPublication: { isChecked: false },
  inpPubReason: { text: '' },
  chkConfirmPubRemoteReviewed: { isChecked: false },
  chkConfirmVisRemoteReviewed: { isChecked: false },
  // Appsmith exposes the JS object by name (used by the interval callback).
  CatalogMapping: new Proxy({}, { get: (_, key) => jsObject.current[key] }),
};
const jsObject = { current: null };

// The JSObject must not read tblCatalogMappings: it is deliberately absent from
// ctx, so any such read throws. Row selection is simulated by evaluating the
// table's exported onRowSelected handler, exactly as Appsmith fires it.
const CatalogMapping = Function(...Object.keys(ctx), 'return (' + source + ')')(...Object.values(ctx));
jsObject.current = CatalogMapping;
const exported = JSON.parse(fs.readFileSync(path.join(__dirname, 'MushroomProcess.json'), 'utf8'));
const walk = (w) => [w, ...(w.children || []).flatMap(walk)];
const catalogPage = exported.pageList.find(p => p.unpublishedPage.name === 'Inventory - Commerce Mapping');
const tableWidget = walk(catalogPage.unpublishedPage.layouts[0].dsl).find(w => w.widgetName === 'tblCatalogMappings');
const onRowSelected = tableWidget.onRowSelected.replace(/^\{\{|\}\}$/g, '');
const rowSelected = (id) => Function('CatalogMapping', 'tblCatalogMappings', 'return (' + onRowSelected + ')')(
  CatalogMapping, { selectedRow: { ecommerce_id: id } });
// Appsmith derives the table's selection from defaultSelectedRowIndex; the
// binding must read only the store-backed selection.
const defaultIndex = () => Function('CatalogMapping', 'return (' + tableWidget.defaultSelectedRowIndex.replace(/^\{\{|\}\}$/g, '') + ')')(CatalogMapping);

(async () => {
  // 0. The page initialises with nothing selected (fresh session, no store).
  await CatalogMapping.loadCatalog();
  assert.strictEqual(CatalogMapping.selectedId(), null);
  assert.strictEqual(CatalogMapping.selectedMapping(), null);
  assert.strictEqual(defaultIndex(), -1);
  assert.strictEqual(CatalogMapping.readiness(), null);
  assert.strictEqual(CatalogMapping.selectionNote(), '');
  assert.strictEqual(CatalogMapping.issue('activate'), 'Select an existing mapping row first.');
  // Without a selection, the only readiness read is the default-channel automation probe; nothing is selected.
  assert.deepStrictEqual(actionCalls.filter(c => c.action === 'readiness').map(c => c.ecommerce_id), [62]);
  assert.strictEqual(store.catalog_readiness, undefined);
  assert.strictEqual(store.catalog_channel_automation.site_key, 'danks.store');

  // 0b. Automation status is correct with no mapping selected and an empty queue (section 5).
  assert.strictEqual(store.catalog_channel_automation.requests, null);
  assert(CatalogMapping.automationText().startsWith('Automatic request processing: status not loaded yet; choose Refresh Status.'));
  assert(!CatalogMapping.automationText().includes('select a mapping'));
  readinessById[62].automation = {
    requests: { component: 'catalog_requests', state: 'active', active: true, label: 'Automatic request processing is active (runs about every 60 seconds).' },
    metadata: { component: 'catalog_metadata', state: 'active', active: true, label: 'Automatic Item Group refresh is active (runs about every 5 minutes).' } };
  await CatalogMapping.refresh(true);
  assert.strictEqual(CatalogMapping.selectedMapping(), null);
  assert.strictEqual(CatalogMapping.automation().source, 'channel');
  assert.strictEqual(CatalogMapping.automationText(),
    'Automatic request processing is active (runs about every 60 seconds). · Idle: no product requests are waiting.');
  assert(!/fail|not running|has not run/i.test(CatalogMapping.automationText()), 'an idle running automation is never a failure');
  listRequests.push({ request_id: 'q-1', created_at: '2026-12-20T15:00:00Z', request_kind: 'link_existing', status: 'pending',
    provider: 'woocommerce', site_key: 'danks.store', requested_by: 'op@example.test' });
  await CatalogMapping.refresh(true);
  assert(CatalogMapping.automationText().includes('1 product request(s) queued or in progress.'));
  listRequests.length = 0;
  readinessById[62].automation.requests = { state: 'failing', active: false,
    label: 'Automatic request processing is running but its last run failed: HTTP 502 (n8n execution 77). Requests stay queued; ask the administrator.' };
  await CatalogMapping.refresh(true);
  assert(CatalogMapping.automationText().startsWith('Automatic request processing is running but its last run failed: HTTP 502'));
  assert(!CatalogMapping.automationText().includes('Idle'));
  readinessById[62].automation.requests = { state: 'not_running', active: false };
  readinessById[62].automation.metadata = { state: 'not_running', active: false,
    label: 'Automatic Item Group refresh has not run for this channel. Requests stay queued until it is enabled; ask the administrator to check the catalog integration.' };
  await CatalogMapping.refresh(true);
  assert(CatalogMapping.automationText().startsWith('Automatic request processing is not running.'));
  assert(CatalogMapping.automationText().includes('Automatic Item Group refresh has not run for this channel.'));
  // No mappings at all: nothing can be probed, and the text says so instead of reporting a failure.
  const savedSnapshot = store.catalog_list_snapshot;
  const savedChannel = store.catalog_channel_automation;
  store.catalog_list_snapshot = { ...savedSnapshot, mappings: [] };
  delete store.catalog_channel_automation;
  const savedGroups = store.catalog_item_groups;
  delete store.catalog_item_groups;
  assert.strictEqual(CatalogMapping.automationText(), 'Automatic request processing: status appears once a mapping exists.');
  store.catalog_list_snapshot = savedSnapshot;
  store.catalog_channel_automation = savedChannel;
  store.catalog_item_groups = savedGroups;
  readinessById[62].automation = {
    requests: { state: 'active', active: true, label: 'Automatic request processing is active (runs about every 60 seconds).' },
    metadata: { state: 'active', active: true, label: 'Automatic Item Group refresh is active.' } };
  await CatalogMapping.refresh(true);
  for (const bad of [0, '0', '', null, undefined, 'abc', -5]) {
    store.catalog_selected_id = bad;
    assert.strictEqual(CatalogMapping.selectedId(), null, String(bad));
    assert.strictEqual(defaultIndex(), -1, String(bad));
  }
  delete store.catalog_selected_id;
  await rowSelected(62);
  assert.strictEqual(store.catalog_selected_id, 62);
  assert.strictEqual(defaultIndex(), 0);

  // 1. Summary & ownership messaging
  assert(CatalogMapping.summaryBanner().includes('ERPNext owns canonical title/descriptions/SEO'));
  assert(CatalogMapping.summaryBanner().includes('1 active'));

  // 2. Filtering, variation identity display & readable timestamp formatting
  const rows = CatalogMapping.filteredMappings();
  assert.strictEqual(rows.length, 2);
  assert.strictEqual(rows[0].woo_identity, '#2000 / var #2025');
  assert.strictEqual(rows[0].last_synced_display, '2026-12-11 18:30 UTC');
  ctx.selCatDriftFilter.selectedOptionValue = 'drift_detected';
  assert.strictEqual(CatalogMapping.filteredMappings().length, 2, 'a filter that is not shown must not hide products');
  const adminBefore = store.catalog_admin_view;
  store.catalog_admin_view = true;
  assert.strictEqual(CatalogMapping.filteredMappings().length, 1);
  if (adminBefore === undefined) delete store.catalog_admin_view; else store.catalog_admin_view = adminBefore;
  ctx.selCatDriftFilter.selectedOptionValue = 'ALL';

  // One short status per product, for the everyday view.
  const publishBefore = store.catalog_list_snapshot.publish;
  const statusOf = (row, publish) => {
    store.catalog_list_snapshot.publish = publish ? { 7: publish } : {};
    return CatalogMapping.productStatus({ ecommerce_id: 7, ...row });
  };
  assert.strictEqual(statusOf({ display_status: 'active', net_sellable_qty: 3 }), 'Available (3)');
  assert.strictEqual(statusOf({ display_status: 'active', net_sellable_qty: 0, woo_status: 'publish', last_verified_stock: 0 }), 'Published – out of stock');
  assert.strictEqual(statusOf({ display_status: 'active', net_sellable_qty: 0, woo_status: 'publish' }), 'Published – stock not yet verified');
  assert.strictEqual(statusOf({ display_status: 'active', net_sellable_qty: 2, woo_status: 'publish', editorial_drift_status: 'drift_detected' }), 'Needs attention');
  assert.strictEqual(statusOf({ display_status: 'active', net_sellable_qty: 2, woo_status: 'publish', editorial_drift_status: 'in_sync' }, { state: 'failed' }), 'Available (2)');
  assert.strictEqual(statusOf({ display_status: 'active', net_sellable_qty: 3, woo_status: 'draft' }), 'Not published');
  assert.strictEqual(statusOf({ display_status: 'draft' }, { state: 'processing', stage: 'creation' }), 'Preparing product');
  assert.strictEqual(statusOf({ display_status: 'draft' }, { state: 'waiting', stage: 'publication' }), 'Publishing');
  assert.strictEqual(statusOf({ display_status: 'draft' }, { state: 'failed' }), 'Needs attention');
  assert.strictEqual(statusOf({ display_status: 'draft' }, { state: 'needs_decision' }), 'Decision needed');
  assert.strictEqual(statusOf({ display_status: 'draft' }), 'Draft');
  assert.strictEqual(statusOf({ display_status: 'incomplete' }), 'Draft');
  assert.strictEqual(statusOf({ display_status: 'review_required' }), 'Needs attention');
  assert.strictEqual(statusOf({ display_status: 'abandoned' }, { state: 'failed' }), 'Abandoned');
  assert.strictEqual(statusOf({ display_status: 'disabled' }, { state: 'needs_decision' }), 'Disabled');
  assert.strictEqual(statusOf({ display_status: 'paused' }, { state: 'needs_decision' }), 'Paused');
  assert.strictEqual(statusOf({ display_status: 'paused' }, { state: 'processing', stage: 'activation' }), 'Publishing');
  assert.strictEqual(statusOf({ display_status: 'disable_pending', last_sync_error: 'timeout' }), 'Needs attention');
  assert.strictEqual(statusOf({ display_status: 'active', net_sellable_qty: 4 }, { state: 'expired' }), 'Available (4)');
  assert.strictEqual(statusOf({ display_status: 'active', net_sellable_qty: 4 }, { state: 'failed' }), 'Needs attention');
  const editStatus = ctx.selPubStatus.selectedOptionValue;
  ctx.selPubStatus.selectedOptionValue = 'CHOOSE';
  for (const action of ['preview', 'create_draft', 'update_draft']) assert.strictEqual(CatalogMapping.issue(action), 'Choose the sellable inventory.');
  ctx.selPubStatus.selectedOptionValue = editStatus;
  store.catalog_list_snapshot.publish = publishBefore;

  // 3. Trusted admin links & variation note
  assert(CatalogMapping.selectedDetail().includes('Parent product #2000 · Variation #2025'));
  CatalogMapping.openLink('erp_content_url');
  CatalogMapping.openLink('woo_admin_edit_url');
  assert.strictEqual(navigated[0].url, 'https://erp.danks.store/app/commercial-product-content/ERP-62');
  assert.strictEqual(navigated[1].url, 'https://dankmushrooms.net/wp-admin/post.php?post=2000&action=edit');

  // 4. Live-impact confirmation gate & optimistic revision payload
  assert(CatalogMapping.issue('disable').includes('Confirm live inventory availability impact'));
  ctx.chkConfirmLiveImpact.isChecked = true;
  assert(CatalogMapping.issue('disable').includes('Enter an operator review reason'));
  ctx.inpCatReason.text = 'Out of season';
  assert.strictEqual(CatalogMapping.issue('disable'), '');
  await CatalogMapping.run('disable');
  const disableCall = actionCalls.find(c => c.action === 'disable');
  assert.strictEqual(disableCall.ecommerce_id, 62);
  assert.strictEqual(disableCall.expected_revision, 3);
  assert.strictEqual(disableCall.confirmed_live_impact, true);

  // 5. Storefront visibility: display, explicit review, revision guard and copyable link
  assert.strictEqual(rows[0].visibility_display, 'Hidden · verified on Woo');
  assert(CatalogMapping.visibilityText().startsWith('Observed = intended'));
  assert(CatalogMapping.visibilityText().includes('not access control'));
  assert.strictEqual(rows[1].visibility_display, 'Undeclared · not declared');
  assert(CatalogMapping.visibilityText().includes('Applies to Woo parent #2000 and mapping(s) 63'));
  assert(CatalogMapping.visibilityText().includes('https://dankmushrooms.net/?add-to-cart=2025&quantity=1'));
  ctx.inpCatReason.text = 'Direct link only';
  assert.strictEqual(CatalogMapping.visibilityIssue('set'), 'Confirm the storefront visibility review first.');
  ctx.chkConfirmVisibility.isChecked = true;
  assert.strictEqual(CatalogMapping.visibilityIssue('set'), 'This visibility is already saved.');
  ctx.selEditVisibility.selectedOptionValue = 'search';
  assert.strictEqual(CatalogMapping.visibilityIssue('set'), '');
  await CatalogMapping.runVisibility('set');
  const setCall = visibilityCalls.find(c => c.action === 'set');
  assert.deepStrictEqual(
    { v: setCall.visibility, rev: setCall.expected_visibility_revision, id: setCall.ecommerce_id, scope: setCall.confirm_parent_scope },
    { v: 'search', rev: 2, id: 62, scope: true });
  assert.strictEqual(await CatalogMapping.copyPurchaseLink(), 'https://dankmushrooms.net/?add-to-cart=2025&quantity=1');
  assert.deepStrictEqual(copied, ['https://dankmushrooms.net/?add-to-cart=2025&quantity=1']);
  await rowSelected(99);
  ctx.chkConfirmVisibility.isChecked = true;
  ctx.inpCatReason.text = 'Apply';
  assert.strictEqual(CatalogMapping.visibilityIssue('request_apply'), 'Save an intended visibility first.');
  assert.strictEqual(await CatalogMapping.copyPurchaseLink(), undefined);
  assert(alerts.some(a => a.msg.startsWith('Activate the reviewed mapping')));
  await rowSelected(62);

  // 6. Selection is retained by mapping ID across refresh and filters.
  await rowSelected(62);
  await CatalogMapping.refresh(true);
  assert.strictEqual(CatalogMapping.selectedMapping().ecommerce_id, 62);
  assert.strictEqual(CatalogMapping.readiness().stage, 'active');
  ctx.selCatStatusFilter.selectedOptionValue = 'disabled';
  assert.strictEqual(CatalogMapping.selectedRowIndex(), -1);
  assert(CatalogMapping.selectedDetail().includes('stays selected but is hidden'));
  ctx.selCatStatusFilter.selectedOptionValue = 'ALL';
  assert.strictEqual(CatalogMapping.selectedRowIndex(), 0);
  // Searching narrows the rows; the default index follows the same mapping.
  ctx.inpCatSearch.text = 'no such mapping';
  assert.strictEqual(defaultIndex(), -1);
  assert.strictEqual(CatalogMapping.selectedMapping().ecommerce_id, 62);
  ctx.inpCatSearch.text = '';
  assert.strictEqual(defaultIndex(), 0);
  // Inventory without a listing has no product panel, so the selection is not carried there and back.
  await CatalogMapping.switchView('unmapped');
  assert.strictEqual(CatalogMapping.selectedMapping(), null);
  await CatalogMapping.switchView('mappings');
  await rowSelected(62);
  // Re-selecting the same row does not clear its readiness.
  await rowSelected(62);
  assert.strictEqual(CatalogMapping.readiness().stage, 'active');

  // 7. Activation is unavailable until readiness passes, listing what is outstanding.
  await CatalogMapping.selectMapping(99);
  ctx.chkConfirmLiveImpact.isChecked = true;
  ctx.inpCatReason.text = 'Go live';
  assert(CatalogMapping.issue('reenable').startsWith('Not ready: Commerce tax readiness'));
  assert(CatalogMapping.stageText().includes('Blocking activation: Commerce tax readiness'));
  readinessById[99] = { ...readinessById[99], stage: 'ready_to_reenable', ready_to_activate: true, blockers: [] };
  await CatalogMapping.loadReadiness();
  assert.strictEqual(CatalogMapping.issue('reenable'), '');
  assert(CatalogMapping.stageText().includes('Technical activation safeguards pass (commercial decisions are listed above). Activation starts stock synchronization; it does not publish the product.'));

  // 8. Specification semantics are labelled the same everywhere.
  assert.strictEqual(CatalogMapping.statusLabel(''), 'Products only (no lots)');
  assert.strictEqual(CatalogMapping.statusLabel('Sterilized'), 'Sterilized lots + matching Products');
  assert.strictEqual(CatalogMapping.filteredUnmapped()[0].lot_status, 'Products only (no lots)');
  assert.strictEqual(CatalogMapping.filteredUnmapped()[0].status_value, '');
  ctx.tblUnmappedSpecs.selectedRow = { item_id: 13, item_name: 'Fruiting block', strain_id: 2, discovery_status: 'unsupported_lot_status', status_value: 'Unsupported: Fruiting' };
  await CatalogMapping.prefillFromUnmapped();
  assert(alerts[alerts.length - 1].msg.includes('the lots are not changed'));
  assert.deepStrictEqual([store.catalog_draft_prefill.item_id, store.catalog_draft_prefill.strain_id, store.catalog_draft_prefill.status,
    store.catalog_draft_prefill.choose_status], [13, 2, '', true], 'item and strain are kept, the unsellable stage is not');
  ctx.selPubStatus.selectedOptionValue = 'CHOOSE';
  assert(CatalogMapping.publishIssue().includes('sellable inventory'), 'nothing is chosen for the operator');
  ctx.selPubStatus.selectedOptionValue = '';
  ctx.tblUnmappedSpecs.selectedRow = { item_id: 12, strain_id: 2, item_name: 'Dried Lion Mane', strain_name: 'Lions Mane', status_value: '' };

  // 9. Start a draft, preview with progress/specification echo, and invalidate a stale preview.
  await CatalogMapping.prefillFromUnmapped();
  assert.strictEqual(store.catalog_draft_prefill.item_id, 12);
  assert.strictEqual(store.catalog_draft_prefill.status, '');
  assert.strictEqual(store.catalog_view, 'mappings');
  assert.strictEqual(CatalogMapping.selectedMapping(), null);
  assert.strictEqual(CatalogMapping.workflowStep(), 2);
  ctx.inpCatReason.text = '';
  assert.strictEqual(CatalogMapping.issue('create_draft'), 'Preview Inventory first.');
  await CatalogMapping.run('preview');
  assert(store.catalog_preview.request_key.startsWith('draft-'));
  assert(CatalogMapping.previewSummary().includes('DRIED-2OZ / Lions Mane · Products only (no lots)'));
  assert(CatalogMapping.previewSummary().includes('evaluated 2026-12-19 10:00 UTC'));
  assert.strictEqual(CatalogMapping.workflowStep(), 3);
  ctx.selPubStatus.selectedOptionValue = 'Sterilized';
  assert(CatalogMapping.previewStale());
  assert(CatalogMapping.issue('create_draft').includes('Preview Inventory again'));
  ctx.selPubStatus.selectedOptionValue = '';
  assert.strictEqual(CatalogMapping.issue('create_draft'), '');

  // 10. A lost create response is retried with the same request key: no duplicate draft.
  const key = store.catalog_preview.request_key;
  failNextCreate = true;
  await CatalogMapping.run('create_draft');
  assert(alerts[alerts.length - 1].msg.includes('response lost'));
  assert.strictEqual(store.catalog_preview.request_key, key);
  await CatalogMapping.run('create_draft');
  const creates = actionCalls.filter(c => c.action === 'create_draft');
  assert.strictEqual(creates.length, 2);
  assert(creates.every(c => c.request_key === key));
  assert(alerts[alerts.length - 1].msg.includes('already existed'));
  assert.strictEqual(listMappings.length, 1);
  assert.strictEqual(store.catalog_selected_id, 100);
  assert.strictEqual(CatalogMapping.selectedMapping().ecommerce_id, 100);
  assert.strictEqual(store.catalog_preview, undefined);

  // 11. Duplicate-specification drafts need an explicit override and reason.
  await CatalogMapping.prefillFromUnmapped();
  previewResult = { ...previewResult, overlapping_draft_ids: [100] };
  await CatalogMapping.run('preview');
  assert(CatalogMapping.previewSummary().includes('Draft mapping(s) already cover this specification: 100'));
  assert(CatalogMapping.issue('create_draft').includes('Draft mapping(s) 100 already cover'));
  ctx.chkAllowDuplicateDraft.isChecked = true;
  assert.strictEqual(CatalogMapping.issue('create_draft'), 'Enter a reason for creating another draft.');
  ctx.chkAllowDuplicateDraft.isChecked = false;
  previewResult = { ...previewResult, overlapping_draft_ids: [] };
  await CatalogMapping.selectMapping(100);

  // 12. Product information: visible missing prerequisites, defaults and generated identities.
  readinessById[100] = { stage: 'local_draft', next_action: 'Create new ERPNext + WooCommerce products, or link existing ones for verification.',
    ready_to_activate: false, can_request_creation: true, can_request_link: true, can_abandon: true,
    blockers: [{ code: 'woo_product', message: 'Numeric WooCommerce product ID is missing.' }], warnings: [],
    identity: { suggested_sku: 'MP-DRIED-2OZ-LM-100', suggested_source_key: 'mushroomprocess:danks.store:ecommerce:100' } };
  await CatalogMapping.loadReadiness();
  // Selected mappings show server readiness tracks, never an inferred step number.
  assert.strictEqual(CatalogMapping.workflowText(), 'Product workflow: Local draft');
  assert(CatalogMapping.stageText().includes('Stage: Local draft'));
  // 12a. ERPNext Item Groups: unavailable, loading, stale and suggested states; confirmation required.
  assert(CatalogMapping.itemGroupText().includes('unavailable') && CatalogMapping.itemGroupText().includes('Choose Refresh Item Groups'));
  assert(!CatalogMapping.itemGroupText().includes('--refresh-item-groups'));
  assert.deepStrictEqual(CatalogMapping.itemGroupOptions(), [{ label: 'No ERPNext Item Groups loaded', value: '' }]);
  store.catalog_item_groups_loading = true;
  assert.strictEqual(CatalogMapping.itemGroupText(), 'ERPNext Item Groups: loading…');
  delete store.catalog_item_groups_loading;
  itemGroupState = { available: true, snapshot_id: 4, observed_at: '2026-12-17T09:00:00Z', observed_by: 'catalog-request-worker',
    age_hours: 49, stale: true, stale_after_hours: 24, suggested: 'Gourmet Mushrooms', suggestion_source: 'products of the same inventory item',
    groups: [{ name: 'Consumable' }, { name: 'Gourmet Mushrooms', parent: 'Products' }, { name: 'Raw Material' }] };
  await CatalogMapping.loadItemGroups();
  assert(CatalogMapping.itemGroupText().includes('3 leaf groups, last refreshed from ERPNext 2026-12-17 09:00 UTC'));
  assert(CatalogMapping.itemGroupText().includes('STALE (older than 24 h): choose Refresh Lists.'));
  assert.strictEqual(CatalogMapping.suggestedItemGroup(), 'Gourmet Mushrooms');
  assert.deepStrictEqual(CatalogMapping.itemGroupOptions()[2], { label: 'Gourmet Mushrooms (in Products)', value: 'Gourmet Mushrooms' });
  assert.strictEqual(CatalogMapping.itemGroupOptions()[0].value, '');
  assert(!actionCalls.some(c => c.action === 'item_groups' && 'erp_authorization' in c));
  // 12b. Numeric widget values: missing, zero, negative, invalid, excessive precision and positive are distinct.
  for (const v of ['', undefined, null]) assert.strictEqual(CatalogMapping.priceProblem(v), 'reviewed price', `price ${JSON.stringify(v)}`);
  for (const v of ['0', '0.00', '-3']) assert.strictEqual(CatalogMapping.priceProblem(v), 'price greater than 0', v);
  for (const v of ['abc', '24,00', '1e3', '$24']) assert.strictEqual(CatalogMapping.priceProblem(v), 'price as a plain number (for example 24.00)', v);
  for (const v of ['24.005', '0.001']) assert.strictEqual(CatalogMapping.priceProblem(v), 'price with at most 2 decimals', v);
  for (const v of ['24', '19.99', '24.00', '0.5']) assert.strictEqual(CatalogMapping.priceProblem(v), '', v);
  for (const ok of ['', '2', '0.5', '16']) assert.strictEqual(CatalogMapping.weightProblem(ok), '', `weight ${JSON.stringify(ok)}`);
  for (const bad of ['0', '0.0', '-1', '-0.5', 'abc', '2oz', 'Infinity', 'NaN']) assert(CatalogMapping.weightProblem(bad), `weight ${JSON.stringify(bad)}`);

  // 12d. A failed submission is reported persistently and keeps the selection.
  ctx.inpEditSku.text = 'SKU-EXIST';
  ctx.inpEditWooProductId.text = '4200';
  ctx.inpEditErpItem.text = 'ERP-EXIST';
  failNextRequest = 'request_link_verification';
  const callsBefore = actionCalls.length;
  await CatalogMapping.run('request_link_verification');
  assert.strictEqual(store.catalog_selected_id, 100);
  assert(CatalogMapping.requestFeedbackText().includes('Submission failed: Stale mapping revision'));
  assert(alerts[alerts.length - 1].level === 'error');
  assert(actionCalls.length > callsBefore);
  // A validation failure is recorded too.
  ctx.inpEditWooProductId.text = '';
  await CatalogMapping.run('request_link_verification');
  assert(CatalogMapping.requestFeedbackText().includes('Not submitted: '));

  // 13. While the request is open, activation and abandonment stay unavailable.
  readinessById[100] = { ...readinessById[100], stage: 'request_queued', can_request_creation: false, can_abandon: false,
    next_action: 'Submitted; automatic processing picks it up on its next run.',
    latest_request: { request_id: 'r-1', request_kind: 'create_new_product', status: 'pending', attempt: 1 },
    blockers: [{ code: 'request_open', message: 'The create new product request is pending; it is processed automatically.' }] };
  await CatalogMapping.loadReadiness();
  assert(CatalogMapping.workflowText().startsWith('Product workflow: '));
  assert(CatalogMapping.stageText().includes('Latest request: create new product attempt 1 · pending'));
  ctx.chkConfirmLiveImpact.isChecked = true;
  ctx.inpCatReason.text = 'Too early';
  assert(CatalogMapping.issue('activate').startsWith('Not ready: The create new product request is pending'));
  assert(CatalogMapping.issue('abandon_draft').startsWith('Only a draft (or a disabled mapping) that never reached'));
  assert.strictEqual(CatalogMapping.issue('retry_request'), 'Only a failed or cancelled request can be retried.');
  assert.strictEqual(CatalogMapping.issue('cancel_request'), '');

  // 13b. An uncertain request is reconciled automatically; once it stops, cancel needs review.
  readinessById[100] = { ...readinessById[100], stage: 'request_uncertain',
    latest_request: { request_id: 'r-1', request_kind: 'create_new_product', status: 'uncertain', attempt: 1, reconcile_only: true } };
  await CatalogMapping.loadReadiness();
  assert.strictEqual(CatalogMapping.issue('cancel_request'),
    'Automatic reconciliation is still in progress for this request (attempt 1 of 5); wait for it to finish or stop before cancelling.');
  readinessById[100] = { ...readinessById[100], stage: 'request_needs_review' };
  await CatalogMapping.loadReadiness();
  assert(CatalogMapping.stageText().includes('Reconciliation stopped'));
  assert(CatalogMapping.issue('cancel_request').includes('then confirm'));
  ctx.chkConfirmRemoteReviewed.isChecked = true;
  assert.strictEqual(CatalogMapping.issue('cancel_request'), '');
  await CatalogMapping.run('cancel_request');
  const cancel = actionCalls.filter(c => c.action === 'cancel_request').pop();
  assert.deepStrictEqual({ id: cancel.request_id, c: cancel.confirm_remote_reviewed }, { id: 'r-1', c: true });

  // 14. A failed request can be retried with a reason.
  readinessById[100] = { ...readinessById[100], stage: 'request_failed',
    latest_request: { request_id: 'r-1', request_kind: 'create_new_product', status: 'failed', attempt: 1, error: 'product_invalid_sku' } };
  await CatalogMapping.loadReadiness();
  assert(CatalogMapping.workflowText().startsWith('Product workflow: '));
  ctx.inpCatReason.text = 'SKU conflict resolved';
  assert.strictEqual(CatalogMapping.issue('retry_request'), '');
  await CatalogMapping.run('retry_request');
  const retry = actionCalls.filter(c => c.action === 'retry_request').pop();
  assert.strictEqual(retry.request_id, 'r-1');
  assert(alerts[alerts.length - 1].msg.includes('attempt 2'));

  // 15. Link Existing saves locally and reports that remote verification is still pending.
  ctx.inpEditSku.text = 'SKU-EXIST';
  ctx.inpEditWooProductId.text = '';
  ctx.inpEditErpItem.text = 'ERP-EXIST';
  assert(CatalogMapping.issue('request_link_verification').includes('numeric Woo product ID'));
  ctx.inpEditWooProductId.text = '4200';
  ctx.chkConfirmSourceKeyWrite.isChecked = true;
  assert.strictEqual(CatalogMapping.issue('request_link_verification'), '');
  await CatalogMapping.run('request_link_verification');
  const link = actionCalls.filter(c => c.action === 'request_link_verification').pop();
  assert.deepStrictEqual({ p: link.external_product_id, s: link.external_sku, e: link.erp_item_code, w: link.confirm_source_key_write },
    { p: '4200', s: 'SKU-EXIST', e: 'ERP-EXIST', w: true });
  assert(alerts[alerts.length - 1].msg.includes('NOT yet complete'));
  assert(!alerts.some(a => /Saved (link_existing|request_link_verification) successfully/.test(a.msg)));
  assert.strictEqual(store.catalog_selected_id, 100, 'selection kept after linking');
  assert.strictEqual(CatalogMapping.selectedMapping().ecommerce_id, 100);

  // 15b. Updating a draft keeps it selected; a page refresh too.
  ctx.inpCatReason.text = 'Corrected SKU';
  assert.strictEqual(CatalogMapping.issue('update_draft'), '');
  await CatalogMapping.run('update_draft');
  assert(actionCalls.some(c => c.action === 'update_draft' && c.ecommerce_id === 100));
  assert.strictEqual(store.catalog_selected_id, 100, 'selection kept after updating');
  await CatalogMapping.loadCatalog();
  assert.strictEqual(CatalogMapping.selectedMapping().ecommerce_id, 100, 'selection kept after reload');
  assert.strictEqual(defaultIndex(), CatalogMapping.filteredMappings().findIndex(r => r.ecommerce_id === 100));

  // 16. Reviewed abandonment of an unlinked draft.
  readinessById[100] = { ...readinessById[100], stage: 'local_draft', can_abandon: true, latest_request: null, blockers: [] };
  await CatalogMapping.loadReadiness();
  ctx.inpCatReason.text = 'dup';
  assert(CatalogMapping.issue('abandon_draft').includes('at least 10 characters'));
  ctx.inpCatReason.text = 'Duplicate of mapping #62';
  assert.strictEqual(CatalogMapping.issue('abandon_draft'), 'Confirm that this draft should be abandoned.');
  ctx.chkConfirmAbandon.isChecked = true;
  await CatalogMapping.run('abandon_draft');
  const abandon = actionCalls.filter(c => c.action === 'abandon_draft').pop();
  assert.deepStrictEqual({ id: abandon.ecommerce_id, c: abandon.confirm_abandon }, { id: 100, c: true });

  // 16b. Request status is explicit for every state, with identity and error.
  const statusFor = (q) => CatalogMapping.requestStatusText({ request_id: 'r-9', request_kind: 'create_new_product', attempt: 2,
    created_at: '2026-12-19T10:00:00Z', requested_by: 'op@example.test', ...q });
  assert(statusFor({ status: 'pending' }).startsWith('Queued: create new product r-9 (attempt 2), requested 2026-12-19 10:00 UTC by op@example.test.'));
  assert(statusFor({ status: 'claimed', claimed_at: '2026-12-19T10:05:00Z' }).startsWith('Processing: create new product r-9 (attempt 2), started 2026-12-19 10:05 UTC'));
  assert(statusFor({ status: 'completed', completed_at: '2026-12-19T10:06:00Z' }).startsWith('Completed: create new product r-9 (attempt 2) 2026-12-19 10:06 UTC'));
  assert(statusFor({ status: 'uncertain', error: 'Woo response lost', reconcile_attempts: 2 }).includes('Remote outcome uncertain: create new product r-9 (attempt 2) · Woo response lost'));
  assert(statusFor({ status: 'uncertain', reconcile_attempts: 2 }).includes('(2 of 5 attempts); do not resubmit'));
  assert(statusFor({ status: 'failed', error: 'product_invalid_sku' }).startsWith('Failed: create new product r-9 (attempt 2) · product_invalid_sku. Correct'));
  assert(statusFor({ status: 'cancelled' }).startsWith('Cancelled: create new product r-9'));
  readinessById[100] = { ...readinessById[100], can_request_creation: false, latest_request: { request_id: 'r-9', request_kind: 'create_new_product', status: 'claimed', attempt: 1, claimed_at: '2026-12-19T10:05:00Z' } };
  await CatalogMapping.loadReadiness();
  assert(CatalogMapping.requestFeedbackText().includes('Request status: Processing: create new product r-9'));

  // 16c. A stale shutdown of a never-linked mapping is cleared with evidence, reason and confirmation.
  readinessById[100] = { ...readinessById[100], stage: 'disable_pending_local', can_reconcile_local_disable: true, can_abandon: false,
    next_action: 'This mapping never reached WooCommerce, so no remote shutdown can ever be confirmed.',
    blockers: [{ code: 'stale_shutdown', message: 'A remote shutdown is pending for a mapping that never had a WooCommerce product.' }],
    latest_request: null, shutdown_request: { request_id: 'sd-1', status: 'pending', created_at: '2026-12-19T19:38:03Z' },
    local_only: { local_only: true, checks: [{ code: 'no_remote_product', ok: true, detail: 'No WooCommerce product, variation or public URL.' }] } };
  listMappings.find(x => x.ecommerce_id === 100).lifecycle_state = 'disabled';
  await CatalogMapping.loadReadiness();
  assert(CatalogMapping.stageText().includes('Stage: Stale shutdown: never reached WooCommerce'));
  assert(CatalogMapping.stageText().includes('Local-only evidence: ✓ No WooCommerce product, variation or public URL.'));
  assert(CatalogMapping.requestFeedbackText().includes('Remote shutdown request sd-1: pending since 2026-12-19 19:38 UTC'));
  ctx.inpCatReason.text = 'short';
  ctx.chkConfirmLocalOnly.isChecked = false;
  assert.strictEqual(CatalogMapping.issue('reconcile_local_disable'), 'Enter a reason of at least 10 characters.');
  ctx.inpCatReason.text = 'Never linked; stale shutdown';
  assert.strictEqual(CatalogMapping.issue('reconcile_local_disable'), 'Confirm that this mapping never reached ERPNext or WooCommerce.');
  ctx.chkConfirmLocalOnly.isChecked = true;
  assert.strictEqual(CatalogMapping.issue('reconcile_local_disable'), '');
  await CatalogMapping.run('reconcile_local_disable');
  const rec = actionCalls.filter(c => c.action === 'reconcile_local_disable').pop();
  assert.deepStrictEqual({ id: rec.ecommerce_id, c: rec.confirm_local_only, reason: rec.reason }, { id: 100, c: true, reason: 'Never linked; stale shutdown' });
  assert(alerts[alerts.length - 1].msg.includes('Cleared the stale shutdown of mapping #100; cancelled 1 never-claimed shutdown request(s).'));
  assert.strictEqual(store.catalog_selected_id, 100);
  readinessById[100] = { ...readinessById[100], stage: 'disable_pending', can_reconcile_local_disable: false };
  await CatalogMapping.loadReadiness();
  assert(CatalogMapping.issue('reconcile_local_disable').includes('stock publication confirms its shutdown automatically'));
  listMappings.find(x => x.ecommerce_id === 100).lifecycle_state = 'draft';

  // 17. A stored selection whose mapping no longer exists is harmless.
  store.catalog_selected_id = 4242;
  assert.strictEqual(CatalogMapping.selectedMapping(), null);
  assert.strictEqual(defaultIndex(), -1);
  assert.strictEqual(await CatalogMapping.loadReadiness(), null);

  // 18. Readiness tracks, advisory acknowledgement, reviewed publication and draft preview.
  const advisory = [{ code: 'tax_unverified', message: 'Tax classification is not verified. This is not an approved tax exemption.' },
    { code: 'erp_content_draft', message: 'ERPNext content is Draft.' }];
  listMappings.push({
    ecommerce_id: 101, item_id: 14, item_name: 'Chestnut Block', strain_name: 'Chestnut', lot_status: '', provider: 'woocommerce',
    site_key: 'danks.store', display_status: 'draft', lifecycle_state: 'draft', revision: 4, external_sku: 'MP-CH-101',
    external_product_id: '5101', external_variation_id: '', erp_item_code: 'MP-CH-101', identity_verified: true,
    links: { woo_public_url: 'https://dankmushrooms.net/?p=5101', woo_admin_edit_url: 'https://dankmushrooms.net/wp-admin/post.php?post=5101&action=edit' },
  });
  readinessById[101] = {
    stage: 'ready_to_activate', next_action: 'Activate the mapping with a review reason and confirmation.', ready_to_activate: true,
    can_request_creation: false, can_request_link: true, can_abandon: false, blockers: [], warnings: advisory,
    identity: { sku: 'MP-CH-101', verified: true },
    workflow: [
      { key: 'identity', label: 'Verify identities', state: 'done', detail: 'Verified 2026-12-20 14:17 UTC' },
      { key: 'content', label: 'Canonical content', state: 'pending', detail: 'ERPNext content is Draft.' },
      { key: 'tax', label: 'Tax classification', state: 'advisory', detail: 'Not verified.' },
      { key: 'publication', label: 'Publish storefront product', state: 'pending', detail: 'WooCommerce status draft.' },
      { key: 'activation', label: 'Activate mapping (stock sync)', state: 'ready_with_advisories', detail: 'Acknowledge 2 advisory item(s).' },
    ],
    activation: { ready: true, blocking: [], advisory, acknowledgement_required: ['tax_unverified', 'erp_content_draft'] },
    publication: { state: 'pending', can_request: true, can_check: true, blocking: [], erp_publication_status: 'Draft', woo_status: 'draft',
      editorial_drift_status: 'pending_projection', observation: null },
    storefront: { state: 'pending', published: false, detail: 'Not purchasable: the WooCommerce product is not published.',
      preview_url: 'https://dankmushrooms.net/?post_type=product&p=5101&preview=true',
      public_url_issue: 'The WooCommerce product is draft; its public page returns "not found" until publication is verified.' },
    requests: { creation: { label: 'Product creation', request_id: 'r-c', status: 'completed', attempt: 1, completed_at: '2026-12-20T14:00:00Z' }, link: null, publication: null },
  };
  await CatalogMapping.refresh(true);
  await CatalogMapping.selectMapping(101);
  const flow = CatalogMapping.workflowText();
  assert(flow.includes('✓ Verify identities: Verified'));
  assert(flow.includes('○ Canonical content: ERPNext content is Draft.'));
  assert(flow.includes('⚠ Tax classification'));
  assert(!flow.includes('✓ Publish storefront product'));
  assert(CatalogMapping.stageText().includes('Advisory (acknowledge when activating): Tax classification is not verified'));
  assert(CatalogMapping.stageText().includes('Product creation: attempt 1 · completed'));
  // Draft products: the public page is disabled with the reason; the preview opens instead.
  assert(CatalogMapping.publicPageIssue().includes('returns "not found"'));
  assert.strictEqual(CatalogMapping.previewIssue(), '');
  // The reason is shown as text beside the storefront link buttons, naming only the unavailable one.
  assert(CatalogMapping.linksReason().startsWith('Public Product Page: '));
  assert(!CatalogMapping.linksReason().includes('Preview Draft'));
  CatalogMapping.openLink('woo_preview_url');
  assert.strictEqual(navigated[navigated.length - 1].url, 'https://dankmushrooms.net/?post_type=product&p=5101&preview=true');
  // Activation requires acknowledging the advisory items, which are sent with the request.
  ctx.chkConfirmLiveImpact.isChecked = true;
  ctx.inpCatReason.text = 'Reviewed for launch';
  ctx.chkAckAdvisories.isChecked = false;
  assert(CatalogMapping.issue('activate').startsWith('Review and acknowledge the advisory items first: Tax classification'));
  ctx.chkAckAdvisories.isChecked = true;
  assert.strictEqual(CatalogMapping.issue('activate'), '');
  await CatalogMapping.run('activate');
  const act = actionCalls.filter(c => c.action === 'activate').pop();
  assert.deepStrictEqual(act.acknowledged_warnings, ['tax_unverified', 'erp_content_draft']);
  assert(alerts[alerts.length - 1].msg.includes('the product is not published, so it is not yet purchasable'));
  // Publication needs its own reason and confirmation.
  ctx.inpPubReason.text = 'short';
  assert.strictEqual(CatalogMapping.issue('request_publication'), 'Enter a publication review reason of at least 10 characters.');
  ctx.inpPubReason.text = 'Reviewed content, SEO and price';
  assert(CatalogMapping.issue('request_publication').startsWith('Confirm that the content'));
  ctx.chkConfirmPublication.isChecked = true;
  assert.strictEqual(CatalogMapping.issue('request_publication'), '');
  await CatalogMapping.run('request_publication');
  const pub = actionCalls.filter(c => c.action === 'request_publication').pop();
  assert.deepStrictEqual({ id: pub.ecommerce_id, rev: pub.expected_revision, reason: pub.reason, c: pub.confirm_publication },
    { id: 101, rev: 4, reason: 'Reviewed content, SEO and price', c: true });
  assert(alerts[alerts.length - 1].msg.includes('The mapping is not activated.'));
  assert(CatalogMapping.publicationText().includes('Edit title, descriptions and SEO in ERPNext'));
  readinessById[101].publication = { ...readinessById[101].publication, can_request: false,
    blocking: [{ code: 'identity_unverified', message: 'Verify the product identities first.' }] };
  readinessById[101].requests.publication = { label: 'Storefront publication', request_id: 'p-1', status: 'pending', attempt: 1, created_at: '2026-12-20T15:00:00Z' };
  await CatalogMapping.loadReadiness();
  assert.strictEqual(CatalogMapping.issue('request_publication'), 'A Storefront publication request is already pending.');
  assert.strictEqual(CatalogMapping.issue('cancel_publication'), '');
  assert(CatalogMapping.publicationText().includes('Queued: Storefront publication p-1'));
  // A publication whose reconciliation stopped can be cancelled only after review.
  readinessById[101].requests.publication = { label: 'Storefront publication', request_id: 'p-1', status: 'uncertain', attempt: 1,
    reconcile_attempts: 5, needs_review: true, error: 'Woo timeout' };
  await CatalogMapping.loadReadiness();
  assert(CatalogMapping.publicationText().includes('reconciliation stopped after 5 attempts (Woo timeout)'));
  assert(CatalogMapping.issue('cancel_publication').startsWith('Check the product in WooCommerce'));
  ctx.chkConfirmPubRemoteReviewed.isChecked = true;
  assert.strictEqual(CatalogMapping.issue('cancel_publication'), '');
  await CatalogMapping.run('cancel_publication');
  assert.strictEqual(actionCalls.filter(c => c.action === 'cancel_publication').pop().confirm_remote_reviewed, true);

  // Link Existing with already-verified identities reports a no-op.
  ctx.inpEditWooProductId.text = '5101';
  ctx.inpEditSku.text = 'MP-CH-101';
  ctx.inpEditErpItem.text = 'MP-CH-101';
  await CatalogMapping.run('request_link_verification');
  assert.strictEqual(alerts[alerts.length - 1].msg, 'These identities are already verified; nothing was changed or queued.');

  // 20. Automatic processing (MushroomProcess 099): status, bounded auto-refresh, Item Group and visibility actions.
  const AUTO_ACTIVE = { component: 'catalog_requests', state: 'active', active: true,
    label: 'Automatic request processing is active (runs about every 60 seconds).' };
  readinessById[101].automation = { requests: AUTO_ACTIVE, metadata: { state: 'active', label: 'Automatic Item Group refresh is active.' } };
  readinessById[101].requests.publication = { label: 'Storefront publication', request_id: 'p-2', status: 'claimed', attempt: 1,
    claimed_at: '2026-12-20T15:01:00Z', progress: { state: 'processing', label: 'Processing now.', outstanding: true } };
  readinessById[101].outstanding_requests = ['publication'];
  for (const k of Object.keys(intervals)) delete intervals[k];
  delete store.catalog_auto_refresh;
  await CatalogMapping.refreshStatus();
  assert.strictEqual(CatalogMapping.selectedId(), 101, 'Refresh Status keeps the selected mapping');
  assert(intervals.catalogAutoRefresh && intervals.catalogAutoRefresh.ms === 15000, 'auto-refresh starts while a request is outstanding');
  assert(CatalogMapping.automationText().startsWith('Automatic request processing is active'));
  assert(CatalogMapping.automationText().includes('Status refreshes every 15 seconds'));
  assert(CatalogMapping.publicationText().includes('Storefront publication p-2 (attempt 1): Processing now.'));
  assert(!CatalogMapping.publicationText().includes('worker'));
  // A tick while still outstanding keeps polling; completion stops it without changing the selection.
  const listCalls = () => actionCalls.filter(c => c.action === 'readiness' && c.ecommerce_id === 101).length;
  const before = listCalls();
  await intervals.catalogAutoRefresh.callback();
  assert(listCalls() > before);
  readinessById[101].requests.publication = { ...readinessById[101].requests.publication, status: 'completed',
    progress: { state: 'completed', label: 'Completed and verified by readback.', outstanding: false } };
  readinessById[101].outstanding_requests = [];
  await CatalogMapping.autoRefreshTick();
  assert(!intervals.catalogAutoRefresh, 'auto-refresh stops when nothing is outstanding');
  assert.strictEqual(store.catalog_auto_refresh, undefined);
  assert.strictEqual(CatalogMapping.selectedId(), 101);
  // Polling is bounded: after 10 minutes it stops and asks for Refresh Status.
  readinessById[101].outstanding_requests = ['publication'];
  await CatalogMapping.loadReadiness();
  await CatalogMapping.startAutoRefresh(true);
  store.catalog_auto_refresh.until = Date.now() - 1;
  await intervals.catalogAutoRefresh.callback();
  assert(!intervals.catalogAutoRefresh);
  assert(CatalogMapping.automationText().includes('stopped after 10 minutes; choose Refresh Status'));
  assert.strictEqual(await CatalogMapping.startAutoRefresh(false), false, 'a stopped refresh restarts only on request');
  assert.strictEqual(await CatalogMapping.startAutoRefresh(true), true);
  await CatalogMapping.stopAutoRefresh(false);
  // Integration unavailable is reported, not hidden.
  readinessById[101].automation.requests = { state: 'not_running', active: false,
    label: 'Automatic request processing has not run since 2026-12-20 14:00 UTC (disabled in this environment or unavailable). Requests stay queued; ask the administrator to check the catalog integration.' };
  await CatalogMapping.loadReadiness();
  assert(CatalogMapping.automationText().includes('disabled in this environment or unavailable'));

  // Visibility change progress and reviewed cancellation.
  visibilityRows.push({ ecommerce_id: 101, woo_product_id: '5101', woo_variation_id: null, visibility_scope: 'product',
    parent_scope_ecommerce_ids: [], intended_visibility: 'catalog', visibility_revision: 2, remote_visibility: 'hidden',
    visibility_status: 'apply_uncertain', purchase_url: null, purchase_url_issue: 'Activate first.', purchase_url_warning: null });
  await CatalogMapping.loadVisibility();
  readinessById[101].requests.visibility = { label: 'Visibility change', request_id: 'v-1', status: 'uncertain', visibility: 'catalog',
    attempt: 1, reconcile_attempts: 2, needs_review: false, error: 'Woo timeout',
    progress: { state: 'retry_scheduled', label: 'The outcome is uncertain; automatic reconciliation by readback is scheduled (attempt 3 of 5). Do not resubmit.', outstanding: true } };
  await CatalogMapping.loadReadiness();
  assert(CatalogMapping.visibilityText().includes('Visibility change to Catalog only: The outcome is uncertain; automatic reconciliation by readback is scheduled (attempt 3 of 5)'));
  assert.strictEqual(CatalogMapping.visibilityCancelIssue(),
    'Automatic reconciliation is still in progress (attempt 3 of 5); wait for it to finish or stop.');
  readinessById[101].requests.visibility = { ...readinessById[101].requests.visibility, reconcile_attempts: 5, needs_review: true,
    progress: { state: 'needs_review', label: 'Reconciliation stopped after 5 attempts.', outstanding: false } };
  await CatalogMapping.loadReadiness();
  assert(CatalogMapping.visibilityCancelIssue().startsWith('Check the product\'s catalog visibility in WooCommerce'));
  ctx.chkConfirmVisRemoteReviewed.isChecked = true;
  ctx.inpCatReason.text = 'no';
  assert.strictEqual(CatalogMapping.visibilityCancelIssue(), 'Enter a reason of at least 5 characters.');
  ctx.inpCatReason.text = 'Checked Woo: still hidden';
  assert.strictEqual(CatalogMapping.visibilityCancelIssue(), '');
  await CatalogMapping.cancelVisibilityRequest();
  const vcancel = actionCalls.filter(c => c.action === 'cancel_visibility_request').pop();
  assert.deepStrictEqual({ ec: vcancel.ecommerce_id, confirm: vcancel.confirm_remote_reviewed, reason: vcancel.reason },
    { ec: 101, confirm: true, reason: 'Checked Woo: still hidden' });
  assert(!('operator' in vcancel), 'the query adds the signed-in operator');
  readinessById[101].requests.visibility = { ...readinessById[101].requests.visibility, status: 'claimed' };
  await CatalogMapping.loadReadiness();
  assert.strictEqual(CatalogMapping.visibilityCancelIssue(), 'The visibility change is being applied now; wait for it to finish.');
  delete readinessById[101].requests.visibility;

  // Item Group refresh request: idempotent, read-only and reported with its progress and failure.
  itemGroupState = { ...itemGroupState, refresh: { automation: { state: 'active' }, request: null,
    last_failure: { failed_at: '2026-12-20T13:00:00Z', error: 'HTTP 503: Service Unavailable' } } };
  await CatalogMapping.loadItemGroups();
  assert(CatalogMapping.itemGroupText().includes('Last refresh failed 2026-12-20 13:00 UTC: HTTP 503: Service Unavailable'));
  assert.strictEqual(CatalogMapping.itemGroupRefreshIssue(), '');
  await CatalogMapping.requestItemGroupRefresh();
  const refreshCall = actionCalls.filter(c => c.action === 'request_item_group_refresh').pop();
  assert.strictEqual(refreshCall.ecommerce_id, 101);
  assert(!Object.keys(refreshCall).some(k => /authorization|token|password/i.test(k)));
  assert(alerts[alerts.length - 1].msg.includes('Requested the Item Groups and tax classifications'));
  itemGroupState = { ...itemGroupState, refresh: { automation: { state: 'active' }, last_failure: null,
    request: { trigger: 'operator', requested_by: 'op@example.test', status: 'pending',
      progress: { state: 'submitted', label: 'Submitted; automatic processing picks it up on its next run.', outstanding: true } } } };
  await CatalogMapping.loadItemGroups();
  assert(CatalogMapping.itemGroupText().includes('Refresh requested by op@example.test: Submitted'));
  assert.strictEqual(CatalogMapping.itemGroupRefreshIssue(), 'The lists are already being refreshed; this takes up to five minutes.');
  assert(CatalogMapping.outstandingRequests().includes('item_groups'));
  // #217: the queued refresh is run now through n8n; the scheduled run stays the fallback.
  {
    const queued = itemGroupState;
    const idle = { ...itemGroupState, refresh: { automation: { state: 'active' }, last_failure: null, request: null } };
    const attempt = async (reply) => {
      itemGroupState = idle;
      await CatalogMapping.loadItemGroups();
      const order = [];
      const before = actionCalls.length;
      const unconfigured = lookupReply;
      lookupReply = (...args) => {
        assert.deepStrictEqual(args, [], 'the lookup sends no parameters');
        order.push(...actionCalls.slice(before).map(c => c.action));
        assert(!ctx.appsmith.store.catalog_busy, 'the page stays usable during the lookup');
        if (reply instanceof Error) throw reply;
        return reply;
      };
      await CatalogMapping.requestItemGroupRefresh();
      await CatalogMapping.stopAutoRefresh(false);
      lookupReply = unconfigured;
      assert(order.includes('request_item_group_refresh'), 'the refresh is queued before the lookup');
      return { alert: alerts[alerts.length - 1], after: actionCalls.slice(before + order.length).map(c => c.action) };
    };
    const state = (groups, tax, categories) => ({ status: 'ok', lists: { item_groups: { state: groups },
      tax_classifications: { state: tax }, categories: { state: categories } } });
    let r = await attempt(state('refreshed', 'refreshed', 'current'));
    assert.strictEqual(r.alert.msg, 'The ERPNext and WooCommerce lists are up to date.');
    for (const action of ['item_groups', 'tax_options', 'storefront_categories']) assert(r.after.includes(action), action + ' is read again');
    r = await attempt(state('refreshed', 'refreshed', 'disabled'));
    assert.strictEqual(r.alert.level, 'warning');
    assert(r.alert.msg.includes('Could not read now: WooCommerce categories.'));
    r = await attempt(state('running', 'running', 'refreshed'));
    assert(r.alert.msg.startsWith('Still being read: ERPNext Item Groups, tax classifications.'));
    for (const reply of [new Error('ECONNREFUSED'), undefined, { message: 'Workflow not active' }, '<html>']) {
      r = await attempt(reply);
      assert(r.alert.msg.startsWith('Requested the Item Groups') && r.alert.msg.includes('within about five minutes'));
    }
    itemGroupState = queued;
    await CatalogMapping.loadItemGroups();
  }
  // A failure older than the list in use was superseded by a later successful refresh (test3 finding):
  // a new queued request must not bring it back.
  itemGroupState = { ...itemGroupState, observed_at: '2026-12-20T14:00:00Z', refresh: { ...itemGroupState.refresh,
    last_failure: { failed_at: '2026-12-20T13:00:00Z', error: 'HTTP 401: UNAUTHORIZED' } } };
  await CatalogMapping.loadItemGroups();
  assert(!CatalogMapping.itemGroupText().includes('Last refresh failed'), 'superseded failure is not shown');
  assert(CatalogMapping.itemGroupText().includes('Refresh requested by op@example.test'));
  itemGroupState = { ...itemGroupState, observed_at: '2026-12-17T09:00:00Z' };
  await CatalogMapping.loadItemGroups();
  assert(CatalogMapping.itemGroupText().includes('Last refresh failed 2026-12-20 13:00 UTC: HTTP 401'), 'newer failure stays visible');
  await CatalogMapping.stopAutoRefresh(false);

  // 21. Normal view and admin view (presentation only), evaluated from the exported isVisible bindings.
  const pageWidgets = walk(catalogPage.unpublishedPage.layouts[0].dsl).filter(w => w.widgetName && w.type !== 'CANVAS_WIDGET');
  const binding = (value) => Function('CatalogMapping', 'ProductFamilies', 'appsmith', 'return (' + value.replace(/^\{\{|\}\}$/g, '') + ')')(CatalogMapping, ctx.ProductFamilies, ctx.appsmith);
  const visibleSet = () => new Set(pageWidgets.filter(w => (typeof w.isVisible === 'string' ? Boolean(binding(w.isVisible)) : w.isVisible !== false))
    .map(w => w.widgetName));
  const ADMIN_WIDGETS = ['btnViewActivity', 'tblCatalogActivity', 'tblCatalogRequests', 'btnCatPause', 'btnCatResume',
    'chkConfirmLocalOnly', 'btnCatClearShutdown', 'txtCatShutdownReason', 'chkAllowDuplicateDraft', 'chkConfirmAbandon',
    'btnCatAbandon', 'btnCatRetryRequest', 'btnCatCancelRequest', 'chkConfirmRemoteReviewed', 'btnCatCancelPublication',
    'chkConfirmPubRemoteReviewed', 'btnCatCancelVisibility', 'chkConfirmVisRemoteReviewed'];
  // The individual operations and their own reviews are Advanced Administration.
  const REVIEWS = ['inpCatReason', 'chkConfirmLiveImpact', 'txtCatAdvisories', 'chkAckAdvisories', 'chkConfirmVisibility',
    'chkConfirmPublication', 'inpPubReason', 'chkConfirmSourceKeyWrite', 'txtCatalogStage',
    'txtCatalogWorkflow', 'txtCatalogState', 'txtAdvancedTitle', 'btnCatReenable'];
  const ORDINARY = ['txtPublishTitle', 'inpPubPrice', 'selPubVisibility', 'selPubTax', 'btnPublishActivate',
    'txtPubProgress', 'txtPubReadiness', 'chkCatAdminView'];
  // Make every exceptional control applicable to the selected mapping, so only the switch decides.
  await rowSelected(99);
  readinessById[99] = { ...readinessById[99], stage: 'request_needs_review', can_abandon: true, can_reconcile_local_disable: true,
    latest_request: { request_id: 'r-9', request_kind: 'link_existing', status: 'uncertain', needs_review: true, attempt: 1 },
    publication: { can_request: false, can_check: true, blocking: [] }, storefront: { published: false },
    requests: { publication: { label: 'Storefront publication', request_id: 'p-9', status: 'uncertain', needs_review: true,
      progress: { state: 'needs_review', label: 'Reconciliation stopped after 5 attempts.', outstanding: false } },
    visibility: { label: 'Visibility change', request_id: 'v-9', status: 'uncertain', needs_review: true, visibility: 'hidden',
      progress: { state: 'needs_review', label: 'Reconciliation stopped after 5 attempts.', outstanding: false } } } };
  await CatalogMapping.loadReadiness();
  await CatalogMapping.setAdminView(false);
  assert.strictEqual(store.catalog_admin_view, false);
  let shown = visibleSet();
  const adminVisibleOff = ADMIN_WIDGETS.filter(n => shown.has(n));
  assert.deepStrictEqual(adminVisibleOff, [], 'the normal view hides admin controls');
  for (const name of ORDINARY) assert(shown.has(name), `${name} is part of the normal view`);
  for (const name of REVIEWS) assert(!shown.has(name), `${name} belongs to Advanced Administration`);
  // Lifecycle buttons that do not apply to a disabled mapping are hidden, not just disabled.
  for (const name of ['btnCatActivate', 'btnCatDisable', 'btnCatPreview', 'btnCatCreateDraft']) assert(!shown.has(name), name);
  // Switch on: every applicable admin control appears; safeguards are unchanged.
  await CatalogMapping.setAdminView(true);
  assert.strictEqual(store.catalog_admin_view, true, 'persisted with storeValue');
  shown = visibleSet();
  // Still hidden only because they do not apply: Activity tables need the Activity view, Pause/Resume an
  // active mapping, the shutdown reason a blocked Clear Stale Shutdown, "Create another draft" a new
  // specification with an overlapping draft, and Retry a failed request.
  const adminHiddenOn = ADMIN_WIDGETS.filter(n => !shown.has(n));
  assert.deepStrictEqual(adminHiddenOn, ['tblCatalogActivity', 'tblCatalogRequests', 'btnCatPause', 'btnCatResume',
    'txtCatShutdownReason', 'chkAllowDuplicateDraft', 'btnCatRetryRequest']);
  assert.strictEqual(CatalogMapping.groupReason('shutdown'), '');
  for (const name of [...REVIEWS, ...ORDINARY]) assert(shown.has(name), name);
  await CatalogMapping.switchView('activity');
  assert.strictEqual(CatalogMapping.view(), 'activity');
  shown = visibleSet();
  assert(shown.has('tblCatalogActivity') && shown.has('tblCatalogRequests') && !shown.has('tblCatalogMappings'));
  // Switching back to the normal view leaves the raw audit history.
  await CatalogMapping.setAdminView(false);
  assert.strictEqual(CatalogMapping.view(), 'mappings');
  assert.strictEqual(store.catalog_view, 'mappings');
  store.catalog_view = 'activity';
  assert.strictEqual(CatalogMapping.view(), 'mappings', 'a stored Activity view never shows without admin options');
  store.catalog_view = 'mappings';
  // Hidden is presentation only: the prerequisites and the server checks are unchanged.
  ctx.chkConfirmRemoteReviewed.isChecked = false;
  ctx.inpCatReason.text = 'Checked both systems';
  assert(CatalogMapping.issue('cancel_request').startsWith('Check ERPNext and WooCommerce for the reserved SKU'));

  // adminHint: one line when the situation needs a hidden operation, with a direct way to show it.
  const hintKey = () => CatalogMapping.adminHintInfo()?.key || null;
  assert.strictEqual(hintKey(), 'request_needs_review');
  assert(CatalogMapping.adminHint().startsWith('Automatic reconciliation stopped'));
  assert(!CatalogMapping.adminHint().includes('\n'), 'the hint is one line');
  shown = visibleSet();
  assert(shown.has('txtCatAdminHint') && shown.has('btnCatShowAdmin'));
  readinessById[99] = { ...readinessById[99], stage: 'disable_pending_local', latest_request: null };
  await CatalogMapping.loadReadiness();
  assert.strictEqual(hintKey(), 'stale_shutdown');
  readinessById[99] = { ...readinessById[99], stage: 'request_failed', can_reconcile_local_disable: false,
    latest_request: { request_id: 'r-10', request_kind: 'create_new_product', status: 'failed', error: 'SKU already exists in ERPNext', attempt: 1 } };
  await CatalogMapping.loadReadiness();
  assert.strictEqual(hintKey(), 'request_failed');
  assert(CatalogMapping.adminHint().includes('create new product request failed: SKU already exists in ERPNext'));
  readinessById[99] = { ...readinessById[99], stage: 'remote_review', latest_request: null };
  await CatalogMapping.loadReadiness();
  assert.strictEqual(hintKey(), 'publication_needs_review');
  delete readinessById[99].requests.publication;
  await CatalogMapping.loadReadiness();
  assert.strictEqual(hintKey(), 'visibility_needs_review');
  readinessById[99].requests = {};
  await CatalogMapping.loadReadiness();
  assert.strictEqual(hintKey(), null);
  assert.strictEqual(CatalogMapping.adminHint(), '');
  shown = visibleSet();
  assert(!shown.has('txtCatAdminHint') && !shown.has('btnCatShowAdmin'));
  // A paused active mapping needs Resume Sync (admin).
  const pausedRow = store.catalog_list_snapshot.mappings.find(m => m.ecommerce_id === 62);
  await rowSelected(62);
  pausedRow.display_status = 'paused';
  assert.strictEqual(hintKey(), 'sync_paused');
  assert.strictEqual(CatalogMapping.relevant('resume_sync'), true);
  assert.strictEqual(CatalogMapping.relevant('pause_sync'), false);
  pausedRow.display_status = 'active';
  // An overlapping draft for a new specification needs "Create another draft" (admin).
  store.catalog_selected_id = 0;
  store.catalog_preview = { overlapping_draft_ids: [100], spec_key: CatalogMapping.specKey() };
  assert.strictEqual(hintKey(), 'duplicate_draft');
  assert(CatalogMapping.adminHint().includes('Draft mapping(s) 100 already cover this specification'));
  assert(visibleSet().has('btnCatShowAdmin') && !visibleSet().has('chkAllowDuplicateDraft'));
  // "Show admin option" turns the admin view on and says where the control is.
  assert.strictEqual(await CatalogMapping.revealAdmin(), 'duplicate_draft');
  assert.strictEqual(store.catalog_admin_view, true);
  assert(alerts[alerts.length - 1].msg.includes('"Create another draft" is beside Ledger Site Key.'));
  assert.strictEqual(CatalogMapping.adminHint(), '', 'no hint once admin options are shown');
  assert(visibleSet().has('chkAllowDuplicateDraft') && !visibleSet().has('btnCatShowAdmin'));
  delete store.catalog_preview;
  await CatalogMapping.setAdminView(false);

  // Disabled reasons sit beside their button group and name only the shown buttons.
  await rowSelected(62);
  ctx.chkConfirmLiveImpact.isChecked = false;
  const lifecycleReason = CatalogMapping.groupReason('lifecycle');
  assert.strictEqual(lifecycleReason, 'Disable Sellability: Confirm live inventory availability impact first.');
  assert(!lifecycleReason.includes('Activate') && !lifecycleReason.includes('Pause'));
  const reasonWidget = pageWidgets.find(w => w.widgetName === 'txtCatLifecycleReason');
  const disableWidget = pageWidgets.find(w => w.widgetName === 'btnCatDisable');
  // Directly below the buttons, allowing one layout spacer row (spcCatBand*) in between.
  const spacerBetween = pageWidgets.some(w => w.widgetName.startsWith('spcCatBand') &&
    w.topRow >= disableWidget.bottomRow && w.bottomRow <= reasonWidget.topRow);
  assert.strictEqual(reasonWidget.topRow, disableWidget.bottomRow + 1 + (spacerBetween ? 1 : 0), 'lifecycle reason sits directly below its buttons');
  await CatalogMapping.setAdminView(true);
  assert(visibleSet().has('txtCatLifecycleReason'));
  ctx.chkConfirmLiveImpact.isChecked = true;
  ctx.inpCatReason.text = 'Seasonal';
  assert.strictEqual(CatalogMapping.groupReason('lifecycle'), '');
  assert(!visibleSet().has('txtCatLifecycleReason'), 'no reason text when every shown action is available');
  await CatalogMapping.setAdminView(false);

  // Declared, pending and verified state per track.
  pausedRow.identity_verified = false;
  let tracks = Object.fromEntries(CatalogMapping.trackStates().map(t => [t.track, t]));
  assert.strictEqual(tracks.Identities.state, 'Declared, not verified');
  assert(tracks.Identities.detail.includes('SKU SKU-62, Woo #2000 / var #2025, ERP ERP-62'));
  assert(tracks.Identities.detail.includes('Save Link + Request Verification'));
  assert.strictEqual(tracks.Stock.state, 'Verified');
  pausedRow.identity_verified = true;
  tracks = Object.fromEntries(CatalogMapping.trackStates().map(t => [t.track, t]));
  assert.strictEqual(tracks.Identities.state, 'Verified');
  assert.strictEqual(tracks.Publication.state, 'Declared, not verified');
  assert(CatalogMapping.stateText().startsWith('State (Declared = MushroomProcess intends it · Pending = request queued, processing or uncertain · Verified = confirmed by readback)'));
  readinessById[62] = { ...readinessById[62], storefront: { published: true },
    requests: { link: { label: 'Link existing', request_id: 'r-62', status: 'pending', attempt: 1,
      progress: { state: 'queued', label: 'Queued behind other requests; processed on a following run.', outstanding: true } } } };
  pausedRow.identity_verified = false;
  await CatalogMapping.loadReadiness();
  tracks = Object.fromEntries(CatalogMapping.trackStates().map(t => [t.track, t]));
  assert.deepStrictEqual([tracks.Identities.state, tracks.Identities.detail], ['Pending', 'Queued behind other requests; processed on a following run.']);
  assert.strictEqual(tracks.Publication.state, 'Verified');
  assert.deepStrictEqual([tracks.Visibility.state, tracks.Visibility.detail], ['Verified', 'Hidden read back from Woo']);
  visibilityRows[0].visibility_status = 'apply_pending';
  await CatalogMapping.loadVisibility();
  tracks = Object.fromEntries(CatalogMapping.trackStates().map(t => [t.track, t]));
  assert.deepStrictEqual([tracks.Visibility.state, tracks.Visibility.detail], ['Pending', 'Hidden: change queued']);
  visibilityRows[0].visibility_status = 'in_sync';
  await CatalogMapping.loadVisibility();
  pausedRow.last_verified_stock = 1;
  tracks = Object.fromEntries(CatalogMapping.trackStates().map(t => [t.track, t]));
  assert.strictEqual(tracks.Stock.state, 'Declared, not verified');
  assert(tracks.Stock.detail.includes('MushroomProcess 2 · Woo last read 1'));
  store.catalog_selected_id = 0;
  assert(CatalogMapping.stateText().startsWith('State: select a mapping.'));
  await rowSelected(62);

  // Every operation refreshes status after success and after failure.
  const listRuns = () => actionCalls.filter(c => c.action === 'readiness' && c.ecommerce_id === 62).length;
  let beforeRuns = listRuns();
  ctx.selEditVisibility.selectedOptionValue = 'visible';
  ctx.chkConfirmVisibility.isChecked = true;
  ctx.inpCatReason.text = 'Show in shop';
  await CatalogMapping.runVisibility('set');
  assert(listRuns() > beforeRuns, 'visibility success refreshes');
  const originalVisibilityRun = ctx.qCatalogVisibility.run;
  ctx.qCatalogVisibility.run = async (params) => {
    if (JSON.parse(params.payload).action !== 'list') throw new Error('Stale visibility revision');
    return originalVisibilityRun(params);
  };
  beforeRuns = listRuns();
  ctx.chkConfirmVisibility.isChecked = true;
  ctx.inpCatReason.text = 'Show in shop';
  await CatalogMapping.runVisibility('set');
  assert(listRuns() > beforeRuns, 'visibility failure refreshes');
  assert.strictEqual(alerts[alerts.length - 1].msg, 'Stale visibility revision');
  ctx.qCatalogVisibility.run = originalVisibilityRun;
  assert.strictEqual(CatalogMapping.selectedId(), 62);

  // No operator-facing text tells the operator to run a server command.
  for (const text of [CatalogMapping.stageText(), CatalogMapping.automationText(), CatalogMapping.itemGroupText(),
    CatalogMapping.requestFeedbackText(), CatalogMapping.publicationText(), CatalogMapping.visibilityText(),
    ...alerts.map(a => a.msg)]) {
    assert(!/catalog request worker|run the worker|--refresh-item-groups|--confirm-live/i.test(text), text);
  }

  // 22. Publish & Activate Product.
  await CatalogMapping.setAdminView(false);
  const published = () => actionCalls.filter(c => c.action === 'publish_and_activate');
  const evaluateAll = () => pageWidgets.forEach(w => (w.dynamicBindingPathList || []).filter(b => ['text', 'defaultText', 'defaultOptionValue', 'tooltip', 'isDisabled'].includes(b.key) && String(w[b.key]).includes('CatalogMapping'))
    .forEach(b => assert(!/undefined|NaN|\[object/.test(String(binding(w[b.key]) ?? '')), `${w.widgetName}.${b.key}`)));
  taxOptionState = { available: true, options: [{ value: 'cultivation_supply', label: 'Cultivation supplies' }, { value: 'new_kind', label: 'Added in ERPNext later' }] };
  itemGroupState = { available: true, groups: [{ name: 'Growing Kits', parent: 'Products' }], observed_at: '2026-12-23T09:00:00Z' };
  ctx.inpCatSearch.text = '';
  ctx.selPubItem.selectedOptionValue = '';
  ctx.selPubStrain.selectedOptionValue = '';
  await CatalogMapping.startNewProduct();
  assert.strictEqual(CatalogMapping.selectedId(), null);
  assert.deepStrictEqual(CatalogMapping.taxOptions().map(o => o.value), ['', 'cultivation_supply', 'new_kind'], 'choices come from ERPNext');
  assert(CatalogMapping.publishIssue().includes('inventory item, title, ERPNext Item Group, reviewed price, storefront visibility, tax classification, approval'));
  let seen = visibleSet();
  for (const n of ['selPubItem', 'inpPubTitle', 'inpPubFull', 'chkPubApprove', 'txtPubIssue']) assert(seen.has(n), n);
  for (const n of ['btnPubSaveTax', 'btnPubCancel', 'btnPubCheckAgain', 'chkPubAcknowledge']) assert(!seen.has(n), n);
  evaluateAll();
  ctx.selPubItem.selectedOptionValue = '12';
  ctx.selPubStrain.selectedOptionValue = '2';
  ctx.inpPubTitle.text = 'Oyster Grow Block';
  ctx.inpPubShort.text = 'Ready to fruit';
  ctx.inpPubFull.text = 'Line one\nline two\n\nKeep < 20 °C & moist';
  ctx.selPubItemGroup.selectedOptionValue = 'Growing Kits';
  ctx.inpPubPrice.text = 15;
  ctx.selPubVisibility.selectedOptionValue = 'hidden';
  ctx.selPubTax.selectedOptionValue = 'cultivation_supply';
  assert.strictEqual(CatalogMapping.publishIssue(), 'Still needed: approval of the title and descriptions.');
  ctx.chkPubApprove.isChecked = true;
  assert.strictEqual(CatalogMapping.publishIssue(), '');
  // Categories come from WooCommerce; search texts and categories are optional and only sent when given.
  assert.deepStrictEqual(CatalogMapping.categoryOptions(), []);
  assert(CatalogMapping.categoryText().includes('can be published without one'));
  assert(!('woo_category_ids' in CatalogMapping.publishPacket().product) && !('seo_title' in CatalogMapping.publishPacket().product));
  categoryState = { available: true, categories: [{ id: 15, name: 'Kits', path: 'Growing > Kits' }] };
  await CatalogMapping.loadCategories();
  assert.deepStrictEqual(CatalogMapping.categoryOptions(), [{ label: 'Growing > Kits', value: '15' }]);
  assert(CatalogMapping.categoryText().includes('Uncategorized'));
  ctx.selPubCategories.selectedOptionValues = ['15'];
  ctx.inpPubSeoTitle.text = 'Oyster kit';
  ctx.inpPubSeoDescription.text = 'x'.repeat(501);
  assert.strictEqual(CatalogMapping.categoryText(), '');
  assert(CatalogMapping.publishIssue().includes('a search description of at most 500 characters'));
  ctx.inpPubSeoDescription.text = 'Grow oysters at home';
  const product = CatalogMapping.publishPacket().product;
  assert.deepStrictEqual([product.woo_category_ids, product.seo_title, product.seo_description], [[15], 'Oyster kit', 'Grow oysters at home']);
  const html = CatalogMapping.publishPacket().product.full_description;
  assert.strictEqual(html, '<p>Line one<br>line two</p><p>Keep &lt; 20 °C &amp; moist</p>');
  assert.strictEqual(CatalogMapping.toText(html), ctx.inpPubFull.text);
  // The answer is lost: the same inputs are sent again with the same key; other inputs get a new one.
  publishReply = new Error('Network timeout (response lost)');
  assert.strictEqual(await CatalogMapping.publishAndActivate(), undefined);
  publishReply = { ok: true, duplicate: true, ecommerce_id: 99, state: 'processing' };
  const firstKey = published().pop().request_key;
  await CatalogMapping.publishAndActivate();
  assert.strictEqual(published().pop().request_key, firstKey);
  assert.strictEqual(published().pop().specification.item_id, '12');
  assert.deepStrictEqual(published().pop().classification, { category: 'cultivation_supply', expected_review: '' });
  assert.strictEqual(CatalogMapping.selectedId(), 99, 'the submitted product is selected');
  assert.strictEqual(store.catalog_publish_submission, undefined);
  assert.strictEqual(store.catalog_busy, undefined);

  // An existing linked draft that stopped: observed and verified state, technical and commercial readiness, and decisions.
  const steps = ['products', 'content', 'compliance', 'publication', 'activation', 'storefront'].map((key, i) => ({ key, label: 'Step ' + key, state: i < 2 ? 'done' : i === 3 ? 'attention' : 'pending' }));
  readinessById[99] = { ...readinessById[99], stage: 'ready_to_activate', latest_request: null,
    requests: { publication: { label: 'Storefront publication', request_id: 'p-9', status: 'uncertain', needs_review: true, reconcile_attempts: 5 } },
    classification: { state: 'classified', label: 'Cultivation supplies, effective 2026-12-23, reviewed by op@example.test', observed_at: new Date().toISOString(),
      current: { review_id: 'TAX-1', category: 'cultivation_supply', label: 'Cultivation supplies' }, scheduled: null, options: taxOptionState.options,
      request: null, enforcement: { active: false, verified: false, label: 'Checkout tax enforcement is not active for this store. The classification is not a tax exemption.' } },
    publish: { mode: 'existing_product', can_submit: true, issue: null, steps,
      decisions: [{ code: 'pool_shared', kind: 'acknowledge', message: 'Another mapping shares this stock.' }],
      technical: { ready: true, missing: [] }, commercial: { ready: false, missing: ['The storefront product is not published with the approved content and visibility.'] },
      defaults: { title: 'Bronze Block', price: '15.00', visibility: 'hidden', content_status: 'Draft', content_hash: 'h1', changed_fields: ['full_description'] },
      availability: { available: false, detail: 'Not published.' },
      remote_state: { verified: { woo_status: 'draft', editorial: 'pending_projection', visibility: 'hidden', observed_at: '2026-12-23T08:00:00Z' },
        observed: { woo_status: 'publish', editorial: 'drift_detected', visibility: 'hidden', matches: false, detail: 'full_description differs.', observed_at: '2026-12-23T09:00:00Z' } },
      authorization: { state: 'failed', stage: 'publication', message: 'Reconciliation stopped.', authorized_at: '2026-12-23T08:30:00Z', authorized_by: 'op@example.test', open: false } } };
  await rowSelected(62);
  await rowSelected(99);
  seen = visibleSet();
  for (const n of ['selPubItem', 'inpPubTitle', 'btnPubCancel']) assert(!seen.has(n), n);
  for (const n of ['btnPubCheckAgain', 'chkPubAcknowledge', 'chkPubApprove']) assert(seen.has(n), n);
  assert(!seen.has('btnPubSaveTax'), 'nothing to save while the saved classification is chosen');
  evaluateAll();
  assert.strictEqual(CatalogMapping.savedClassification(), 'cultivation_supply');
  assert.strictEqual(CatalogMapping.saveClassificationIssue(), 'This classification is already saved.');
  assert(CatalogMapping.classificationText().includes('is not a tax exemption'));
  assert(CatalogMapping.publishProgressText().startsWith('STOPPED at "Step publication": Reconciliation stopped.'));
  assert(CatalogMapping.publishProgressText().includes('2 of 6 steps done'));
  const plain = CatalogMapping.publishReadinessText();
  assert(plain.includes('Customers cannot buy') && plain.includes('Still open: ') && !plain.includes('Technical readiness'), plain);
  store.catalog_admin_view = true;
  const ready = CatalogMapping.publishReadinessText();
  delete store.catalog_admin_view;
  for (const t of ['Customers cannot buy', 'Technical readiness: ready', 'Commercial readiness: not ready', 'Last verified in WooCommerce: status draft',
    'Latest check (not verified, 2026-12-23 09:00 UTC): status publish']) assert(ready.includes(t), t);
  ctx.chkPubApprove.isChecked = true;
  ctx.inpPubPrice.text = '15.00';
  assert.strictEqual(CatalogMapping.publishIssue(), 'Still needed: confirmation of the points to decide.');
  ctx.chkPubAcknowledge.isChecked = true;
  publishReply = { ok: true, duplicate: false, ecommerce_id: 99, state: 'processing' };
  await CatalogMapping.publishAndActivate();
  const again = published().pop();
  assert.deepStrictEqual([again.ecommerce_id, again.expected_revision, again.content_hash, again.classification, again.acknowledged, again.product],
    [99, 5, 'h1', null, ['pool_shared'], undefined]);
  await CatalogMapping.recheckPublication();
  assert(actionCalls.some(c => c.action === 'recheck_publication' && c.ecommerce_id === 99));
  // Saving another classification names the review it replaces.
  ctx.selPubTax.selectedOptionValue = 'new_kind';
  assert(visibleSet().has('btnPubSaveTax'));
  await CatalogMapping.saveClassification();
  assert.deepStrictEqual(actionCalls.filter(c => c.action === 'save_classification').pop().classification, { category: 'new_kind', expected_review: 'TAX-1' });
  // ERPNext unavailable, unclassified and unread are different states; nothing is preselected.
  for (const [state, word] of [['unavailable', 'NOT AVAILABLE'], ['unclassified', 'NOT CLASSIFIED'], ['not_loaded', 'not read yet']]) {
    readinessById[99].classification = { ...readinessById[99].classification, state, current: null, reading: true };
    await CatalogMapping.loadReadiness();
    assert(CatalogMapping.classificationText().includes(word), word);
    assert.strictEqual(CatalogMapping.savedClassification(), '');
  }

  // 23. Active channels come from configuration; history stays reachable; hidden selections cannot be acted on.
  await CatalogMapping.setAdminView(false);
  listMappings.push({ ecommerce_id: 19, item_id: 30, item_name: 'Legacy LC', provider: 'ecwid', site_key: 'legacy-store',
    display_status: 'shared_pool_alias', lifecycle_state: 'active', revision: 1, links: {} });
  await CatalogMapping.refresh(true);
  ctx.selCatProviderFilter.selectedOptionValue = 'ACTIVE';
  assert(!CatalogMapping.filteredMappings().some(r => r.ecommerce_id === 19));
  assert.deepStrictEqual(CatalogMapping.channelOptions().map(o => o.label), ['Active channels', 'WooCommerce', 'Ecwid (history)', 'All channels']);
  ctx.selCatProviderFilter.selectedOptionValue = 'ALL';
  await rowSelected(19);
  assert.strictEqual(CatalogMapping.selectedMapping().ecommerce_id, 19);
  ctx.selCatProviderFilter.selectedOptionValue = 'ACTIVE';
  assert.strictEqual(CatalogMapping.selectedMapping(), null, 'a channel that is not shown is not selected');
  await CatalogMapping.channelChanged();
  assert.strictEqual(store.catalog_selected_id, 0);
  await rowSelected(62);
  ctx.inpCatSearch.text = 'no such product';
  assert(CatalogMapping.publishIssue().includes('hidden by the search or filters'));
  assert(CatalogMapping.issue('activate').includes('hidden by the search or filters'));
  ctx.inpCatSearch.text = '';
  // Choosing inventory that has no listing never leaves the previous product's panel behind.
  await CatalogMapping.switchView('unmapped');
  assert.strictEqual(CatalogMapping.selectedMapping(), null);
  assert.strictEqual(CatalogMapping.readiness(), null);
  await CatalogMapping.switchView('mappings');

  // 24. Typed values survive the status reloads that reset Appsmith inputs; a finished product forgets them.
  await CatalogMapping.startNewProduct();
  ctx.inpPubTitle.text = 'Blue Oyster LC';
  ctx.inpPubPrice.text = '12.50';
  ctx.chkPubApprove.isChecked = true;
  await CatalogMapping.refresh(true);
  ctx.inpPubTitle.text = '';
  assert.strictEqual(CatalogMapping.publishDefault('title'), 'Blue Oyster LC');
  assert.strictEqual(CatalogMapping.publishDefault('price'), '12.50');
  assert.strictEqual(CatalogMapping.publishDefault('approve'), true);
  ctx.inpPubTitle.text = 'Blue Oyster LC';
  ctx.inpPubPrice.text = '';
  await CatalogMapping.refresh(true);
  assert.strictEqual(CatalogMapping.publishDefault('price'), '', 'a cleared field stays cleared');
  // Every input is cleared at once and before the lists are read: a late reset would erase what was chosen.
  const events = [], run = ctx.qCatalogAction.run;
  resetHook = async name => {
    events.push(`start ${name}`);
    await Promise.resolve();
    // As in the page, a reset empties the input before anything reads it again.
    if (name.startsWith('inpPub') && ctx[name]) ctx[name].text = '';
    if (name.startsWith('chkPub') && ctx[name]) ctx[name].isChecked = false;
    events.push(`end ${name}`);
  };
  ctx.qCatalogAction.run = async (...args) => { events.push('query'); return run(...args); };
  await CatalogMapping.startNewProduct();
  resetHook = null;
  ctx.qCatalogAction.run = run;
  const resets = events.filter(e => e.startsWith('start ')).length;
  assert(resets > 15 && events.slice(0, resets).every(e => e.startsWith('start ')), 'the resets run together');
  assert(events.indexOf('query') >= 2 * resets, 'the form is cleared before the lists are read');
  assert.strictEqual(CatalogMapping.publishDefault('title'), '');

  // 25. A family variation is one submission of the same form.
  const family = { family_key: 'gourmet-lc', title: 'Gourmet LC', state: 'approved', catalog_visibility: 'visible',
    attributes: [{ key: 'strain', label: 'Strain' }], variations: [] };
  ctx.ProductFamilies.families = () => [family];
  ctx.selPubFamily.selectedOptionValue = 'gourmet-lc';
  assert.deepStrictEqual(CatalogMapping.familyChoices().map(o => o.value), ['', 'gourmet-lc']);
  assert.strictEqual(CatalogMapping.visibilityDefault(), 'visible');
  assert(CatalogMapping.familyHint().includes('Adds a variation to Gourmet LC.'));
  ctx.selPubItem.selectedOptionValue = '12';
  ctx.selPubStrain.selectedOptionValue = '2';
  const packet = CatalogMapping.publishPacket();
  assert.deepStrictEqual([packet.family, packet.visibility], [{ family_key: 'gourmet-lc', values: {} }, 'visible']);
  ctx.selPubStrain.selectedOptionValue = '';
  assert(CatalogMapping.publishIssue().includes('strain'));

  console.log('CatalogMapping Appsmith smoke tests passed.');
})().catch((error) => { console.error(error); process.exit(1); });
