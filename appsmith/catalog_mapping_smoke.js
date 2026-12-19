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
    run: async () => [{
      result: {
        summary: { total_mappings: 2, active_mappings: 1, paused_mappings: 0, disabled_mappings: 1, draft_or_incomplete: 0, unmapped_specs: 1, editorial_drift_count: 1 },
        mappings: [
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
    }],
  },
  qCatalogDrilldown: { run: async () => [{ result: { units: [{ kind: 'lot', code: 'LOT-1', eligible: true, exclusion_reason: 'eligible', location: 'Cooler' }] } }] },
  qCatalogTaxStatus: { run: async () => [{ result: {} }] },
  qCatalogAction: {
    run: async (params) => { actionCalls.push(JSON.parse(params.payload)); return [{ result: { ok: true, revision: 4 } }]; },
  },
  inpCatSearch: { text: '' },
  selCatStatusFilter: { selectedOptionValue: 'ALL' },
  selCatProviderFilter: { selectedOptionValue: 'ALL' },
  selCatDriftFilter: { selectedOptionValue: 'ALL' },
  selCatStockFilter: { selectedOptionValue: 'ALL' },
  tblCatalogMappings: { selectedRow: { ecommerce_id: 62 } },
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
  selNewProductType: { selectedOptionValue: 'simple' },
  inpCatReason: { text: '' },
  chkConfirmLiveImpact: { isChecked: false },
};

const CatalogMapping = Function(...Object.keys(ctx), 'return (' + source + ')')(...Object.values(ctx));

(async () => {
  await CatalogMapping.loadCatalog();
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
  assert.strictEqual(actionCalls[0].action, 'disable');
  assert.strictEqual(actionCalls[0].ecommerce_id, 62);
  assert.strictEqual(actionCalls[0].expected_revision, 3);
  assert.strictEqual(actionCalls[0].confirmed_live_impact, true);

  // 5. Storefront visibility: display, explicit review, revision guard and copyable link
  assert.strictEqual(rows[0].visibility_display, 'Hidden · verified on Woo');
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
  ctx.tblCatalogMappings.selectedRow = { ecommerce_id: 99 };
  ctx.chkConfirmVisibility.isChecked = true;
  ctx.inpCatReason.text = 'Apply';
  assert.strictEqual(CatalogMapping.visibilityIssue('request_apply'), 'Save an intended visibility first.');
  assert.strictEqual(await CatalogMapping.copyPurchaseLink(), undefined);
  assert(alerts.some(a => a.msg.startsWith('Activate the reviewed mapping')));
  ctx.tblCatalogMappings.selectedRow = { ecommerce_id: 62 };

  // 6. Prefill from unmapped spec
  await CatalogMapping.prefillFromUnmapped();
  assert.strictEqual(store.catalog_draft_prefill.item_id, 12);
  assert.strictEqual(store.catalog_view, 'mappings');

  console.log('CatalogMapping Appsmith smoke tests passed.');
})();
