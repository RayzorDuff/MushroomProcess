export default {
  // Location-to-expected-state policies on Administration -> Settings (#210).
  // PostgreSQL authorizes and audits every change; these checks only explain refusals early.
  listKey: 'location_policies',
  historyKey: 'location_policy_history',
  selectedKey: 'location_policy_selected',
  draftKey: 'location_policy_draft',
  allHistoryKey: 'location_policy_history_all',
  statusKey: 'location_policy_status',
  busyKey: 'location_policy_busy',

  busy() {
    return appsmith.store[this.busyKey] === true;
  },

  canWrite() {
    return appsmith.store.admin_settings_snapshot?.can_write === true;
  },

  // Every non-terminal location, mapped or not, plus mappings whose location became terminal.
  rows() {
    const list = appsmith.store[this.listKey] || {};
    const policies = Array.isArray(list.policies) ? list.policies : [];
    const locations = Array.isArray(list.locations) ? list.locations : [];
    const listed = new Set(locations.map((row) => String(row.location_id)));
    const merged = locations
      .map((row) => ({ ...row, ...(policies.find((p) => String(p.location_id) === String(row.location_id)) || {}) }))
      .concat(policies.filter((p) => !listed.has(String(p.location_id))).map((p) => ({ ...p, terminal: true })));
    return merged.map((row) => {
      const mapped = row.version !== undefined && row.version !== null;
      let status = 'Not mapped';
      if (mapped) status = row.enabled === true ? 'Enabled' : 'Disabled';
      if (row.terminal === true) status = 'Not used (terminal location)';
      return {
        location_id: row.location_id,
        location_name: row.location_name + (row.location_active === false ? ' (inactive)' : ''),
        expected_status: row.expected_status || '',
        enabled: row.enabled === true,
        status_display: status,
        version: mapped ? Number(row.version) : null,
        notes: row.notes || '',
        updated_at_display: row.updated_at ? moment(row.updated_at).format('YYYY-MM-DD HH:mm') : '—',
        updated_by: row.updated_by || '—',
        terminal: row.terminal === true,
      };
    });
  },

  selected() {
    const id = String(appsmith.store[this.selectedKey] ?? '');
    return this.rows().find((row) => String(row.location_id) === id) || null;
  },

  selectedRowIndex() {
    const id = String(appsmith.store[this.selectedKey] ?? '');
    return this.rows().findIndex((row) => String(row.location_id) === id);
  },

  stateOptions() {
    const states = appsmith.store[this.listKey]?.allowed_states;
    return (Array.isArray(states) ? states : []).map((state) => ({ label: state, value: state }));
  },

  initialDraft(row) {
    return {
      location_id: row ? String(row.location_id) : '',
      state: row ? row.expected_status : '',
      enabled: row && row.version !== null ? row.enabled : true,
      notes: row ? row.notes : '',
      reason: '',
      confirmRemove: false,
    };
  },

  draft() {
    const row = this.selected();
    const stored = appsmith.store[this.draftKey];
    if (row && stored && stored.location_id === String(row.location_id)) return stored;
    return this.initialDraft(row);
  },

  editIssue() {
    if (!this.selected()) return 'Select a location.';
    if (this.busy()) return 'A policy change is in progress.';
    if (this.canWrite()) return '';
    return 'Read-only: changing policies requires the settings.write permission in PostgreSQL.';
  },

  saveIssue() {
    const issue = this.editIssue();
    if (issue) return issue;
    const row = this.selected();
    const draft = this.draft();
    if (row.terminal) return 'A terminal location cannot be mapped. Remove this mapping.';
    if (!this.stateOptions().some((option) => option.value === draft.state)) return 'Choose the expected state.';
    if (row.notes && !draft.notes.trim()) return 'Saved notes can be replaced, not cleared.';
    if (row.version !== null && draft.state === row.expected_status && draft.enabled === row.enabled
      && draft.notes.trim() === row.notes) return 'Nothing has changed.';
    return '';
  },

  removeIssue() {
    const issue = this.editIssue();
    if (issue) return issue;
    if (this.selected().version === null) return 'This location has no mapping.';
    if (this.draft().confirmRemove) return '';
    return 'Tick "Confirm removal" first. To pause a mapping, clear Enabled and save.';
  },

  heading() {
    const list = appsmith.store[this.listKey] || {};
    const check = list.check_enabled === false
      ? 'The location state check is OFF (reconciliation.location_state_check_enabled), so no mapping has an effect.'
      : 'Inventory - Reconcile compares a lot with the state expected at its location.';
    return `Expected lot state by location\n${check}`;
  },

  selectedText() {
    const row = this.selected();
    if (!row) return 'Select a location in the table to view or change its mapping.';
    return `${row.location_name}: ${row.status_display}${row.expected_status ? ` — ${row.expected_status}` : ''}`
      + (row.version === null ? '' : ` (version ${row.version})`);
  },

  statusText() {
    return appsmith.store[this.statusKey] || this.saveIssue() || 'Ready to save.';
  },

  historyRows() {
    const rows = appsmith.store[this.historyKey];
    const side = (state, enabled) => (state ? `${state}${enabled === false ? ' (disabled)' : ''}` : '—');
    return (Array.isArray(rows) ? rows : []).map((row) => ({
      history_id: row.history_id,
      changed_at_display: moment(row.changed_at).format('YYYY-MM-DD HH:mm'),
      location_name: row.location_name || String(row.location_id),
      action: row.action,
      old_display: side(row.old_expected_status, row.old_enabled),
      new_display: side(row.new_expected_status, row.new_enabled),
      changed_by: row.changed_by,
      change_reason: row.change_reason || '—',
      policy_version: row.policy_version,
    }));
  },

  async say(message, kind) {
    await storeValue(this.statusKey, message);
    if (message) showAlert(message, kind || 'info');
  },

  async loadHistory() {
    const row = this.selected();
    const all = appsmith.store[this.allHistoryKey] === true;
    const result = await qLocationPolicyHistory.run({ location_id: all || !row ? null : row.location_id });
    await storeValue(this.historyKey, result?.[0]?.result?.history || []);
  },

  // Keeps the selection; the draft restarts from the saved mapping.
  async refresh() {
    try {
      const result = await qLocationPolicies.run();
      await storeValue(this.listKey, result?.[0]?.result || {});
      if (!this.selected()) await storeValue(this.selectedKey, this.rows()[0]?.location_id ?? '');
      await storeValue(this.draftKey, this.initialDraft(this.selected()));
      await this.loadHistory();
    } catch (error) {
      await this.say(`Location policies could not be loaded: ${error?.message || error}`, 'error');
    }
  },

  // AdminSettings.init calls this before its first refresh, which loads both sections.
  async init() {
    await storeValue(this.busyKey, false);
    await storeValue(this.statusKey, '');
  },

  async select() {
    const id = tblLocationPolicies.selectedRow?.location_id;
    if (id === undefined || id === null || id === '') return;
    await storeValue(this.selectedKey, id);
    await storeValue(this.draftKey, this.initialDraft(this.selected()));
    await storeValue(this.statusKey, '');
    await this.loadHistory();
  },

  async toggleHistory() {
    await storeValue(this.allHistoryKey, chkPolicyHistoryAll.isChecked === true);
    await this.loadHistory();
  },

  async edit(field) {
    const row = this.selected();
    if (!row) return;
    const next = { ...this.draft(), location_id: String(row.location_id) };
    if (field === 'state') next.state = String(selPolicyState.selectedOptionValue || '');
    if (field === 'enabled') next.enabled = chkPolicyEnabled.isChecked === true;
    if (field === 'notes') next.notes = String(inpPolicyNotes.text || '');
    if (field === 'reason') next.reason = String(inpPolicyReason.text || '');
    if (field === 'remove') next.confirmRemove = chkPolicyRemove.isChecked === true;
    await storeValue(this.draftKey, next);
    await storeValue(this.statusKey, '');
  },

  async submit(payload, done) {
    await storeValue(this.busyKey, true);
    try {
      await qLocationPolicyAction.run({ payload: JSON.stringify(payload) });
      await this.say(done, 'success');
    } catch (error) {
      await this.say(`Not saved: ${error?.message || error}`, 'error');
    } finally {
      await storeValue(this.busyKey, false);
    }
    // Also after a refusal: a concurrent change must become visible.
    await this.refresh();
  },

  async save() {
    const issue = this.saveIssue();
    if (issue) return this.say(issue, 'warning');
    const row = this.selected();
    const draft = this.draft();
    return this.submit({
      action: 'upsert',
      location_id: row.location_id,
      expected_status: draft.state,
      enabled: draft.enabled,
      notes: draft.notes.trim(),
      reason: draft.reason.trim(),
      expected_version: row.version === null ? 0 : row.version, // 0: no mapping may exist yet
    }, `Saved ${row.location_name}: ${draft.state}${draft.enabled ? '' : ' (disabled)'}.`);
  },

  async remove() {
    const issue = this.removeIssue();
    if (issue) return this.say(issue, 'warning');
    const row = this.selected();
    return this.submit({
      action: 'delete',
      location_id: row.location_id,
      reason: this.draft().reason.trim(),
      expected_version: row.version,
    }, `Removed the mapping of ${row.location_name}.`);
  },
};
