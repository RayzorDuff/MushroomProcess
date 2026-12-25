#!/usr/bin/env node
/**
 * Smoke tests for Issue #204 context-aware QR scanning and #102 + #204 integration.
 */
const assert = require("assert");
const fs = require("fs");
const path = require("path");
const vm = require("vm");

const qr = require("./qr_scan_context.js");

// ============================================================================
// 1. Parser tests (emitted resolver URLs, extended migration 101 IDs, footers,
//    legacy IDs, malformed/arbitrary URLs, ambiguity rejection)
// ============================================================================
assert.deepStrictEqual(qr.parseQrScanInput("LOT-260624-rTT0"), {
  ok: true, code: "LOT-260624-rTT0", kindHint: "lot", raw: "LOT-260624-rTT0",
});
assert.deepStrictEqual(qr.parseQrScanInput("LOT-261223-ab12-4512"), {
  ok: true, code: "LOT-261223-ab12-4512", kindHint: "lot", raw: "LOT-261223-ab12-4512",
});
assert.deepStrictEqual(qr.parseQrScanInput("PROD-260801-bojs"), {
  ok: true, code: "PROD-260801-bojs", kindHint: "product", raw: "PROD-260801-bojs",
});
assert.deepStrictEqual(qr.parseQrScanInput("Lot: LOT-260624-rTT0"), {
  ok: true, code: "LOT-260624-rTT0", kindHint: "lot", raw: "Lot: LOT-260624-rTT0",
});
assert.deepStrictEqual(qr.parseQrScanInput("https://qr.danks.store/r?i=PROD-260801-bojs"), {
  ok: true, code: "PROD-260801-bojs", kindHint: "product", raw: "https://qr.danks.store/r?i=PROD-260801-bojs",
});
assert.deepStrictEqual(qr.parseQrScanInput("https%3A%2F%2Fqr.danks.store%2Fr%3Fi%3DLOT-260624-rTT0"), {
  ok: true, code: "LOT-260624-rTT0", kindHint: "lot", raw: "https%3A%2F%2Fqr.danks.store%2Fr%3Fi%3DLOT-260624-rTT0",
});
assert.deepStrictEqual(qr.parseQrScanInput("recABCDEF12345678"), {
  ok: true, code: "recABCDEF12345678", kindHint: "legacy", raw: "recABCDEF12345678",
});
assert.strictEqual(qr.parseQrScanInput("").ok, false);
assert.strictEqual(qr.parseQrScanInput("https://evil.example.invalid/redirect").ok, false);
assert.strictEqual(qr.parseQrScanInput("LOT-260624-AAAA and PROD-260624-BBBB").ok, false);

// ============================================================================
// 2. #91-compatible centralized policy contract (allowlists, required strain_id,
//    safe fallback on invalid/missing config)
// ============================================================================
assert.deepStrictEqual(qr.resolveQrContextDimensions("harvest", null), ["strain_id"]);
assert.deepStrictEqual(
  qr.resolveQrContextDimensions("harvest", { grouping_dimensions: ["location_id"] }),
  ["strain_id", "location_id"],
  "required strain_id must never be removable"
);
assert.deepStrictEqual(
  qr.resolveQrContextDimensions("harvest", { grouping_dimensions: ["strain_id", "DROP TABLE lots"] }),
  ["strain_id"],
  "unlisted/injected dimension must fall back safely to default"
);
assert.deepStrictEqual(
  qr.resolveQrContextDimensions("lots", undefined),
  ["strain_id", "status", "item_category", "location_id"]
);
assert.deepStrictEqual(
  qr.resolveQrContextDimensions("products", undefined),
  ["strain_id", "item_category", "location_id", "tray_state"]
);
assert.deepStrictEqual(
  qr.resolveQrContextDimensions("inoculate", undefined),
  ["strain_id", "source_category"]
);
assert.deepStrictEqual(
  qr.resolveQrContextDimensions("spawn_to_bulk", undefined),
  ["strain_id"]
);
assert.deepStrictEqual(
  qr.resolveQrContextDimensions("draw_syringes", undefined),
  ["strain_id"]
);

