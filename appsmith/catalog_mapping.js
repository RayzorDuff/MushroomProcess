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
      await this.loadReadiness();
      await this.loadItemGroups();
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

  // ---- Selection: retained by mapping ID across refresh, pagination and filters.
  // Data flows one way: the table's onRowSelected event writes the store, and the
  // table's defaultSelectedRowIndex reads it. Nothing evaluated here may read the
  // table's own selection (selectedRow/selectedRowIndex) — that would make
  // tblCatalogMappings.defaultSelectedRowIndex depend on itself, a cyclic
  // dependency that stops Appsmith from initialising the page.
  selectedId() {
    // 0 means "deliberately nothing selected" (a new draft is being prepared).
    const stored = appsmith.store.catalog_selected_id;
    if (stored === undefined || stored === null || stored === '' || Number(stored) === 0) return null;
    const id = Number(stored);
    return Number.isFinite(id) && id > 0 ? id : null;
  },
  async selectMapping(id) {
    // Event handler only: the table passes the clicked row's ecommerce_id.
    const chosen = Number(id);
    if (!Number.isFinite(chosen) || chosen <= 0) return null;
    if (chosen !== Number(appsmith.store.catalog_selected_id)) {
      await storeValue('catalog_selected_id', chosen);
      await removeValue('catalog_readiness');
      await removeValue('catalog_tax_readback');
      await removeValue('catalog_draft_prefill');
    }
    await this.loadDrilldown(false);
    await this.loadReadiness();
    await this.loadItemGroups();
    return chosen;
  },
  selectedRowIndex() {
    const id = this.selectedId();
    if (!id) return -1;
    return this.filteredMappings().findIndex(row => row.ecommerce_id === id);
  },
  selectedMapping() {
    const id = this.selectedId();
    if (!id) return null;
    return (this.data().mappings || []).find(row => row.ecommerce_id === id) || null;
  },
  selectionNote() {
    const m = this.selectedMapping();
    if (!m) return '';
    return this.selectedRowIndex() < 0
      ? ` · Mapping #${m.ecommerce_id} stays selected but is hidden by the current search or filters.`
      : '';
  },

  // ---- Readiness: the server names the stage, next action and every outstanding requirement.
  async loadReadiness() {
    const id = this.selectedMapping()?.ecommerce_id;
    if (!id) return null;
    await storeValue('catalog_readiness_loading', id, false);
    try {
      const state = this.parse(await qCatalogAction.run({payload: JSON.stringify({action: 'readiness', ecommerce_id: id})}));
      if (this.selectedMapping()?.ecommerce_id === id) {
        await storeValue('catalog_readiness', {...state, ecommerce_id: id}, false);
        await removeValue('catalog_readiness_error');
      }
      return state;
    } catch (error) {
      if (this.selectedMapping()?.ecommerce_id === id) {
        await storeValue('catalog_readiness_error', 'Readiness is unavailable: ' + (error?.message || String(error)), false);
      }
      return null;
    } finally {
      await removeValue('catalog_readiness_loading');
    }
  },
  readiness() {
    const r = appsmith.store.catalog_readiness;
    const m = this.selectedMapping();
    return r && m && r.ecommerce_id === m.ecommerce_id ? r : null;
  },
  stageLabel(stage) {
    return {
      abandoned: 'Abandoned draft (kept for audit)',
      paused: 'Active, sync paused',
      active: 'Active and synchronizing stock',
      disable_pending: 'Disable pending stock confirmation',
      disable_pending_local: 'Stale shutdown: never reached WooCommerce',
      request_queued: 'Request queued for the catalog worker',
      request_processing: 'Catalog worker processing',
      request_uncertain: 'Outcome uncertain; worker will reconcile',
      request_needs_review: 'Reconciliation stopped; review ERPNext and Woo',
      request_failed: 'Request failed',
      local_draft: 'Local draft',
      identities_unverified: 'Identities not verified',
      remote_review: 'Remote products linked; review outstanding',
      ready_to_reenable: 'Ready to re-enable',
      ready_to_activate: 'Ready to activate'
    }[stage] || stage || 'unknown';
  },
  workflowStep() {
    const r = this.readiness();
    if (!this.selectedMapping()) {
      if (appsmith.store.catalog_preview && !this.previewStale()) return 3;
      return appsmith.store.catalog_draft_prefill ? 2 : 1;
    }
    if (!r) return 4;
    return {
      local_draft: 5, request_failed: 6, request_queued: 7, request_processing: 7, request_uncertain: 7, request_needs_review: 7,
      identities_unverified: 8, remote_review: 9, ready_to_activate: 11, ready_to_reenable: 11,
      active: 12, paused: 12, disable_pending: 12, disable_pending_local: 4, abandoned: 4
    }[r.stage] || 4;
  },
  workflowText() {
    const steps = ['Specification', 'Inventory', 'Preview', 'Draft', 'Product info', 'Request', 'Worker',
      'Verify identities', 'Review content/price/tax', 'Visibility', 'Activate', 'Stock sync'];
    const current = this.workflowStep();
    const line = steps.map((s, i) => (i + 1 < current ? '✓ ' : (i + 1 === current ? '▶ ' : '')) + `${i + 1} ${s}`).join(' · ');
    return 'New product workflow: ' + line;
  },
  stageText() {
    if (appsmith.store.catalog_readiness_error) return appsmith.store.catalog_readiness_error;
    const m = this.selectedMapping();
    if (!m) {
      return 'No mapping selected. To add a new product: open Unmapped Inventory, select a specification, ' +
        'Start Draft, Preview Inventory, then Create Draft. To connect products that already exist, select a draft and use Link Existing.';
    }
    const r = this.readiness();
    if (!r) return appsmith.store.catalog_readiness_loading ? `Checking readiness of mapping #${m.ecommerce_id}…` : 'Refresh to check readiness.';
    const lines = [`Mapping #${m.ecommerce_id} · Stage: ${this.stageLabel(r.stage)} · Next: ${r.next_action}`];
    if (r.latest_request) {
      const q = r.latest_request;
      lines.push(`Latest request: ${String(q.request_kind).replace(/_/g, ' ')} attempt ${q.attempt || 1} · ${q.status}` +
        (q.reconcile_only ? ' (reconcile only)' : '') + (q.error ? ` · ${q.error}` : ''));
    }
    if ((r.blockers || []).length) {
      lines.push('Outstanding before activation: ' + r.blockers.map(b => b.message).join(' | '));
    } else if (r.ready_to_activate) {
      lines.push('All activation safeguards pass.');
    }
    if ((r.warnings || []).length) lines.push('Warnings: ' + r.warnings.map(w => w.message).join(' | '));
    if (r.local_only && (r.stage === 'disable_pending_local' || r.stage === 'disable_pending' || m.lifecycle_state === 'disabled')) {
      lines.push('Local-only evidence: ' + (r.local_only.checks || []).map(c => `${c.ok ? '✓' : '✗'} ${c.detail}`).join(' '));
    }
    return lines.join('\n');
  },

  // ---- Visibility (a storefront listing setting, not access control).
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
  visibilityState(status) {
    if (['apply_pending', 'apply_claimed', 'apply_uncertain', 'unverified'].includes(status)) return 'Pending';
    if (status === 'drift_detected') return 'Drift';
    if (status === 'readback_error') return 'Error';
    if (status === 'in_sync') return 'Observed = intended';
    return 'Intended only';
  },
  visibilityText() {
    if (appsmith.store.catalog_visibility_error) return appsmith.store.catalog_visibility_error;
    const m = this.selectedMapping();
    if (!m) return 'Select a mapping to review storefront visibility and its direct purchase link.';
    const v = this.visibilityFor(m.ecommerce_id);
    if (!v) return 'Storefront visibility applies to WooCommerce mappings.';
    const parts = [
      `${this.visibilityState(v.visibility_status)} · Intended: ${this.visibilityLabel(v.intended_visibility)} · Observed on Woo: ${v.remote_visibility ? this.visibilityLabel(v.remote_visibility) : 'not yet read back'} · ${this.visibilityStatusLabel(v.visibility_status)}` +
        (v.visibility_scope === 'parent_product' ? ` · Applies to Woo parent #${v.woo_product_id}` +
          ((v.parent_scope_ecommerce_ids || []).length ? ` and mapping(s) ${v.parent_scope_ecommerce_ids.join(', ')}` : '') : ''),
      v.purchase_url ? `Direct purchase link: ${v.purchase_url}` : `No purchase link: ${v.purchase_url_issue}`,
      'Visibility controls storefront listing only; it is not access control. Anyone with the direct link can still buy a hidden product.'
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
    if (!this.fieldText(inpCatReason)) return 'Enter an operator review reason.';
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
      reason: this.fieldText(inpCatReason),
      confirm_parent_scope: Boolean(chkConfirmVisibility.isChecked),
      confirmed_remote_change: Boolean(chkConfirmVisibility.isChecked)
    };
    if (action === 'set') packet.visibility = selEditVisibility.selectedOptionValue;
    await storeValue('catalog_busy', true, false);
    try {
      const result = this.parse(await qCatalogVisibility.run({payload: JSON.stringify(packet)}));
      showAlert(action === 'set'
        ? 'Saved the intended storefront visibility (not yet applied to WooCommerce).'
        : 'Queued the reviewed Woo visibility change; it is pending until the worker reads it back.', 'success');
      await this.loadVisibility();
      await this.loadReadiness();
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
      `${s.abandoned_mappings || 0} abandoned`,
      `Unmapped specs: ${s.unmapped_specs || 0}`,
      `Editorial drift/pending: ${s.editorial_drift_count || 0}`,
      'Authority: ERPNext owns canonical title/descriptions/SEO; WooCommerce owns storefront imagery; MushroomProcess owns physical stock & mappings.'
    ].join(' · ');
  },

  // ---- Specification semantics shared by every view.
  statusLabel(status) {
    if (status === undefined || status === null || status === '' || status === '—') return 'Products only (no lots)';
    if (String(status).startsWith('Unsupported:')) return status + ' (not sellable)';
    return `${status} lots + matching Products`;
  },
  filteredMappings() {
    const q = this.fieldText(inpCatSearch).toLowerCase();
    const status = selCatStatusFilter.selectedOptionValue || 'ALL';
    const provider = selCatProviderFilter.selectedOptionValue || 'ALL';
    const drift = selCatDriftFilter.selectedOptionValue || 'ALL';
    const stock = selCatStockFilter.selectedOptionValue || 'ALL';
    return (this.data().mappings || []).filter(row => {
      if (status !== 'ALL' && row.display_status !== status) return false;
      if (status === 'ALL' && row.display_status === 'abandoned') return false;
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
        String(row.ecommerce_id),
        this.visibilityLabel(this.visibilityFor(row.ecommerce_id)?.intended_visibility),
        this.visibilityFor(row.ecommerce_id)?.visibility_status
      ].join(' ').toLowerCase();
      return hay.includes(q);
    }).map(row => ({
      ecommerce_id: row.ecommerce_id,
      item_name: row.item_name,
      strain_name: row.strain_name || '—',
      size_display: row.size_display || '—',
      lot_status: this.statusLabel(row.lot_status),
      recipe_spec: row.recipe_spec || '—',
      erp_public_title: row.erp_public_title || '—',
      woo_title: row.woo_title || '—',
      external_sku: row.external_sku || '—',
      woo_identity: row.external_variation_id
        ? `#${row.external_product_id} / var #${row.external_variation_id}`
        : (row.external_product_id ? `#${row.external_product_id}` : '—'),
      erp_item_code: row.erp_item_code || '—',
      display_status: row.display_status,
      identity_display: row.identity_verified ? 'Verified' : (row.external_product_id ? 'Unverified' : '—'),
      request_display: row.latest_request ? `${String(row.latest_request.request_kind).replace(/_/g, ' ')}: ${row.latest_request.status}` : '—',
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
    const q = this.fieldText(inpCatSearch).toLowerCase();
    return (this.data().unmapped || []).filter(row => {
      if (!q) return true;
      return [row.item_name, row.item_code, row.strain_name, row.lot_status, row.discovery_status]
        .join(' ').toLowerCase().includes(q);
    }).map(row => ({
      item_id: row.item_id,
      strain_id: row.strain_id || '',
      status_value: row.lot_status || '',
      item_name: row.item_name,
      item_code: row.item_code,
      strain_name: row.strain_name || '—',
      lot_status: this.statusLabel(row.lot_status),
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
  selectedDetail() {
    const m = this.selectedMapping();
    if (!m) return 'Select a mapping row to inspect canonical ERP content, channel links, physical unit drill-down, or lifecycle controls.';
    const parts = [
      `Mapping #${m.ecommerce_id} (${m.display_status}, rev ${m.revision}) · ${m.provider} / ${m.site_key} · ${this.statusLabel(m.lot_status)}` + this.selectionNote(),
      `ERP Item: ${m.erp_item_code || 'unlinked'} · Content: ${m.erp_content_name || 'unlinked'} (${m.erp_publication_status || 'unknown'}) · Identities: ${m.identity_verified ? 'verified' : 'not verified'}`,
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

  // ---- Preview: specification echo, conflicts, progress and staleness.
  editorSpec() {
    const m = this.selectedMapping();
    return {
      item_id: selEditItem.selectedOptionValue || m?.item_id || null,
      strain_id: selEditStrain.selectedOptionValue || null,
      recipe_id: selEditRecipe.selectedOptionValue || null,
      status: selEditStatus.selectedOptionValue || '',
      provider: selEditProvider.selectedOptionValue || 'woocommerce',
      site_key: this.fieldText(inpEditSiteKey, 'danks.store')
    };
  },
  specKey(spec) {
    const s = spec || this.editorSpec();
    return [s.item_id, s.strain_id, s.recipe_id, s.status, s.provider, s.site_key].map(v => String(v ?? '')).join('|');
  },
  previewStale() {
    const p = appsmith.store.catalog_preview;
    return !!p && p.spec_key !== this.specKey();
  },
  previewSummary() {
    if (appsmith.store.catalog_preview_loading) return 'Evaluating the inventory specification…';
    const p = appsmith.store.catalog_preview;
    if (!p) return 'Click Preview Inventory to see the eligible units and conflicts before creating a draft.';
    if (this.previewStale()) return 'The specification changed after the last preview. Preview Inventory again before creating a draft.';
    const spec = p.specification || {};
    const warns = [];
    if ((p.overlapping_active_ids || []).length) warns.push('ACTIVE mapping(s) already sell this pool: ' + p.overlapping_active_ids.join(', '));
    if ((p.overlapping_draft_ids || []).length) warns.push('Draft mapping(s) already cover this specification: ' + p.overlapping_draft_ids.join(', ') + ' (select one instead of creating another)');
    if ((p.duplicate_sku_ids || []).length) warns.push('DUPLICATE SKU on mapping(s): ' + p.duplicate_sku_ids.join(', '));
    if ((p.duplicate_target_ids || []).length) warns.push('DUPLICATE WOO TARGET on mapping(s): ' + p.duplicate_target_ids.join(', '));
    return `Preview of ${spec.item_code || 'item ' + (spec.item_id || '?')}${spec.strain_name ? ' / ' + spec.strain_name : ''} · ${spec.semantics || this.statusLabel(spec.status)}` +
      ` (evaluated ${this.formatTime(p.evaluated_at)}): ${p.eligible_products || 0} eligible Products, ${p.eligible_lots || 0} eligible Lots (${p.gross_eligible || 0} gross). ` +
      (warns.length ? warns.join(' | ') : 'No SKU, target, draft or active pool conflicts detected.');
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
    if (row.discovery_status === 'unsupported_lot_status') {
      return showAlert('These lots have no supported lot status, so they cannot be mapped. Correct the lot status in inventory first.', 'warning');
    }
    await storeValue('catalog_selected_id', 0);
    await removeValue('catalog_preview');
    await removeValue('catalog_readiness');
    await storeValue('catalog_draft_prefill', {
      item_id: row.item_id,
      strain_id: row.strain_id || '',
      status: row.status_value || '',
      name: row.strain_name && row.strain_name !== '—' ? `${row.item_name} — ${row.strain_name}` : row.item_name
    });
    await this.switchView('mappings');
    showAlert('Started a new draft from the selected specification. Preview Inventory, then Create Draft.', 'info');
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
      payload = {action: 'drilldown', item_id: row.item_id, strain_id: row.strain_id || null, status: row.status_value || ''};
    } else {
      const m = this.selectedMapping();
      if (!m) return showAlert('Select a mapping row first.', 'warning');
      payload = {action: 'drilldown', ecommerce_id: m.ecommerce_id};
    }
    const rows = await qCatalogDrilldown.run({payload: JSON.stringify(payload)});
    await storeValue('catalog_drilldown_snapshot', this.parse(rows), false);
    if (!fromUnmapped) await this.loadTaxStatus();
  },

  // ---- New product information with documented defaults.
  suggestedTitle() {
    const m = this.selectedMapping();
    if (!m) return '';
    return m.erp_public_title || [m.item_name, m.strain_name].filter(Boolean).join(' — ');
  },
  // Appsmith Number inputs return numbers (or undefined/'' when empty); text
  // inputs return strings. Normalise every widget value to trimmed text.
  fieldText(widget, fallback = '') {
    const v = widget ? widget.text : undefined;
    if (v === undefined || v === null) return fallback;
    if (typeof v === 'number') return Number.isFinite(v) ? String(v) : 'NaN';
    const t = String(v).trim();
    return t === '' ? fallback : t;
  },
  // missing | invalid | zero | negative | too_precise | positive
  numberState(text, maxDecimals) {
    if (text === '' || text === null || text === undefined) return 'missing';
    if (!/^-?[0-9]+(\.[0-9]+)?$/.test(text)) return 'invalid';
    const n = Number(text);
    if (!Number.isFinite(n)) return 'invalid';
    if (n === 0) return 'zero';
    if (n < 0) return 'negative';
    if (maxDecimals !== undefined && (text.split('.')[1] || '').length > maxDecimals) return 'too_precise';
    return 'positive';
  },
  priceProblem(text) {
    return {
      missing: 'reviewed price',
      invalid: 'price as a plain number (for example 24.00)',
      zero: 'price greater than 0',
      negative: 'price greater than 0',
      too_precise: 'price with at most 2 decimals'
    }[this.numberState(text, 2)] || '';
  },
  weightProblem(text) {
    const state = this.numberState(text);
    if (state === 'missing' || state === 'positive') return '';
    return state === 'invalid' ? 'weight as a plain number of ounces' : 'positive weight';
  },
  productInput() {
    const weight = this.fieldText(inpNewWeightOz);
    return {
      public_title: this.fieldText(inpNewTitle) || this.suggestedTitle(),
      sku: this.fieldText(inpNewSku) || null,
      erp_item_code: this.fieldText(inpNewErpItem) || null,
      uom: this.fieldText(inpNewUom, 'Nos'),
      category: String(selNewItemGroup.selectedOptionValue || '').trim(),
      category_confirmed: Boolean(chkConfirmItemGroup.isChecked),
      price: this.fieldText(inpNewPrice),
      currency: this.fieldText(inpNewCurrency, 'USD').toUpperCase(),
      weight_oz: weight === '' ? null : weight,
      product_type: 'simple'
    };
  },
  isPositiveNumber(value) {
    const n = Number(value);
    return Number.isFinite(n) && n > 0;
  },

  // ---- ERPNext Item Groups: read from the worker's latest read-only snapshot.
  async loadItemGroups() {
    const id = this.selectedMapping()?.ecommerce_id ?? null;
    await storeValue('catalog_item_groups_loading', true, false);
    try {
      const state = this.parse(await qCatalogAction.run({payload: JSON.stringify({action: 'item_groups', ecommerce_id: id})}));
      await storeValue('catalog_item_groups', {...state, ecommerce_id: id, loaded_at: new Date().toISOString()}, false);
      await removeValue('catalog_item_groups_error');
      return state;
    } catch (error) {
      await storeValue('catalog_item_groups_error', 'ERPNext Item Groups are unavailable: ' + (error?.message || String(error)), false);
      return null;
    } finally {
      await removeValue('catalog_item_groups_loading');
    }
  },
  itemGroups() {
    const g = appsmith.store.catalog_item_groups;
    return g && g.available ? g : null;
  },
  itemGroupOptions() {
    const groups = (this.itemGroups()?.groups || []).map(x => ({
      label: x.parent ? `${x.name} (in ${x.parent})` : x.name,
      value: x.name
    }));
    return [{label: groups.length ? 'Choose an ERPNext Item Group' : 'No ERPNext Item Groups loaded', value: ''}].concat(groups);
  },
  suggestedItemGroup() {
    const g = this.itemGroups();
    const m = this.selectedMapping();
    return g && m && g.ecommerce_id === m.ecommerce_id ? (g.suggested || '') : '';
  },
  itemGroupText() {
    if (appsmith.store.catalog_item_groups_loading) return 'ERPNext Item Groups: loading…';
    if (appsmith.store.catalog_item_groups_error) return appsmith.store.catalog_item_groups_error;
    const g = appsmith.store.catalog_item_groups;
    if (!g) return 'ERPNext Item Groups: not loaded yet. Select a draft or click Reload Item Groups.';
    if (!g.available) return 'ERPNext Item Groups: unavailable. ' + (g.message || '');
    const when = this.formatTime(g.observed_at);
    const parts = [`ERPNext Item Groups: ${(g.groups || []).length} leaf groups read from ERPNext ${when}` + (g.observed_by ? ` by ${g.observed_by}` : '') + '.'];
    if (g.stale) parts.push(`STALE (older than ${g.stale_after_hours || 24} h): run the catalog request worker with --refresh-item-groups, then Reload Item Groups.`);
    if (g.suggested) parts.push(`Suggested: ${g.suggested} (${g.suggestion_source}).`);
    parts.push('Confirm the selection before requesting new products.');
    return parts.join(' ');
  },
  createMissing() {
    const r = this.readiness();
    const m = this.selectedMapping();
    const missing = [];
    if (!m) return ['Select or create a draft mapping.'];
    if (r && !r.can_request_creation) {
      if (r.latest_request && ['pending', 'claimed', 'uncertain'].includes(r.latest_request.status)) missing.push('A request is already in progress.');
      else if (m.external_product_id) missing.push('This mapping already has a WooCommerce product; use Link Existing to verify it.');
      else if (m.provider !== 'woocommerce') missing.push('New products are created for WooCommerce mappings only.');
      else missing.push('Only an unlinked draft can request new products.');
      return missing;
    }
    const p = this.productInput();
    if (!p.public_title) missing.push('public title');
    const price = this.priceProblem(p.price);
    if (price) missing.push(price);
    if (!this.itemGroups()) missing.push('ERPNext Item Groups (not loaded)');
    else if (!p.category) missing.push('ERPNext Item Group');
    else if (!(this.itemGroups().groups || []).some(g => g.name === p.category)) missing.push('an ERPNext Item Group from the current list');
    else if (!p.category_confirmed) missing.push('confirmation of the ERPNext Item Group');
    if (!/^[A-Z]{3}$/.test(p.currency)) missing.push('3-letter currency');
    const weight = this.weightProblem(p.weight_oz === null ? '' : p.weight_oz);
    if (weight) missing.push(weight);
    return missing;
  },
  createChecklist() {
    try {
      return this.createChecklistText();
    } catch (error) {
      return 'Create New ERPNext + WooCommerce Products: could not check prerequisites (' + (error?.message || String(error)) + '). Refresh the page; if this persists, report it.';
    }
  },
  createChecklistText() {
    const m = this.selectedMapping();
    if (!m) return 'Create New ERPNext + WooCommerce Products: select or create a draft first.';
    const r = this.readiness();
    const id = r?.identity || {};
    const missing = this.createMissing();
    const head = 'Create New ERPNext + WooCommerce Products · ' +
      `SKU ${this.fieldText(inpNewSku) || id.suggested_sku || '(generated)'} · ERP Item ${this.fieldText(inpNewErpItem) || 'same as SKU'} · ` +
      `Source key ${id.suggested_source_key || id.source_key || '(generated)'} · Title "${this.productInput().public_title || '—'}"`;
    return head + '\n' + (missing.length ? 'Still needed: ' + missing.join(', ') + '.' : 'Ready to request. A simple product is created as a draft; nothing is published or sold.') +
      ' For a variation, create it in WooCommerce and use Link Existing.';
  },
  linkChecklist() {
    const m = this.selectedMapping();
    if (!m) return 'Link Existing Products (separate workflow): select a draft mapping first.';
    const missing = [];
    if (!/^[1-9][0-9]*$/.test(this.fieldText(inpEditWooProductId))) missing.push('numeric Woo product ID');
    if (!this.fieldText(inpEditSku)) missing.push('SKU');
    if (!this.fieldText(inpEditErpItem)) missing.push('ERP Item code');
    const r = this.readiness();
    if (r && !r.can_request_link) missing.push(m.display_status === 'active' ? 'disable the active mapping first' : 'wait for the open request');
    return 'Link Existing Products (separate workflow): entered identities are saved locally, then verified remotely by the catalog worker. ' +
      'If the Woo product has no source key, the worker writes it only when you check the confirmation.\n' +
      (missing.length ? 'Still needed: ' + missing.join(', ') + '.' : 'Ready to save and request verification.');
  },
  draftRequestKey() {
    return appsmith.store.catalog_preview?.request_key || null;
  },

  // ---- Action guards: buttons stay unavailable until their prerequisites pass.
  issue(action) {
    try {
      return this.issueText(action);
    } catch (error) {
      return 'Could not check prerequisites: ' + (error?.message || String(error));
    }
  },
  issueText(action) {
    if (this.loading()) return 'Wait for the active catalog request to complete.';
    const m = this.selectedMapping();
    const r = this.readiness();
    const reason = this.fieldText(inpCatReason);
    if (action === 'preview') {
      return selEditItem.selectedOptionValue ? '' : 'Select an inventory item.';
    }
    if (action === 'create_draft') {
      if (!selEditItem.selectedOptionValue) return 'Select an inventory item.';
      const p = appsmith.store.catalog_preview;
      if (!p) return 'Preview Inventory first.';
      if (this.previewStale()) return 'The specification changed; Preview Inventory again.';
      if ((p.overlapping_draft_ids || []).length && !chkAllowDuplicateDraft.isChecked) {
        return `Draft mapping(s) ${p.overlapping_draft_ids.join(', ')} already cover this specification. Select it, or check "Create another draft" and enter a reason.`;
      }
      if ((p.overlapping_draft_ids || []).length && !reason) return 'Enter a reason for creating another draft.';
      return '';
    }
    if (!m) return 'Select an existing mapping row first.';
    if (m.display_status === 'abandoned') return 'This draft was abandoned; it is kept only for audit history.';
    if (action === 'update_draft') {
      return m.display_status === 'active' ? 'Disable the active mapping before editing its identity.' : '';
    }
    if (action === 'request_link_verification') {
      const missing = this.linkChecklist().split('\n')[1];
      return missing.startsWith('Still needed') ? missing : '';
    }
    if (action === 'request_creation') {
      if (!r) return 'Wait for readiness to load.';
      const missing = this.createMissing();
      return missing.length ? 'Still needed: ' + missing.join(', ') + '.' : '';
    }
    if (action === 'abandon_draft') {
      if (!r) return 'Wait for readiness to load.';
      if (!r.can_abandon) return 'Only a draft (or a disabled mapping) that never reached ERPNext or WooCommerce, without open requests, a pending shutdown or order history, can be abandoned.';
      if (reason.length < 10) return 'Enter a reason of at least 10 characters (for example, "Duplicate of mapping #87").';
      return chkConfirmAbandon.isChecked ? '' : 'Confirm that this draft should be abandoned.';
    }
    if (action === 'reconcile_local_disable') {
      if (!r) return 'Wait for readiness to load.';
      if (!r.can_reconcile_local_disable) {
        return r.stage === 'disable_pending'
          ? 'This mapping may exist in WooCommerce; the stock worker must confirm its shutdown.'
          : 'Only a disabled mapping with a stale shutdown that never reached WooCommerce can be cleared.';
      }
      if (reason.length < 10) return 'Enter a reason of at least 10 characters.';
      return chkConfirmLocalOnly.isChecked ? '' : 'Confirm that this mapping never reached ERPNext or WooCommerce.';
    }
    if (action === 'retry_request' || action === 'cancel_request') {
      const q = r?.latest_request;
      if (!q) return 'There is no request to ' + (action === 'retry_request' ? 'retry.' : 'cancel.');
      if (action === 'retry_request' && !['failed', 'cancelled'].includes(q.status)) return 'Only a failed or cancelled request can be retried.';
      if (action === 'cancel_request') {
        if (q.status === 'uncertain' && r.stage === 'request_needs_review') {
          if (!chkConfirmRemoteReviewed.isChecked) return 'Check ERPNext and WooCommerce for the reserved SKU and source key, then confirm.';
        } else if (q.status === 'uncertain') {
          return 'The worker is still reconciling this request; run it again instead of cancelling.';
        } else if (q.status !== 'pending') {
          return 'Only a request that the worker has not claimed can be cancelled.';
        }
      }
      return reason ? '' : 'Enter an operator review reason.';
    }
    if (['activate', 'disable', 'reenable'].includes(action)) {
      if (action === 'reenable' && m.lifecycle_state !== 'disabled') return 'Only disabled mappings can be re-enabled.';
      if (action === 'activate' && m.lifecycle_state === 'active') return 'This mapping is already active.';
      if (action === 'activate' && m.lifecycle_state === 'disabled') return 'Use Re-enable for a disabled mapping.';
      if (action !== 'disable') {
        if (!r) return 'Wait for readiness to load.';
        if (!r.ready_to_activate) {
          return 'Not ready: ' + ((r.blockers || []).map(b => b.message).join(' | ') || this.stageLabel(r.stage));
        }
      }
      if (action === 'disable' && !['active'].includes(m.lifecycle_state)) return 'Only an active mapping can be disabled.';
      if (!chkConfirmLiveImpact.isChecked) return 'Confirm live inventory availability impact first.';
      if (!reason) return 'Enter an operator review reason.';
      return '';
    }
    if (['pause_sync', 'resume_sync'].includes(action)) {
      if (m.lifecycle_state !== 'active') return 'Only active mappings can pause or resume sync.';
      return reason ? '' : 'Enter a reason to pause or resume sync.';
    }
    return '';
  },
  outcomeMessage(action, result) {
    if (action === 'create_draft') {
      return result.duplicate
        ? `Draft #${result.ecommerce_id} already existed for this request; it is now selected (no duplicate was created).`
        : `Created local draft #${result.ecommerce_id} and selected it. Next: enter product information or link existing products.`;
    }
    if (action === 'request_creation') {
      return result.duplicate
        ? 'A creation request is already open for this draft; nothing new was queued.'
        : `Queued creation request ${result.request_id} (SKU ${result.sku}, Item Group ${result.item_group || 'as entered'}). Nothing is created remotely until the catalog request worker runs; then Refresh.`;
    }
    if (action === 'request_link_verification') {
      return result.duplicate
        ? 'A verification request is already open for this draft; nothing new was queued.'
        : 'Saved locally. Remote verification is queued but NOT yet complete: run the catalog request worker, then Refresh.';
    }
    if (action === 'retry_request') return `Queued attempt ${result.attempt} with the same reserved identities. Run the catalog request worker, then Refresh.`;
    if (action === 'cancel_request') return 'Cancelled the pending request.';
    if (action === 'abandon_draft') return `Abandoned draft #${result.ecommerce_id}; its history is retained.`;
    if (action === 'reconcile_local_disable') {
      return `Cleared the stale shutdown of mapping #${result.ecommerce_id}; cancelled ${(result.cancelled_requests || []).length} never-claimed shutdown request(s). The change and its evidence are in the mapping history.`;
    }
    if (action === 'disable' && result.local_only) return 'Disabled locally. This mapping never reached WooCommerce, so no remote shutdown is needed.';
    if (action === 'update_draft') return 'Saved the draft locally. Changed identities must be verified again before activation.';
    if (action === 'activate' || action === 'reenable') return 'Activated. Stock now synchronizes through the existing publication.';
    return `Saved ${action.replace(/_/g, ' ')}.`;
  },
  buildPacket(action) {
    const m = this.selectedMapping();
    const r = this.readiness();
    const packet = {
      action,
      reason: this.fieldText(inpCatReason),
      confirmed_live_impact: Boolean(chkConfirmLiveImpact.isChecked)
    };
    if (action === 'preview' || action === 'create_draft' || action === 'update_draft') {
      Object.assign(packet, this.editorSpec());
      if (action === 'create_draft') {
        packet.request_key = this.draftRequestKey();
        packet.name = appsmith.store.catalog_draft_prefill?.name || null;
        if ((appsmith.store.catalog_preview?.overlapping_draft_ids || []).length) packet.allow_duplicate_specification = true;
      }
    }
    if (action === 'update_draft' || action === 'request_link_verification') {
      Object.assign(packet, {
        external_sku: this.fieldText(inpEditSku) || null,
        external_product_id: this.fieldText(inpEditWooProductId) || null,
        external_variation_id: this.fieldText(inpEditWooVariationId) || null,
        erp_item_code: this.fieldText(inpEditErpItem) || null,
        source_key: this.fieldText(inpEditSourceKey) || null
      });
    }
    if (m && !['preview', 'create_draft', 'retry_request', 'cancel_request'].includes(action)) {
      packet.ecommerce_id = m.ecommerce_id;
      packet.expected_revision = m.revision;
    }
    if (action === 'retry_request' || action === 'cancel_request') {
      packet.request_id = r.latest_request.request_id;
      packet.expected_revision = m.revision;
    }
    if (action === 'abandon_draft') packet.confirm_abandon = Boolean(chkConfirmAbandon.isChecked);
    if (action === 'cancel_request') packet.confirm_remote_reviewed = Boolean(chkConfirmRemoteReviewed.isChecked);
    if (action === 'request_link_verification') packet.confirm_source_key_write = Boolean(chkConfirmSourceKeyWrite.isChecked);
    if (action === 'reconcile_local_disable') packet.confirm_local_only = Boolean(chkConfirmLocalOnly.isChecked);
    if (action === 'request_creation') packet.product = this.productInput();
    return packet;
  },

  // ---- Request feedback: kept per mapping until the next submission.
  async recordFeedback(action, kind, message, extra = {}) {
    const id = extra.ecommerce_id ?? this.selectedMapping()?.ecommerce_id ?? null;
    await storeValue('catalog_request_feedback', {
      action, kind, message, ecommerce_id: id, at: new Date().toISOString(), ...extra
    });
  },
  requestStatusText(q) {
    if (!q) return '';
    const id = `${String(q.request_kind || 'request').replace(/_/g, ' ')} ${q.request_id} (attempt ${q.attempt || 1})`;
    const when = t => (t ? this.formatTime(t) : '');
    const text = {
      pending: `Queued: ${id}, requested ${when(q.created_at)}${q.requested_by ? ' by ' + q.requested_by : ''}. Waiting for the catalog request worker (it does not run automatically).`,
      claimed: `Processing: ${id}, claimed by the catalog worker ${when(q.claimed_at)}. Refresh shortly.`,
      completed: `Completed: ${id} ${when(q.completed_at)}. Review the remote identities and readiness below.`,
      uncertain: `Remote outcome uncertain: ${id}${q.error ? ' · ' + q.error : ''}. The worker reconciles by SKU and source key (${q.reconcile_attempts || 0} of 5 attempts); do not resubmit.`,
      failed: `Failed: ${id}${q.error ? ' · ' + q.error : ''}. Correct the product information, then Retry Failed Request or Abandon Draft.`,
      cancelled: `Cancelled: ${id}${q.error ? ' · ' + q.error : ''}.`
    }[q.status];
    return text || `${id}: ${q.status}`;
  },
  requestFeedbackText() {
    const m = this.selectedMapping();
    if (!m) return 'Request status: select a draft mapping.';
    const lines = [];
    const f = appsmith.store.catalog_request_feedback;
    if (f && f.ecommerce_id === m.ecommerce_id && ['request_creation', 'request_link_verification', 'retry_request', 'cancel_request'].includes(f.action)) {
      const label = {validation: 'Not submitted', submission_failed: 'Submission failed', submitted: 'Submitted', duplicate: 'Already open'}[f.kind] || f.kind;
      lines.push(`Last submission (${this.formatTime(f.at)}): ${label}: ${f.message}`);
    }
    const r = this.readiness();
    if (r?.latest_request) lines.push('Request status: ' + this.requestStatusText(r.latest_request));
    else if (r) lines.push('Request status: no creation or link request for this mapping yet.');
    if (r?.shutdown_request && r.shutdown_request.status === 'pending') {
      lines.push(`Remote shutdown request ${r.shutdown_request.request_id}: pending since ${this.formatTime(r.shutdown_request.created_at)}.`);
    }
    return lines.join('\n');
  },

  async run(action) {
    // Validation and payload construction are inside the handler's error
    // handling, so an unexpected value is reported instead of failing silently.
    let packet;
    try {
      const problem = this.issue(action);
      if (problem) {
        await this.recordFeedback(action, 'validation', problem);
        showAlert(problem, 'warning');
        return undefined;
      }
      packet = this.buildPacket(action);
    } catch (error) {
      const message = 'Could not prepare the request: ' + (error?.message || String(error));
      await this.recordFeedback(action, 'submission_failed', message);
      showAlert(message, 'error');
      return undefined;
    }
    await storeValue('catalog_busy', true, false);
    if (action === 'preview') await storeValue('catalog_preview_loading', true, false);
    try {
      const result = this.parse(await qCatalogAction.run({payload: JSON.stringify(packet)}));
      if (action === 'preview') {
        const key = 'draft-' + Date.now().toString(36) + '-' + Math.random().toString(36).slice(2, 10);
        await storeValue('catalog_preview', {...result, spec_key: this.specKey(), request_key: key});
        return result;
      }
      const message = this.outcomeMessage(action, result);
      await this.recordFeedback(action, result.duplicate ? 'duplicate' : 'submitted', message,
        {request_id: result.request_id || null, status: result.status || null,
         ecommerce_id: result.ecommerce_id ?? packet.ecommerce_id ?? null});
      showAlert(message, result.duplicate ? 'info' : 'success');
      if (action === 'create_draft') {
        await storeValue('catalog_selected_id', Number(result.ecommerce_id));
        await removeValue('catalog_preview');
        await removeValue('catalog_draft_prefill');
        await resetWidget('chkAllowDuplicateDraft', true);
      }
      await this.refresh(true);
      if (this.selectedMapping()) await this.loadDrilldown(false);
      await resetWidget('chkConfirmLiveImpact', true);
      await resetWidget('chkConfirmAbandon', true);
      await resetWidget('chkConfirmRemoteReviewed', true);
      await resetWidget('chkConfirmSourceKeyWrite', true);
      await resetWidget('chkConfirmLocalOnly', true);
      await resetWidget('chkConfirmItemGroup', true);
      await resetWidget('inpCatReason', true);
      return result;
    } catch (error) {
      const message = error?.message || String(error);
      await this.recordFeedback(action, 'submission_failed', message, {ecommerce_id: packet.ecommerce_id ?? null});
      showAlert(message, 'error');
      // The mapping may have changed (for example, a stale revision); reload it, keeping the selection.
      try { await this.refresh(true); } catch (_) { /* the list error is shown separately */ }
      return undefined;
    } finally {
      await removeValue('catalog_busy');
      await removeValue('catalog_preview_loading');
    }
  }
};
