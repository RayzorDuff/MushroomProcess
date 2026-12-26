#!/usr/bin/env node
/**
 * End-to-end smoke & acceptance tests for Issue #208:
 *   - Shared helper contract (appsmith/lifecycle_state_correction.js)
 *   - Inventory Reconciliation state discrepancy prompts, confirmation,
 *     deferral, completion summary, unmapped/disabled/4th locations, duplicate
 *     scans, and failed/stale correction handling (from committed MushroomProcess.json)
 *   - Harvest manual & QR Colonizing -> Fruiting prompt, form preservation,
 *     decline safeguards, already-fruiting & terminal lots, and continued
 *     harvest submission (from committed MushroomProcess.json)
 */
const assert = require("assert");
const fs = require("fs");
const path = require("path");
const vm = require("vm");

const shared = require("./lifecycle_state_correction.js");
const app = JSON.parse(fs.readFileSync(path.join(__dirname, "MushroomProcess.json"), "utf8"));

const reconBody = app.actionCollectionList.find(c => c.id === "Inventory - Reconcile_InventoryReconcile").publishedCollection.body;
const harvestLotsBody = app.actionCollectionList.find(c => c.id === "Harvest_LotsHarvest").publishedCollection.body;
const harvestQrBody = app.actionCollectionList.find(c => c.id === "Harvest_QrScanContext").publishedCollection.body;

// ============================================================================
// 1. Shared helper contract tests
// ============================================================================
assert.match(
  shared.buildPromptMessage({
    source: "inventory_reconciliation",
    lot_id: "LOT-261225-01",
    current_status: "Colonizing",
    expected_status: "Fruiting",
    location_name: "Fruiting Chamber",
  }),
  /recorded as Colonizing.*reconciling Fruiting Chamber.*change its state to Fruiting/i
);
assert.match(
  shared.buildPromptMessage({
    source: "harvest_selection",
    lot_id: "LOT-261225-01",
    current_status: "Colonizing",
    expected_status: "Fruiting",
  }),
  /still recorded as Colonizing.*change its state to Fruiting before harvesting/i
);
const samplePayload = shared.buildCorrectionPayload({
  source: "inventory_reconciliation",
  lot_nocopk: 42,
  current_status: "Colonizing",
  expected_status: "Fruiting",
  location_id: 25,
  location_name: "Fruiting Chamber",
  policy_version: 2,
  session_id: "recon-1",
  idempotency_key: "key-1",
}, "op@example.test");
assert.strictEqual(samplePayload.actual_transition_time_known, false);
assert.strictEqual(samplePayload.actual_transition_at, null);
assert.strictEqual(samplePayload.expected_policy_version, 2);

assert.strictEqual(shared.isHarvestColonizingCandidate({
  item_category_mat: "fruiting_block", status: "Colonizing", strain_id: 10, retired_at: null,
}), true);
assert.strictEqual(shared.isHarvestColonizingCandidate({
  item_category_mat: "fruiting_block", status: "Contaminated", strain_id: 10, retired_at: "2026-12-20",
}), false);
assert.strictEqual(shared.isHarvestColonizingCandidate({
  item_category_mat: "lc_flask", status: "Colonizing", strain_id: 10, retired_at: null,
}), false);

