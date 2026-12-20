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
    const parsed = await this.refresh(true);
    await this.startAutoRefresh(false);
    return parsed;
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
    await this.startAutoRefresh(true);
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

  // ---- Automatic processing (MushroomProcess 099): n8n runs every request; the page only reports.
  automation() {
    return this.readiness()?.automation || {
      requests: null,
      metadata: appsmith.store.catalog_item_groups?.refresh?.automation || null
    };
  },
  automationText() {
    const a = this.automation();
    const parts = [];
    if (a.requests) parts.push(a.requests.label);
    else parts.push(this.selectedMapping() ? 'Automatic request processing: refresh to check.' : 'Automatic request processing: select a mapping to see its requests.');
    if (a.metadata && a.metadata.state !== 'active') parts.push(a.metadata.label);
    const auto = appsmith.store.catalog_auto_refresh;
    if (auto?.running) parts.push(`Status refreshes every 15 seconds while a request is outstanding (until ${this.formatTime(new Date(auto.until).toISOString())}).`);
    else if (auto?.stopped) parts.push('Automatic status refresh stopped after 10 minutes; choose Refresh Status to check again.');
    return parts.join(' · ');
  },
  outstandingRequests() {
    const list = [...(this.readiness()?.outstanding_requests || [])];
    if (appsmith.store.catalog_item_groups?.refresh?.request?.progress?.outstanding) list.push('item_groups');
    return list;
  },
  async refreshStatus(quiet = false) {
    // Reloads the list, readiness, visibility and Item Groups; the selected mapping is kept by ID.
    // refresh() never starts polling itself, so the interval callback cannot form a dependency cycle.
    try {
      await this.refresh(true);
      if (this.selectedMapping()) await this.loadDrilldown(false);
    } catch (error) {
      if (!quiet) showAlert('Could not refresh: ' + (error?.message || String(error)), 'error');
    }
    if (!quiet) await this.startAutoRefresh(true);
  },
  async startAutoRefresh(force) {
    const state = appsmith.store.catalog_auto_refresh;
    if (!this.outstandingRequests().length) {
      if (state?.running) await this.stopAutoRefresh(false);
      return false;
    }
    if (state?.running && Date.now() < state.until) return true;
    if (state?.stopped && !force) return false;
    await storeValue('catalog_auto_refresh', {running: true, until: Date.now() + 10 * 60 * 1000}, false);
    setInterval(() => CatalogMapping.autoRefreshTick(), 15000, 'catalogAutoRefresh');
    return true;
  },
  async autoRefreshTick() {
    const state = appsmith.store.catalog_auto_refresh;
    if (!state?.running) return clearInterval('catalogAutoRefresh');
    if (Date.now() >= state.until) return this.stopAutoRefresh(true);
    if (appsmith.store.catalog_busy || appsmith.store.catalog_list_loading) return undefined;
    try { await this.refresh(true); } catch (_) { /* the list error is shown on the page */ }
    if (!this.outstandingRequests().length) await this.stopAutoRefresh(false);
    return undefined;
  },
  async stopAutoRefresh(expired) {
    clearInterval('catalogAutoRefresh');
    if (expired) await storeValue('catalog_auto_refresh', {stopped: true}, false);
    else await removeValue('catalog_auto_refresh');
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
      request_queued: 'Request queued for automatic processing',
      request_processing: 'Request processing',
      request_uncertain: 'Outcome uncertain; automatic reconciliation scheduled',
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
    if (appsmith.store.catalog_preview && !this.previewStale()) return 3;
    return appsmith.store.catalog_draft_prefill ? 2 : 1;
  },
  workflowMark(state) {
    return {done: '✓', pending: '○', in_progress: '…', attention: '!', blocking: '✗', advisory: '⚠',
      ready: '▶', ready_with_advisories: '▶'}[state] || '○';
  },
  workflowText() {
    if (!this.selectedMapping()) {
      const steps = ['Specification', 'Preview inventory', 'Create local draft'];
      const current = this.workflowStep();
      return 'New product: ' + steps.map((s, i) => (i + 1 < current ? '✓ ' : (i + 1 === current ? '▶ ' : '')) + s).join(' · ');
    }
    const r = this.readiness();
    if (!r) return 'Product workflow: refresh to check readiness.';
    if (!(r.workflow || []).length) return 'Product workflow: ' + this.stageLabel(r.stage);
    return 'Product workflow (✓ done · ▶ ready · ⚠ advisory · ! needs attention · ✗ blocking · ○ outstanding)\n' +
      r.workflow.map(s => `${this.workflowMark(s.state)} ${s.label}: ${s.detail}`).join('\n');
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
    const requests = r.requests || {};
    const shown = ['creation', 'link', 'publication', 'visibility'].filter(k => requests[k]);
    shown.forEach(k => {
      const q = requests[k];
      lines.push(`${q.label}: attempt ${q.attempt || 1} · ${q.progress?.label || q.status}` +
        (q.error && !q.progress ? ` · ${q.error}` : ''));
    });
    if (!shown.length && r.latest_request) {
      const q = r.latest_request;
      lines.push(`Latest request: ${String(q.request_kind).replace(/_/g, ' ')} attempt ${q.attempt || 1} · ${q.status}` +
        (q.reconcile_only ? ' (reconcile only)' : '') + (q.error ? ` · ${q.error}` : ''));
    }
    if ((r.blockers || []).length) {
      lines.push('Blocking activation: ' + r.blockers.map(b => b.message).join(' | '));
    } else if (r.ready_to_activate) {
      lines.push('Activation safeguards pass. Activation starts stock synchronization; it does not publish the product.');
    }
    const advisory = r.activation?.advisory || r.warnings || [];
    if (advisory.length) lines.push('Advisory (acknowledge when activating): ' + advisory.map(w => w.message).join(' | '));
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
    const q = this.readiness()?.requests?.visibility;
    if (q && ['pending', 'claimed', 'uncertain'].includes(q.status)) {
      parts.push(`Visibility change to ${this.visibilityLabel(q.visibility)}: ${q.progress?.label || q.status}` +
        (q.error && q.status === 'uncertain' ? ` (${q.error})` : ''));
    } else if (v.open_request?.error) {
      parts.push(`Last change: ${v.open_request.error}`);
    }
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
        : 'Queued the reviewed Woo visibility change. Automatic processing applies it and reads it back, usually within a minute.', 'success');
      await this.loadVisibility();
      await this.loadReadiness();
      if (action !== 'set') await this.startAutoRefresh(true);
      await resetWidget('chkConfirmVisibility', true);
      await resetWidget('inpCatReason', true);
      return result;
    } catch (error) {
      showAlert(error?.message || String(error), 'error');
    } finally {
      await removeValue('catalog_busy');
    }
  },
  visibilityCancelIssue() {
    if (this.loading()) return 'Wait for the active catalog request to complete.';
    if (!this.selectedMapping()) return 'Select an existing mapping row first.';
    const q = this.readiness()?.requests?.visibility;
    if (!q || !['pending', 'claimed', 'uncertain'].includes(q.status)) return 'There is no queued or stopped visibility change to cancel.';
    if (q.status === 'claimed') return 'The visibility change is being applied now; wait for it to finish.';
    if (q.status === 'uncertain' && !q.needs_review) {
      return `Automatic reconciliation is still in progress (attempt ${(q.reconcile_attempts || 0) + 1} of 5); wait for it to finish or stop.`;
    }
    if (q.needs_review && !chkConfirmVisRemoteReviewed.isChecked) {
      return 'Check the product\'s catalog visibility in WooCommerce, then confirm that you checked it.';
    }
    return this.fieldText(inpCatReason).length < 5 ? 'Enter a reason of at least 5 characters.' : '';
  },
  async cancelVisibilityRequest() {
    const problem = this.visibilityCancelIssue();
    if (problem) return showAlert(problem, 'warning');
    const m = this.selectedMapping();
    await storeValue('catalog_busy', true, false);
    try {
      const result = this.parse(await qCatalogAction.run({payload: JSON.stringify({
        action: 'cancel_visibility_request', ecommerce_id: m.ecommerce_id, reason: this.fieldText(inpCatReason),
        confirm_remote_reviewed: Boolean(chkConfirmVisRemoteReviewed.isChecked)
      })}));
      showAlert('Cancelled the visibility change. Save and apply a new one if needed.', 'success');
      await this.loadVisibility();
      await this.loadReadiness();
      await resetWidget('chkConfirmVisRemoteReviewed', true);
      await resetWidget('inpCatReason', true);
      return result;
    } catch (error) {
      showAlert(error?.message || String(error), 'error');
      await this.loadReadiness();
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
    const url = kind === 'woo_preview_url' ? this.readiness()?.storefront?.preview_url : m?.links?.[kind];
    if (!url) return showAlert('No verified trusted URL available for ' + kind + '.', 'warning');
    return navigateTo(url, {}, 'NEW_WINDOW');
  },
  // A draft's public page returns "not found". Offer the WooCommerce preview
  // (requires a signed-in WooCommerce administrator) until publication is verified.
  publicPageIssue() {
    const m = this.selectedMapping();
    if (!m?.links?.woo_public_url) return 'No verified WooCommerce product.';
    const r = this.readiness();
    if (!r) return 'Wait for readiness to load.';
    return r.storefront?.public_url_issue || '';
  },
  previewIssue() {
    const r = this.readiness();
    if (!r) return 'Wait for readiness to load.';
    if (r.storefront?.published) return 'The product is published; use Public Product Page.';
    return r.storefront?.preview_url ? '' : 'No verified WooCommerce product to preview.';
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
      catalog_visibility: String(selNewVisibility.selectedOptionValue || '') || null,
      product_type: 'simple'
    };
  },
  isPositiveNumber(value) {
    const n = Number(value);
    return Number.isFinite(n) && n > 0;
  },

  // ---- ERPNext Item Groups: a read-only snapshot refreshed automatically (every 12 h) or on request.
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
    if (!g) return 'ERPNext Item Groups: not loaded yet. Choose Refresh Status.';
    const refresh = this.itemGroupRefreshText(g.refresh);
    if (!g.available) return ['ERPNext Item Groups: unavailable. ' + (g.message || ''), refresh].filter(Boolean).join(' ');
    const when = this.formatTime(g.observed_at);
    const parts = [`ERPNext Item Groups: ${(g.groups || []).length} leaf groups, last refreshed from ERPNext ${when}` + (g.observed_by ? ` by ${g.observed_by}` : '') + '.'];
    if (g.stale) parts.push(`STALE (older than ${g.stale_after_hours || 24} h): choose Refresh Item Groups.`);
    if (refresh) parts.push(refresh);
    if (g.suggested) parts.push(`Suggested: ${g.suggested} (${g.suggestion_source}).`);
    parts.push('Confirm the selection before requesting new products.');
    return parts.join(' ');
  },
  itemGroupRefreshText(state) {
    if (!state) return '';
    const parts = [];
    const q = state.request;
    if (q?.progress?.outstanding) parts.push(`Refresh ${q.trigger === 'operator' ? 'requested' + (q.requested_by ? ' by ' + q.requested_by : '') : 'scheduled'}: ${q.progress.label}`);
    if (state.last_failure) parts.push(`Last refresh failed ${this.formatTime(state.last_failure.failed_at)}: ${state.last_failure.error || 'no detail'}. The previous list stays in use; choose Refresh Item Groups to try again.`);
    if (state.automation && state.automation.state !== 'active') parts.push(state.automation.label);
    return parts.join(' ');
  },
  itemGroupRefreshIssue() {
    if (appsmith.store.catalog_busy) return 'Wait for the active catalog request to complete.';
    const q = appsmith.store.catalog_item_groups?.refresh?.request;
    return q?.progress?.outstanding ? 'An Item Group refresh is already queued.' : '';
  },
  async requestItemGroupRefresh() {
    const problem = this.itemGroupRefreshIssue();
    if (problem) return showAlert(problem, 'info');
    const m = this.selectedMapping();
    await storeValue('catalog_busy', true, false);
    try {
      const result = this.parse(await qCatalogAction.run({payload: JSON.stringify({
        action: 'request_item_group_refresh', ecommerce_id: m?.ecommerce_id ?? null,
        reason: 'Requested from Inventory & Commerce Mapping'
      })}));
      showAlert(result.duplicate ? 'An Item Group refresh is already queued.'
        : 'Requested an Item Group refresh from ERPNext. It runs within about five minutes; the list updates here.', 'success');
      await this.loadItemGroups();
      await this.startAutoRefresh(true);
      return result;
    } catch (error) {
      showAlert(error?.message || String(error), 'error');
    } finally {
      await removeValue('catalog_busy');
    }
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
    if (!p.catalog_visibility) missing.push('intended storefront visibility');
    const declared = this.selectedVisibility()?.intended_visibility;
    if (declared && p.catalog_visibility && declared !== p.catalog_visibility) {
      missing.push(`visibility ${declared} (already declared for this mapping)`);
    }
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
    return head + '\n' + (missing.length ? 'Still needed: ' + missing.join(', ') + '.' : 'Ready to request. A simple product is created as a draft with the chosen visibility (declared now, with your name); nothing is published or sold.') +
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
    return 'Link Existing Products (separate workflow): entered identities are saved locally, then verified remotely by automatic processing. ' +
      'If the Woo product has no source key, it is written only when you check the confirmation.\n' +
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
          ? 'This mapping may exist in WooCommerce; stock publication confirms its shutdown automatically.'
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
          return `Automatic reconciliation is still in progress for this request (attempt ${(q.reconcile_attempts || 0) + 1} of 5); wait for it to finish or stop before cancelling.`;
        } else if (q.status !== 'pending') {
          return 'Only a request that is still queued can be cancelled.';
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
        if ((r.activation?.acknowledgement_required || []).length && !chkAckAdvisories.isChecked) {
          return 'Review and acknowledge the advisory items first: ' + this.advisoryText();
        }
      }
      if (action === 'disable' && !['active'].includes(m.lifecycle_state)) return 'Only an active mapping can be disabled.';
      if (!chkConfirmLiveImpact.isChecked) return 'Confirm live inventory availability impact first.';
      if (!reason) return 'Enter an operator review reason.';
      return '';
    }
    if (action === 'request_publication' || action === 'request_editorial_check' || action === 'cancel_publication') {
      return this.publicationIssue(action);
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
        : `Queued creation request ${result.request_id} (SKU ${result.sku}, Item Group ${result.item_group || 'as entered'}). Automatic processing creates the ERPNext and WooCommerce drafts, usually within a minute; this page updates while it runs.`;
    }
    if (action === 'request_link_verification') {
      if (result.unchanged) return 'These identities are already verified; nothing was changed or queued.';
      return result.duplicate
        ? 'A verification request is already open for this draft; nothing new was queued.'
        : 'Saved locally. Remote verification is queued and NOT yet complete; automatic processing verifies it, usually within a minute.';
    }
    if (action === 'request_publication') {
      return result.duplicate
        ? 'A publication request is already open; nothing new was queued.'
        : 'Queued the reviewed publication. WooCommerce is unchanged until automatic processing publishes and reads it back, usually within a minute. The mapping is not activated.';
    }
    if (action === 'request_editorial_check') {
      return result.duplicate ? 'An editorial check is already open.' : 'Queued a read-only editorial check; automatic processing records the comparison, usually within a minute.';
    }
    if (action === 'cancel_publication') return 'Cancelled the pending publication or editorial check.';
    if (action === 'retry_request') return `Queued attempt ${result.attempt} with the same reserved identities; automatic processing runs it, usually within a minute.`;
    if (action === 'cancel_request') return 'Cancelled the pending request.';
    if (action === 'abandon_draft') return `Abandoned draft #${result.ecommerce_id}; its history is retained.`;
    if (action === 'reconcile_local_disable') {
      return `Cleared the stale shutdown of mapping #${result.ecommerce_id}; cancelled ${(result.cancelled_requests || []).length} never-claimed shutdown request(s). The change and its evidence are in the mapping history.`;
    }
    if (action === 'disable' && result.local_only) return 'Disabled locally. This mapping never reached WooCommerce, so no remote shutdown is needed.';
    if (action === 'update_draft') return 'Saved the draft locally. Changed identities must be verified again before activation.';
    if (action === 'activate' || action === 'reenable') {
      return 'Activated. Stock now synchronizes through the existing stock publication' +
        (this.readiness()?.storefront?.published ? '.' : '; the product is not published, so it is not yet purchasable.');
    }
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
    if (action === 'activate' || action === 'reenable') {
      packet.acknowledged_warnings = chkAckAdvisories.isChecked ? (r?.activation?.acknowledgement_required || []) : [];
    }
    if (action === 'request_publication' || action === 'request_editorial_check' || action === 'cancel_publication') {
      packet.reason = this.fieldText(inpPubReason);
      packet.confirm_publication = Boolean(chkConfirmPublication.isChecked);
      packet.confirm_remote_reviewed = Boolean(chkConfirmPubRemoteReviewed.isChecked);
    }
    return packet;
  },

  // ---- Activation advisories: shown and acknowledged, never silently ignored.
  advisoryText() {
    const r = this.readiness();
    const items = r?.activation?.advisory || [];
    return items.length ? items.map(a => a.message).join(' | ') : 'None.';
  },
  advisorySummary() {
    const r = this.readiness();
    if (!r) return 'Activation advisories: select a mapping.';
    const blocking = r.activation?.blocking || r.blockers || [];
    const parts = [];
    if (blocking.length) parts.push('Blocking (must be resolved): ' + blocking.map(b => b.message).join(' | '));
    parts.push('Advisory (acknowledge to activate): ' + this.advisoryText());
    return parts.join('\n');
  },

  // ---- Reviewed storefront publication (separate from activation).
  publicationText() {
    const m = this.selectedMapping();
    if (!m) return 'Select a mapping to review its storefront publication.';
    const r = this.readiness();
    if (!r?.publication) return 'Refresh to check publication readiness.';
    const p = r.publication;
    const lines = [
      `ERPNext content: ${p.erp_publication_status || 'unknown'} · WooCommerce: ${p.woo_status || 'not verified'} · Editorial: ${p.editorial_drift_status || 'unknown'} · Storefront: ${r.storefront?.detail || ''}`,
      'Edit title, descriptions and SEO in ERPNext (Item > Commerce > Edit Commerce Content) and set its status to Published there. ' +
        'Edit images and page layout in Woo Admin. Price and tax stay under their ERPNext reviews.'
    ];
    if ((p.blocking || []).length) lines.push('Before publication: ' + p.blocking.map(b => b.message).join(' | '));
    const q = r.requests?.publication;
    if (q?.needs_review) {
      lines.push(`${q.label} ${q.request_id}: reconciliation stopped after ${q.reconcile_attempts} attempts` +
        (q.error ? ` (${q.error})` : '') + '. Check the product in WooCommerce, confirm below and cancel the request; then request again if needed.');
    } else if (q) {
      lines.push(this.requestStatusText(q));
    }
    const o = p.observation;
    if (o) {
      lines.push(`Last readback ${this.formatTime(o.observed_at)}: price ERPNext ${o.erp_price || '—'} / Woo ${o.woo_price || '—'}` +
        ` (${o.price_matches ? 'matches' : 'differs'}) · visibility ${o.catalog_visibility || '—'}` +
        ((o.changed_fields || []).length ? ` · differs on ${o.changed_fields.join(', ')}` : ''));
    }
    return lines.join('\n');
  },
  publicationIssue(action) {
    const m = this.selectedMapping();
    const r = this.readiness();
    if (!r?.publication) return 'Wait for readiness to load.';
    const q = r.requests?.publication;
    const open = q && ['pending', 'claimed', 'uncertain'].includes(q.status);
    if (action === 'cancel_publication') {
      if (q?.needs_review) {
        return chkConfirmPubRemoteReviewed.isChecked ? '' : 'Check the product in WooCommerce, then confirm that you reviewed it.';
      }
      if (q?.status !== 'pending') return 'Only a publication or editorial check that is still queued can be cancelled.';
      return '';
    }
    if (action === 'request_editorial_check') {
      if (open) return `A ${q.label} request is already ${q.status}.`;
      return r.publication.can_check ? '' : 'Verify the product identities first.';
    }
    if (m.display_status === 'abandoned') return 'This draft was abandoned.';
    if (open) return `A ${q.label} request is already ${q.status}.`;
    if (!r.publication.can_request) {
      return 'Not available: ' + ((r.publication.blocking || []).map(b => b.message).join(' | ') || 'already published.');
    }
    if (this.fieldText(inpPubReason).length < 10) return 'Enter a publication review reason of at least 10 characters.';
    return chkConfirmPublication.isChecked ? '' : 'Confirm that the content, SEO, price, tax and visibility were reviewed.';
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
    if (q.progress) {
      const id = `${q.label || String(q.request_kind || 'request').replace(/_/g, ' ')} ${q.request_id} (attempt ${q.attempt || 1})`;
      const when = q.completed_at || q.claimed_at || q.created_at;
      return `${id}: ${q.progress.label}${when ? ' · ' + this.formatTime(when) : ''}` +
        (q.error && q.progress.state === 'retry_scheduled' ? ` · ${q.error}` : '');
    }
    const id = `${q.label || String(q.request_kind || 'request').replace(/_/g, ' ')} ${q.request_id} (attempt ${q.attempt || 1})`;
    const when = t => (t ? this.formatTime(t) : '');
    const text = {
      pending: `Queued: ${id}, requested ${when(q.created_at)}${q.requested_by ? ' by ' + q.requested_by : ''}.`,
      claimed: `Processing: ${id}, started ${when(q.claimed_at)}.`,
      completed: `Completed: ${id} ${when(q.completed_at)}. Review the remote identities and readiness below.`,
      uncertain: `Remote outcome uncertain: ${id}${q.error ? ' · ' + q.error : ''}. Automatic reconciliation checks by SKU and source key (${q.reconcile_attempts || 0} of 5 attempts); do not resubmit.`,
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
    if (f && f.ecommerce_id === m.ecommerce_id && ['request_creation', 'request_link_verification', 'retry_request', 'cancel_request',
      'request_publication', 'request_editorial_check', 'cancel_publication'].includes(f.action)) {
      const label = {validation: 'Not submitted', submission_failed: 'Submission failed', submitted: 'Submitted', duplicate: 'Already open'}[f.kind] || f.kind;
      lines.push(`Last submission (${this.formatTime(f.at)}): ${label}: ${f.message}`);
    }
    const r = this.readiness();
    const latest = r?.latest_request
      ? (Object.values(r.requests || {}).find(q => q?.request_id === r.latest_request.request_id) || r.latest_request) : null;
    if (latest) lines.push('Request status: ' + this.requestStatusText(latest));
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
      await this.startAutoRefresh(true);
      await resetWidget('chkConfirmLiveImpact', true);
      await resetWidget('chkConfirmAbandon', true);
      await resetWidget('chkConfirmRemoteReviewed', true);
      await resetWidget('chkConfirmSourceKeyWrite', true);
      await resetWidget('chkConfirmLocalOnly', true);
      await resetWidget('chkConfirmItemGroup', true);
      await resetWidget('chkAckAdvisories', true);
      await resetWidget('chkConfirmPublication', true);
      await resetWidget('chkConfirmPubRemoteReviewed', true);
      await resetWidget('inpPubReason', true);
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
