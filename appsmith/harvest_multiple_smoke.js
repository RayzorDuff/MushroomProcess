#!/usr/bin/env node
/**
 * Smoke tests for Issue #102 multiple-lot Harvest JSObject (appsmith/harvest_lots.js).
 */
const assert = require("assert");
const fs = require("fs");
const path = require("path");
const vm = require("vm");

const source = fs.readFileSync(path.join(__dirname, "harvest_lots.js"), "utf8");

function makeHarness(overrides = {}) {
  const store = { ...(overrides.store || {}) };
  const alerts = [];
  const resetCalls = [];
  const lotRows = overrides.lots || [
    {
      nocopk: 101,
      lot_id: "LOT-261225-A1",
      item_name_mat: "Fruiting Block",
      item_category_mat: "fruiting_block",
      strain_id: 10,
      strain_species_strain_mat: "Blue Oyster",
      status: "Fruiting",
      is_regulated: false,
    },
    {
      nocopk: 102,
      lot_id: "LOT-261225-A2",
      item_name_mat: "Cordyceps Sub",
      item_category_mat: "cordyceps_substrate",
      strain_id: 10,
      strain_species_strain_mat: "Blue Oyster",
      status: "Fruiting",
      is_regulated: false,
    },
    {
      nocopk: 103,
      lot_id: "LOT-261225-A3",
      item_name_mat: "AIO Bag",
      item_category_mat: "all_in_one_bag",
      strain_id: 10,
      strain_species_strain_mat: "Blue Oyster",
      status: "Fruiting",
      is_regulated: false,
    },
    {
      nocopk: 104,
      lot_id: "LOT-261225-B1",
      item_name_mat: "Fruiting Block",
      item_category_mat: "fruiting_block",
      strain_id: 20,
      strain_species_strain_mat: "Lions Mane",
      status: "Fruiting",
      is_regulated: false,
    },
    {
      nocopk: 105,
      lot_id: "LOT-261225-COL",
      item_name_mat: "Fruiting Block",
      item_category_mat: "fruiting_block",
      strain_id: 10,
      strain_species_strain_mat: "Blue Oyster",
      status: "Colonizing",
      is_regulated: false,
    },
    {
      nocopk: 106,
      lot_id: "LOT-261225-TERM",
      item_name_mat: "Fruiting Block",
      item_category_mat: "fruiting_block",
      strain_id: 10,
      strain_species_strain_mat: "Blue Oyster",
      status: "Contaminated",
      retired_at: "2026-12-20T00:00:00Z",
      is_regulated: false,
    },
  ];

  const locations = [
    { nocopk: 1, name: "Fulfillment", active: true },
    { nocopk: 2, name: "Products Storage", active: true },
    { nocopk: 3, name: "Freezer", active: true },
    { nocopk: 4, name: "Retired", active: true },
  ];

  const state = {
    selectedRows: [],
    weight: "",
    freshCount: "0",
    frozenCount: "1",
    flushText: "",
    notes: "",
    freshLoc: "",
    frozenLoc: "3",
    strainFilter: "All",
    submittedPayloads: [],
    previewCalls: [],
  };

  const sandbox = {
    appsmith: {
      store,
      user: { email: "operator@example.invalid", name: "Operator" },
    },
    storeValue: async (k, v) => {
      store[k] = v;
    },
    showAlert: (msg, level) => {
      alerts.push({ msg, level });
    },
    resetWidget: async (name) => {
      resetCalls.push(name);
      if (name === "tblLots") state.selectedRows = [];
      if (name === "inpHarvestFlushNo") state.flushText = "";
    },
    qLots: { data: lotRows, run: async () => lotRows },
    qHarvestItems: { data: [], run: async () => [] },
    qProductLocations: { data: locations, run: async () => locations },
    qHarvestFlushNo: {
      data: [],
      run: async (params) => {
        state.previewCalls.push(params);
        if (overrides.previewRunner) return overrides.previewRunner(params);
        const ids = JSON.parse(params.lotIdsJson || "[]");
        const flushMap = { 101: 1, 102: 3, 103: 1 };
        const lots = ids.map((id, idx) => {
          const row = lotRows.find(r => r.nocopk === id);
          return {
            lot_nocopk: id,
            lot_id: row.lot_id,
            lot_position: idx + 1,
            next_flush_no: flushMap[id] || 1,
          };
        });
        const expected = {};
        lots.forEach(l => { expected[String(l.lot_nocopk)] = l.next_flush_no; });
        const distinct = Array.from(new Set(lots.map(l => l.next_flush_no)));
        return [{
          preview: {
            ok: true,
            error: null,
            lot_count: lots.length,
            common_flush_no: distinct.length === 1 ? distinct[0] : null,
            mixed_flushes: distinct.length > 1,
            expected_flushes: expected,
            lots,
          },
        }];
      },
    },
    qHarvestLot: {
      run: async (params) => {
        const parsed = JSON.parse(params.payload);
        state.submittedPayloads.push(parsed);
        return [{
          result: {
            batch_id: 999,
            replayed: false,
            created_count: parsed.fresh_tray_count + parsed.frozen_tray_count,
            lot_count: parsed.lot_ids.length,
          },
        }];
      },
    },
    tblLots: {
      get selectedRows() { return state.selectedRows; },
    },
    inpStrains: {
      get selectedOptionValue() { return state.strainFilter; },
    },
    chkRegulated: { isChecked: false },
    chkUnRegulated: { isChecked: false },
    inpHarvestWeightG: {
      get text() { return state.weight; },
      setValue: async (v) => { state.weight = String(v); },
    },
    inpHarvestFreshTrayCount: {
      get text() { return state.freshCount; },
      setValue: async (v) => { state.freshCount = String(v); },
    },
    inpHarvestFrozenTrayCount: {
      get text() { return state.frozenCount; },
      setValue: async (v) => { state.frozenCount = String(v); },
    },
    inpHarvestFlushNo: {
      get text() { return state.flushText; },
      setValue: async (v) => { state.flushText = String(v); },
    },
    inpHarvestNotes: {
      get text() { return state.notes; },
      setValue: async (v) => { state.notes = String(v); },
    },
    selHarvestFreshStorageLocation: {
      get selectedOptionValue() { return state.freshLoc; },
      setSelectedOption: async (v) => { state.freshLoc = v; },
    },
    selHarvestFrozeStorageLocation: {
      get selectedOptionValue() { return state.frozenLoc; },
      setSelectedOption: async (v) => { state.frozenLoc = v; },
    },
    Date,
    Math,
    JSON,
    Number,
    String,
    Array,
    Set,
    Map,
    Promise,
  };

  const transformed = source.replace(/export\s+default\s+/, "const __obj = ") + "\n__obj;";
  const obj = vm.runInNewContext(transformed, sandbox, { filename: "harvest_lots.js" });
  return { obj, state, store, alerts, resetCalls, lotRows };
}