// ============================================================================
// 2. Inventory Reconciliation end-to-end tests against canonical export
// ============================================================================
async function testInventoryReconciliation() {
  const store = {};
  const alerts = [];
  const openedModals = [];
  const closedModals = [];
  const correctionCalls = [];

  const policies = new Map([
    [10, { location_id: 10, location_name: "Dark Room", has_mapping: true, enabled: true, expected_status: "Colonizing", policy_version: 1 }],
    [20, { location_id: 20, location_name: "Fruiting Chamber", has_mapping: true, enabled: true, expected_status: "Fruiting", policy_version: 1 }],
    [30, { location_id: 30, location_name: "Fridge", has_mapping: true, enabled: true, expected_status: "Fridge", policy_version: 1 }],
    [40, { location_id: 40, location_name: "Unmapped Storage", has_mapping: false, enabled: false, expected_status: null, policy_version: null }],
    [50, { location_id: 50, location_name: "Trailer Fruiting", has_mapping: true, enabled: true, expected_status: "Fruiting", policy_version: 1 }],
  ]);

  const dbLots = new Map([
    [101, { inventory_type: "Lot", entity_key: "lot:101", nocopk: 101, inventory_id: "LOT-208-COL1", lot_id: "LOT-208-COL1", item_category_mat: "fruiting_block", strain_id: 1, storage_location_id: 10, storage_location: "Dark Room", status: "Colonizing" }],
    [102, { inventory_type: "Lot", entity_key: "lot:102", nocopk: 102, inventory_id: "LOT-208-COL2", lot_id: "LOT-208-COL2", item_category_mat: "fruiting_block", strain_id: 1, storage_location_id: 10, storage_location: "Dark Room", status: "Colonizing" }],
    [103, { inventory_type: "Lot", entity_key: "lot:103", nocopk: 103, inventory_id: "LOT-208-OKF", lot_id: "LOT-208-OKF", item_category_mat: "fruiting_block", strain_id: 1, storage_location_id: 20, storage_location: "Fruiting Chamber", status: "Fruiting" }],
    [104, { inventory_type: "Lot", entity_key: "lot:104", nocopk: 104, inventory_id: "LOT-208-FRT", lot_id: "LOT-208-FRT", item_category_mat: "fruiting_block", strain_id: 1, storage_location_id: 20, storage_location: "Fruiting Chamber", status: "Fruiting" }],
    [105, { inventory_type: "Lot", entity_key: "lot:105", nocopk: 105, inventory_id: "LOT-208-GRN", lot_id: "LOT-208-GRN", item_category_mat: "grain", strain_id: 1, storage_location_id: 10, storage_location: "Dark Room", status: "Colonizing" }],
  ]);

  const state = {
    selectedLocId: 20,
    selectedLocLabel: "Fruiting Chamber",
    productInput: "",
    notes: "",
    failNextCorrection: null,
  };

  const sandbox = {
    appsmith: { store, user: { email: "op@example.test", name: "Op" } },
    storeValue: async (k, v) => { store[k] = v; },
    showAlert: (msg, level) => { alerts.push({ msg, level }); },
    showModal: (name) => { openedModals.push(name); },
    closeModal: (name) => { closedModals.push(name); },
    resetWidget: async () => {},
    modalReconFinalize: { name: "modalReconFinalize" },
    modalStateCorrection: { name: "modalStateCorrection" },
    selReconLocation: {
      get selectedOptionValue() { return state.selectedLocId; },
      get selectedOptionLabel() { return state.selectedLocLabel; },
      setSelectedOption: async (v) => { state.selectedLocId = v; },
    },
    inpReconProductNumber: {
      get text() { return state.productInput; },
      setValue: async (v) => { state.productInput = String(v); },
    },
    inpReconNotes: {
      get text() { return state.notes; },
      setValue: async (v) => { state.notes = String(v); },
    },
    chkReconCorrectShipped: { isChecked: false },
    chkReconConfirmMissing: { isChecked: true },
    tblReconExpectedProducts: { selectedRows: [] },
    tblReconFoundProducts: { selectedRows: [] },
    qReconLocations: { data: Array.from(policies.values()).map(p => ({ nocopk: p.location_id, name: p.location_name })) },
    qReconExpectedProducts: {
      run: async ({ location_id }) => Array.from(dbLots.values()).filter(l => l.storage_location_id === location_id).map(l => ({ ...l })),
    },
    qReconLocationPolicy: {
      run: async ({ location_id }) => [{ policy: policies.get(location_id) || { has_mapping: false, expected_status: null } }],
    },
    qReconFindProduct: {
      run: async ({ product_code }) => {
        const hit = Array.from(dbLots.values()).find(l => l.lot_id.toLowerCase() === String(product_code).toLowerCase());
        return hit ? [{ ...hit }] : [];
      },
    },
    qReconEvaluateLotState: {
      run: async ({ lot_nocopk, location_id }) => {
        const lot = dbLots.get(lot_nocopk);
        const pol = policies.get(location_id);
        if (!pol || !pol.enabled || !pol.expected_status || lot.status === pol.expected_status) {
          return [{ evaluation: { ok: true, has_discrepancy: false, eligible_for_correction: false } }];
        }
        return [{
          evaluation: {
            ok: true,
            source: "inventory_reconciliation",
            lot_nocopk: lot.nocopk,
            lot_id: lot.lot_id,
            current_status: lot.status,
            expected_status: pol.expected_status,
            location_id: pol.location_id,
            location_name: pol.location_name,
            policy_version: pol.policy_version,
            has_discrepancy: true,
            eligible_for_correction: true,
            blocked: false,
            incompatible: false,
            prompt_message: `This lot (${lot.lot_id}) is recorded as ${lot.status}, but you are reconciling ${pol.location_name}. Would you like to change its state to ${pol.expected_status}?`,
          },
        }];
      },
    },
    qReconCorrectLotState: {
      run: async ({ payload }) => {
        const p = JSON.parse(payload);
        correctionCalls.push(p);
        if (state.failNextCorrection) {
          const err = state.failNextCorrection;
          state.failNextCorrection = null;
          throw new Error(err);
        }
        const lot = dbLots.get(p.lot_nocopk);
        const prev = lot.status;
        lot.status = p.target_status;
        return [{
          result: {
            ok: true,
            applied: true,
            replayed: false,
            correction_id: correctionCalls.length,
            lot_nocopk: lot.nocopk,
            lot_id: lot.lot_id,
            previous_status: prev,
            corrected_status: p.target_status,
            actual_transition_time_known: false,
            actual_transition_at: null,
          },
        }];
      },
    },
    qReconFinalize: {
      run: async (params) => [{
        target_location: state.selectedLocLabel,
        moved_in_count: params.found_lot_ids.length,
        marked_missing_count: 0,
        skipped_expected_count: 0,
        expected_product_count: 0,
        expected_lot_count: params.expected_lot_ids.length,
      }],
    },
    Date, Math, JSON, Number, String, Array, Set, Map, Promise, Boolean, Error,
  };

  const recon = vm.runInNewContext(reconBody.replace(/export\s+default\s+/, "const __r = ") + "\n__r;", sandbox);

  // Start reconciliation in Fruiting Chamber
  await recon.startReconciliation();
  assert.match(recon.statusText(), /Expected lot state: Fruiting/);

  // 1) Scan Colonizing lot -> immediately prompts for Fruiting
  await recon.addProduct("https://qr.danks.store/r?i=LOT-208-COL1", true);
  assert.strictEqual(openedModals[openedModals.length - 1], "modalStateCorrection");
  assert.match(recon.stateCorrectionPrompt(), /LOT-208-COL1.*Colonizing.*Fruiting Chamber.*Fruiting/);
  assert.strictEqual(store.recon_found_rows.length, 1);

  // Failed correction does NOT appear successful or mutate UI status
  state.failNextCorrection = "Policy modified concurrently";
  const failedRes = await recon.confirmStateCorrection();
  assert.strictEqual(failedRes, null);
  assert.strictEqual(recon.foundRows()[0].status, "Colonizing");
  assert.match(recon.stateCorrectionError(), /Policy modified concurrently/);

  // Retry succeeds -> refreshes UI status without duplicating count
  const okRes = await recon.confirmStateCorrection();
  assert.strictEqual(okRes.corrected_status, "Fruiting");
  assert.strictEqual(store.recon_found_rows.length, 1, "correction must not duplicate found count");
  assert.strictEqual(recon.foundRows()[0].status, "Fruiting");
  assert.match(recon.foundRows()[0].state_discrepancy, /Corrected → Fruiting/);
  assert.strictEqual(correctionCalls[correctionCalls.length - 1].actual_transition_time_known, false);

  // Duplicate scan of same lot must NOT duplicate found rows
  await recon.addProduct("LOT-208-COL1", false);
  assert.strictEqual(store.recon_found_rows.length, 1);

  // 2) Correctly classified Fruiting lot -> NO prompt
  const modalsBeforeOk = openedModals.length;
  await recon.addProduct("LOT-208-OKF", false);
  assert.strictEqual(openedModals.length, modalsBeforeOk, "correctly classified lot must not prompt");

  // 3) Manual add of second Colonizing lot -> Decline leaves visible unresolved discrepancy
  state.productInput = "LOT-208-COL2";
  await recon.addProduct(undefined, false);
  assert.strictEqual(openedModals[openedModals.length - 1], "modalStateCorrection");
  await recon.declineStateCorrection();
  assert.strictEqual(dbLots.get(102).status, "Colonizing", "decline must not mutate DB");
  assert.strictEqual(recon.unresolvedStateDiscrepancies().length, 1);
  assert.match(recon.summaryText(), /Unresolved state discrepancies: 1/);
  assert.match(recon.finalizeSummary(), /LOT-208-COL2: recorded as Colonizing, expected Fruiting \[Deferred\]/);

  // Finalize preserves unresolved discrepancy in completion summary
  await recon.finalizeReconciliation();
  assert.match(store.recon_last_message, /Unresolved lifecycle state discrepancies \(1\): LOT-208-COL2/);

  // 4) Dark Room mismatch -> prompts for Colonizing
  state.selectedLocId = 10;
  state.selectedLocLabel = "Dark Room";
  await recon.startReconciliation();
  await recon.addProduct("LOT-208-FRT", false);
  assert.match(recon.stateCorrectionPrompt(), /LOT-208-FRT.*Fruiting.*Dark Room.*Colonizing/);
  await recon.confirmStateCorrection();
  assert.strictEqual(dbLots.get(104).status, "Colonizing");
  await recon.resetReconciliation();

  // 5) Fridge mismatch -> prompts for canonical 'Fridge'
  state.selectedLocId = 30;
  state.selectedLocLabel = "Fridge";
  await recon.startReconciliation();
  await recon.addProduct("LOT-208-GRN", false);
  assert.match(recon.stateCorrectionPrompt(), /LOT-208-GRN.*Colonizing.*Fridge.*Fridge/);
  await recon.confirmStateCorrection();
  assert.strictEqual(dbLots.get(105).status, "Fridge");
  await recon.resetReconciliation();

  // 6) Unmapped location -> NO prompt
  state.selectedLocId = 40;
  state.selectedLocLabel = "Unmapped Storage";
  await recon.startReconciliation();
  const modalsBeforeUnmapped = openedModals.length;
  await recon.addProduct("LOT-208-COL2", false);
  assert.strictEqual(openedModals.length, modalsBeforeUnmapped, "unmapped location must not prompt");
  await recon.resetReconciliation();

  // 7) Fourth configured location works; disabling it suppresses prompt
  state.selectedLocId = 50;
  state.selectedLocLabel = "Trailer Fruiting";
  await recon.startReconciliation();
  await recon.addProduct("LOT-208-COL2", false);
  assert.match(recon.stateCorrectionPrompt(), /Trailer Fruiting.*Fruiting/);
  await recon.declineStateCorrection();
  await recon.resetReconciliation();

  policies.get(50).enabled = false;
  policies.get(50).expected_status = null;
  await recon.startReconciliation();
  const modalsBeforeDisabled = openedModals.length;
  await recon.addProduct("LOT-208-COL2", false);
  assert.strictEqual(openedModals.length, modalsBeforeDisabled, "disabled mapping must not prompt");
  await recon.resetReconciliation();
}