// ============================================================================
// 3. Per-interface eligibility & typed identity rules
// ============================================================================
const fruitingLot = {
  inventory_type: "Lot", nocopk: 101, lot_id: "LOT-261225-A1",
  item_category_mat: "fruiting_block", status: "Fruiting", strain_id: 10,
  species_strain: "Blue Oyster", location_id: 5, location_name: "Fruiting Tent 1",
};
const colonizingBlock = { ...fruitingLot, nocopk: 105, lot_id: "LOT-261225-COL", status: "Colonizing" };
const retiredBlock = { ...fruitingLot, nocopk: 106, lot_id: "LOT-261225-RET", status: "Contaminated", retired_at: "2026-12-20" };
const nullStrainBlock = { ...fruitingLot, nocopk: 107, lot_id: "LOT-261225-NULL", strain_id: null, species_strain: null };
const trayProduct = {
  inventory_type: "Product", nocopk: 501, product_id: "PROD-261225-T1",
  item_category_mat: "freezer_tray", strain_id: 10, species_strain: "Blue Oyster",
  storage_location_id: 3, storage_location: "Freezer", tray_state: "freezer_tray",
};
const grainSpawn = {
  inventory_type: "Lot", nocopk: 201, lot_id: "LOT-261225-G1",
  item_category_mat: "grain", status: "Fridge", strain_id: 10, species_strain: "Blue Oyster",
};
const uninocGrain = { ...grainSpawn, nocopk: 202, lot_id: "LOT-261225-G0", status: "Sterilized", strain_id: null };
const lcFlask = {
  inventory_type: "Lot", nocopk: 301, lot_id: "LOT-261225-LC1",
  item_category_mat: "lc_flask", status: "FullyColonized", strain_id: 10,
  species_strain: "Blue Oyster", remaining_volume_ml: 250,
};
const depletedLc = { ...lcFlask, nocopk: 302, lot_id: "LOT-261225-LC0", remaining_volume_ml: 0 };

// Harvest
assert.strictEqual(qr.evaluateScanForInterface("harvest", fruitingLot).ok, true);
assert.strictEqual(qr.evaluateScanForInterface("harvest", colonizingBlock).ok, false);
assert.strictEqual(qr.evaluateScanForInterface("harvest", retiredBlock).ok, false);
assert.strictEqual(qr.evaluateScanForInterface("harvest", nullStrainBlock).ok, false);
assert.strictEqual(qr.evaluateScanForInterface("harvest", trayProduct).ok, false);

// Spawn to Bulk
assert.strictEqual(qr.evaluateScanForInterface("spawn_to_bulk", grainSpawn).ok, true);
assert.strictEqual(qr.evaluateScanForInterface("spawn_to_bulk", uninocGrain).ok, false);
assert.strictEqual(qr.evaluateScanForInterface("spawn_to_bulk", fruitingLot).ok, false);
assert.strictEqual(qr.evaluateScanForInterface("spawn_to_bulk", trayProduct).ok, false);

// Inoculate
const inocEval = qr.evaluateScanForInterface("inoculate", lcFlask);
assert.strictEqual(inocEval.ok, true);
assert.strictEqual(inocEval.context.source_group, "liquid_culture");
assert.strictEqual(qr.evaluateScanForInterface("inoculate", depletedLc).ok, false);
assert.strictEqual(qr.evaluateScanForInterface("inoculate", fruitingLot).ok, false);
assert.strictEqual(qr.evaluateScanForInterface("inoculate", trayProduct).ok, false);

// Draw Syringes
assert.strictEqual(qr.evaluateScanForInterface("draw_syringes", lcFlask).ok, true);
assert.strictEqual(qr.evaluateScanForInterface("draw_syringes", depletedLc).ok, false);
assert.strictEqual(qr.evaluateScanForInterface("draw_syringes", grainSpawn).ok, false);
assert.strictEqual(qr.evaluateScanForInterface("draw_syringes", trayProduct).ok, false);

// Lots (explicit null strain/status preserved, Product rejected)
const nullLotEval = qr.evaluateScanForInterface("lots", nullStrainBlock);
assert.strictEqual(nullLotEval.ok, true);
assert.strictEqual(nullLotEval.context.strain_id, null);
assert.strictEqual(qr.evaluateScanForInterface("lots", trayProduct).ok, false);

// Products (Product accepted; Lot accepted with scanned_kind='lot' without treating Lot as Product)
const prodEval = qr.evaluateScanForInterface("products", trayProduct);
assert.strictEqual(prodEval.ok, true);
assert.strictEqual(prodEval.context.scanned_kind, "product");
const prodLotEval = qr.evaluateScanForInterface("products", fruitingLot);
assert.strictEqual(prodLotEval.ok, true);
assert.strictEqual(prodLotEval.context.scanned_kind, "lot");