(async () => {
  // 1. Deterministic conserved weight allocation math.
  const h1 = makeHarness();
  assert.deepStrictEqual(Array.from(h1.obj.allocateWeights(300, 3)), [100, 100, 100]);
  assert.deepStrictEqual(Array.from(h1.obj.allocateWeights(100, 3)), [33.34, 33.33, 33.33]);
  assert.deepStrictEqual(Array.from(h1.obj.allocateWeights(100, 6)), [16.67, 16.67, 16.67, 16.67, 16.66, 16.66]);
  assert.strictEqual(h1.obj.allocateWeights(0.01, 3), null);

  // 2. No implicit first-row selection fallback.
  assert.deepStrictEqual(Array.from(h1.obj.selectedLotRows()), []);
  assert.strictEqual(h1.obj.canSubmitHarvest(), false);
  await h1.obj.openHarvestModal();
  assert.deepStrictEqual(Array.from(h1.obj.selectedLotIds()), []);

  // 3. Reject mixed strains, non-fruiting, terminal rows.
  h1.state.selectedRows = [h1.lotRows[0], h1.lotRows[3]]; // Strain A + Strain B
  assert.strictEqual(h1.obj.lotModalValidation("harvest").ok, false);
  assert.match(h1.obj.lotModalValidation("harvest").message, /Mixed strains/i);

  h1.state.selectedRows = [h1.lotRows[0], h1.lotRows[4]]; // Fruiting + Colonizing
  assert.strictEqual(h1.obj.lotModalValidation("harvest").ok, false);
  assert.match(h1.obj.lotModalValidation("harvest").message, /Fruiting/i);

  h1.state.selectedRows = [h1.lotRows[5]]; // Contaminated / retired
  assert.strictEqual(h1.obj.lotModalValidation("harvest").ok, false);
  assert.match(h1.obj.lotModalValidation("harvest").message, /terminal/i);

  // 4. Multi-lot selection (3 same-strain fruiting lots with differing next flushes: 1, 3, 1),
  //    form reset on selection change, allocation preview, and single shared tray submission.
  h1.state.weight = "999";
  h1.state.notes = "stale note";
  h1.state.selectedRows = [h1.lotRows[2], h1.lotRows[0], h1.lotRows[1]]; // unsorted -> sorted 101,102,103
  await h1.obj.onSelectionChanged();

  assert.strictEqual(h1.state.weight, "", "weight must reset when selection changes");
  assert.strictEqual(h1.state.notes, "", "notes must reset when selection changes");
  assert.strictEqual(h1.state.flushText, "Mixed (1, 3)");
  assert.strictEqual(h1.obj.submitButtonText(), "Harvest 3 Lots");
  assert.strictEqual(h1.obj.canSubmitHarvest(), false, "cannot submit before weight entered");

  h1.state.weight = "100";
  const previewText = h1.obj.previewSummary();
  assert.match(previewText, /evenly allocated estimates/i);
  assert.match(previewText, /LOT-261225-A1: Flush #1 · 33\.34 g \(est\.\)/);
  assert.match(previewText, /LOT-261225-A2: Flush #3 · 33\.33 g \(est\.\)/);
  assert.match(previewText, /LOT-261225-A3: Flush #1 · 33\.33 g \(est\.\)/);
  assert.match(previewText, /Mixed histories/);
  assert.match(previewText, /0 fresh \+ 1 freezer = 1 total \(100\.00 g each\)/);
  assert.strictEqual(h1.obj.canSubmitHarvest(), true);

  // Submit 1 shared tray across 3 lots (NOT 3 trays).
  const res = await h1.obj.harvestSelectedLot();
  assert.strictEqual(res.created_count, 1);
  assert.strictEqual(res.lot_count, 3);
  assert.strictEqual(h1.state.submittedPayloads.length, 1);
  assert.deepStrictEqual(h1.state.submittedPayloads[0].lot_ids, [101, 102, 103]);
  assert.strictEqual(h1.state.submittedPayloads[0].fresh_tray_count, 0);
  assert.strictEqual(h1.state.submittedPayloads[0].frozen_tray_count, 1);
  assert.deepStrictEqual(h1.state.submittedPayloads[0].expected_flushes, { "101": 1, "102": 3, "103": 1 });
  assert.ok(h1.state.submittedPayloads[0].idempotency_key);
  assert.deepStrictEqual(h1.state.selectedRows, [], "selection resets after refresh");

  // 5. Stale selection protection: if selectedRows change without matching preview, canSubmitHarvest is false.
  h1.state.selectedRows = [h1.lotRows[0]];
  await h1.obj.onSelectionChanged();
  h1.state.weight = "120";
  assert.strictEqual(h1.obj.canSubmitHarvest(), true);
  h1.state.selectedRows = [h1.lotRows[0], h1.lotRows[1]]; // changed without preview reload
  assert.strictEqual(h1.obj.canSubmitHarvest(), false, "stale preview must disable submit");

  // 6. Filter change excludes hidden selected rows.
  h1.state.selectedRows = [h1.lotRows[0]];
  h1.state.strainFilter = "Lions Mane";
  assert.deepStrictEqual(Array.from(h1.obj.selectedLotRows()), [], "hidden row must not remain selected");

  console.log("harvest_multiple_smoke.js passed");
})().catch((err) => {
  console.error(err);
  process.exit(1);
});
