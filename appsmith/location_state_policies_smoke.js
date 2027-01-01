'use strict';
// Administration -> Settings location policies (#210): merged grid, role gate, versions sent to PostgreSQL.
const fs = require('fs'), path = require('path'), assert = require('assert');
const source = fs.readFileSync(path.join(__dirname, 'location_state_policies.js'), 'utf8')
  .replace(/^\s*export\s+default\s+/, '').replace(/;\s*$/, '');

function page({ canWrite = true, refuse = null } = {}) {
  const store = { admin_settings_snapshot: { can_write: canWrite } };
  const sent = [], alerts = [], histories = [];
  const db = { check_enabled: true, allowed_states: ['Colonizing', 'Fridge', 'Fruiting'],
    policies: [
      { location_id: 1, location_name: 'Dark Room', location_active: true, expected_status: 'Colonizing', enabled: true, version: 3, notes: 'seeded', updated_at: '2026-12-26T10:00:00Z', updated_by: 'migration 110' },
      { location_id: 9, location_name: 'Retired', location_active: true, expected_status: 'Fridge', enabled: true, version: 1 }],
    locations: [
      { location_id: 1, location_name: 'Dark Room', location_active: true, has_mapping: true, expected_status: 'Colonizing', enabled: true, version: 3 },
      { location_id: 2, location_name: 'New Shelf', location_active: false, has_mapping: false, enabled: false }] };
  const w = { tblLocationPolicies: {}, selPolicyState: {}, chkPolicyEnabled: {}, inpPolicyNotes: {}, inpPolicyReason: {}, chkPolicyRemove: {}, chkPolicyHistoryAll: {} };
  const scope = { ...w, appsmith: { store }, moment: () => ({ format: () => 'time' }),
    storeValue: async (k, v) => { store[k] = v; }, showAlert: (m, k) => alerts.push([m, k]),
    qLocationPolicies: { run: async () => [{ result: db }] },
    qLocationPolicyHistory: { run: async (p) => { histories.push(p.location_id); return [{ result: { history: [
      { history_id: 1, location_id: 1, location_name: 'Dark Room', action: 'disable', old_expected_status: 'Colonizing', new_expected_status: 'Colonizing', old_enabled: true, new_enabled: false, changed_by: 'a', policy_version: 3, changed_at: 'x' }] } }]; } },
    qLocationPolicyAction: { run: async (p) => { sent.push(JSON.parse(p.payload)); if (refuse) throw new Error(refuse); } } };
  const js = new Function(...Object.keys(scope), `return (${source});`)(...Object.values(scope));
  return { js, w, store, sent, alerts, histories };
}
const choose = async (p, id) => { p.w.tblLocationPolicies.selectedRow = { location_id: id }; await p.js.select(); };

(async () => {
  const p = page();
  await p.js.init(); await p.js.refresh();
  assert.deepStrictEqual(p.js.rows().map((r) => [r.location_id, r.status_display, r.version]),
    [[1, 'Enabled', 3], [2, 'Not mapped', null], [9, 'Not used (terminal location)', 1]]);
  assert.strictEqual(p.js.rows()[1].location_name, 'New Shelf (inactive)');
  assert.strictEqual(p.js.selected().location_id, 1);
  assert.deepStrictEqual(p.histories, [1]);
  assert.strictEqual(p.js.historyRows()[0].new_display, 'Colonizing (disabled)');
  assert.strictEqual(p.js.saveIssue(), 'Nothing has changed.');

  // Disable an existing mapping: its version and the kept state are sent.
  p.w.chkPolicyEnabled.isChecked = false; await p.js.edit('enabled');
  p.w.inpPolicyReason.text = ' room rebuilt '; await p.js.edit('reason');
  await p.js.save();
  assert.deepStrictEqual(p.sent.pop(), { action: 'upsert', location_id: 1, expected_status: 'Colonizing', enabled: false, notes: 'seeded', reason: 'room rebuilt', expected_version: 3 });

  // Create: a state is required, and version 0 refuses a concurrently created mapping.
  await choose(p, 2);
  assert.strictEqual(p.js.saveIssue(), 'Choose the expected state.');
  p.w.selPolicyState.selectedOptionValue = 'Fridge'; await p.js.edit('state');
  await p.js.save();
  assert.strictEqual(p.sent.pop().expected_version, 0);
  assert.match(p.js.removeIssue(), /no mapping/);

  // Removal needs the confirmation; a terminal location can only be removed.
  await choose(p, 9);
  assert.match(p.js.saveIssue(), /terminal location/);
  await p.js.remove();
  assert.strictEqual(p.sent.length, 0);
  p.w.chkPolicyRemove.isChecked = true; await p.js.edit('remove'); await p.js.remove();
  assert.deepStrictEqual(p.sent.pop(), { action: 'delete', location_id: 9, reason: '', expected_version: 1 });
  // Another selection never inherits a draft or a confirmation.
  await choose(p, 1);
  assert.strictEqual(p.js.draft().confirmRemove, false);
  p.w.chkPolicyHistoryAll.isChecked = true; await p.js.toggleHistory();
  assert.strictEqual(p.histories.pop(), null);

  // Read-only operators can view but not send anything.
  const reader = page({ canWrite: false });
  await reader.js.init(); await reader.js.refresh();
  assert.strictEqual(reader.js.rows().length, 3);
  reader.w.selPolicyState.selectedOptionValue = 'Fruiting'; await reader.js.edit('state');
  await reader.js.save(); await reader.js.remove();
  assert.strictEqual(reader.sent.length, 0);
  assert.match(reader.js.saveIssue(), /settings\.write/);

  // A PostgreSQL refusal is shown, and the page reloads and unlocks.
  const stale = page({ refuse: 'modified concurrently' });
  await stale.js.init(); await stale.js.refresh();
  stale.w.selPolicyState.selectedOptionValue = 'Fruiting'; await stale.js.edit('state'); await stale.js.save();
  assert.match(stale.js.statusText(), /modified concurrently/);
  assert.strictEqual(stale.js.busy(), false);
  assert.strictEqual(stale.js.draft().state, 'Colonizing');
  console.log('Location policy editor checks passed');
})().catch((e) => { console.error(e); process.exit(1); });
