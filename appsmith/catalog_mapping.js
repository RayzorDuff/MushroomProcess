export default {
  parse(rows) {
    const raw = Array.isArray(rows) ? rows[0]?.result : rows?.result;
    if (!raw) return {};
    return typeof raw === 'string' ? JSON.parse(raw) : raw;
  },
  loading() {
    return !!appsmith.store.catalog_list_loading || !!appsmith.store.catalog_busy;
  },
  data() {
    return appsmith.store.catalog_list_snapshot || {};
  },
  drilldownData() {
    return appsmith.store.catalog_drilldown_snapshot || {};
  },
  view() { return appsmith.store.catalog_view || 'mappings'; },
  async switchView(name) {
    await storeValue('catalog_view', name);
  },
  async loadCatalog() {
    return this.refresh(true);
  },
  async refresh(quiet = false) {
    if (appsmith.store.catalog_list_loading) return this.data();
    const token = Date.now().toString(36) + '-' + Math.random().toString(36).slice(2, 8);
    await storeValue('catalog_list_loading', {token}, false);
    try {
      const rows = await qCatalogList.run();
      if (appsmith.store.catalog_list_loading?.token !== token) return this.data();
      const parsed = this.parse(rows);
      await storeValue('catalog_list_snapshot', parsed, false);
      await removeValue('catalog_list_error');
      await this.loadVisibility(token);
      return parsed;
    } catch (error) {
      if (appsmith.store.catalog_list_loading?.token === token) {
        const message = 'Could not load catalog mappings: ' + (error?.message || String(error));
        await storeValue('catalog_list_error', message, false);
        if (!quiet) showAlert(message, 'error');
      }
      throw error;
    } finally {
      if (appsmith.store.catalog_list_loading?.token === token) {
        await removeValue('catalog_list_loading');
      }
    }
  },
  async loadVisibility(token) {
    try {
      const parsed = this.parse(await qCatalogVisibility.run({payload: JSON.stringify({action: 'list'})}));
      if (token && appsmith.store.catalog_list_loading?.token !== token) return;
      await storeValue('catalog_visibility_snapshot', parsed, false);
      await removeValue('catalog_visibility_error');
    } catch (error) {
      await storeValue('catalog_visibility_error', 'Storefront visibility is unavailable: ' + (error?.message || String(error)), false);
    }
  },
  visibilityFor(id) {
    return (appsmith.store.catalog_visibility_snapshot?.visibility || []).find(row => row.ecommerce_id === id) || null;
  },
  selectedVisibility() {
    const m = this.selectedMapping();
    return m ? this.visibilityFor(m.ecommerce_id) : null;
  },
  visibilityLabel(value) {
    return {visible: 'Visible', catalog: 'Catalog only', search: 'Search only', hidden: 'Hidden'}[value] || 'Undeclared';
  },
  visibilityStatusLabel(status) {
    return {
      undeclared: 'not declared',
      unverified: 'awaiting Woo readback',
      in_sync: 'verified on Woo',
      drift_detected: 'WOO DIFFERS',
      readback_error: 'readback failed',
      apply_pending: 'change queued',
      apply_claimed: 'change in progress',
      apply_uncertain: 'change uncertain; reconcile',
      not_applicable: 'not applicable'
    }[status] || status || 'unknown';
  },
  visibilityText() {
    if (appsmith.store.catalog_visibility_error) return appsmith.store.catalog_visibility_error;
    const m = this.selectedMapping();
    if (!m) return 'Select a mapping to review storefront visibility and its direct purchase link.';
    const v = this.visibilityFor(m.ecommerce_id);
    if (!v) return 'Storefront visibility applies to WooCommerce mappings.';
    const parts = [
      `Intended: ${this.visibilityLabel(v.intended_visibility)} · Woo: ${v.remote_visibility ? this.visibilityLabel(v.remote_visibility) : 'unverified'} · ${this.visibilityStatusLabel(v.visibility_status)}` +
        (v.visibility_scope === 'parent_product' ? ` · Applies to Woo parent #${v.woo_product_id}` +
          ((v.parent_scope_ecommerce_ids || []).length ? ` and mapping(s) ${v.parent_scope_ecommerce_ids.join(', ')}` : '') : ''),
      v.purchase_url ? `Direct purchase link: ${v.purchase_url}` : `No purchase link: ${v.purchase_url_issue}`
    ];
    if (v.purchase_url_warning) parts.push(v.purchase_url_warning);
    if (v.open_request?.error) parts.push(`Last change: ${v.open_request.error}`);
    return parts.join('\n');
  },
  visibilityIssue(action) {
    if (this.loading()) return 'Wait for the active catalog request to complete.';
    const m = this.selectedMapping();
    if (!m) return 'Select an existing mapping row first.';
    const v = this.visibilityFor(m.ecommerce_id);
    if (!v) return 'Storefront visibility applies to WooCommerce mappings.';
    if (!(inpCatReason.text || '').trim()) return 'Enter an operator review reason.';
    if (!chkConfirmVisibility.isChecked) return 'Confirm the storefront visibility review first.';
    if (action === 'set') {
      const chosen = selEditVisibility.selectedOptionValue || '';
      if (!chosen) return 'Choose a catalog visibility.';
      return chosen === v.intended_visibility ? 'This visibility is already saved.' : '';
    }
    if (!v.intended_visibility) return 'Save an intended visibility first.';
    if (!v.woo_product_id) return 'Link a numeric WooCommerce product ID first.';
    if (['apply_pending', 'apply_claimed', 'apply_uncertain'].includes(v.visibility_status)) {
      return 'A storefront visibility change is already in progress.';
    }
    return '';
  },
  async runVisibility(action) {
    const problem = this.visibilityIssue(action);
    if (problem) return showAlert(problem, 'warning');
    const m = this.selectedMapping();
    const v = this.visibilityFor(m.ecommerce_id);
    const packet = {
      action,
      ecommerce_id: m.ecommerce_id,
      expected_visibility_revision: Number(v.visibility_revision || 0),
      reason: (inpCatReason.text || '').trim(),
      confirm_parent_scope: Boolean(chkConfirmVisibility.isChecked),
      confirmed_remote_change: Boolean(chkConfirmVisibility.isChecked)
    };
    if (action === 'set') packet.visibility = selEditVisibility.selectedOptionValue;
    await storeValue('catalog_busy', true, false);
    try {
      const result = this.parse(await qCatalogVisibility.run({payload: JSON.stringify(packet)}));
      showAlert(action === 'set' ? 'Saved intended storefront visibility.' : 'Queued the reviewed Woo visibility change.', 'success');
      await this.loadVisibility();
      await resetWidget('chkConfirmVisibility', true);
      await resetWidget('inpCatReason', true);
      return result;
    } catch (error) {
      showAlert(error?.message || String(error), 'error');
    } finally {
      await removeValue('catalog_busy');
    }
  },
  async copyPurchaseLink() {
    const v = this.selectedVisibility();
    if (!v?.purchase_url) return showAlert(v?.purchase_url_issue || 'No verified purchase link is available.', 'warning');
    await copyToClipboard(v.purchase_url);
    showAlert('Copied the direct purchase link.' + (v.purchase_url_warning ? ' ' + v.purchase_url_warning : ''), v.purchase_url_warning ? 'warning' : 'success');
    return v.purchase_url;
  },
  formatTime(value) {
    if (!value) return '—';
    const d = new Date(value);
    if (Number.isNaN(d.getTime())) return String(value);
    return d.toISOString().replace('T', ' ').slice(0, 16) + ' UTC';
  },
  summaryBanner() {
    if (appsmith.store.catalog_list_loading) return 'Loading catalog mappings…';
    if (appsmith.store.catalog_list_error) return appsmith.store.catalog_list_error;
    const s = this.data().summary || {};
    return [
      `Mappings: ${s.total_mappings || 0} total`,
      `${s.active_mappings || 0} active`,
      `${s.paused_mappings || 0} paused`,
      `${s.disabled_mappings || 0} disabled`,
      `${s.draft_or_incomplete || 0} draft/incomplete`,
      `Unmapped specs: ${s.unmapped_specs || 0}`,
      `Editorial drift/pending: ${s.editorial_drift_count || 0}`,
      'Authority: ERPNext owns canonical title/descriptions/SEO; WooCommerce owns storefront imagery; MushroomProcess owns physical stock & mappings.'
    ].join(' · ');
  },
  filteredMappings() {
    const q = (inpCatSearch.text || '').trim().toLowerCase();
    const status = selCatStatusFilter.selectedOptionValue || 'ALL';
    const provider = selCatProviderFilter.selectedOptionValue || 'ALL';
    const drift = selCatDriftFilter.selectedOptionValue || 'ALL';
    const stock = selCatStockFilter.selectedOptionValue || 'ALL';
    return (this.data().mappings || []).filter(row => {
      if (status !== 'ALL' && row.display_status !== status) return false;
      if (provider !== 'ALL' && row.provider !== provider) return false;
      if (drift !== 'ALL' && row.editorial_drift_status !== drift) return false;
      if (stock === 'IN_STOCK' && Number(row.net_sellable_qty || 0) <= 0) return false;
      if (stock === 'ZERO_STOCK' && Number(row.net_sellable_qty || 0) > 0) return false;
      if (stock === 'DRIFT' && row.last_verified_stock !== null && Number(row.last_verified_stock) === Number(row.net_sellable_qty || 0)) return false;
      if (!q) return true;
      const hay = [
        row.item_name, row.item_code, row.strain_name, row.size_display, row.lot_status,
        row.recipe_spec, row.erp_public_title, row.woo_title, row.external_sku,
        row.external_product_id, row.external_variation_id, row.erp_item_code, row.display_status,
        this.visibilityLabel(this.visibilityFor(row.ecommerce_id)?.intended_visibility),
        this.visibilityFor(row.ecommerce_id)?.visibility_status
      ].join(' ').toLowerCase();
      return hay.includes(q);
    }).map(row => ({
      ecommerce_id: row.ecommerce_id,
      item_name: row.item_name,
      strain_name: row.strain_name || '—',
      size_display: row.size_display || '—',
      lot_status: row.lot_status || '—',
      recipe_spec: row.recipe_spec || '—',
      erp_public_title: row.erp_public_title || '—',
      woo_title: row.woo_title || '—',
      external_sku: row.external_sku || '—',
      woo_identity: row.external_variation_id
        ? `#${row.external_product_id} / var #${row.external_variation_id}`
        : (row.external_product_id ? `#${row.external_product_id}` : '—'),
      erp_item_code: row.erp_item_code || '—',
      display_status: row.display_status,
      visibility_display: (() => {
        const v = this.visibilityFor(row.ecommerce_id);
        return v ? `${this.visibilityLabel(v.intended_visibility)} · ${this.visibilityStatusLabel(v.visibility_status)}` : '—';
      })(),
      eligible_products: row.eligible_products || 0,
      eligible_lots: row.eligible_lots || 0,
      holds_total: Number(row.reserved_qty || 0) + Number(row.legacy_hold_qty || 0),
      net_sellable_qty: row.net_sellable_qty || 0,
      last_verified_stock: row.last_verified_stock === null || row.last_verified_stock === undefined ? '—' : String(row.last_verified_stock),
      last_synced_display: this.formatTime(row.last_synced_at),
      editorial_drift_status: row.editorial_drift_status || 'unknown',
      last_sync_error: row.last_sync_error || '',
      revision: row.revision || 0
    }));
  },
  filteredUnmapped() {
    const q = (inpCatSearch.text || '').trim().toLowerCase();
    return (this.data().unmapped || []).filter(row => {
      if (!q) return true;
      return [row.item_name, row.item_code, row.strain_name, row.lot_status, row.discovery_status]
        .join(' ').toLowerCase().includes(q);
    }).map(row => ({
      item_id: row.item_id,
      strain_id: row.strain_id || '',
      item_name: row.item_name,
      item_code: row.item_code,
      strain_name: row.strain_name || '—',
      lot_status: row.lot_status || '—',
      default_size: row.default_size || '—',
      elig_products: row.elig_products || 0,
      elig_lots: row.elig_lots || 0,
      total_units: Number(row.total_products || 0) + Number(row.total_lots || 0),
      discovery_status: row.discovery_status
    }));
  },
  activityRows() {
    return (this.data().activity || []).map(row => ({
      id: row.id,
      when: this.formatTime(row.created_at),
      mapping_name: row.mapping_name,
      revision: row.revision,
      action: row.action,
      actor: row.actor,
      reason: row.reason || '—',
      receipt_id: row.receipt_id || '—'
    }));
  },
  requestRows() {
    return (this.data().requests || []).map(row => ({
      request_id: row.request_id,
      when: this.formatTime(row.created_at),
      request_kind: row.request_kind,
      status: row.status,
      provider_site: `${row.provider} / ${row.site_key}`,
      requested_by: row.requested_by,
      reason: row.reason || '—',
      error: row.error || ''
    }));
  },
  selectedMapping() {
    const id = tblCatalogMappings.selectedRow?.ecommerce_id;
    if (!id) return null;
    return (this.data().mappings || []).find(row => row.ecommerce_id === id) || null;
  },
  selectedDetail() {
    const m = this.selectedMapping();
    if (!m) return 'Select a mapping row to inspect canonical ERP content, channel links, physical unit drill-down, or lifecycle controls.';
    const parts = [
      `Mapping #${m.ecommerce_id} (${m.display_status}, rev ${m.revision}) · ${m.provider} / ${m.site_key}`,
      `ERP Item: ${m.erp_item_code || 'unlinked'} · Content: ${m.erp_content_name || 'unlinked'} (${m.erp_publication_status || 'unknown'})`,
      `Editorial: ${m.editorial_drift_status} (projection mode: ${m.links?.editorial_sync_mode || 'staging_draft_only'})` + (m.editorial_drift_detail ? ` — ${m.editorial_drift_detail}` : ''),
      `Pool owner: ${m.is_pool_owner ? 'Yes' : 'No (non-owner reports 0 sellable)'} · Open orders: ${m.open_order_count || 0} · Reserved: ${m.reserved_qty || 0}`
    ];
    if (m.links?.woo_variation_note) parts.push(`Variation: ${m.links.woo_variation_note}`);
    if (m.last_sync_error) parts.push(`Last error: ${m.last_sync_error}`);
    return parts.join('\n');
  },
  drilldownUnits() {
    const d = this.drilldownData();
    return (d.units || []).map(u => ({
      kind: u.kind,
      code: u.code,
      eligible: u.eligible ? 'Eligible' : 'Excluded',
      exclusion_reason: u.exclusion_reason,
      location: u.location,
      status: u.status || '—',
      use_by: u.use_by || '—',
      size: u.size || '—',
      recipe: u.recipe || '—',
      assigned_order: u.assigned_order || '—'
    }));
  },
  previewSummary() {
    const p = appsmith.store.catalog_preview;
    if (!p) return 'Click Preview Affected Inventory before creating or updating a mapping.';
    const warns = [];
    if ((p.duplicate_sku_ids || []).length) warns.push('DUPLICATE SKU on mapping(s): ' + p.duplicate_sku_ids.join(', '));
    if ((p.duplicate_target_ids || []).length) warns.push('DUPLICATE WOO TARGET on mapping(s): ' + p.duplicate_target_ids.join(', '));
    if ((p.overlapping_pool_ids || []).length) warns.push('OVERLAPPING POOL on mapping(s): ' + p.overlapping_pool_ids.join(', '));
    return `Preview: ${p.eligible_products || 0} eligible Products, ${p.eligible_lots || 0} eligible Lots (${p.gross_eligible || 0} gross). ` +
      (warns.length ? warns.join(' | ') : 'No SKU, target, or active pool conflicts detected.');
  },
  openLink(kind) {
    const m = this.selectedMapping();
    const url = m?.links?.[kind];
    if (!url) return showAlert('No verified trusted URL available for ' + kind + '.', 'warning');
    return navigateTo(url, {}, 'NEW_WINDOW');
  },
  async prefillFromUnmapped() {
    const row = tblUnmappedSpecs.selectedRow;
    if (!row || !row.item_id) return showAlert('Select an unmapped inventory specification first.', 'warning');
    await storeValue('catalog_draft_prefill', {
      item_id: row.item_id,
      strain_id: row.strain_id || '',
      status: row.lot_status === '—' ? '' : row.lot_status,
      name: row.strain_name && row.strain_name !== '—' ? `${row.item_name} — ${row.strain_name}` : row.item_name
    });
    await this.switchView('mappings');
    showAlert('Prefilled Mapping Editor from selected unmapped specification.', 'info');
  },
  async loadTaxStatus() {
    const id = this.selectedMapping()?.ecommerce_id;
    if (!id) return;
    try {
      const status = this.parse(await qCatalogTaxStatus.run({ ecommerce_id: id }));
      if (this.selectedMapping()?.ecommerce_id === id) {
        await storeValue('catalog_tax_readback', { ...status, ecommerce_id: id });
      }
    } catch (_) {
      if (this.selectedMapping()?.ecommerce_id === id) {
        await storeValue('catalog_tax_readback', { ecommerce_id: id, issue: 'synchronization_unavailable' });
      }
    }
  },
  taxStatusText() {
    const mapping = this.selectedMapping();
    if (!mapping) return 'Select a mapping to review tax readiness.';
    const state = appsmith.store.catalog_tax_readback;
    if (state?.ecommerce_id !== mapping.ecommerce_id) return 'Refresh to view the last verified tax readback.';
    const classes = {
      grocery_food: 'Culinary food',
      cultivation_supply: 'Cultivation supplies',
      other_reviewed: 'Other reviewed merchandise'
    };
    const findings = {
      readback_required: 'Awaiting ERP and Woo readback',
      erp_identity_mismatch: 'Verify the ERP channel link',
      erp_review_required: 'ERP tax review required',
      woo_identity_mismatch: 'Verify the Woo product link',
      woo_tax_status_review: 'Woo tax status needs synchronization',
      policy_pending: 'Awaiting matching active policy',
      synchronizing: 'Synchronizing',
      sync_failed: 'Synchronization failed · contact the commerce administrator',
      business_review: 'Business policy review required',
      synchronization_unavailable: 'Tax readback temporarily unavailable'
    };
    const summary = state.commercial_class
      ? `${classes[state.commercial_class] || state.commercial_class} · Colorado GIS ${state.gis_classification} · effective ${state.effective_from}`
      : 'No verified classification';
    return `Tax · ${summary} · Woo ${state.woo_tax_status || 'unverified'} · ${state.issue ? (findings[state.issue] || 'Verification required') : (state.review_id ? 'Ready' : 'Verification required')}`;
  },
  geoStatusText() {
    const mapping = this.selectedMapping();
    const state = appsmith.store.catalog_tax_readback;
    const findings = {
      reviewed: 'ERP review on file',
      review_required: 'ERP review required',
      pending: 'Compliance review pending',
      review_expired: 'ERP review expired'
    };
    const reason = mapping && mapping.ecommerce_id === state?.ecommerce_id
      ? findings[state?.geo_status] : null;
    return `Geographic eligibility · ${reason || 'No verified readback'} · Enforcement inactive`;
  },
  async loadDrilldown(fromUnmapped) {
    let payload;
    if (fromUnmapped) {
      const row = tblUnmappedSpecs.selectedRow;
      if (!row || !row.item_id) return showAlert('Select an unmapped specification first.', 'warning');
      payload = {action: 'drilldown', item_id: row.item_id, strain_id: row.strain_id || null, status: row.lot_status === '—' ? '' : row.lot_status};
    } else {
      const m = this.selectedMapping();
      if (!m) return showAlert('Select a mapping row first.', 'warning');
      payload = {action: 'drilldown', ecommerce_id: m.ecommerce_id};
    }
    const rows = await qCatalogDrilldown.run({payload: JSON.stringify(payload)});
    await storeValue('catalog_drilldown_snapshot', this.parse(rows), false);
    if (!fromUnmapped) await this.loadTaxStatus();
  },
  issue(action) {
    if (this.loading()) return 'Wait for the active catalog request to complete.';
    const m = this.selectedMapping();
    const reason = (inpCatReason.text || '').trim();
    if (action === 'preview' || action === 'create_draft') {
      return selEditItem.selectedOptionValue ? '' : 'Select an inventory item.';
    }
    if (!m) return 'Select an existing mapping row first.';
    if (action === 'update_draft' || action === 'link_existing') {
      return m.display_status === 'active' ? 'Disable the active mapping before editing its identity.' : '';
    }
    if (action === 'request_new_product') {
      if (!inpNewTitle.text?.trim() || !inpEditSku.text?.trim() || !inpNewPrice.text?.trim()) {
        return 'Enter a public title, SKU, and positive price.';
      }
      return '';
    }
    if (['activate', 'disable', 'reenable'].includes(action)) {
      if (!chkConfirmLiveImpact.isChecked) return 'Confirm live inventory availability impact first.';
      if (!reason) return 'Enter an operator review reason.';
      const readback = appsmith.store.catalog_tax_readback;
      if (action !== 'disable' && readback?.ecommerce_id === m.ecommerce_id && readback.enforced && readback.issue) {
        return 'Resolve the tax readiness finding before activation.';
      }
      if (action === 'reenable' && m.lifecycle_state !== 'disabled') return 'Only disabled mappings can be re-enabled.';
      return '';
    }
    if (['pause_sync', 'resume_sync'].includes(action)) {
      if (m.lifecycle_state !== 'active') return 'Only active mappings can pause or resume sync.';
      return reason ? '' : 'Enter a reason to pause or resume sync.';
    }
    return '';
  },
  async run(action) {
    const problem = this.issue(action);
    if (problem) return showAlert(problem, 'warning');
    const m = this.selectedMapping();
    const packet = {
      action,
      reason: (inpCatReason.text || '').trim(),
      confirmed_live_impact: Boolean(chkConfirmLiveImpact.isChecked)
    };
    if (action === 'preview' || action === 'create_draft' || action === 'update_draft' || action === 'link_existing') {
      Object.assign(packet, {
        item_id: selEditItem.selectedOptionValue || m?.item_id || null,
        strain_id: selEditStrain.selectedOptionValue || null,
        recipe_id: selEditRecipe.selectedOptionValue || null,
        status: selEditStatus.selectedOptionValue || '',
        provider: selEditProvider.selectedOptionValue || 'woocommerce',
        site_key: (inpEditSiteKey.text || 'danks.store').trim(),
        external_sku: (inpEditSku.text || '').trim() || null,
        external_product_id: (inpEditWooProductId.text || '').trim() || null,
        external_variation_id: (inpEditWooVariationId.text || '').trim() || null,
        erp_item_code: (inpEditErpItem.text || '').trim() || null,
        source_key: (inpEditSourceKey.text || '').trim() || null
      });
    }
    if (m && action !== 'create_draft') {
      packet.ecommerce_id = m.ecommerce_id;
      packet.expected_revision = m.revision;
    }
    if (action === 'request_new_product') {
      packet.idempotency_key = `create:${m.ecommerce_id}:${(inpEditSku.text || '').trim()}:rev:${m.revision}`;
      packet.product = {
        public_title: (inpNewTitle.text || '').trim(),
        sku: (inpEditSku.text || '').trim(),
        erp_item_code: (inpEditErpItem.text || '').trim() || null,
        uom: (inpNewUom.text || 'Nos').trim(),
        category: (inpNewCategory.text || '').trim(),
        price: (inpNewPrice.text || '').trim(),
        currency: (inpNewCurrency.text || 'USD').trim(),
        tax_class: 'pending_erp_review',
        weight_oz: Number(inpNewWeightOz.text || 0) || null,
        product_type: selNewProductType.selectedOptionValue || 'simple',
        parent_woo_id: (inpEditWooProductId.text || '').trim() || null
      };
    }
    await storeValue('catalog_busy', true, false);
    try {
      const result = this.parse(await qCatalogAction.run({payload: JSON.stringify(packet)}));
      if (action === 'preview') {
        await storeValue('catalog_preview', result);
        return result;
      }
      showAlert(`Saved ${action} successfully.`, 'success');
      await this.refresh(true);
      if (m) {
        const drillRows = await qCatalogDrilldown.run({payload: JSON.stringify({action: 'drilldown', ecommerce_id: m.ecommerce_id})});
        await storeValue('catalog_drilldown_snapshot', this.parse(drillRows), false);
      }
      await resetWidget('chkConfirmLiveImpact', true);
      await resetWidget('inpCatReason', true);
      return result;
    } catch (error) {
      showAlert(error?.message || String(error), 'error');
    } finally {
      await removeValue('catalog_busy');
    }
  }
};
