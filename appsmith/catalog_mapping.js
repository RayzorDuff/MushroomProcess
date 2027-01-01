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
  view() {
    // Raw audit history belongs to the admin view; the normal view falls back to mappings.
    const stored = appsmith.store.catalog_view || 'mappings';
    return stored === 'activity' && !this.adminView() ? 'mappings' : stored;
  },
  async switchView(name) {
    // Inventory without a listing has no product to act on: the panel must not keep an earlier one.
    if (name === 'unmapped' && this.selectedId()) await this.clearSelection();
    await storeValue('catalog_view', name);
  },
  async clearSelection() {
    await storeValue('catalog_selected_id', 0);
    for (const key of ['catalog_readiness', 'catalog_tax_readback', 'catalog_publish_submission']) await removeValue(key);
    await this.resetPublishInputs();
  },
  async selectUnmapped() {
    if (this.selectedId()) await this.clearSelection();
    return this.loadDrilldown(true);
  },

  // ---- Channels. The default list comes from the application setting commerce.active_channels.
  channelKey(row) { return `${String(row.provider || 'woocommerce').toLowerCase()}|${row.site_key || 'danks.store'}`; },
  activeChannels() {
    const set = this.data().active_channels;
    return set && set.length ? set : [{provider: 'woocommerce', site_key: 'danks.store', label: 'WooCommerce'}];
  },
  channelLabel(row) {
    const active = this.activeChannels().find(c => this.channelKey(c) === this.channelKey(row));
    if (active) return active.label || active.provider;
    const name = String(row.provider || 'woocommerce');
    return `${name.charAt(0).toUpperCase()}${name.slice(1)} (history)`;
  },
  channelOptions() {
    const known = this.activeChannels().map(c => ({label: c.label || c.provider, value: this.channelKey(c)}));
    (this.data().mappings || []).forEach(row => {
      if (!known.some(k => k.value === this.channelKey(row))) known.push({label: this.channelLabel(row), value: this.channelKey(row)});
    });
    return [{label: 'Active channels', value: 'ACTIVE'}].concat(known, [{label: 'All channels', value: 'ALL'}]);
  },
  inChannel(row) {
    const chosen = selCatProviderFilter.selectedOptionValue || 'ACTIVE';
    if (chosen === 'ALL') return true;
    if (chosen === 'ACTIVE') return this.activeChannels().some(c => this.channelKey(c) === this.channelKey(row));
    return this.channelKey(row) === chosen;
  },
  async channelChanged() {
    const id = this.selectedId();
    const row = (this.data().mappings || []).find(x => x.ecommerce_id === id);
    if (row && !this.inChannel(row)) await this.clearSelection();
  },
  // A selection that the search or filters hide is shown with its progress, but nothing acts on it.
  hiddenSelectionIssue() {
    return this.selectedMapping() && this.selectedRowIndex() < 0
      ? 'The selected product is hidden by the search or filters. Clear them, or select a product in the table.' : '';
  },

  // ---- Normal view and Advanced Administration.
  // PRESENTATION ONLY. The normal view shows Publish & Activate Product; the
  // "Advanced Administration" switch adds the individual operations. It never grants
  // or withdraws permission. Every action keeps its issue() prerequisites, each review
  // and confirmation stays beside the operation that needs it, and the database
  // functions (mp_catalog_operator, mp_catalog_visibility) re-check every request
  // whatever this page shows.
  adminView() { return appsmith.store.catalog_admin_view === true; },
  async setAdminView(on) {
    // Persisted (storeValue's default) so the chosen view survives a page refresh.
    await storeValue('catalog_admin_view', on === true);
    if (on !== true && appsmith.store.catalog_view === 'activity') await storeValue('catalog_view', 'mappings');
  },
  async revealAdmin() {
    const hint = this.adminHintInfo();
    await this.setAdminView(true);
    // Appsmith has no action to scroll to a widget, so the alert names where the control is.
    showAlert('Advanced Administration is shown.' + (hint ? ' ' + hint.where : ''), 'info');
    return hint ? hint.key : null;
  },
  // Exceptional operations shown only in the admin view.
  adminActions() {
    return ['pause_sync', 'resume_sync', 'reconcile_local_disable', 'abandon_draft', 'retry_request', 'cancel_request',
      'cancel_publication', 'cancel_visibility_request', 'allow_duplicate_draft', 'activity'];
  },
  actionLabel(action) {
    return {
      activate: 'Activate Mapping', pause_sync: 'Pause Sync Only', resume_sync: 'Resume Sync', disable: 'Disable Sellability',
      reenable: 'Re-enable Mapping', reconcile_local_disable: 'Clear Stale Shutdown', preview: 'Preview Inventory',
      create_draft: 'Create Draft', update_draft: 'Save Draft Edit', abandon_draft: 'Abandon Draft',
      retry_request: 'Retry Failed Request', cancel_request: 'Cancel Request',
      request_link_verification: 'Save Link + Request Verification', request_publication: 'Request Publication',
      request_editorial_check: 'Check Editorial Content', cancel_publication: 'Cancel Publication Request',
      set: 'Save Visibility', request_apply: 'Apply to Woo', cancel_visibility_request: 'Cancel Visibility Change'
    }[action] || action;
  },
  // Does this control apply to the selected mapping's current state? Controls that do
  // not apply are hidden instead of shown disabled. Applicable controls stay visible
  // and, when blocked, say why beside their button group (groupReason).
  relevant(action) {
    try {
      return this.relevantFor(action);
    } catch (_) {
      return true;
    }
  },
  relevantFor(action) {
    const m = this.selectedMapping();
    const r = this.readiness();
    const open = q => !!q && ['pending', 'claimed', 'uncertain'].includes(q.status);
    if (action === 'preview' || action === 'create_draft') return !m;
    if (action === 'allow_duplicate_draft') {
      const p = appsmith.store.catalog_preview;
      return !m && !!p && !this.previewStale() && (p.overlapping_draft_ids || []).length > 0;
    }
    if (!m || m.display_status === 'abandoned') return false;
    const life = m.lifecycle_state;
    switch (action) {
      case 'update_draft':
      case 'request_link_verification':
        return life !== 'active';
      case 'abandon_draft':
        return !!r?.can_abandon;
      case 'activate':
        return !['active', 'disabled'].includes(life);
      case 'reenable':
        return life === 'disabled';
      case 'disable':
        return life === 'active';
      case 'pause_sync':
        return life === 'active' && m.display_status !== 'paused';
      case 'resume_sync':
        return life === 'active' && m.display_status === 'paused';
      case 'reconcile_local_disable':
        return !!r && (!!r.can_reconcile_local_disable || r.stage === 'disable_pending_local');
      case 'retry_request':
        return ['failed', 'cancelled'].includes(r?.latest_request?.status);
      case 'cancel_request':
        return ['pending', 'uncertain'].includes(r?.latest_request?.status);
      case 'confirm_remote_reviewed':
        return r?.stage === 'request_needs_review' || !!r?.latest_request?.needs_review;
      case 'request_publication':
        return !!r?.publication && !r.storefront?.published;
      case 'request_editorial_check':
        return !!r?.publication;
      case 'cancel_publication': {
        const q = r?.requests?.publication;
        return !!q && (q.status === 'pending' || !!q.needs_review);
      }
      case 'confirm_pub_remote_reviewed':
        return !!r?.requests?.publication?.needs_review;
      case 'set':
      case 'request_apply':
        return !!this.visibilityFor(m.ecommerce_id);
      case 'cancel_visibility_request': {
        const q = r?.requests?.visibility;
        return open(q) && q.status !== 'claimed';
      }
      case 'confirm_vis_remote_reviewed':
        return !!r?.requests?.visibility?.needs_review;
      default:
        return true;
    }
  },
  shown(action) {
    return this.relevant(action) && (this.adminView() || !this.adminActions().includes(action));
  },
  actionIssue(action) {
    if (action === 'set' || action === 'request_apply') return this.visibilityIssue(action);
    if (action === 'cancel_visibility_request') return this.visibilityCancelIssue();
    return this.issue(action);
  },
  groupActions(group) {
    return {
      lifecycle: ['activate', 'pause_sync', 'resume_sync', 'disable', 'reenable'],
      shutdown: ['reconcile_local_disable'],
      draft: ['preview', 'create_draft', 'update_draft', 'abandon_draft'],
      request: ['retry_request', 'cancel_request'],
      link: ['request_link_verification'],
      visibility: ['set', 'request_apply', 'cancel_visibility_request'],
      publication: ['request_publication', 'request_editorial_check', 'cancel_publication']
    }[group] || [];
  },
  // Why each shown button of a group is unavailable, placed beside that group.
  groupReason(group) {
    try {
      const blocked = this.groupActions(group).filter(a => this.shown(a))
        .map(a => [a, this.actionIssue(a)]).filter(([, problem]) => problem);
      return blocked.map(([a, problem]) => `${this.actionLabel(a)}: ${problem}`).join('\n');
    } catch (error) {
      return 'Could not check prerequisites: ' + (error?.message || String(error));
    }
  },
  // The situation needs an operation that only the admin view shows: say so in one
  // line and offer "Show Advanced Administration". Returns null when nothing hidden is needed.
  adminHintInfo() {
    const m = this.selectedMapping();
    const r = this.readiness();
    if (!m) {
      const p = appsmith.store.catalog_preview;
      if (p && !this.previewStale() && (p.overlapping_draft_ids || []).length) {
        return {key: 'duplicate_draft', where: '"Create another draft" is beside Ledger Site Key.',
          text: `Draft mapping(s) ${p.overlapping_draft_ids.join(', ')} already cover this specification. Select one, or create another draft deliberately under Advanced Administration.`};
      }
      return null;
    }
    if (!r || m.display_status === 'abandoned') return null;
    const q = r.latest_request;
    if (r.stage === 'request_needs_review' || q?.needs_review) {
      return {key: 'request_needs_review', where: 'Cancel Request and its review confirmation are under Advanced Administration.',
        text: 'Automatic reconciliation stopped: check ERPNext and WooCommerce for the reserved SKU, then cancel the request under Advanced Administration.'};
    }
    if (r.can_reconcile_local_disable) {
      return {key: 'stale_shutdown', where: 'Clear Stale Shutdown is below the lifecycle buttons.',
        text: 'A stale shutdown that never reached WooCommerce blocks stock publication; clear it with evidence under Advanced Administration.'};
    }
    if (q?.status === 'failed') {
      return {key: 'request_failed', where: 'Retry Failed Request and Abandon Draft are under Advanced Administration.',
        text: `The ${String(q.request_kind || 'catalog').replace(/_/g, ' ')} request failed${q.error ? ': ' + q.error : ''}. Correct the cause, then choose Publish & Activate Product again (or retry or abandon the draft under Advanced Administration).`};
    }
    if (r.requests?.publication?.needs_review) {
      return {key: 'publication_needs_review', where: 'Cancel Publication Request and its confirmation are in Storefront Publication.',
        text: 'Publication reconciliation stopped: choose Check WooCommerce Again. If it stops again, check the product in WooCommerce and cancel the publication request under Advanced Administration.'};
    }
    if (r.requests?.visibility?.needs_review) {
      return {key: 'visibility_needs_review', where: 'Cancel Visibility Change and its confirmation are in Storefront Visibility.',
        text: 'Visibility reconciliation stopped: check the catalog visibility in WooCommerce, then cancel the change under Advanced Administration.'};
    }
    if (m.display_status === 'paused') {
      return {key: 'sync_paused', where: 'Resume Sync is with the lifecycle buttons.',
        text: 'Stock synchronization is paused for this mapping; Resume Sync is under Advanced Administration.'};
    }
    return null;
  },
  adminHint() {
    if (this.adminView()) return '';
    const hint = this.adminHintInfo();
    return hint ? hint.text : '';
  },
  async loadCatalog() {
    const parsed = await this.refresh(true);
    await this.ensureClassification(false);
    await ProductFamilies.reload();
    await this.startAutoRefresh(false);
    return parsed;
  },
  async refresh(quiet = false) {
    if (appsmith.store.catalog_list_loading) return this.data();
    await this.keepForm();
    const token = Date.now().toString(36) + '-' + Math.random().toString(36).slice(2, 8);
    await storeValue('catalog_list_loading', {token}, false);
    try {
      const rows = await qCatalogList.run();
      if (appsmith.store.catalog_list_loading?.token !== token) return this.data();
      const parsed = this.parse(rows);
      // New lists re-evaluate the form's dropdowns: keep what was chosen while the query ran.
      await this.keepForm();
      await storeValue('catalog_list_snapshot', parsed, false);
      await removeValue('catalog_list_error');
      await this.loadVisibility(token);
      await this.loadReadiness();
      await this.loadItemGroups();
      await this.loadTaxOptions();
      await this.loadCategories();
      await this.loadChannelAutomation(token);
      await this.forgetCompletedForm();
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
    const changed = chosen !== Number(appsmith.store.catalog_selected_id);
    if (changed) {
      await storeValue('catalog_selected_id', chosen);
      await removeValue('catalog_readiness');
      await removeValue('catalog_tax_readback');
      await removeValue('catalog_draft_prefill');
      await removeValue('catalog_publish_submission');
      await removeValue('catalog_form');
    }
    await this.loadDrilldown(false);
    await this.loadReadiness();
    await this.loadItemGroups();
    if (changed) await this.resetPublishInputs();
    await this.ensureClassification(false);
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
    // A stored selection of another channel is not a selection: nothing may act on a product the page does not list.
    return (this.data().mappings || []).find(row => row.ecommerce_id === id && this.inChannel(row)) || null;
  },
  selectionNote() {
    const m = this.selectedMapping();
    if (!m) return '';
    return this.selectedRowIndex() < 0
      ? ` · Mapping #${m.ecommerce_id} stays selected but is hidden by the current search or filters.`
      : '';
  },

  // ---- Automatic processing (MushroomProcess 099): n8n runs every request; the page only reports.
  // Automation status is kept per channel. MushroomProcess 099 returns request
  // processing status only inside a mapping's readiness (readiness.automation), so
  // with no mapping selected the page reads it from the readiness of a mapping on
  // the default channel (read-only; nothing is selected or changed).
  channelProbe() {
    const rows = (this.data().mappings || []).filter(row => (row.provider || 'woocommerce') === 'woocommerce');
    const preferred = rows.filter(row => (row.site_key || 'danks.store') === 'danks.store');
    const pool = preferred.length ? preferred : rows;
    return pool.find(row => row.display_status !== 'abandoned') || pool[0] || null;
  },
  async loadChannelAutomation(token) {
    if (this.selectedMapping()) return null;
    const probe = this.channelProbe();
    if (!probe) {
      await removeValue('catalog_channel_automation');
      return null;
    }
    try {
      const state = this.parse(await qCatalogAction.run({payload: JSON.stringify({action: 'readiness', ecommerce_id: probe.ecommerce_id})}));
      if (token && appsmith.store.catalog_list_loading?.token !== token) return null;
      await storeValue('catalog_channel_automation', {
        requests: state?.automation?.requests || null,
        metadata: state?.automation?.metadata || null,
        provider: probe.provider || 'woocommerce',
        site_key: probe.site_key || 'danks.store',
        checked_at: new Date().toISOString()
      }, false);
      return state?.automation || null;
    } catch (_) {
      await removeValue('catalog_channel_automation');
      return null;
    }
  },
  automation() {
    const selected = this.readiness()?.automation;
    if (selected) return {requests: selected.requests || null, metadata: selected.metadata || null, source: 'selected'};
    const channel = this.selectedMapping() ? null : appsmith.store.catalog_channel_automation;
    return {
      requests: channel?.requests || null,
      metadata: channel?.metadata || appsmith.store.catalog_item_groups?.refresh?.automation || null,
      source: channel?.requests ? 'channel' : null
    };
  },
  automationLabel(state) {
    if (!state) return '';
    return state.label || {
      active: 'Automatic request processing is active.',
      failing: 'Automatic request processing is running but its last run failed. Requests stay queued; ask the administrator.',
      not_running: 'Automatic request processing is not running. Requests stay queued; ask the administrator to check the catalog integration.'
    }[state.state] || `Automatic request processing: ${state.state || 'unknown'}.`;
  },
  // Product requests (creation, link, shutdown) queued, processing or uncertain in the list's recent requests.
  queuedRequestCount() {
    return (this.data().requests || []).filter(q => ['pending', 'claimed', 'uncertain'].includes(q.status)).length;
  },
  automationText() {
    const a = this.automation();
    const parts = [];
    if (a.requests) {
      parts.push(this.automationLabel(a.requests));
      if (a.requests.state === 'active') {
        const queued = this.queuedRequestCount();
        parts.push(queued ? `${queued} product request(s) queued or in progress.` : 'Idle: no product requests are waiting.');
      }
    } else if (appsmith.store.catalog_list_loading || appsmith.store.catalog_readiness_loading) {
      parts.push('Automatic request processing: checking…');
    } else if (this.selectedMapping() || this.channelProbe()) {
      parts.push('Automatic request processing: status not loaded yet; choose Refresh Status.');
    } else {
      parts.push('Automatic request processing: status appears once a mapping exists.');
    }
    if (a.metadata && a.metadata.state !== 'active') parts.push(this.automationLabel(a.metadata));
    const auto = appsmith.store.catalog_auto_refresh;
    if (auto?.running) parts.push(`Status refreshes every 15 seconds while a request is outstanding (until ${this.formatTime(new Date(auto.until).toISOString())}).`);
    else if (auto?.stopped) parts.push('Automatic status refresh stopped after 10 minutes; choose Refresh Status to check again.');
    return parts.join(' · ');
  },
  outstandingRequests() {
    const list = [...(this.readiness()?.outstanding_requests || [])];
    const c = this.readiness()?.classification;
    if (c && (c.reading || (c.request?.open && !c.request.needs_review))) list.push('classification');
    if (appsmith.store.catalog_item_groups?.refresh?.request?.progress?.outstanding) list.push('item_groups');
    return list;
  },
  async refreshStatus(quiet = false) {
    // Reloads the list, readiness, visibility and Item Groups; the selected mapping is kept by ID.
    // refresh() never starts polling itself, so the interval callback cannot form a dependency cycle.
    try {
      await this.refresh(true);
      if (this.selectedMapping()) await this.loadDrilldown(false);
      if (!quiet) await this.ensureClassification(true);
    } catch (error) {
      if (!quiet) showAlert('Could not refresh: ' + (error?.message || String(error)), 'error');
    }
    if (!quiet) await this.startAutoRefresh(true);
  },
  // Every operation reloads status after success and after failure, keeping the selection.
  async refreshAfterAction() {
    try {
      await this.refresh(true);
      if (this.selectedMapping()) await this.loadDrilldown(false);
    } catch (_) {
      /* the list error is shown on the page */
    }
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
    // A refresh resets the family and culture specification inputs, so it waits while that section is open.
    if (appsmith.store.families_open === true) return undefined;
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
      ready_to_activate: 'Technically ready to activate'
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
      return 'No mapping selected. To add a new product: open Inventory Not in the Store, select a specification, ' +
        'Start New Product, enter the price and approve the texts, then Publish & Activate Product. To connect products that already exist, select a draft and use Link Existing.';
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
      lines.push('Technical activation safeguards pass (commercial decisions are listed above). Activation starts stock synchronization; it does not publish the product.');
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
      await this.refreshAfterAction();
      if (action !== 'set') await this.startAutoRefresh(true);
      await resetWidget('chkConfirmVisibility', true);
      await resetWidget('inpCatReason', true);
      return result;
    } catch (error) {
      showAlert(error?.message || String(error), 'error');
      // The visibility revision may have changed; reload it, keeping the selection.
      await this.refreshAfterAction();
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
      await this.refreshAfterAction();
      await resetWidget('chkConfirmVisRemoteReviewed', true);
      await resetWidget('inpCatReason', true);
      return result;
    } catch (error) {
      showAlert(error?.message || String(error), 'error');
      await this.refreshAfterAction();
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

  // The everyday view: what customers can buy and what needs work. Details are in the admin view.
  summaryLine() {
    if (this.adminView() || appsmith.store.catalog_list_loading || appsmith.store.catalog_list_error) return this.summaryBanner();
    const rows = (this.data().mappings || []).filter(row => !['abandoned', 'disabled', 'shared_pool_alias'].includes(row.display_status));
    const count = test => rows.filter(row => test(this.productStatus(row))).length;
    return [`${count(s => s.startsWith('Available'))} available`, `${count(s => s.startsWith('Published – '))} out of stock`,
      `${count(s => s === 'Preparing product' || s === 'Publishing')} in progress`,
      `${count(s => s === 'Decision needed' || s === 'Needs attention')} need attention`, `${count(s => s === 'Draft')} drafts`,
      `${count(s => ['Paused', 'Not published', 'Stopping sale'].includes(s))} paused or not published`].join(' · ');
  },
  showAutomation() {
    const a = this.automation();
    return this.adminView() || !!(a.requests && a.requests.state !== 'active') || !!(a.metadata && a.metadata.state !== 'active');
  },
  // One short status for each product.
  productStatus(row) {
    // An ended mapping stays ended, whatever its last publication attempt did.
    const ended = {disabled: 'Disabled', shared_pool_alias: 'Shares other inventory', abandoned: 'Abandoned'}[row.display_status];
    if (ended) return ended;
    if (row.display_status === 'disable_pending') return row.last_sync_error ? 'Needs attention' : 'Stopping sale';
    const p = this.data().publish?.[String(row.ecommerce_id)];
    if (['accepted', 'processing', 'waiting'].includes(p?.state)) {
      return ['publication', 'activation', 'storefront'].includes(p.stage) ? 'Publishing' : 'Preparing product';
    }
    if (row.display_status === 'paused') return 'Paused';
    if (p?.state === 'needs_decision') return 'Decision needed';
    // An approval that lapsed does not change a product that is already on sale.
    const verified = row.display_status === 'active' && row.woo_status === 'publish' && row.editorial_drift_status === 'in_sync';
    if ((p?.state === 'failed' && !verified) || (p?.state === 'expired' && row.display_status !== 'active') || row.last_sync_error
        || row.display_status === 'review_required'
        || (row.display_status === 'active' && row.editorial_drift_status === 'drift_detected')) return 'Needs attention';
    if (row.display_status === 'active') {
      if (row.woo_status && row.woo_status !== 'publish') return 'Not published';
      if (Number(row.net_sellable_qty || 0) > 0) return `Available (${row.net_sellable_qty})`;
      return row.last_verified_stock === null || row.last_verified_stock === undefined
        ? 'Published – stock not yet verified' : 'Published – out of stock';
    }
    return 'Draft';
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
    // The editorial filter is shown in the admin view only and applies only there.
    const drift = this.adminView() && selCatDriftFilter.selectedOptionValue || 'ALL';
    const stock = selCatStockFilter.selectedOptionValue || 'ALL';
    return (this.data().mappings || []).filter(row => {
      if (status !== 'ALL' && row.display_status !== status) return false;
      if (status === 'ALL' && row.display_status === 'abandoned') return false;
      if (!this.inChannel(row)) return false;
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
      product_status: this.productStatus(row),
      display_status: row.display_status,
      channel_display: this.channelLabel(row),
      identity_display: row.identity_verified ? 'Verified' : (row.external_product_id ? 'Unverified' : '—'),
      publish_display: this.publishLabel(row.ecommerce_id),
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
      discovery_status: row.discovery_status,
      existing_listing: this.relatedListings(row)
    }));
  },
  // Listings of the same item and strain that sell another specification; "unmapped" alone reads as "none".
  relatedListings(spec) {
    const rows = (this.data().mappings || []).filter(m => m.item_id === spec.item_id
      && String(m.strain_id || '') === String(spec.strain_id || '') && m.display_status !== 'abandoned');
    return rows.map(m => `#${m.ecommerce_id} ${this.channelLabel(m)}: ${this.statusLabel(m.lot_status)}, ${m.display_status}`).join('; ') || '—';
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
    const all = (this.data().requests || []).concat(this.data().publication_requests || []);
    return all.sort((a, b) => String(b.created_at).localeCompare(String(a.created_at))).map(row => ({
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
  // ---- Declared (MushroomProcess intends it), pending (a request is queued, processing
  // or uncertain) and verified (confirmed by readback) state, per track.
  trackStates() {
    const m = this.selectedMapping();
    if (!m) return [];
    const r = this.readiness();
    const tracks = [];
    const outstanding = q => !!q && (q.progress ? !!q.progress.outstanding : ['pending', 'claimed', 'uncertain'].includes(q.status));
    // Identities
    const idq = [r?.requests?.creation, r?.requests?.link].find(outstanding);
    const ids = [m.external_sku ? `SKU ${m.external_sku}` : '', m.external_product_id ? `Woo #${m.external_product_id}` +
      (m.external_variation_id ? ` / var #${m.external_variation_id}` : '') : '', m.erp_item_code ? `ERP ${m.erp_item_code}` : '']
      .filter(Boolean).join(', ');
    if (m.identity_verified) tracks.push({track: 'Identities', state: 'Verified', detail: `${ids} confirmed by readback`});
    else if (idq) tracks.push({track: 'Identities', state: 'Pending', detail: idq.progress?.label || idq.status});
    else if (ids) tracks.push({track: 'Identities', state: 'Declared, not verified', detail: `${ids}; use Save Link + Request Verification`});
    else tracks.push({track: 'Identities', state: 'Not declared', detail: 'request new products or link existing ones'});
    // Storefront visibility
    const v = this.visibilityFor(m.ecommerce_id);
    if (v) {
      const intended = this.visibilityLabel(v.intended_visibility);
      const status = v.visibility_status;
      if (status === 'in_sync') tracks.push({track: 'Visibility', state: 'Verified', detail: `${intended} read back from Woo`});
      else if (['apply_pending', 'apply_claimed', 'apply_uncertain'].includes(status)) {
        tracks.push({track: 'Visibility', state: 'Pending', detail: `${intended}: ${this.visibilityStatusLabel(status)}`});
      } else if (status === 'drift_detected') {
        tracks.push({track: 'Visibility', state: 'Declared, Woo differs', detail: `intended ${intended}, Woo shows ${this.visibilityLabel(v.remote_visibility)}; Apply to Woo`});
      } else if (status === 'readback_error') {
        tracks.push({track: 'Visibility', state: 'Declared, readback failed', detail: `${intended}; Refresh Status, then Apply to Woo if it persists`});
      } else if (v.intended_visibility) {
        tracks.push({track: 'Visibility', state: 'Declared, not verified', detail: `${intended}; Apply to Woo to verify`});
      } else {
        tracks.push({track: 'Visibility', state: 'Not declared', detail: 'choose and save a visibility'});
      }
    }
    // Storefront publication
    if (!r) {
      tracks.push({track: 'Publication', state: 'Unknown', detail: 'Refresh Status to check'});
    } else {
      const pq = r.requests?.publication;
      const erp = m.erp_publication_status || r.publication?.erp_publication_status || 'unknown';
      if (r.storefront?.published) tracks.push({track: 'Publication', state: 'Verified', detail: 'WooCommerce status publish read back'});
      else if (outstanding(pq)) tracks.push({track: 'Publication', state: 'Pending', detail: pq.progress?.label || pq.status});
      else if (erp === 'Published') tracks.push({track: 'Publication', state: 'Declared, not verified', detail: 'ERPNext content is Published; Request Publication'});
      else tracks.push({track: 'Publication', state: 'Not declared', detail: `ERPNext content is ${erp}; publish it in ERPNext first`});
    }
    // Stock synchronization
    const net = Number(m.net_sellable_qty || 0);
    const woo = m.last_verified_stock === null || m.last_verified_stock === undefined ? null : Number(m.last_verified_stock);
    const stock = `MushroomProcess ${net} · Woo last read ${woo === null ? 'never' : woo}`;
    if (m.display_status === 'disable_pending') tracks.push({track: 'Stock', state: 'Pending', detail: 'shutdown queued; waiting for zero stock readback'});
    else if (m.lifecycle_state !== 'active') tracks.push({track: 'Stock', state: 'Not active', detail: `mapping is ${m.display_status || m.lifecycle_state}`});
    else if (m.display_status === 'paused') tracks.push({track: 'Stock', state: 'Declared, sync paused', detail: stock});
    else if (woo !== null && woo === net) tracks.push({track: 'Stock', state: 'Verified', detail: stock});
    else tracks.push({track: 'Stock', state: 'Declared, not verified', detail: `${stock}; the stock publication updates it`});
    return tracks;
  },
  stateText() {
    const legend = 'Declared = MushroomProcess intends it · Pending = request queued, processing or uncertain · Verified = confirmed by readback';
    if (!this.selectedMapping()) return 'State: select a mapping. ' + legend + '.';
    return ['State (' + legend + ')']
      .concat(this.trackStates().map(t => `${t.track}: ${t.state}${t.detail ? ' · ' + t.detail : ''}`)).join('\n');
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
      item_id: selPubItem.selectedOptionValue || m?.item_id || null,
      strain_id: selPubStrain.selectedOptionValue || null,
      recipe_id: selPubRecipe.selectedOptionValue || null,
      status: selPubStatus.selectedOptionValue || '',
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
  linksReason() {
    // Reasons for the storefront link buttons, shown beside them (only once a Woo product exists).
    if (!this.selectedMapping()?.links?.woo_admin_edit_url) return '';
    const parts = [];
    const pub = this.publicPageIssue();
    const preview = this.previewIssue();
    if (pub) parts.push(`Public Product Page: ${pub}`);
    if (preview) parts.push(`Preview Draft: ${preview}`);
    return parts.join(' · ');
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
    // Lots that cannot be sold in their present stage: the item is taken over, the operator chooses what will be sold.
    const unsellable = row.discovery_status === 'unsupported_lot_status';
    await storeValue('catalog_selected_id', 0);
    await removeValue('catalog_preview');
    await removeValue('catalog_readiness');
    await this.loadChannelAutomation();
    await storeValue('catalog_draft_prefill', {
      item_id: row.item_id,
      strain_id: row.strain_id || '',
      status: unsellable ? '' : row.status_value || '',
      choose_status: unsellable,
      name: row.strain_name && row.strain_name !== '—' ? `${row.item_name} — ${row.strain_name}` : row.item_name
    });
    await this.switchView('mappings');
    await this.resetPublishInputs();
    await this.ensureReferenceLists();
    if (unsellable) {
      return showAlert('These lots cannot be sold in their present stage. Choose under Sellable Inventory what customers will buy later. ' +
        'The product shows as out of stock until such inventory exists; the lots are not changed.', 'info');
    }
    showAlert('Started a new product from the selected inventory. Enter the price and other inputs, then Publish & Activate Product.', 'info');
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
      await this.keepForm();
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
    const refresh = this.itemGroupRefreshText(g.refresh, g.observed_at);
    if (!g.available) return ['ERPNext Item Groups: unavailable. ' + (g.message || ''), refresh].filter(Boolean).join(' ');
    const when = this.formatTime(g.observed_at);
    const parts = [`ERPNext Item Groups: ${(g.groups || []).length} leaf groups, last refreshed from ERPNext ${when}` + (g.observed_by ? ` by ${g.observed_by}` : '') + '.'];
    if (g.stale) parts.push(`STALE (older than ${g.stale_after_hours || 24} h): choose Refresh Lists.`);
    if (refresh) parts.push(refresh);
    if (g.suggested) parts.push(`Suggested: ${g.suggested} (${g.suggestion_source}).`);
    parts.push('Confirm the selection before requesting new products.');
    return parts.join(' ');
  },
  itemGroupRefreshText(state, observedAt) {
    if (!state) return '';
    // A failure older than the list currently in use was superseded by a later successful refresh.
    const superseded = (f) => observedAt && f?.failed_at && new Date(observedAt) >= new Date(f.failed_at);
    const parts = [];
    const q = state.request;
    if (q?.progress?.outstanding) parts.push(`Refresh ${q.trigger === 'operator' ? 'requested' + (q.requested_by ? ' by ' + q.requested_by : '') : 'scheduled'}: ${q.progress.label}`);
    if (state.last_failure && !superseded(state.last_failure)) parts.push(`Last refresh failed ${this.formatTime(state.last_failure.failed_at)}: ${state.last_failure.error || 'no detail'}. The previous list stays in use; choose Refresh Lists to try again.`);
    // The processing status line at the top already shows the full automation label; point to it.
    if (state.automation && state.automation.state === 'failing') parts.push('Automatic refresh is failing; see the processing status at the top.');
    else if (state.automation && state.automation.state !== 'active') parts.push('Automatic refresh is not running; see the processing status at the top.');
    return parts.join(' ');
  },
  itemGroupRefreshIssue() {
    if (appsmith.store.catalog_busy) return 'Wait for the active catalog request to complete.';
    const q = appsmith.store.catalog_item_groups?.refresh?.request;
    return q?.progress?.outstanding ? 'The lists are already being refreshed; this takes up to five minutes.' : '';
  },
  async requestItemGroupRefresh() {
    const problem = this.itemGroupRefreshIssue();
    if (problem) return showAlert(problem, 'info');
    const m = this.selectedMapping();
    let result;
    await storeValue('catalog_busy', true, false);
    try {
      result = this.parse(await qCatalogAction.run({payload: JSON.stringify({
        action: 'request_item_group_refresh', ecommerce_id: m?.ecommerce_id ?? null,
        reason: 'Requested from Inventory & Commerce Mapping'
      })}));
      await this.loadItemGroups();
    } catch (error) {
      showAlert(error?.message || String(error), 'error');
      await this.loadItemGroups();
      return undefined;
    } finally {
      await removeValue('catalog_busy');
    }
    const report = this.lookupReport(await this.runLookup());
    showAlert(report.message, report.style);
    await this.startAutoRefresh(true);
    return result;
  },
  // Have n8n do the queued refresh now (RootedOps - Catalog Lookup). It gets no parameters: the request
  // above, which the database authorized, says what to read. Without an answer the scheduled run does it.
  async runLookup() {
    let answer = null;
    try {
      const raw = await apiCatalogLookup.run();
      answer = raw && raw.lists ? raw : null;
    } catch (_) {
      return null;
    }
    if (!answer) return null;
    await this.loadItemGroups();
    await this.loadTaxOptions();
    await this.loadCategories();
    return answer;
  },
  lookupReport(answer) {
    const scheduled = 'It runs within about five minutes; the lists update here.';
    if (!answer) {
      return {style: 'success', message: 'Requested the Item Groups and tax classifications from ERPNext and the categories from WooCommerce. ' + scheduled};
    }
    const names = {item_groups: 'ERPNext Item Groups', tax_classifications: 'tax classifications', categories: 'WooCommerce categories'};
    const having = states => Object.keys(names).filter(k => states.includes(answer.lists[k]?.state)).map(k => names[k]).join(', ');
    const failed = having(['failed', 'disabled', 'retry_later']);
    if (failed) return {style: 'warning', message: `Could not read now: ${failed}. The previous lists stay in use and automatic processing tries again.`};
    const running = having(['running']);
    if (running) return {style: 'info', message: `Still being read: ${running}. ${scheduled}`};
    return {style: 'success', message: 'The ERPNext and WooCommerce lists are up to date.'};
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
    if (this.hiddenSelectionIssue()) return this.hiddenSelectionIssue();
    const m = this.selectedMapping();
    const r = this.readiness();
    const reason = this.fieldText(inpCatReason);
    if (['preview', 'create_draft', 'update_draft'].includes(action) && selPubStatus.selectedOptionValue === 'CHOOSE') {
      return 'Choose the sellable inventory.';
    }
    if (action === 'preview') {
      return selPubItem.selectedOptionValue ? '' : 'Select an inventory item.';
    }
    if (action === 'create_draft') {
      if (!selPubItem.selectedOptionValue) return 'Select an inventory item.';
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
        : `Created local draft #${result.ecommerce_id} and selected it. Next: enter the price and other inputs, then Publish & Activate Product; or link existing products.`;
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
        (q.error ? ` (${q.error})` : '') + '. Check the product in WooCommerce, then confirm and cancel the request (Advanced Administration); request again if needed.');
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
      failed: `Failed: ${id}${q.error ? ' · ' + q.error : ''}. Correct the product information, then Retry Failed Request or Abandon Draft (Advanced Administration).`,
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

  // ---- Publish & Activate Product (MushroomProcess 105): the ordinary workflow.
  // One submission authorizes the whole publication. The server runs the existing
  // operations one after the other through the automatic processing; this page only
  // submits the business inputs and shows progress. Every safeguard is checked there.
  publishLabel(id) {
    const p = this.data().publish?.[String(id)];
    if (!p) return '—';
    if (p.state === 'completed') return p.outcome === 'available' ? 'Available' : 'Active, no stock';
    return {accepted: 'Accepted', processing: 'In progress', waiting: 'Waiting', needs_decision: 'Needs your decision', failed: 'Stopped',
      cancelled: 'Cancelled', expired: 'Expired'}[p.state] || p.state;
  },
  publishState() { return this.readiness()?.publish || null; },
  classification() {
    if (this.selectedMapping()) return this.readiness()?.classification || null;
    const o = appsmith.store.catalog_tax_options;
    return {state: 'no_item', options: o?.options || [], options_message: o?.message || appsmith.store.catalog_tax_options_error || '',
      label: 'Recorded in ERPNext when the product is created.', current: null, scheduled: null, request: null, enforcement: null};
  },
  async loadTaxOptions() {
    try {
      const lists = this.parse(await qCatalogAction.run({payload: JSON.stringify({action: 'tax_options'})}));
      await this.keepForm();
      await storeValue('catalog_tax_options', lists, false);
      await removeValue('catalog_tax_options_error');
    } catch (error) {
      await storeValue('catalog_tax_options_error', 'The tax classifications could not be loaded: ' + (error?.message || String(error)), false);
    }
  },
  // WooCommerce's own category list. Without migration 106 the form works as before, without categories.
  async loadCategories() {
    try {
      const lists = this.parse(await qCatalogAction.run({payload: JSON.stringify({action: 'storefront_categories'})}));
      await this.keepForm();
      await storeValue('catalog_categories', lists, false);
    } catch (_) {
      await removeValue('catalog_categories');
    }
  },
  categoryOptions() {
    return (appsmith.store.catalog_categories?.categories || []).map(c => ({label: c.path, value: String(c.id)}));
  },
  categoryText() {
    const c = appsmith.store.catalog_categories;
    if (!c?.available) return c?.message || 'The WooCommerce categories could not be loaded. The product can be published without one.';
    return (selPubCategories.selectedOptionValues || []).length ? ''
      : 'Without a category, WooCommerce lists the product as "Uncategorized".';
  },
  // Ask ERPNext for the classification again when it is missing or older than 15 minutes (or on request).
  async ensureClassification(force) {
    const m = this.selectedMapping();
    const c = this.classification();
    if (!m || !c || c.state === 'no_item' || c.reading || c.request?.open) return false;
    const age = c.observed_at ? Date.now() - new Date(c.observed_at).getTime() : Infinity;
    if (!force && age < 15 * 60 * 1000) return false;
    try {
      await qCatalogAction.run({payload: JSON.stringify({action: 'refresh_classification', ecommerce_id: m.ecommerce_id})});
      await this.loadReadiness();
      return true;
    } catch (_) {
      return false;  // the last readback stays on the page with its time
    }
  },
  taxOptions() {
    const options = this.classification()?.options || [];
    return [{label: options.length ? 'Choose a tax classification' : 'No classifications loaded from ERPNext', value: ''}].concat(options);
  },
  savedClassification() {
    const c = this.classification();
    return c?.scheduled?.category || c?.current?.category || '';
  },
  chosenClassification() {
    return String(selPubTax.selectedOptionValue || '');
  },
  classificationText() {
    const c = this.classification();
    if (!c) return 'Tax classification: choose Refresh Status to read it from ERPNext.';
    const state = {no_item: 'not recorded yet', unavailable: 'ERPNext NOT AVAILABLE', not_loaded: 'not read yet',
      classified: 'read back from ERPNext', scheduled: 'change scheduled', unclassified: 'NOT CLASSIFIED'}[c.state] || c.state;
    const lines = [`Tax classification (${state}): ${c.label}`];
    if (c.observed_at) lines.push(`Last read from ERPNext ${this.formatTime(c.observed_at)}.` + (c.reading ? ' Reading it again now.' : ''));
    const q = c.request;
    if (q?.needs_review) lines.push(`Saving "${q.label}" could not be confirmed: ${q.error || 'no detail'}. Save it again to check once more.`);
    else if (q?.open) lines.push(`Saving "${q.label}" in ERPNext${q.requested_by ? ' for ' + q.requested_by : ''}.` + (q.error ? ` Last attempt: ${q.error}.` : ''));
    else if (q?.status === 'failed') lines.push(`"${q.label}" was NOT saved: ${q.error || 'no detail'}.`);
    if (c.enforcement) lines.push(c.enforcement.label);
    if (!(c.options || []).length && c.options_message) lines.push(c.options_message);
    return lines.join('\n');
  },
  saveClassificationIssue() {
    if (this.loading()) return 'Wait for the active catalog request to complete.';
    if (!this.selectedMapping()) return 'A new product is classified when it is published.';
    const c = this.classification();
    if (!c) return 'Wait for the product status to load.';
    if (c.state === 'no_item') return 'There is no ERPNext Item yet; Publish & Activate records the classification.';
    if (c.request?.open && !c.request.needs_review) return 'A classification is being saved.';
    const chosen = this.chosenClassification();
    if (!chosen) return 'Choose a tax classification.';
    return c.state === 'classified' && !c.scheduled && c.current?.category === chosen ? 'This classification is already saved.' : '';
  },
  async saveClassification() {
    const m = this.selectedMapping();
    return this.submit('save_classification', this.saveClassificationIssue(), () => ({
      action: 'save_classification', ecommerce_id: m.ecommerce_id,
      classification: {category: this.chosenClassification(), expected_review: this.classification().current?.review_id || ''}
    }), result => result.unchanged ? 'This classification is already saved in ERPNext; nothing was changed.'
      : result.duplicate ? 'This classification is already being saved.'
        : 'Submitted the classification. It is recorded in ERPNext under your name and read back, usually within a minute.');
  },

  showSaveClassification() {
    const c = this.classification();
    const chosen = this.chosenClassification();
    return !!this.selectedMapping() && !!c && c.state !== 'no_item' && !!chosen
      && !(c.state === 'classified' && !c.scheduled && c.current?.category === chosen);
  },

  // Plain text in, simple escaped paragraphs out; and back again for a corrected resubmission.
  toHtml(text) {
    const escaped = String(text || '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
    return escaped.split(/\n\s*\n/).map(p => p.trim()).filter(Boolean).map(p => `<p>${p.replace(/\s*\n\s*/g, '<br>')}</p>`).join('');
  },
  toText(html) {
    return String(html || '').replace(/<br\s*\/?>/g, '\n').replace(/<\/p>\s*<p>/g, '\n\n').replace(/<[^>]*>/g, '')
      .replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&amp;/g, '&').trim();
  },
  newProduct() {
    return !this.selectedMapping() || this.publishState()?.mode === 'new_product';
  },
  // The inventory selectors belong to a new product; under Advanced a draft's specification can be changed with them.
  showSpecification() {
    const m = this.selectedMapping();
    return !m || (this.adminView() && m.lifecycle_state !== 'active');
  },
  publishSpec() {
    return {
      item_id: selPubItem.selectedOptionValue || null, strain_id: selPubStrain.selectedOptionValue || null,
      recipe_id: selPubRecipe.selectedOptionValue || null, status: selPubStatus.selectedOptionValue || '',
      provider: 'woocommerce', site_key: 'danks.store'
    };
  },
  // What was typed is kept for the product it was typed for. Appsmith resets inputs when page state is
  // written, so it is saved first and then serves as the input's default.
  formId() { return this.selectedId() || 0; },
  form() {
    const f = appsmith.store.catalog_form;
    return f && f.id === this.formId() ? f.values : {};
  },
  formWidgets() {
    return {item: () => selPubItem.selectedOptionValue, strain: () => selPubStrain.selectedOptionValue,
      status: () => selPubStatus.selectedOptionValue, recipe: () => selPubRecipe.selectedOptionValue,
      title: () => inpPubTitle.text, item_group: () => selPubItemGroup.selectedOptionValue, weight_oz: () => inpPubWeight.text,
      short_description: () => inpPubShort.text, full_description: () => inpPubFull.text,
      categories: () => selPubCategories.selectedOptionValues, seo_title: () => inpPubSeoTitle.text,
      seo_description: () => inpPubSeoDescription.text, price: () => inpPubPrice.text,
      visibility: () => selPubVisibility.selectedOptionValue, tax: () => selPubTax.selectedOptionValue,
      family: () => selPubFamily.selectedOptionValue, family_values: () => inpPubValues.text,
      approve: () => chkPubApprove.isChecked || '', acknowledge: () => chkPubAcknowledge.isChecked || ''};
  },
  async keepForm() {
    const values = {...this.form()};
    Object.entries(this.formWidgets()).forEach(([name, read]) => {
      let value;
      try { value = read(); } catch (_) { return; }
      if (value === undefined || value === null) return;
      // An empty input may simply not have received its default yet. It counts as cleared only when
      // something had been typed there.
      if ((value === '' || (Array.isArray(value) && !value.length)) && !(name in values)) return;
      if (String(value) === String(this.serverDefault(name))) delete values[name];
      else values[name] = value;
    });
    if (Object.keys(values).length) await storeValue('catalog_form', {id: this.formId(), values}, false);
    else await removeValue('catalog_form');
  },
  async forgetCompletedForm() {
    if (appsmith.store.catalog_form && this.publishState()?.authorization?.state === 'completed') await removeValue('catalog_form');
  },
  serverDefault(key) {
    const d = this.publishState()?.defaults || {};
    const prefill = appsmith.store.catalog_draft_prefill;
    const m = this.selectedMapping();
    if (key === 'item') return String(prefill?.item_id || m?.item_id || '');
    if (key === 'strain') return String(prefill?.strain_id || m?.strain_id || '');
    if (key === 'status') return prefill?.choose_status ? 'CHOOSE' : prefill?.status || m?.lot_status || '';
    if (key === 'recipe') return String(m?.recipe_id || '');
    if (key === 'title') {
      if (m) return d.title || this.suggestedTitle();
      return prefill?.name || '';
    }
    if (key === 'item_group') return d.item_group || this.suggestedItemGroup();
    if (key === 'short_description' || key === 'full_description') return this.toText(d[key]);
    if (key === 'categories') return (d.woo_category_ids || []).map(String);
    if (key === 'tax') return this.savedClassification();
    if (key === 'visibility') return d.visibility || '';
    return d[key] || '';
  },
  publishDefault(key) { return this.form()[key] ?? this.serverDefault(key); },
  // Kept apart from publishDefault: the family selector's own default would otherwise depend on itself.
  visibilityDefault() { return this.sharedVisibility() || this.publishDefault('visibility'); },
  // The family a new product is about to join, or the one it already belongs to.
  chosenFamily() {
    const member = ProductFamilies.membership();
    if (member) return member.family;
    const key = this.newProduct() ? selPubFamily.selectedOptionValue : '';
    return key ? ProductFamilies.families().find(f => f.family_key === key) || null : null;
  },
  familyChoices() {
    return [{label: 'Standalone product (no family)', value: ''}].concat(ProductFamilies.families()
      .filter(f => f.state === 'approved').map(f => ({label: f.title, value: f.family_key})));
  },
  sharedVisibility() { return this.chosenFamily()?.catalog_visibility || ''; },
  otherAttributes() {
    return (this.chosenFamily()?.attributes || []).filter(a => a.key !== 'strain');
  },
  familyHint() {
    const f = this.chosenFamily();
    if (!f) return '';
    const member = ProductFamilies.membership();
    return (member ? `Variation "${member.variation.label}" of ${f.title}.` : `Adds a variation to ${f.title}.`)
      + ' The family supplies the store page title, descriptions and visibility. The full description here is shown for this variation; price, SKU and stock are its own.';
  },
  publishDecisions(kind) {
    return (this.publishState()?.decisions || []).filter(d => !kind || d.kind === kind);
  },
  needsContentApproval() {
    if (this.newProduct()) return true;
    const d = this.publishState()?.defaults || {};
    return d.content_status === 'Draft' && !!d.content_hash;
  },
  publishHeading() {
    const m = this.selectedMapping();
    if (!m) return 'New product. Choose the inventory to sell, or select a product in the table above.';
    const title = m.erp_public_title || [m.item_name, m.strain_name].filter(Boolean).join(' — ');
    return `Mapping #${m.ecommerce_id} · ${title} · ${this.statusLabel(m.lot_status)} · ${m.net_sellable_qty || 0} sellable` + this.selectionNote();
  },
  // What the operator still has to review for this product, in one place.
  publishReviewText() {
    const d = this.publishState()?.defaults || {};
    if (this.newProduct()) {
      return 'The product is created with these texts, price and classification. It can be published without stock: customers then see it as out of stock until inventory is available. Add images in WooCommerce afterwards.';
    }
    const lines = [];
    lines.push(d.content_status ? `ERPNext content: "${d.title || '—'}" (${d.content_status}). Use Edit Title & Description for the texts and search details, and Edit Images in WooCommerce for images and categories.`
      : 'The ERPNext content and price have not been read yet. Publish & Activate reads them first and asks if anything needs your decision.');
    if ((d.changed_fields || []).length) lines.push('Will be updated in WooCommerce: ' + d.changed_fields.join(', ') + '.');
    const open = this.publishDecisions().filter(x => x.kind !== 'approve');
    if (open.length) lines.push('To decide: ' + open.map(x => x.message).join(' | '));
    return lines.join('\n');
  },
  publishPacket() {
    const m = this.selectedMapping();
    const c = this.classification();
    const d = this.publishState()?.defaults || {};
    const chosen = this.chosenClassification();
    const packet = {
      action: 'publish_and_activate',
      visibility: String(selPubVisibility.selectedOptionValue || ''),
      price: this.fieldText(inpPubPrice),
      approve_content: this.needsContentApproval() && Boolean(chkPubApprove.isChecked),
      content_hash: d.content_hash || null,
      acknowledged: chkPubAcknowledge.isChecked ? this.publishDecisions('acknowledge').map(x => x.code) : [],
      classification: chosen && !(c?.state === 'classified' && !c.scheduled && c.current?.category === chosen)
        ? {category: chosen, expected_review: c?.current?.review_id || ''} : null
    };
    if (m) Object.assign(packet, {ecommerce_id: m.ecommerce_id, expected_revision: m.revision});
    else packet.specification = this.publishSpec();
    if (this.newProduct()) {
      packet.product = {
        public_title: this.fieldText(inpPubTitle), category: String(selPubItemGroup.selectedOptionValue || ''), category_confirmed: true,
        short_description: this.toHtml(this.fieldText(inpPubShort)), full_description: this.toHtml(this.fieldText(inpPubFull)),
        weight_oz: this.fieldText(inpPubWeight) || null, currency: 'USD', uom: 'Nos', product_type: 'simple'
      };
      const overrides = this.adminView() ? {sku: this.fieldText(inpNewSku), erp_item_code: this.fieldText(inpNewErpItem)} : {};
      Object.keys(overrides).forEach(key => { if (overrides[key]) packet.product[key] = overrides[key]; });
      const family = this.chosenFamily();
      if (family && !ProductFamilies.membership()) {
        packet.family = {family_key: family.family_key, values: ProductFamilies.parseValues(this.fieldText(inpPubValues), family)};
        packet.visibility = family.catalog_visibility;
      }
      const seo = {seo_title: this.fieldText(inpPubSeoTitle), seo_description: this.fieldText(inpPubSeoDescription)};
      Object.keys(seo).forEach(key => { if (seo[key]) packet.product[key] = seo[key]; });
      const categories = (selPubCategories.selectedOptionValues || []).map(Number);
      if (categories.length) packet.product.woo_category_ids = categories;
    }
    return packet;
  },
  publishMissing() {
    const missing = [];
    const c = this.classification();
    if (!this.selectedMapping() && !selPubItem.selectedOptionValue) missing.push('inventory item');
    if (this.newProduct()) {
      if (!this.selectedMapping() && selPubStatus.selectedOptionValue === 'CHOOSE') missing.push('sellable inventory');
      if (!this.fieldText(inpPubTitle)) missing.push('title');
      const group = String(selPubItemGroup.selectedOptionValue || '');
      if (!this.itemGroups()) missing.push('ERPNext Item Groups (choose Refresh Lists)');
      else if (!(this.itemGroups().groups || []).some(g => g.name === group)) missing.push('ERPNext Item Group');
      const family = this.chosenFamily();
      if (family && !ProductFamilies.membership()) {
        if (family.attributes.some(a => a.key === 'strain')
            && !(this.selectedMapping()?.strain_id || selPubStrain.selectedOptionValue)) missing.push('strain');
        try {
          const values = ProductFamilies.parseValues(this.fieldText(inpPubValues), family);
          this.otherAttributes().filter(a => !values[a.key]).forEach(a => missing.push(`a value for ${a.label}`));
        } catch (error) {
          missing.push(error.message);
        }
      }
      const weight = this.weightProblem(this.fieldText(inpPubWeight));
      if (weight) missing.push(weight);
      if (this.fieldText(inpPubSeoTitle).length > 140) missing.push('a search title of at most 140 characters');
      if (this.fieldText(inpPubSeoDescription).length > 500) missing.push('a search description of at most 500 characters');
    }
    const price = this.priceProblem(this.fieldText(inpPubPrice));
    if (price) missing.push(price);
    if (!selPubVisibility.selectedOptionValue) missing.push('storefront visibility');
    if (['no_item', 'unclassified'].includes(c?.state) && !this.chosenClassification()) {
      missing.push((c.options || []).length ? 'tax classification' : 'tax classifications from ERPNext (choose Refresh Lists)');
    }
    if (this.needsContentApproval() && !chkPubApprove.isChecked) missing.push('approval of the title and descriptions');
    if (this.publishDecisions('acknowledge').length && !chkPubAcknowledge.isChecked) missing.push('confirmation of the points to decide');
    return missing;
  },
  publishIssue() {
    try {
      if (this.loading()) return 'Wait for the active catalog request to complete.';
      if (this.hiddenSelectionIssue()) return this.hiddenSelectionIssue();
      if (this.selectedMapping()) {
        const p = this.publishState();
        if (!p) return this.readiness() ? 'This product cannot be published here.' : 'Wait for the product status to load.';
        if (!p.can_submit) return p.issue || 'This product cannot be published now.';
      }
      const missing = this.publishMissing();
      return missing.length ? 'Still needed: ' + missing.join(', ') + '.' : '';
    } catch (error) {
      return 'Could not check the inputs: ' + (error?.message || String(error));
    }
  },
  // The key is reused only while the answer to the same submission is unknown (for example, a lost
  // connection), so a second click can never create a second product.
  async publishAndActivate() {
    let key = null;
    const result = await this.submit('publish_and_activate', this.publishIssue(), async () => {
      const packet = this.publishPacket();
      const fingerprint = JSON.stringify(packet);
      const open = appsmith.store.catalog_publish_submission;
      key = open?.fingerprint === fingerprint ? open.key : 'publish-' + Date.now().toString(36) + '-' + Math.random().toString(36).slice(2, 10);
      await storeValue('catalog_publish_submission', {key, fingerprint}, false);
      return {...packet, request_key: key};
    }, r => r.duplicate ? `Publication of mapping #${r.ecommerce_id} was already submitted; nothing was repeated.`
      : r.state === 'needs_decision' ? 'Your decision is needed: ' + r.message
        : `Accepted. Mapping #${r.ecommerce_id} is now processed automatically; this page shows the progress.`);
    if (!result) return undefined;
    await removeValue('catalog_publish_submission');
    const typed = this.form();
    await removeValue('catalog_draft_prefill');
    if (this.selectedId() !== Number(result.ecommerce_id)) {
      await storeValue('catalog_selected_id', Number(result.ecommerce_id));
      await storeValue('catalog_form', {id: Number(result.ecommerce_id), values: typed}, false);
      await this.refreshAfterAction();
      await this.startAutoRefresh(true);
    }
    await ProductFamilies.reload();
    return result;
  },
  publishOpen() { return !!this.publishState()?.authorization?.open; },
  async cancelPublish() {
    const m = this.selectedMapping();
    return this.submit('cancel_publish_and_activate', this.publishOpen() ? '' : 'No publication is in progress.',
      () => ({action: 'cancel_publish_and_activate', ecommerce_id: m.ecommerce_id}),
      () => 'Cancelled. Steps that were already completed stay as they are.');
  },
  canRecheck() {
    return !!this.readiness()?.requests?.publication?.needs_review;
  },
  async recheckPublication() {
    const m = this.selectedMapping();
    return this.submit('recheck_publication', this.canRecheck() ? '' : 'No publication check has stopped.',
      () => ({action: 'recheck_publication', ecommerce_id: m.ecommerce_id}),
      r => 'WooCommerce is checked again. Nothing is written if it already matches.' + (r.resumed ? ' Your publication then continues by itself.' : ''));
  },
  publishStepLabel(key) {
    return (this.publishState()?.steps || []).find(s => s.key === key)?.label || key;
  },
  publishProgressText() {
    if (!this.selectedMapping()) return 'Progress appears here after you choose Publish & Activate Product.';
    const p = this.publishState();
    if (!p) return appsmith.store.catalog_readiness_error || 'Checking the product status…';
    const a = p.authorization;
    const steps = p.steps || [];
    const lines = [];
    if (a) {
      const at = `submitted ${this.formatTime(a.authorized_at)} by ${a.authorized_by}`;
      const step = this.publishStepLabel(a.stage);
      const head = {
        accepted: `Accepted (${at}). Processing starts within a minute.`,
        processing: `Processing (${at}): ${a.message || step}`,
        waiting: steps.length && steps.every(s => s.state === 'done')
          ? `Done (${at}). Every step was read back; the request closes within a minute.` : `Waiting (${at}): ${a.message}`,
        needs_decision: `YOUR DECISION IS NEEDED: ${a.message} Then choose Publish & Activate Product again.`,
        failed: `STOPPED at "${step}": ${a.message} Correct the cause, then choose Publish & Activate Product again. Completed steps are not repeated.`,
        completed: a.outcome === 'available' ? `Completed (${at}).` : `Completed (${at}): ${a.message}`,
        cancelled: `${a.message || 'Cancelled'}.`,
        expired: a.message
      }[a.state] || a.message || a.state;
      lines.push(head);
    }
    lines.push(`${steps.filter(s => s.state === 'done').length} of ${steps.length} steps done`);
    const mark = {done: '✓', in_progress: '…', waiting: '…', attention: '!', pending: '○'};
    steps.forEach(s => lines.push(`${mark[s.state] || '○'} ${s.label}`));
    return lines.join('\n');
  },
  publishReadinessText() {
    const p = this.publishState();
    if (!p) return 'Select a product to see whether customers can buy it.';
    const list = x => (x?.missing || []).join(' | ');
    const lines = [];
    lines.push(p.availability?.available ? `Customers can buy this product (${p.availability.stock} in stock, checked ${this.formatTime(p.availability.verified_at)}).`
      : `Customers cannot buy this product yet. ${p.availability?.detail || ''}`.trim());
    const m = this.selectedMapping();
    if (m?.editorial_drift_status === 'drift_detected') {
      lines.push('WooCommerce content differs: ' + (m.editorial_drift_detail
        || 'no field was named by the stock readback; use Check Editorial Content under Advanced Administration.'));
    }
    const last = (this.data().publication_requests || []).find(q => q.ecommerce_id === m?.ecommerce_id);
    if (last && ['failed', 'uncertain'].includes(last.status)) lines.push(`Last publication check ${last.status}: ${last.error || 'no detail'}`);
    if (!this.adminView()) {
      const open = [...(p.technical?.missing || []), ...(p.commercial?.missing || [])];
      if (open.length) lines.push('Still open: ' + open.join(' | '));
      return lines.join('\n');
    }
    lines.push(`Technical readiness: ${p.technical?.ready ? 'ready' : 'not ready' + (list(p.technical) ? ' · ' + list(p.technical) : '')}`);
    lines.push(`Commercial readiness: ${p.commercial?.ready ? 'ready' : 'not ready' + (list(p.commercial) ? ' · ' + list(p.commercial) : '')}`);
    const v = p.remote_state?.verified;
    const o = p.remote_state?.observed;
    const show = x => `status ${x.woo_status || 'unknown'}, visibility ${this.visibilityLabel(x.visibility)}, content ${String(x.editorial || 'unknown').replace(/_/g, ' ')}`;
    lines.push(v ? `Last verified in WooCommerce: ${show(v)} (${this.formatTime(v.observed_at)}).` : 'Last verified in WooCommerce: never.');
    if (o && !o.matches) lines.push(`Latest check (not verified, ${this.formatTime(o.observed_at)}): ${show(o)}.` + (o.detail ? ` ${o.detail}` : ''));
    if (o?.matches && (o.normalized_fields || []).length) lines.push(`WooCommerce stores ${o.normalized_fields.join(', ')} with different HTML; the content is the same.`);
    return lines.join('\n');
  },
  async resetPublishInputs() {
    // A default that does not change keeps the typed value, so inputs are reset when the product changes.
    await removeValue('catalog_form');
    // All at once: one after another, the last resets arrived seconds later and erased what had been chosen.
    await Promise.all(['selPubItem', 'selPubStrain', 'selPubStatus', 'selPubRecipe', 'inpPubTitle', 'selPubItemGroup', 'inpPubShort', 'inpPubFull',
      'inpPubSeoTitle', 'inpPubSeoDescription', 'selPubCategories', 'inpPubWeight', 'inpPubPrice', 'selPubVisibility', 'selPubTax', 'chkPubApprove', 'chkPubAcknowledge',
      'selPubFamily', 'inpPubValues', 'inpNewSku', 'inpNewErpItem'].map(name => resetWidget(name, true)));
  },
  async startNewProduct() {
    await storeValue('catalog_selected_id', 0);
    for (const key of ['catalog_preview', 'catalog_readiness', 'catalog_draft_prefill', 'catalog_publish_submission']) await removeValue(key);
    // Clear the form first: the lists take a while, and the operator may start typing meanwhile.
    await this.resetPublishInputs();
    await this.loadTaxOptions();
    await this.loadItemGroups();
    await this.loadCategories();
    await this.ensureReferenceLists();
  },
  // The ERPNext and WooCommerce lists are read through n8n when the form needs them, not only on a schedule.
  async ensureReferenceLists() {
    const g = appsmith.store.catalog_item_groups;
    if (!g || (g.available && !g.stale) || this.itemGroupRefreshIssue()) return false;
    try {
      await qCatalogAction.run({payload: JSON.stringify({action: 'request_item_group_refresh',
        ecommerce_id: this.selectedMapping()?.ecommerce_id ?? null, reason: 'The product form needs the current lists'})});
      await this.loadItemGroups();
      await this.runLookup();
      await this.startAutoRefresh(true);
      return true;
    } catch (_) {
      return false;  // Refresh Lists stays available and says what failed
    }
  },
  // One submission: validate, send, report, and reload the authoritative state.
  async submit(action, problem, build, describe) {
    if (problem) {
      showAlert(problem, 'warning');
      return undefined;
    }
    await this.keepForm();
    await storeValue('catalog_busy', true, false);
    try {
      const packet = await build();
      const result = this.parse(await qCatalogAction.run({payload: JSON.stringify(packet)}));
      const message = describe(result);
      await this.recordFeedback(action, result.duplicate ? 'duplicate' : 'submitted', message, {ecommerce_id: result.ecommerce_id ?? packet.ecommerce_id ?? null});
      showAlert(message, result.duplicate || result.unchanged ? 'info' : 'success');
      await this.refreshAfterAction();
      await this.startAutoRefresh(true);
      return result;
    } catch (error) {
      const message = error?.message || String(error);
      await this.recordFeedback(action, 'submission_failed', message);
      showAlert(message, 'error');
      await this.refreshAfterAction();
      return undefined;
    } finally {
      await removeValue('catalog_busy');
    }
  },

  async run(action) {
    await this.keepForm();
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
      await this.refreshAfterAction();
      await this.startAutoRefresh(true);
      await resetWidget('chkConfirmLiveImpact', true);
      await resetWidget('chkConfirmAbandon', true);
      await resetWidget('chkConfirmRemoteReviewed', true);
      await resetWidget('chkConfirmSourceKeyWrite', true);
      await resetWidget('chkConfirmLocalOnly', true);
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
      await this.refreshAfterAction();
      return undefined;
    } finally {
      await removeValue('catalog_busy');
      await removeValue('catalog_preview_loading');
    }
  }
};
