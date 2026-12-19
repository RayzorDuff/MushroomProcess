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
const readinessById = {
  62: { stage: 'active', next_action: 'Monitor stock publication and storefront visibility.', ready_to_activate: false,
        can_request_creation: false, can_request_link: false, can_abandon: false, blockers: [], warnings: [], identity: { sku: 'SKU-62' } },
  99: { stage: 'remote_review', next_action: 'Resolve the outstanding requirements listed below.', ready_to_activate: false,
        can_request_creation: false, can_request_link: true, can_abandon: false,
        blockers: [{ code: 'tax_readback_required', message: 'Commerce tax readiness: no ERP/Woo tax readback yet.' }],
        warnings: [], identity: { sku: 'SKU-99' } },
};
let failNextCreate = false;
let previewResult = { eligible_products: 4, eligible_lots: 0, gross_eligible: 4, overlapping_active_ids: [], overlapping_draft_ids: [],
  evaluated_at: '2026-12-19T10:00:00Z', specification: { item_id: 12, item_code: 'DRIED-2OZ', strain_name: 'Lions Mane', status: '', semantics: 'Products only (no lots)' } };
const listMappings = [];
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

const ctx = {
  appsmith: { store, user: { email: 'op@example.test' } },
  storeValue: async (k, v) => { store[k] = v; },
  removeValue: async (k) => { delete store[k]; },
  showAlert: (msg, level) => { alerts.push({ msg, level }); },
  navigateTo: (url, params, target) => { navigated.push({ url, target }); },
  resetWidget: async () => {},
  copyToClipboard: async (value) => { copied.push(value); },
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
        requests: [],
      },
    }])),
  },
  qCatalogDrilldown: { run: async () => [{ result: { units: [{ kind: 'lot', code: 'LOT-1', eligible: true, exclusion_reason: 'eligible', location: 'Cooler' }] } }] },
  qCatalogTaxStatus: { run: async () => [{ result: {} }] },
  qCatalogAction: {
    run: async (params) => {
      const packet = JSON.parse(params.payload);
      actionCalls.push(packet);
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
      if (packet.action === 'request_link_verification') return [{ result: { ok: true, request_id: 'r-2', saved_locally: true, verified: false, status: 'pending' } }];
      if (packet.action === 'retry_request') return [{ result: { ok: true, request_id: 'r-3', attempt: 2 } }];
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
  selEditItem: { selectedOptionValue: 12 },
  selEditStrain: { selectedOptionValue: 2 },
  selEditRecipe: { selectedOptionValue: '' },
  selEditStatus: { selectedOptionValue: '' },
  selEditProvider: { selectedOptionValue: 'woocommerce' },
  inpEditSiteKey: { text: 'danks.store' },
  inpEditSku: { text: 'SKU-NEW' },
  inpEditWooProductId: { text: '' },
  inpEditWooVariationId: { text: '' },
  inpEditErpItem: { text: 'ERP-NEW' },
  inpEditSourceKey: { text: 'src:new' },
  inpNewTitle: { text: 'New Dried Bag' },
  inpNewCategory: { text: 'Dried' },
  inpNewUom: { text: 'Nos' },
  inpNewCurrency: { text: 'USD' },
  inpNewPrice: { text: '24.00' },
  inpNewWeightOz: { text: '2' },
  inpNewSku: { text: '' },
  inpNewErpItem: { text: '' },
  inpNewParentWooId: { text: '' },
  chkAllowDuplicateDraft: { isChecked: false },
  chkConfirmAbandon: { isChecked: false },
  chkConfirmRemoteReviewed: { isChecked: false },
  chkConfirmSourceKeyWrite: { isChecked: false },
  selNewProductType: { selectedOptionValue: 'simple' },
  inpCatReason: { text: '' },
  chkConfirmLiveImpact: { isChecked: false },
};

// The JSObject must not read tblCatalogMappings: it is deliberately absent from
// ctx, so any such read throws. Row selection is simulated by evaluating the
// table's exported onRowSelected handler, exactly as Appsmith fires it.
const CatalogMapping = Function(...Object.keys(ctx), 'return (' + source + ')')(...Object.values(ctx));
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
  assert(CatalogMapping.createChecklist().includes('select or create a draft first'));
  assert.strictEqual(actionCalls.filter(c => c.action === 'readiness').length, 0);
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
  assert.strictEqual(CatalogMapping.filteredMappings().length, 1);
  ctx.selCatDriftFilter.selectedOptionValue = 'ALL';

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
  // Leaving the view and returning keeps the selection (the store persists).
  await CatalogMapping.switchView('unmapped');
  await CatalogMapping.switchView('mappings');
  assert.strictEqual(CatalogMapping.selectedMapping().ecommerce_id, 62);
  // Re-selecting the same row does not clear its readiness.
  await rowSelected(62);
  assert.strictEqual(CatalogMapping.readiness().stage, 'active');

  // 7. Activation is unavailable until readiness passes, listing what is outstanding.
  await CatalogMapping.selectMapping(99);
  ctx.chkConfirmLiveImpact.isChecked = true;
  ctx.inpCatReason.text = 'Go live';
  assert(CatalogMapping.issue('reenable').startsWith('Not ready: Commerce tax readiness'));
  assert(CatalogMapping.stageText().includes('Outstanding before activation: Commerce tax readiness'));
  readinessById[99] = { ...readinessById[99], stage: 'ready_to_reenable', ready_to_activate: true, blockers: [] };
  await CatalogMapping.loadReadiness();
  assert.strictEqual(CatalogMapping.issue('reenable'), '');
  assert(CatalogMapping.stageText().includes('All activation safeguards pass'));

  // 8. Specification semantics are labelled the same everywhere.
  assert.strictEqual(CatalogMapping.statusLabel(''), 'Products only (no lots)');
  assert.strictEqual(CatalogMapping.statusLabel('Sterilized'), 'Sterilized lots + matching Products');
  assert.strictEqual(CatalogMapping.filteredUnmapped()[0].lot_status, 'Products only (no lots)');
  assert.strictEqual(CatalogMapping.filteredUnmapped()[0].status_value, '');
  ctx.tblUnmappedSpecs.selectedRow = { item_id: 13, discovery_status: 'unsupported_lot_status', status_value: 'Unsupported: (blank)' };
  await CatalogMapping.prefillFromUnmapped();
  assert(alerts[alerts.length - 1].msg.includes('no supported lot status'));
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
  ctx.selEditStatus.selectedOptionValue = 'Sterilized';
  assert(CatalogMapping.previewStale());
  assert(CatalogMapping.issue('create_draft').includes('Preview Inventory again'));
  ctx.selEditStatus.selectedOptionValue = '';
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
  assert.strictEqual(CatalogMapping.workflowStep(), 5);
  assert(CatalogMapping.stageText().includes('Stage: Local draft'));
  ctx.inpNewTitle.text = '';
  ctx.inpNewPrice.text = '';
  ctx.inpNewCategory.text = '';
  const checklist = CatalogMapping.createChecklist();
  assert(checklist.includes('SKU MP-DRIED-2OZ-LM-100'));
  assert(checklist.includes('mushroomprocess:danks.store:ecommerce:100'));
  assert(checklist.includes('Title "Dried Lion Mane — Lions Mane"'));
  assert(checklist.includes('Still needed: positive price with at most 2 decimals, ERPNext Item Group (category).'));
  assert(CatalogMapping.issue('request_creation').startsWith('Still needed'));
  ctx.inpNewPrice.text = '24.00';
  ctx.inpNewCategory.text = 'Dried Mushrooms';
  assert.strictEqual(CatalogMapping.issue('request_creation'), '');
  await CatalogMapping.run('request_creation');
  const creation = actionCalls.filter(c => c.action === 'request_creation').pop();
  assert.deepStrictEqual(
    { id: creation.ecommerce_id, rev: creation.expected_revision, sku: creation.product.sku, title: creation.product.public_title, price: creation.product.price },
    { id: 100, rev: 1, sku: null, title: 'Dried Lion Mane — Lions Mane', price: '24.00' });
  assert(alerts[alerts.length - 1].msg.includes('not yet created remotely'));

  // 13. While the request is open, activation and abandonment stay unavailable.
  readinessById[100] = { ...readinessById[100], stage: 'request_queued', can_request_creation: false, can_abandon: false,
    next_action: 'Run the catalog request worker (it is not automatic), then refresh.',
    latest_request: { request_id: 'r-1', request_kind: 'create_new_product', status: 'pending', attempt: 1 },
    blockers: [{ code: 'request_open', message: 'The create new product request is pending; wait for the catalog request worker.' }] };
  await CatalogMapping.loadReadiness();
  assert.strictEqual(CatalogMapping.workflowStep(), 7);
  assert(CatalogMapping.stageText().includes('Latest request: create new product attempt 1 · pending'));
  ctx.chkConfirmLiveImpact.isChecked = true;
  ctx.inpCatReason.text = 'Too early';
  assert(CatalogMapping.issue('activate').startsWith('Not ready: The create new product request is pending'));
  assert(CatalogMapping.issue('abandon_draft').startsWith('Only an unlinked draft'));
  assert.strictEqual(CatalogMapping.issue('retry_request'), 'Only a failed or cancelled request can be retried.');
  assert.strictEqual(CatalogMapping.issue('cancel_request'), '');
  assert(CatalogMapping.createChecklist().includes('A request is already in progress.'));

  // 13b. An uncertain request is reconciled by the worker; once it stops, cancel needs review.
  readinessById[100] = { ...readinessById[100], stage: 'request_uncertain',
    latest_request: { request_id: 'r-1', request_kind: 'create_new_product', status: 'uncertain', attempt: 1, reconcile_only: true } };
  await CatalogMapping.loadReadiness();
  assert(CatalogMapping.issue('cancel_request').includes('still reconciling'));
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
  assert.strictEqual(CatalogMapping.workflowStep(), 6);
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

  // 15c. Product weight: blank is optional; zero, negative, non-numeric and infinite are refused.
  const weightRefused = (text) => { ctx.inpNewWeightOz.text = text; return CatalogMapping.createMissing().includes('positive weight'); };
  readinessById[100] = { ...readinessById[100], stage: 'local_draft', can_request_creation: true, latest_request: null };
  await CatalogMapping.loadReadiness();
  for (const ok of ['', '   ', '2', '0.5', '16']) assert.strictEqual(weightRefused(ok), false, `weight ${JSON.stringify(ok)}`);
  for (const bad of ['0', '0.0', '-1', '-0.5', 'abc', '2oz', 'Infinity', 'NaN']) assert.strictEqual(weightRefused(bad), true, `weight ${JSON.stringify(bad)}`);
  ctx.inpNewWeightOz.text = '2';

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

  // 17. A stored selection whose mapping no longer exists is harmless.
  store.catalog_selected_id = 4242;
  assert.strictEqual(CatalogMapping.selectedMapping(), null);
  assert.strictEqual(defaultIndex(), -1);
  assert.strictEqual(await CatalogMapping.loadReadiness(), null);

  console.log('CatalogMapping Appsmith smoke tests passed.');
})().catch((error) => { console.error(error); process.exit(1); });