// Duplicate scan suppression
assert.strictEqual(qr.shouldSuppressDuplicateScan({ lastKey: "lot-1", lastAt: 1000, processing: false, processingAt: 0 }, "lot-1", 2500), true);
assert.strictEqual(qr.shouldSuppressDuplicateScan({ lastKey: "lot-1", lastAt: 1000, processing: false, processingAt: 0 }, "lot-1", 3500), false);
assert.strictEqual(qr.shouldSuppressDuplicateScan({ lastKey: "lot-1", lastAt: 1000, processing: true, processingAt: 2000 }, "lot-2", 3000), true);

// Stable typed row index lookup (does not confuse Product nocopk=101 with Lot nocopk=101)
const mixedRows = [
  { inventory_kind: "product", product_nocopk: 101, nocopk: 101, product_id: "PROD-1" },
  { nocopk: 102, lot_id: "LOT-2" },
  { nocopk: 101, lot_id: "LOT-1" },
];
assert.strictEqual(qr.findDisplayedRowIndex(mixedRows, "lot", 101), 2);
assert.strictEqual(qr.findDisplayedRowIndex(mixedRows, "product", 101), 0);

// ============================================================================
// 4. End-to-end #102 + #204 Harvest runtime integration test from canonical export
// ============================================================================
const app = JSON.parse(fs.readFileSync(path.join(__dirname, "MushroomProcess.json"), "utf8"));
const harvestQrBody = app.actionCollectionList.find(c => c.id === "Harvest_QrScanContext").publishedCollection.body;
const harvestLotsBody = app.actionCollectionList.find(c => c.id === "Harvest_LotsHarvest").publishedCollection.body;

