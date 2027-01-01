#!/usr/bin/env node
'use strict';

const assert = require('assert');
const fs = require('fs');
const path = require('path');

const ROOT = path.resolve(__dirname, '..');
const source = fs.readFileSync(path.join(ROOT, 'appsmith/admin_settings.js'), 'utf8')
  .replace(/^\s*export\s+default\s+/, '')
  .replace(/;\s*$/, '');

function makeHarness({ canWrite = true, operator = 'admin@example.test', settings = null, onAction = null } = {}) {
  const store = {};
  const alerts = [];
  const calls = { list: [], history: [], action: [], policies: [] };
  let currentSettings = settings || [
    {
      setting_key: 'system.cultivation_operating_timezone',
      setting_group: 'System',
      display_name: 'Cultivation operating timezone',
      description: 'Read-only timezone.',
      implementation_status: 'implemented',
      value_type: 'text',
      value_json: 'America/Denver',
      default_value_json: 'America/Denver',
      is_modified: false,
      allowed_values: null,
      min_value: null,
      max_value: null,
      validation_schema: { allow_blank: false, max_length: 64 },
      admin_editable: false,
      restart_required: false,
      version: 1,
      updated_at: '2026-12-25T12:00:00Z',
      updated_by: 'migration 108',
    },
    {
      setting_key: 'forecasting.enabled',
      setting_group: 'Forecasting',
      display_name: 'Enable lifecycle forecasting',
      description: 'Prospective toggle.',
      implementation_status: 'prospective',
      value_type: 'boolean',
      value_json: true,
      default_value_json: true,
      is_modified: false,
      allowed_values: null,
      min_value: null,
      max_value: null,
      validation_schema: null,
      admin_editable: true,
      restart_required: false,
      version: 1,
      updated_at: '2026-12-25T12:00:00Z',
      updated_by: 'migration 108',
    },
    {
      setting_key: 'forecasting.minimum_confidence_to_display',
      setting_group: 'Forecasting',
      display_name: 'Minimum confidence to display (%)',
      description: 'Prospective threshold.',
      implementation_status: 'prospective',
      value_type: 'integer',
      value_json: 0,
      default_value_json: 0,
      is_modified: false,
      allowed_values: null,
      min_value: 0,
      max_value: 100,
      validation_schema: null,
      admin_editable: true,
      restart_required: false,
      version: 2,
      updated_at: '2026-12-25T12:00:00Z',
      updated_by: 'migration 108',
    },
    {
      setting_key: 'printing.default_label_width_in',
      setting_group: 'Printing',
      display_name: 'Default label width (inches)',
      description: 'Prospective width.',
      implementation_status: 'prospective',
      value_type: 'numeric',
      value_json: 4.0,
      default_value_json: 4.0,
      is_modified: false,
      allowed_values: null,
      min_value: 1.0,
      max_value: 8.5,
      validation_schema: null,
      admin_editable: true,
      restart_required: true,
      version: 1,
      updated_at: '2026-12-25T12:00:00Z',
      updated_by: 'migration 108',
    },
    {
      setting_key: 'printing.qr_resolver_base_url',
      setting_group: 'Printing',
      display_name: 'QR resolver base URL',
      description: 'Prospective URL.',
      implementation_status: 'prospective',
      value_type: 'text',
      value_json: 'https://qr.danks.store/r',
      default_value_json: 'https://qr.danks.store/r',
      is_modified: false,
      allowed_values: null,
      min_value: null,
      max_value: null,
      validation_schema: { allow_blank: false, max_length: 255, url_schemes: ['https', 'http'] },
      admin_editable: true,
      restart_required: true,
      version: 1,
      updated_at: '2026-12-25T12:00:00Z',
      updated_by: 'migration 108',
    },
    {
      setting_key: 'commerce.default_provider',
      setting_group: 'Commerce',
      display_name: 'Default commerce provider',
      description: 'Prospective default provider.',
      implementation_status: 'prospective',
      value_type: 'text',
      value_json: 'woocommerce',
      default_value_json: 'woocommerce',
      is_modified: false,
      allowed_values: ['woocommerce', 'ecwid'],
      min_value: null,
      max_value: null,
      validation_schema: null,
      admin_editable: true,
      restart_required: false,
      version: 1,
      updated_at: '2026-12-25T12:00:00Z',
      updated_by: 'migration 108',
    },
    {
      setting_key: 'qr_context.harvest',
      setting_group: 'QR Context',
      display_name: 'QR candidate grouping — Harvest',
      description: 'Prospective QR grouping.',
      implementation_status: 'prospective',
      value_type: 'json',
      value_json: { grouping_dimensions: ['strain_id'] },
      default_value_json: { grouping_dimensions: ['strain_id'] },
      is_modified: false,
      allowed_values: null,
      min_value: null,
      max_value: null,
      validation_schema: {
        type: 'object',
        required_keys: ['grouping_dimensions'],
        allowed_keys: ['grouping_dimensions'],
        properties: {
          grouping_dimensions: {
            type: 'string_array',
            required_values: ['strain_id'],
            allowed_values: ['strain_id', 'item_category', 'item_id', 'location_id'],
            unique_items: true,
            min_items: 1,
            max_items: 4,
          },
        },
      },
      admin_editable: true,
      restart_required: false,
      version: 1,
      updated_at: '2026-12-25T12:00:00Z',
      updated_by: 'migration 108',
    },
    {
      setting_key: 'custom.generic_json',
      setting_group: 'System',
      display_name: 'Generic JSON',
      description: 'Generic JSON setting.',
      implementation_status: 'prospective',
      value_type: 'json',
      value_json: { mode: 'safe' },
      default_value_json: { mode: 'safe' },
      is_modified: false,
      allowed_values: null,
      min_value: null,
      max_value: null,
      validation_schema: null,
      admin_editable: true,
      restart_required: false,
      version: 1,
      updated_at: '2026-12-25T12:00:00Z',
      updated_by: 'migration 108',
    },
  ];

  const history = [];
  const widgets = {
    selSettingsGroup: { selectedOptionValue: 'ALL' },
    inpSettingsSearch: { text: '' },
    chkModifiedOnly: { isChecked: false },
    chkHistorySelectedOnly: { isChecked: true },
    tblSettings: { selectedRow: null },
    chkEditBoolean: { isChecked: false },
    selEditAllowed: { selectedOptionValue: '' },
    inpEditNumber: { text: '' },
    inpEditText: { text: '' },
    msEditDimensions: { selectedOptionValues: [] },
    inpEditJson: { text: '' },
    inpChangeReason: { text: '' },
  };

  const ctx = {
    appsmith: {
      store,
      user: { email: operator, name: 'Admin' },
    },
    moment: (v) => ({ format: () => String(v).slice(0, 16).replace('T', ' ') }),
    storeValue: async (k, v) => { store[k] = v; },
    showAlert: (message, level) => { alerts.push({ message, level }); },
    qSettingsList: {
      run: async () => {
        calls.list.push(true);
        const groups = [...new Set(currentSettings.map((s) => s.setting_group))].sort();
        return [{
          result: {
            operator,
            can_write: canWrite,
            permission_checked: 'settings.write',
            groups,
            settings: JSON.parse(JSON.stringify(currentSettings)),
          },
        }];
      },
    },
    qSettingsHistory: {
      run: async (params) => {
        calls.history.push(params);
        const filtered = params.setting_key
          ? history.filter((h) => h.setting_key === params.setting_key)
          : history;
        return [{ result: { setting_key: params.setting_key, limit: params.limit, history: [...filtered] } }];
      },
    },
    qSettingsAction: {
      run: async (params) => {
        const payload = JSON.parse(params.payload);
        calls.action.push(payload);
        if (onAction) return onAction(payload, currentSettings, history);
        const row = currentSettings.find((s) => s.setting_key === payload.setting_key);
        if (!row) throw new Error('Unknown application setting');
        if (payload.expected_version !== row.version) {
          throw new Error('Setting was modified concurrently');
        }
        const oldVal = row.value_json;
        if (payload.action === 'set') {
          row.value_json = payload.value_json;
          row.is_modified = JSON.stringify(row.value_json) !== JSON.stringify(row.default_value_json);
          row.version += 1;
          row.updated_by = operator;
          history.unshift({
            history_id: history.length + 1,
            setting_key: row.setting_key,
            action: 'set',
            old_value_json: oldVal,
            new_value_json: row.value_json,
            setting_version: row.version,
            changed_at: '2026-12-25T13:00:00Z',
            changed_by: operator,
            change_reason: payload.reason,
          });
          return [{ result: { ok: true, changed: true, version: row.version, restart_required: row.restart_required } }];
        }
        if (payload.action === 'reset') {
          row.value_json = row.default_value_json;
          row.is_modified = false;
          row.version += 1;
          row.updated_by = operator;
          history.unshift({
            history_id: history.length + 1,
            setting_key: row.setting_key,
            action: 'reset',
            old_value_json: oldVal,
            new_value_json: row.value_json,
            setting_version: row.version,
            changed_at: '2026-12-25T13:05:00Z',
            changed_by: operator,
            change_reason: payload.reason,
          });
          return [{ result: { ok: true, changed: true, reset: true, version: row.version, restart_required: row.restart_required } }];
        }
        throw new Error('Unsupported action');
      },
    },
    LocationPolicies: { init: async () => { calls.policies.push('init'); }, refresh: async () => { calls.policies.push('refresh'); } },
    ...widgets,
  };

  const fn = new Function(...Object.keys(ctx), `return (${source});`);
  const AdminSettings = fn(...Object.values(ctx));
  return { AdminSettings, store, alerts, calls, widgets, currentSettings };
}