// ============================================================================
// 3. Harvest manual & QR Colonizing -> Fruiting tests against canonical export
// ============================================================================
async function testHarvestSafeguards() {
  const store = {};
  const alerts = [];
  const openedModals = [];
  const closedModals = [];
  const correctionPayloads = [];
  const harvestSubmissions = [];

  const dbLots = [
    { nocopk: 201, lot_id: "LOT-208-H-COL", item_name_mat: "Fruiting Block", item_category_mat: "fruiting_block", strain_id: 10, strain_species_strain_mat: "Blue Oyster", status: "Colonizing", retired_at: null, is_regulated: false },
    { nocopk: 202, lot_id: "LOT-208-H-QR", item_name_mat: "Fruiting Block", item_category_mat: "fruiting_block", strain_id: 10, strain_species_strain_mat: "Blue Oyster", status: "Colonizing", retired_at: null, is_regulated: false },
    { nocopk: 203, lot_id: "LOT-208-H-FRT", item_name_mat: "Fruiting Block", item_category_mat: "fruiting_block", strain_id: 10, strain_species_strain_mat: "Blue Oyster", status: "Fruiting", retired_at: null, is_regulated: false },
    { nocopk: 204, lot_id: "LOT-208-H-TERM", item_name_mat: "Fruiting Block", item_category_mat: "fruiting_block", strain_id: 10, strain_species_strain_mat: "Blue Oyster", status: "Contaminated", retired_at: "2026-12-10", is_regulated: false },
  ];

  const state = {
    qrText: "",
    selectedIndices: [],
    selectedRows: [],
    weight: "",
    freshCount: "0",
    frozenCount: "1",
    flushText: "",
    notes: "",
    freshLoc: "",
    frozenLoc: "3",
    failNextCorrection: null,
  };

  const sandbox = {
    appsmith: { store, user: { email: "harvester@example.test", name: "Harvester" } },
    storeValue: async (k, v) => { store[k] = v; },
    showAlert: (msg, level) => { alerts.push({ msg, level }); },
    showModal: (name) => { openedModals.push(name); },
    closeModal: (name) => { closedModals.push(name); },
    resetWidget: async (name) => {
      if (name === "tblLots") { state.selectedIndices = []; state.selectedRows = []; }
      if (name === "inpHarvestFlushNo") state.flushText = "";
    },
    modalStateCorrection: { name: "modalStateCorrection" },
    qLots: { data: dbLots, run: async () => { sandbox.qLots.data = dbLots.map(r => ({ ...r })); return sandbox.qLots.data; } },
    qHarvestItems: { data: [], run: async () => [] },
    qProductLocations: { data: [{ nocopk: 3, name: "Freezer", active: true }], run: async () => [{ nocopk: 3, name: "Freezer", active: true }] },
    qHarvestEvaluateLotState: {
      run: async ({ lot_nocopk }) => {
        const lot = dbLots.find(l => l.nocopk === lot_nocopk);
        if (!lot || lot.retired_at || lot.status !== "Colonizing") {
          return [{ evaluation: { ok: true, has_discrepancy: false, eligible_for_correction: false } }];
        }
        return [{
          evaluation: {
            ok: true,
            source: "harvest_selection",
            lot_nocopk: lot.nocopk,
            lot_id: lot.lot_id,
            species_strain: lot.strain_species_strain_mat,
            current_status: lot.status,
            expected_status: "Fruiting",
            has_discrepancy: true,
            eligible_for_correction: true,
            prompt_message: `This lot (${lot.lot_id}) is still recorded as ${lot.status}. Would you like to change its state to Fruiting before harvesting?`,
          },
        }];
      },
    },
    qHarvestCorrectLotState: {
      run: async ({ payload }) => {
        const p = JSON.parse(payload);
        correctionPayloads.push(p);
        if (state.failNextCorrection) {
          const err = state.failNextCorrection;
          state.failNextCorrection = null;
          throw new Error(err);
        }
        const lot = dbLots.find(l => l.nocopk === p.lot_nocopk);
        const prev = lot.status;
        lot.status = p.target_status;
        return [{
          result: {
            ok: true,
            applied: true,
            replayed: false,
            correction_id: correctionPayloads.length,
            lot_nocopk: lot.nocopk,
            lot_id: lot.lot_id,
            previous_status: prev,
            corrected_status: p.target_status,
            actual_transition_time_known: false,
            actual_transition_at: null,
          },
        }];
      },
    },
    qQrResolveRecord: {
      run: async ({ code }) => {
        const lot = dbLots.find(l => l.lot_id.toLowerCase() === String(code).toLowerCase());
        if (!lot) return [];
        return [{
          inventory_type: "Lot",
          nocopk: lot.nocopk,
          lot_id: lot.lot_id,
          item_category_mat: lot.item_category_mat,
          strain_id: lot.strain_id,
          species_strain: lot.strain_species_strain_mat,
          status: lot.status,
          retired_at: lot.retired_at,
        }];
      },
    },
    qQrCandidates: {
      data: [],
      run: async ({ contextJson }) => {
        const ctx = JSON.parse(contextJson);
        const matched = dbLots
          .filter(l => !l.retired_at && l.status === "Fruiting" && l.strain_id === ctx.strain_id)
          .map(l => ({ ...l }));
        matched.sort((a, b) => (a.nocopk === ctx.scanned_nocopk ? -1 : b.nocopk === ctx.scanned_nocopk ? 1 : a.nocopk - b.nocopk));
        sandbox.qQrCandidates.data = matched;
        return matched;
      },
    },
    qHarvestFlushNo: {
      data: [],
      run: async ({ lotIdsJson }) => {
        const ids = JSON.parse(lotIdsJson);
        const expected = {};
        const lots = ids.map((id, idx) => {
          const lot = dbLots.find(l => l.nocopk === id);
          expected[String(id)] = 1;
          return { lot_nocopk: id, lot_id: lot.lot_id, lot_position: idx + 1, next_flush_no: 1 };
        });
        return [{
          preview: {
            ok: true,
            error: null,
            lot_count: lots.length,
            common_flush_no: 1,
            mixed_flushes: false,
            expected_flushes: expected,
            lots,
          },
        }];
      },
    },
    qHarvestLot: {
      run: async ({ payload }) => {
        const p = JSON.parse(payload);
        harvestSubmissions.push(p);
        return [{ result: { batch_id: 777, created_count: 1, lot_count: p.lot_ids.length, replayed: false } }];
      },
    },
    tblLots: {
      get selectedRows() { return state.selectedRows; },
      setSelectedRowIndices: async (indices) => {
        state.selectedIndices = indices;
        const rows = sandbox.LotsHarvest.filteredLots();
        state.selectedRows = indices.map(i => rows[i]).filter(Boolean);
      },
    },
    inpQrCode: {
      get text() { return state.qrText; },
      setValue: async (v) => { state.qrText = String(v); },
    },
    inpStrains: { selectedOptionValue: "All" },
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
    Date, Math, JSON, Number, String, Array, Set, Map, Promise, Boolean, Error,
  };

  sandbox.LotsHarvest = vm.runInNewContext(harvestLotsBody.replace(/export\s+default\s+/, "const __h = ") + "\n__h;", sandbox);
  sandbox.QrScanContext = vm.runInNewContext(harvestQrBody.replace(/export\s+default\s+/, "const __q = ") + "\n__q;", sandbox);

  // 1) Manual selection of Colonizing lot with entered harvest weight & notes -> prompts immediately!
  state.weight = "325";
  state.notes = "First flush batch";
  state.selectedRows = [dbLots[0]]; // LOT-208-H-COL (Colonizing)
  await sandbox.LotsHarvest.onSelectionChanged();
  assert.strictEqual(openedModals[openedModals.length - 1], "modalStateCorrection");
  assert.match(sandbox.LotsHarvest.stateCorrectionPrompt(), /LOT-208-H-COL.*Colonizing.*Fruiting before harvesting/);

  // Decline preserves Colonizing state and harvest safeguard (canSubmitHarvest = false)
  await sandbox.LotsHarvest.declineStateCorrection();
  assert.strictEqual(dbLots[0].status, "Colonizing");
  assert.strictEqual(sandbox.LotsHarvest.canSubmitHarvest(), false);
  assert.strictEqual(harvestSubmissions.length, 0);

  // Re-select (clear declined marker via new selection) and Confirm!
  await storeValueOrDirect(store, "harvest_selection_key", "");
  await storeValueOrDirect(store, "harvest_declined_correction_key", "");
  await sandbox.LotsHarvest.onSelectionChanged();
  assert.strictEqual(openedModals[openedModals.length - 1], "modalStateCorrection");

  // Confirm changes state to Fruiting, creates NO harvest yet, preserves entered weight & notes,
  // re-selects the lot, and enables harvesting immediately!
  const corr = await sandbox.LotsHarvest.confirmStateCorrection();
  assert.strictEqual(corr.corrected_status, "Fruiting");
  assert.strictEqual(correctionPayloads[0].correction_source, "harvest_selection");
  assert.strictEqual(correctionPayloads[0].actual_transition_time_known, false);
  assert.strictEqual(harvestSubmissions.length, 0, "correction alone must not submit a harvest");
  assert.strictEqual(state.weight, "325", "entered harvest weight must be preserved");
  assert.strictEqual(state.notes, "First flush batch", "entered harvest notes must be preserved");
  assert.deepStrictEqual(Array.from(sandbox.LotsHarvest.selectedLotIds()), [201]);
  assert.strictEqual(sandbox.LotsHarvest.canSubmitHarvest(), true, "operator can continue harvesting immediately");

  // Now submit harvest normally
  const harv = await sandbox.LotsHarvest.harvestSelectedLot();
  assert.strictEqual(harv.created_count, 1);
  assert.strictEqual(harvestSubmissions.length, 1);
  assert.deepStrictEqual(harvestSubmissions[0].lot_ids, [201]);

  // 2) Already-fruiting lot produces NO prompt
  const modalsBeforeFruiting = openedModals.length;
  state.selectedRows = [dbLots[2]]; // LOT-208-H-FRT
  await sandbox.LotsHarvest.onSelectionChanged();
  assert.strictEqual(openedModals.length, modalsBeforeFruiting, "already-fruiting lot must not prompt");

  // 3) Terminal lot produces NO prompt and cannot be harvested
  const modalsBeforeTerminal = openedModals.length;
  state.selectedRows = [dbLots[3]]; // LOT-208-H-TERM
  await sandbox.LotsHarvest.onSelectionChanged();
  assert.strictEqual(openedModals.length, modalsBeforeTerminal, "terminal lot must not prompt");
  assert.strictEqual(sandbox.LotsHarvest.canSubmitHarvest(), false);

  // 4) QR scan of Colonizing lot -> immediately prompts via shared modal on first scan when clean,
  //    and preserves entered form values if operator had unsaved entries (after #204 confirm scan)!
  state.selectedRows = [];
  state.weight = "";
  state.notes = "";
  await sandbox.QrScanContext.processScan("https://qr.danks.store/r?i=LOT-208-H-QR", true);
  assert.strictEqual(openedModals[openedModals.length - 1], "modalStateCorrection");
  assert.match(sandbox.LotsHarvest.stateCorrectionPrompt(), /LOT-208-H-QR.*Colonizing.*Fruiting/);
  // Operator enters harvest weight/notes before confirming state correction -> must be preserved!
  store.harvest_pending_state_correction.saved_form.weight = "180";
  store.harvest_pending_state_correction.saved_form.notes = "QR scanned block";
  await sandbox.LotsHarvest.confirmStateCorrection();
  assert.strictEqual(dbLots[1].status, "Fruiting");
  assert.strictEqual(sandbox.QrScanContext.isActive(), true, "QR context should activate after confirmation");
  assert.deepStrictEqual(Array.from(sandbox.LotsHarvest.selectedLotIds()), [202], "only the scanned lot should be selected");
  assert.strictEqual(state.weight, "180", "QR correction must preserve entered harvest weight");
  assert.strictEqual(state.notes, "QR scanned block", "QR correction must preserve entered harvest notes");
  assert.strictEqual(sandbox.LotsHarvest.canSubmitHarvest(), true);
}

async function storeValueOrDirect(store, k, v) {
  store[k] = v;
}

(async () => {
  await testInventoryReconciliation();
  await testHarvestSafeguards();
  console.log("lifecycle_state_reconciliation_smoke.js passed");
})().catch((err) => {
  console.error(err);
  process.exit(1);
});
