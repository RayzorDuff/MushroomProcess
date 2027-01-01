export default {
  storeKey: 'admin_settings_snapshot',
  historyKey: 'admin_settings_history',
  selectedKey: 'admin_settings_selected_key',
  filtersKey: 'admin_settings_filters',
  draftKey: 'admin_settings_draft',
  statusKey: 'admin_settings_status',
  busyKey: 'admin_settings_busy',

  snapshot() {
    return appsmith.store[this.storeKey] || {
      operator: this.operatorIdentity(),
      can_write: false,
      permission_checked: 'settings.write',
      groups: [],
      settings: [],
    };
  },

  historySnapshot() {
    return appsmith.store[this.historyKey] || {
      setting_key: null,
      limit: 100,
      history: [],
    };
  },

  operatorIdentity() {
    const email = String(appsmith.user?.email || '').trim().toLowerCase();
    if (email) return email;
    return String(appsmith.user?.name || '').trim();
  },

  busy() {
    return appsmith.store[this.busyKey] === true;
  },

  canWrite() {
    return this.snapshot().can_write === true;
  },

  filters() {
    return appsmith.store[this.filtersKey] || {
      group: 'ALL',
      search: '',
      modifiedOnly: false,
      historySelectedOnly: true,
    };
  },

  allSettings() {
    const rows = this.snapshot().settings;
    return Array.isArray(rows) ? rows : [];
  },

  groupOptions() {
    const groups = Array.isArray(this.snapshot().groups) ? this.snapshot().groups : [];
    const options = [{ label: 'All Groups', value: 'ALL' }];
    for (const g of groups) {
      options.push({ label: String(g), value: String(g) });
    }
    return options;
  },

  formatValue(value) {
    if (value === null || value === undefined) return '—';
    if (typeof value === 'boolean') return value ? 'true' : 'false';
    if (typeof value === 'number' || typeof value === 'string') return String(value);
    if (value && typeof value === 'object' && Array.isArray(value.grouping_dimensions) && Object.keys(value).length === 1) {
      return value.grouping_dimensions.join(', ');
    }
    try {
      return JSON.stringify(value);
    } catch (e) {
      return String(value);
    }
  },

  formatTimestamp(value) {
    if (!value) return '—';
    try {
      return moment(value).format('YYYY-MM-DD HH:mm');
    } catch (e) {
      return String(value);
    }
  },

  statusBadge(row) {
    const parts = [];
    parts.push(row.implementation_status === 'implemented' ? 'Implemented' : 'Prospective');
    if (row.admin_editable === false) parts.push('Read-only');
    if (row.is_modified === true) parts.push('Modified');
    if (row.restart_required === true) parts.push('Restart required');
    return parts.join(' • ');
  },

  filteredSettings() {
    const f = this.filters();
    const group = String(f.group || 'ALL');
    const q = String(f.search || '').trim().toLowerCase();
    const modOnly = f.modifiedOnly === true;
    return this.allSettings()
      .filter((row) => {
        if (group !== 'ALL' && row.setting_group !== group) return false;
        if (modOnly && row.is_modified !== true) return false;
        if (q) {
          const hay = [row.setting_key, row.display_name, row.description, row.setting_group]
            .map((v) => String(v || '').toLowerCase())
            .join(' ');
          if (!hay.includes(q)) return false;
        }
        return true;
      })
      .map((row) => ({
        ...row,
        current_display: this.formatValue(row.value_json),
        default_display: this.formatValue(row.default_value_json),
        status_badge: this.statusBadge(row),
        updated_at_display: this.formatTimestamp(row.updated_at),
        updated_by_display: row.updated_by || '—',
      }));
  },

  selectedSettingKey() {
    const key = appsmith.store[this.selectedKey];
    if (key && this.allSettings().some((row) => row.setting_key === key)) {
      return key;
    }
    const visible = this.filteredSettings();
    return visible.length > 0 ? visible[0].setting_key : '';
  },

  selectedSetting() {
    const key = this.selectedSettingKey();
    if (!key) return null;
    return this.allSettings().find((row) => row.setting_key === key) || null;
  },

  selectedRowIndex() {
    const key = this.selectedSettingKey();
    if (!key) return -1;
    return this.filteredSettings().findIndex((row) => row.setting_key === key);
  },

  isDimensionPolicySchema(row) {
    const schema = row?.validation_schema;
    if (!row || row.value_type !== 'json' || !schema || schema.type !== 'object') return false;
    const prop = schema.properties?.grouping_dimensions;
    return Boolean(
      prop &&
      prop.type === 'string_array' &&
      Array.isArray(prop.allowed_values) &&
      Array.isArray(schema.allowed_keys) &&
      schema.allowed_keys.length === 1 &&
      schema.allowed_keys[0] === 'grouping_dimensions'
    );
  },

  editorKind() {
    const row = this.selectedSetting();
    if (!row) return 'none';
    if (Array.isArray(row.allowed_values) && row.allowed_values.length > 0) return 'select';
    if (row.value_type === 'boolean') return 'boolean';
    if (row.value_type === 'integer') return 'integer';
    if (row.value_type === 'numeric') return 'numeric';
    if (row.value_type === 'text') return 'text';
    if (this.isDimensionPolicySchema(row)) return 'dimension_multi';
    return 'json';
  },

  draftState() {
    const row = this.selectedSetting();
    const stored = appsmith.store[this.draftKey];
    if (row && stored && stored.key === row.setting_key) {
      return stored;
    }
    return this.buildInitialDraft(row);
  },

  buildInitialDraft(row) {
    if (!row) {
      return {
        key: '',
        boolVal: false,
        selectVal: '',
        textVal: '',
        dimensionsVal: [],
        reason: '',
      };
    }
    const kind = this.editorKindForRow(row);
    let textVal = '';
    let selectVal = '';
    let boolVal = false;
    let dimensionsVal = [];
    if (kind === 'boolean') {
      boolVal = row.value_json === true;
    } else if (kind === 'select') {
      selectVal = String(row.value_json ?? '');
    } else if (kind === 'dimension_multi') {
      dimensionsVal = Array.isArray(row.value_json?.grouping_dimensions)
        ? [...row.value_json.grouping_dimensions]
        : [];
    } else if (kind === 'json') {
      textVal = JSON.stringify(row.value_json, null, 2);
    } else {
      textVal = String(row.value_json ?? '');
    }
    return {
      key: row.setting_key,
      boolVal,
      selectVal,
      textVal,
      dimensionsVal,
      reason: '',
    };
  },

  editorKindForRow(row) {
    if (!row) return 'none';
    if (Array.isArray(row.allowed_values) && row.allowed_values.length > 0) return 'select';
    if (row.value_type === 'boolean') return 'boolean';
    if (row.value_type === 'integer') return 'integer';
    if (row.value_type === 'numeric') return 'numeric';
    if (row.value_type === 'text') return 'text';
    if (this.isDimensionPolicySchema(row)) return 'dimension_multi';
    return 'json';
  },

  draftBoolean() {
    return this.draftState().boolVal === true;
  },

  draftSelect() {
    return String(this.draftState().selectVal ?? '');
  },

  draftText() {
    return String(this.draftState().textVal ?? '');
  },

  draftDimensions() {
    const vals = this.draftState().dimensionsVal;
    return Array.isArray(vals) ? vals : [];
  },

  draftReason() {
    return String(this.draftState().reason ?? '');
  },

  allowedOptions() {
    const row = this.selectedSetting();
    if (!row || !Array.isArray(row.allowed_values)) return [];
    return row.allowed_values.map((v) => ({
      label: String(v),
      value: String(v),
    }));
  },

  dimensionOptions() {
    const row = this.selectedSetting();
    const prop = row?.validation_schema?.properties?.grouping_dimensions;
    if (!prop || !Array.isArray(prop.allowed_values)) return [];
    const required = new Set(Array.isArray(prop.required_values) ? prop.required_values : []);
    return prop.allowed_values.map((v) => ({
      label: required.has(v) ? `${v} (required)` : String(v),
      value: String(v),
    }));
  },

  parseDraftValue(row, draft) {
    if (!row) return { ok: false, error: 'Select a setting first.' };
    const kind = this.editorKindForRow(row);
    if (kind === 'boolean') {
      return { ok: true, value: draft.boolVal === true };
    }
    if (kind === 'select') {
      const raw = String(draft.selectVal ?? '');
      const allowed = Array.isArray(row.allowed_values) ? row.allowed_values : [];
      const match = allowed.find((item) => String(item) === raw);
      if (match === undefined) {
        return { ok: false, error: `Choose one of: ${allowed.join(', ')}` };
      }
      return { ok: true, value: match };
    }
    if (kind === 'integer') {
      const raw = String(draft.textVal ?? '').trim();
      if (!/^-?\d+$/.test(raw)) {
        return { ok: false, error: 'Enter a whole integer value.' };
      }
      const num = Number(raw);
      if (!Number.isSafeInteger(num) || num < -2147483648 || num > 2147483647) {
        return { ok: false, error: 'Integer is out of supported range.' };
      }
      if (row.min_value !== null && row.min_value !== undefined && num < Number(row.min_value)) {
        return { ok: false, error: `Value must be at least ${row.min_value}.` };
      }
      if (row.max_value !== null && row.max_value !== undefined && num > Number(row.max_value)) {
        return { ok: false, error: `Value must be at most ${row.max_value}.` };
      }
      return { ok: true, value: num };
    }
    if (kind === 'numeric') {
      const raw = String(draft.textVal ?? '').trim();
      if (!/^-?\d+(?:\.\d+)?$/.test(raw)) {
        return { ok: false, error: 'Enter a valid numeric value.' };
      }
      const num = Number(raw);
      if (!Number.isFinite(num)) {
        return { ok: false, error: 'Enter a finite number.' };
      }
      if (row.min_value !== null && row.min_value !== undefined && num < Number(row.min_value)) {
        return { ok: false, error: `Value must be at least ${row.min_value}.` };
      }
      if (row.max_value !== null && row.max_value !== undefined && num > Number(row.max_value)) {
        return { ok: false, error: `Value must be at most ${row.max_value}.` };
      }
      return { ok: true, value: num };
    }
    if (kind === 'text') {
      const raw = String(draft.textVal ?? '');
      const schema = row.validation_schema || {};
      if (schema.allow_blank === false && raw.trim() === '') {
        return { ok: false, error: 'Value cannot be blank.' };
      }
      if (schema.min_length !== undefined && raw.length < Number(schema.min_length)) {
        return { ok: false, error: `Enter at least ${schema.min_length} characters.` };
      }
      if (schema.max_length !== undefined && raw.length > Number(schema.max_length)) {
        return { ok: false, error: `Use at most ${schema.max_length} characters.` };
      }
      if (Array.isArray(schema.url_schemes)) {
        if (/\s|@/.test(raw)) {
          return { ok: false, error: 'URL must not contain spaces or embedded credentials.' };
        }
        const lower = raw.toLowerCase();
        const schemeOk = schema.url_schemes.some((s) => lower.startsWith(`${String(s).toLowerCase()}://`));
        if (!schemeOk) {
          return { ok: false, error: `URL must start with one of: ${schema.url_schemes.join(', ')}` };
        }
      }
      return { ok: true, value: raw };
    }
    if (kind === 'dimension_multi') {
      const vals = Array.isArray(draft.dimensionsVal) ? draft.dimensionsVal.map(String) : [];
      const prop = row.validation_schema?.properties?.grouping_dimensions || {};
      const allowed = new Set(Array.isArray(prop.allowed_values) ? prop.allowed_values : []);
      const required = Array.isArray(prop.required_values) ? prop.required_values : [];
      const unique = [];
      for (const item of vals) {
        if (!allowed.has(item)) {
          return { ok: false, error: `Dimension "${item}" is not in the allowlist.` };
        }
        if (!unique.includes(item)) unique.push(item);
      }
      for (const req of required) {
        if (!unique.includes(req)) {
          return { ok: false, error: `Mandatory dimension "${req}" cannot be removed.` };
        }
      }
      if (prop.min_items !== undefined && unique.length < Number(prop.min_items)) {
        return { ok: false, error: `Select at least ${prop.min_items} dimension(s).` };
      }
      if (prop.max_items !== undefined && unique.length > Number(prop.max_items)) {
        return { ok: false, error: `Select at most ${prop.max_items} dimension(s).` };
      }
      return { ok: true, value: { grouping_dimensions: unique } };
    }
    try {
      const parsed = JSON.parse(String(draft.textVal ?? ''));
      if (parsed === null || typeof parsed !== 'object') {
        return { ok: false, error: 'JSON setting must be an object or array.' };
      }
      return { ok: true, value: parsed };
    } catch (e) {
      return { ok: false, error: `Invalid JSON: ${e.message}` };
    }
  },

  valuesEqual(a, b) {
    return JSON.stringify(a) === JSON.stringify(b);
  },

  canEditSelected() {
    const row = this.selectedSetting();
    return Boolean(row && row.admin_editable === true && this.canWrite() && !this.busy());
  },

  saveIssue() {
    const row = this.selectedSetting();
    if (!row) return 'Select a setting to edit.';
    if (this.busy()) return 'A settings operation is in progress.';
    if (!this.canWrite()) return 'Write access requires the settings.write permission in PostgreSQL.';
    if (row.admin_editable !== true) return 'This setting is read-only and cannot be edited here.';
    const parsed = this.parseDraftValue(row, this.draftState());
    if (!parsed.ok) return parsed.error;
    if (this.valuesEqual(parsed.value, row.value_json)) return 'Value matches the currently saved setting.';
    return '';
  },

  resetIssue() {
    const row = this.selectedSetting();
    if (!row) return 'Select a setting to reset.';
    if (this.busy()) return 'A settings operation is in progress.';
    if (!this.canWrite()) return 'Reset requires the settings.write permission in PostgreSQL.';
    if (row.admin_editable !== true) return 'This setting is read-only and cannot be reset.';
    if (row.is_modified !== true) return 'Setting is already at its default value.';
    return '';
  },

  canSave() {
    return this.saveIssue() === '';
  },

  canReset() {
    return this.resetIssue() === '';
  },

  bannerText() {
    const snap = this.snapshot();
    const total = this.allSettings().length;
    const modified = this.allSettings().filter((r) => r.is_modified === true).length;
    const op = snap.operator || this.operatorIdentity() || '(unauthenticated)';
    const access = snap.can_write === true
      ? `Write authorized (${snap.permission_checked || 'settings.write'})`
      : `Read-only view (missing ${snap.permission_checked || 'settings.write'} database authorization)`;
    return [
      `Operator: ${op}  •  Access: ${access}  •  Settings: ${total} (${modified} modified from default)`,
      'Policy registry only: credentials, secrets, and machine-local .env settings stay outside this registry. Prospective settings do not activate unimplemented features.',
    ].join('\n');
  },

  selectedHeading() {
    const row = this.selectedSetting();
    if (!row) return 'Select a setting from the table above to inspect or edit.';
    return `${row.display_name}  (${row.setting_key})  —  ${this.statusBadge(row)}  •  v${row.version}`;
  },

  selectedDetailsText() {
    const row = this.selectedSetting();
    if (!row) return 'No setting selected.';
    const constraints = [];
    constraints.push(`Type: ${row.value_type}`);
    if (Array.isArray(row.allowed_values) && row.allowed_values.length > 0) {
      constraints.push(`Allowed: ${row.allowed_values.join(', ')}`);
    }
    if (row.min_value !== null && row.min_value !== undefined) {
      constraints.push(`Min: ${row.min_value}`);
    }
    if (row.max_value !== null && row.max_value !== undefined) {
      constraints.push(`Max: ${row.max_value}`);
    }
    if (this.isDimensionPolicySchema(row)) {
      const prop = row.validation_schema.properties.grouping_dimensions;
      constraints.push(`Mandatory: ${(prop.required_values || []).join(', ')}`);
      constraints.push(`Allowlisted: ${(prop.allowed_values || []).join(', ')}`);
    }
    return [
      row.description || 'No description provided.',
      `Current: ${this.formatValue(row.value_json)}   |   Default: ${this.formatValue(row.default_value_json)}   |   ${constraints.join(' • ')}`,
      `Last changed: ${this.formatTimestamp(row.updated_at)} by ${row.updated_by || '—'}`,
    ].join('\n');
  },

  statusMessage() {
    const stored = appsmith.store[this.statusKey];
    if (stored && stored.message) return stored.message;
    const issue = this.saveIssue();
    if (issue && issue !== 'Value matches the currently saved setting.') return issue;
    return 'Ready.';
  },

  historyHeading() {
    const f = this.filters();
    const row = this.selectedSetting();
    if (f.historySelectedOnly === true && row) {
      return `Change History — ${row.setting_key}`;
    }
    return 'Change History — All Settings';
  },

  historyRows() {
    const rows = this.historySnapshot().history;
    if (!Array.isArray(rows)) return [];
    return rows.map((h) => ({
      ...h,
      changed_at_display: this.formatTimestamp(h.changed_at),
      old_display: this.formatValue(h.old_value_json),
      new_display: this.formatValue(h.new_value_json),
      change_reason_display: h.change_reason || '—',
    }));
  },

  extractResult(response) {
    if (Array.isArray(response) && response.length > 0 && response[0]?.result !== undefined) {
      return response[0].result;
    }
    return response;
  },

  errorMessage(err) {
    return String(err?.message || err?.data || err || 'Unexpected error').trim();
  },

  async init() {
    await storeValue(this.busyKey, false);
    if (!appsmith.store[this.filtersKey]) {
      await storeValue(this.filtersKey, {
        group: 'ALL',
        search: '',
        modifiedOnly: false,
        historySelectedOnly: true,
      });
    }
    await LocationPolicies.init();
    await this.refresh();
  },

  async refresh() {
    await storeValue(this.busyKey, true);
    try {
      const listRaw = await qSettingsList.run();
      const list = this.extractResult(listRaw) || { groups: [], settings: [], can_write: false };
      await storeValue(this.storeKey, list);
      const settings = Array.isArray(list.settings) ? list.settings : [];
      const currentKey = appsmith.store[this.selectedKey];
      const keep = settings.find((r) => r.setting_key === currentKey) || settings[0] || null;
      await storeValue(this.selectedKey, keep ? keep.setting_key : '');
      await storeValue(this.draftKey, this.buildInitialDraft(keep));
      await this.loadHistory(keep ? keep.setting_key : null);
      await LocationPolicies.refresh();
    } catch (err) {
      const msg = `Failed to load application settings: ${this.errorMessage(err)}`;
      await storeValue(this.statusKey, { tone: 'error', message: msg });
      showAlert(msg, 'error');
    } finally {
      await storeValue(this.busyKey, false);
    }
  },

  async loadHistory(selectedKeyOverride) {
    const f = this.filters();
    const targetKey = f.historySelectedOnly === true
      ? (selectedKeyOverride !== undefined ? selectedKeyOverride : this.selectedSettingKey())
      : null;
    const raw = await qSettingsHistory.run({
      setting_key: targetKey || null,
      limit: 100,
    });
    const hist = this.extractResult(raw) || { setting_key: targetKey, limit: 100, history: [] };
    await storeValue(this.historyKey, hist);
  },

  async refreshHistory() {
    const f = {
      ...this.filters(),
      historySelectedOnly: chkHistorySelectedOnly.isChecked === true,
    };
    await storeValue(this.filtersKey, f);
    try {
      await this.loadHistory();
    } catch (err) {
      const msg = `Failed to load change history: ${this.errorMessage(err)}`;
      await storeValue(this.statusKey, { tone: 'error', message: msg });
      showAlert(msg, 'error');
    }
  },

  async onFilterChange() {
    const nextFilters = {
      ...this.filters(),
      group: String(selSettingsGroup.selectedOptionValue || 'ALL'),
      search: String(inpSettingsSearch.text || ''),
      modifiedOnly: chkModifiedOnly.isChecked === true,
    };
    await storeValue(this.filtersKey, nextFilters);
    const visible = this.filteredSettings();
    const currentKey = appsmith.store[this.selectedKey];
    const match = visible.find((r) => r.setting_key === currentKey) || visible[0] || null;
    if ((match ? match.setting_key : '') !== (currentKey || '')) {
      await storeValue(this.selectedKey, match ? match.setting_key : '');
      await storeValue(this.draftKey, this.buildInitialDraft(match));
      await this.loadHistory(match ? match.setting_key : null);
    }
  },

  async selectSetting() {
    const row = tblSettings.selectedRow;
    if (!row || !row.setting_key) return;
    const full = this.allSettings().find((s) => s.setting_key === row.setting_key) || null;
    await storeValue(this.selectedKey, full ? full.setting_key : '');
    await storeValue(this.draftKey, this.buildInitialDraft(full));
    await storeValue(this.statusKey, { tone: 'info', message: '' });
    if (this.filters().historySelectedOnly === true) {
      await this.loadHistory(full ? full.setting_key : null);
    }
  },

  async onDraftChange(control) {
    const row = this.selectedSetting();
    if (!row) return;
    const next = { ...this.draftState(), key: row.setting_key };
    if (control === 'boolean') {
      next.boolVal = chkEditBoolean.isChecked === true;
    } else if (control === 'select') {
      next.selectVal = String(selEditAllowed.selectedOptionValue ?? '');
    } else if (control === 'number') {
      next.textVal = String(inpEditNumber.text ?? '');
    } else if (control === 'text') {
      next.textVal = String(inpEditText.text ?? '');
    } else if (control === 'dimension_multi') {
      next.dimensionsVal = Array.isArray(msEditDimensions.selectedOptionValues)
        ? [...msEditDimensions.selectedOptionValues]
        : [];
    } else if (control === 'json') {
      next.textVal = String(inpEditJson.text ?? '');
    } else if (control === 'reason') {
      next.reason = String(inpChangeReason.text ?? '');
    }
    await storeValue(this.draftKey, next);
    await storeValue(this.statusKey, { tone: 'info', message: '' });
  },

  async saveSelected() {
    const row = this.selectedSetting();
    const issue = this.saveIssue();
    if (issue) {
      await storeValue(this.statusKey, { tone: 'error', message: issue });
      showAlert(issue, 'warning');
      return;
    }
    const draft = this.draftState();
    const parsed = this.parseDraftValue(row, draft);
    if (!parsed.ok) {
      await storeValue(this.statusKey, { tone: 'error', message: parsed.error });
      showAlert(parsed.error, 'error');
      return;
    }
    await storeValue(this.busyKey, true);
    try {
      const payload = {
        action: 'set',
        setting_key: row.setting_key,
        value_json: parsed.value,
        reason: String(draft.reason || '').trim() || null,
        expected_version: row.version,
      };
      const raw = await qSettingsAction.run({ payload: JSON.stringify(payload) });
      const res = this.extractResult(raw) || {};
      const restartNote = res.restart_required === true
        ? ' Dependent service restart may be required for this setting to take effect.'
        : '';
      const msg = res.changed === true
        ? `Saved ${row.setting_key} (v${res.version}).${restartNote}`
        : `No change recorded for ${row.setting_key}.`;
      await storeValue(this.statusKey, { tone: 'success', message: msg });
      showAlert(msg, 'success');
      await this.refresh();
    } catch (err) {
      const msg = `Save rejected: ${this.errorMessage(err)}`;
      await storeValue(this.statusKey, { tone: 'error', message: msg });
      showAlert(msg, 'error');
    } finally {
      await storeValue(this.busyKey, false);
    }
  },

  async resetSelected() {
    const row = this.selectedSetting();
    const issue = this.resetIssue();
    if (issue) {
      await storeValue(this.statusKey, { tone: 'error', message: issue });
      showAlert(issue, 'warning');
      return;
    }
    const draft = this.draftState();
    await storeValue(this.busyKey, true);
    try {
      const payload = {
        action: 'reset',
        setting_key: row.setting_key,
        reason: String(draft.reason || '').trim() || 'Reset to default via Administration Settings',
        expected_version: row.version,
      };
      const raw = await qSettingsAction.run({ payload: JSON.stringify(payload) });
      const res = this.extractResult(raw) || {};
      const restartNote = res.restart_required === true
        ? ' Dependent service restart may be required for this setting to take effect.'
        : '';
      const msg = res.reset === true
        ? `Reset ${row.setting_key} to default (v${res.version}).${restartNote}`
        : `${row.setting_key} was already at its default value.`;
      await storeValue(this.statusKey, { tone: 'success', message: msg });
      showAlert(msg, 'success');
      await this.refresh();
    } catch (err) {
      const msg = `Reset rejected: ${this.errorMessage(err)}`;
      await storeValue(this.statusKey, { tone: 'error', message: msg });
      showAlert(msg, 'error');
    } finally {
      await storeValue(this.busyKey, false);
    }
  },
};