(async () => {
  const store = {};
  const alerts = [];
  const lotsA = [
    { nocopk: 101, lot_id: "LOT-261225-A1", item_name_mat: "Block", item_category_mat: "fruiting_block", strain_id: 10, strain_species_strain_mat: "Blue Oyster", status: "Fruiting" },
    { nocopk: 102, lot_id: "LOT-261225-A2", item_name_mat: "Block", item_category_mat: "fruiting_block", strain_id: 10, strain_species_strain_mat: "Blue Oyster", status: "Fruiting" },
    { nocopk: 103, lot_id: "LOT-261225-A3", item_name_mat: "Block", item_category_mat: "fruiting_block", strain_id: 10, strain_species_strain_mat: "Blue Oyster", status: "Fruiting" },
  ];
  const allLots = [
    ...lotsA,
    { nocopk: 104, lot_id: "LOT-261225-B1", item_name_mat: "Block", item_category_mat: "fruiting_block", strain_id: 20, strain_species_strain_mat: "Lions Mane", status: "Fruiting" },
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
    submitted: [],
    candidateRuns: 0,
  };

  const sandbox = {
    appsmith: { store, user: { email: "op@example.invalid", name: "Op" } },
    storeValue: async (k, v) => { store[k] = v; },
    showAlert: (msg, level) => { alerts.push({ msg, level }); },
    resetWidget: async (name) => {
      if (name === "tblLots") {
        state.selectedIndices = [];
        state.selectedRows = [];
      }
      if (name === "inpHarvestFlushNo") state.flushText = "";
    },
    qLots: { data: allLots, run: async () => allLots },
    qHarvestItems: { data: [], run: async () => [] },
    qProductLocations: { data: [{ nocopk: 3, name: "Freezer", active: true }], run: async () => [{ nocopk: 3, name: "Freezer", active: true }] },
    qQrResolveRecord: {
      run: async ({ code }) => {
        if (code === "LOT-261225-A2") {
          return [{
            inventory_type: "Lot", nocopk: 102, lot_id: "LOT-261225-A2",
            item_category_mat: "fruiting_block", status: "Fruiting",
            strain_id: 10, species_strain: "Blue Oyster",
          }];
        }
        if (code === "LOT-261225-B1") {
          return [{
            inventory_type: "Lot", nocopk: 104, lot_id: "LOT-261225-B1",
            item_category_mat: "fruiting_block", status: "Fruiting",
            strain_id: 20, species_strain: "Lions Mane",
          }];
        }
        return [];
      },
    },
    qQrCandidates: {
      data: [],
      run: async ({ contextJson }) => {
        state.candidateRuns += 1;
        const ctx = JSON.parse(contextJson);
        const matched = allLots.filter(l => l.strain_id === ctx.strain_id);
        // Put scanned lot first, matching SQL ORDER BY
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
        const lots = ids.map((id, i) => {
          expected[String(id)] = id === 102 ? 2 : 1;
          return { lot_nocopk: id, lot_id: "LOT-261225-A" + (id - 100), lot_position: i + 1, next_flush_no: expected[String(id)] };
        });
        const distinct = Array.from(new Set(lots.map(l => l.next_flush_no)));
        return [{
          preview: {
            ok: true, lot_count: lots.length,
            common_flush_no: distinct.length === 1 ? distinct[0] : null,
            mixed_flushes: distinct.length > 1,
            expected_flushes: expected,
            lots,
          },
        }];
      },
    },
    qHarvestLot: {
      run: async ({ payload }) => {
        const p = JSON.parse(payload);
        state.submitted.push(p);
        return [{ result: { batch_id: 42, replayed: false, created_count: 1, lot_count: p.lot_ids.length } }];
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
    inpHarvestWeightG: { get text() { return state.weight; }, setValue: async (v) => { state.weight = String(v); } },
    inpHarvestFreshTrayCount: { get text() { return state.freshCount; }, setValue: async (v) => { state.freshCount = String(v); } },
    inpHarvestFrozenTrayCount: { get text() { return state.frozenCount; }, setValue: async (v) => { state.frozenCount = String(v); } },
    inpHarvestFlushNo: { get text() { return state.flushText; }, setValue: async (v) => { state.flushText = String(v); } },
    inpHarvestNotes: { get text() { return state.notes; }, setValue: async (v) => { state.notes = String(v); } },
    selHarvestFreshStorageLocation: { get selectedOptionValue() { return state.freshLoc; }, setSelectedOption: async (v) => { state.freshLoc = v; } },
    selHarvestFrozeStorageLocation: { get selectedOptionValue() { return state.frozenLoc; }, setSelectedOption: async (v) => { state.frozenLoc = v; } },
    Date, Math, JSON, Number, String, Array, Set, Map, Promise, Boolean,
  };

  sandbox.LotsHarvest = vm.runInNewContext(harvestLotsBody.replace(/export\s+default\s+/, "const __h = ") + "\n__h;", sandbox);
  sandbox.QrScanContext = vm.runInNewContext(harvestQrBody.replace(/export\s+default\s+/, "const __q = ") + "\n__q;", sandbox);

  // Step A: Scan one fruiting lot of strain A (LOT-261225-A2 via full QR URL).
  const ctx = await sandbox.QrScanContext.onCodeDetected("https://qr.danks.store/r?i=LOT-261225-A2");
  assert.strictEqual(ctx.scanned_code, "LOT-261225-A2");
  // All 3 eligible strain A fruiting lots appear (strain B excluded).
  assert.deepStrictEqual(sandbox.LotsHarvest.filteredLots().map(r => r.nocopk).sort(), [101, 102, 103]);
  // ONLY the scanned lot is selected initially!
  assert.deepStrictEqual(Array.from(sandbox.LotsHarvest.selectedLotIds()), [102]);
  assert.strictEqual(state.flushText, "2");

  // Step B: Manually add compatible peers (101 and 103) and enter total weight.
  await sandbox.tblLots.setSelectedRowIndices([0, 1, 2]);
  await sandbox.LotsHarvest.onSelectionChanged();
  assert.deepStrictEqual(Array.from(sandbox.LotsHarvest.selectedLotIds()), [101, 102, 103]);
  state.weight = "300";

  // Step C: Unsaved-work guard — scanning another lot warns instead of discarding manual selections!
  const blocked = await sandbox.QrScanContext.processScan("LOT-261225-B1", false);
  assert.strictEqual(blocked, null);
  assert.deepStrictEqual(Array.from(sandbox.LotsHarvest.selectedLotIds()), [101, 102, 103]);

  // Step D: Submit ONE atomic multi-lot batch under #102.
  const res = await sandbox.LotsHarvest.harvestSelectedLot();
  assert.strictEqual(res.created_count, 1);
  assert.strictEqual(res.lot_count, 3);
  assert.deepStrictEqual(state.submitted[0].lot_ids, [101, 102, 103]);

  // Step E: Post-harvest — QR context is retained while stale selections & form inputs are cleared!
  assert.strictEqual(sandbox.QrScanContext.isActive(), true, "QR context must stay active after harvest completion");
  assert.deepStrictEqual(Array.from(sandbox.LotsHarvest.selectedLotIds()), [], "stale selection must be cleared");
  assert.strictEqual(state.weight, "", "weight must be cleared after completion");
  assert.strictEqual(state.candidateRuns, 2, "qQrCandidates re-ran to refresh active QR cohort");

  // Step F: Clear QR restores ordinary manual filters.
  await sandbox.QrScanContext.clearContext();
  assert.strictEqual(sandbox.QrScanContext.isActive(), false);
  assert.strictEqual(sandbox.LotsHarvest.filteredLots().length, 4);

  console.log("qr_scanning_smoke.js passed");
})().catch((err) => {
  console.error(err);
  process.exit(1);
});