async function run() {
  // 1. Editor kinds, read-only enforcement, and validation for all setting types.
  const h = makeHarness({ canWrite: true });
  await h.AdminSettings.init();
  assert.strictEqual(h.AdminSettings.canWrite(), true);
  assert.deepStrictEqual(h.calls.policies, ['init', 'refresh']);  // the page loads the location policies too (#210)
  assert.strictEqual(h.AdminSettings.filteredSettings().length, 8);

  // Read-only setting blocks edit/save/reset even for authorized admin.
  h.widgets.tblSettings.selectedRow = { setting_key: 'system.cultivation_operating_timezone' };
  await h.AdminSettings.selectSetting();
  assert.strictEqual(h.AdminSettings.editorKind(), 'text');
  assert.strictEqual(h.AdminSettings.canEditSelected(), false);
  assert.strictEqual(h.AdminSettings.canSave(), false);
  assert.match(h.AdminSettings.saveIssue(), /read-only/i);

  // Boolean setting edit + save + reset.
  h.widgets.tblSettings.selectedRow = { setting_key: 'forecasting.enabled' };
  await h.AdminSettings.selectSetting();
  assert.strictEqual(h.AdminSettings.editorKind(), 'boolean');
  assert.strictEqual(h.AdminSettings.draftBoolean(), true);
  assert.strictEqual(h.AdminSettings.canSave(), false); // unchanged
  h.widgets.chkEditBoolean.isChecked = false;
  await h.AdminSettings.onDraftChange('boolean');
  h.widgets.inpChangeReason.text = 'Pause forecasting during calibration';
  await h.AdminSettings.onDraftChange('reason');
  assert.strictEqual(h.AdminSettings.canSave(), true);
  await h.AdminSettings.saveSelected();
  assert.strictEqual(h.calls.action[0].action, 'set');
  assert.strictEqual(h.calls.action[0].value_json, false);
  assert.strictEqual(h.calls.action[0].expected_version, 1);
  assert.strictEqual(h.AdminSettings.selectedSetting().value_json, false);
  assert.strictEqual(h.AdminSettings.canReset(), true);
  await h.AdminSettings.resetSelected();
  assert.strictEqual(h.calls.action[1].action, 'reset');
  assert.strictEqual(h.calls.action[1].expected_version, 2);
  assert.strictEqual(h.AdminSettings.selectedSetting().value_json, true);
  assert.strictEqual(h.AdminSettings.canReset(), false);
  assert.strictEqual(h.AdminSettings.historyRows().length, 2);

  // Integer validation (reject decimals and out-of-range).
  h.widgets.tblSettings.selectedRow = { setting_key: 'forecasting.minimum_confidence_to_display' };
  await h.AdminSettings.selectSetting();
  assert.strictEqual(h.AdminSettings.editorKind(), 'integer');
  h.widgets.inpEditNumber.text = '12.5';
  await h.AdminSettings.onDraftChange('number');
  assert.match(h.AdminSettings.saveIssue(), /whole integer/i);
  h.widgets.inpEditNumber.text = '150';
  await h.AdminSettings.onDraftChange('number');
  assert.match(h.AdminSettings.saveIssue(), /at most 100/i);
  h.widgets.inpEditNumber.text = '75';
  await h.AdminSettings.onDraftChange('number');
  assert.strictEqual(h.AdminSettings.canSave(), true);

  // Numeric validation + restart_required messaging.
  h.widgets.tblSettings.selectedRow = { setting_key: 'printing.default_label_width_in' };
  await h.AdminSettings.selectSetting();
  assert.strictEqual(h.AdminSettings.editorKind(), 'numeric');
  h.widgets.inpEditNumber.text = '4.25';
  await h.AdminSettings.onDraftChange('number');
  await h.AdminSettings.saveSelected();
  assert.match(h.AdminSettings.statusMessage(), /restart may be required/i);

  // Text URL validation (reject javascript: and embedded credentials).
  h.widgets.tblSettings.selectedRow = { setting_key: 'printing.qr_resolver_base_url' };
  await h.AdminSettings.selectSetting();
  assert.strictEqual(h.AdminSettings.editorKind(), 'text');
  h.widgets.inpEditText.text = 'javascript:alert(1)';
  await h.AdminSettings.onDraftChange('text');
  assert.match(h.AdminSettings.saveIssue(), /URL must start with/i);
  h.widgets.inpEditText.text = 'https://user:pass@qr.example/r';
  await h.AdminSettings.onDraftChange('text');
  assert.match(h.AdminSettings.saveIssue(), /embedded credentials/i);

  // Select (allowed_values) validation.
  h.widgets.tblSettings.selectedRow = { setting_key: 'commerce.default_provider' };
  await h.AdminSettings.selectSetting();
  assert.strictEqual(h.AdminSettings.editorKind(), 'select');
  assert.deepStrictEqual(h.AdminSettings.allowedOptions().map((o) => o.value), ['woocommerce', 'ecwid']);
  h.widgets.selEditAllowed.selectedOptionValue = 'shopify';
  await h.AdminSettings.onDraftChange('select');
  assert.match(h.AdminSettings.saveIssue(), /Choose one of/i);
  h.widgets.selEditAllowed.selectedOptionValue = 'ecwid';
  await h.AdminSettings.onDraftChange('select');
  assert.strictEqual(h.AdminSettings.canSave(), true);

  // QR Context allowlisted grouping dimensions (mandatory strain_id + allowlist).
  h.widgets.tblSettings.selectedRow = { setting_key: 'qr_context.harvest' };
  await h.AdminSettings.selectSetting();
  assert.strictEqual(h.AdminSettings.editorKind(), 'dimension_multi');
  h.widgets.msEditDimensions.selectedOptionValues = ['location_id'];
  await h.AdminSettings.onDraftChange('dimension_multi');
  assert.match(h.AdminSettings.saveIssue(), /Mandatory dimension "strain_id"/);
  h.widgets.msEditDimensions.selectedOptionValues = ['strain_id', 'rack'];
  await h.AdminSettings.onDraftChange('dimension_multi');
  assert.match(h.AdminSettings.saveIssue(), /not in the allowlist/);
  h.widgets.msEditDimensions.selectedOptionValues = ['strain_id', 'location_id'];
  await h.AdminSettings.onDraftChange('dimension_multi');
  assert.strictEqual(h.AdminSettings.canSave(), true);
  await h.AdminSettings.saveSelected();
  assert.deepStrictEqual(h.AdminSettings.selectedSetting().value_json, {
    grouping_dimensions: ['strain_id', 'location_id'],
  });

  // Generic JSON editor validation.
  h.widgets.tblSettings.selectedRow = { setting_key: 'custom.generic_json' };
  await h.AdminSettings.selectSetting();
  assert.strictEqual(h.AdminSettings.editorKind(), 'json');
  h.widgets.inpEditJson.text = '{bad json';
  await h.AdminSettings.onDraftChange('json');
  assert.match(h.AdminSettings.saveIssue(), /Invalid JSON/);

  // Filtering by group and modified-only preserves accurate rows.
  h.widgets.selSettingsGroup.selectedOptionValue = 'QR Context';
  h.widgets.chkModifiedOnly.isChecked = true;
  await h.AdminSettings.onFilterChange();
  assert.strictEqual(h.AdminSettings.filteredSettings().length, 1);
  assert.strictEqual(h.AdminSettings.filteredSettings()[0].setting_key, 'qr_context.harvest');

  // 2. Unauthorized operator cannot edit, save, or reset.
  const ro = makeHarness({ canWrite: false, operator: 'readonly@example.test' });
  await ro.AdminSettings.init();
  ro.widgets.tblSettings.selectedRow = { setting_key: 'forecasting.enabled' };
  await ro.AdminSettings.selectSetting();
  assert.strictEqual(ro.AdminSettings.canWrite(), false);
  assert.strictEqual(ro.AdminSettings.canEditSelected(), false);
  assert.strictEqual(ro.AdminSettings.canSave(), false);
  assert.match(ro.AdminSettings.bannerText(), /Read-only view/);
  await ro.AdminSettings.saveSelected();
  assert.strictEqual(ro.calls.action.length, 0);

  // 3. Concurrent modification rejection surfaces clearly from PostgreSQL.
  const conflict = makeHarness({
    canWrite: true,
    onAction: async () => { throw new Error('Setting "forecasting.enabled" was modified concurrently'); },
  });
  await conflict.AdminSettings.init();
  conflict.widgets.tblSettings.selectedRow = { setting_key: 'forecasting.enabled' };
  await conflict.AdminSettings.selectSetting();
  conflict.widgets.chkEditBoolean.isChecked = false;
  await conflict.AdminSettings.onDraftChange('boolean');
  await conflict.AdminSettings.saveSelected();
  assert.match(conflict.AdminSettings.statusMessage(), /modified concurrently/);

  console.log('admin_settings_smoke: PASS');
}

run().catch((err) => {
  console.error(err);
  process.exit(1);
});
