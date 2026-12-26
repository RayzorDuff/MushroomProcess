/**
 * Shared lifecycle state discrepancy formatting, payload construction,
 * reconciliation discrepancy tracking, and harvest compatibility helpers
 * for Issue #208.
 *
 * Tested directly in Node.js (appsmith/lifecycle_state_reconciliation_smoke.js)
 * and mirrored in InventoryReconcile and LotsHarvest Appsmith JSObjects.
 */

const HARVEST_COMPATIBLE_CATEGORIES = Object.freeze([
  "fruitingblock",
  "cordycepssubstrate",
  "allinonebag",
]);

const TERMINAL_LOT_STATUS_TOKENS = Object.freeze([
  "consumed",
  "expired",
  "retired",
  "contaminated",
  "compost",
  "composted",
  "compose",
  "destroyed",
  "inviable",
  "shipped",
  "deleted",
  "spoiled",
]);

function normalizeToken(value) {
  return String(value || "").trim().toLowerCase().replace(/[^a-z0-9]/g, "");
}

function parseJsonResult(raw) {
  if (raw === null || raw === undefined) return null;
  if (typeof raw === "string") {
    try {
      return JSON.parse(raw);
    } catch (_e) {
      return null;
    }
  }
  return raw;
}

function newCorrectionKey(prefix = "lsc") {
  return `${prefix}-${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 10)}`;
}

function isTerminalLotRow(row) {
  if (!row) return true;
  if (row.retired_at) return true;
  const st = normalizeToken(row.status);
  return TERMINAL_LOT_STATUS_TOKENS.some(t => st === t || st.includes(t));
}

function isHarvestColonizingCandidate(row) {
  if (!row) return false;
  if (isTerminalLotRow(row)) return false;
  const cat = normalizeToken(row.item_category_mat || row.item_category);
  if (!HARVEST_COMPATIBLE_CATEGORIES.includes(cat)) return false;
  const strainId = Number(row.strain_id);
  if (!Number.isFinite(strainId) || strainId <= 0) return false;
  return normalizeToken(row.status) === "colonizing";
}

function buildPromptMessage(pending) {
  if (!pending) return "";
  if (pending.prompt_message) return String(pending.prompt_message);
  const lotId = pending.lot_id || `Lot #${pending.lot_nocopk}`;
  const current = pending.current_status || "(blank)";
  const target = pending.expected_status || pending.target_status || "";
  if (pending.source === "harvest_selection") {
    return `This lot (${lotId}) is still recorded as ${current}. Would you like to change its state to ${target} before harvesting?`;
  }
  const locName = pending.location_name || "this location";
  return `This lot (${lotId}) is recorded as ${current}, but you are reconciling ${locName}. Would you like to change its state to ${target}?`;
}

function buildCorrectionDetails(pending) {
  if (!pending) return "";
  const lines = [
    `Lot: ${pending.lot_id || pending.lot_nocopk}`,
    `Current recorded state: ${pending.current_status || "(blank)"}`,
    `Proposed state: ${pending.expected_status || pending.target_status || ""}`,
  ];
  if (pending.source === "inventory_reconciliation") {
    lines.push(`Reconciliation location: ${pending.location_name || pending.location_id || ""}`);
    lines.push(
      "Note: Confirming updates only the lot's lifecycle state now. Physical location movement still happens at Finalize, and the actual biological transition time will be recorded as unknown without fabricating milestone dates."
    );
  } else {
    lines.push(
      "Note: Confirming updates only the lot's lifecycle state to Fruiting so harvesting can continue. No harvest event, yield, product, or location movement is created, and the actual fruiting start date will be recorded as unknown."
    );
  }
  return lines.join("\n");
}

function buildCorrectionPayload(pending, operator) {
  if (!pending) return null;
  const payload = {
    lot_nocopk: Number(pending.lot_nocopk),
    expected_current_status: String(pending.current_status || ""),
    target_status: String(pending.expected_status || pending.target_status || ""),
    correction_source: String(pending.source || "inventory_reconciliation"),
    operator: String(operator || "").trim().toLowerCase(),
    idempotency_key: String(pending.idempotency_key || newCorrectionKey("lsc")),
    actual_transition_time_known: false,
    actual_transition_at: null,
    reason: pending.reason || (
      pending.source === "harvest_selection"
        ? "Operator confirmed Colonizing -> Fruiting before harvesting"
        : `Operator confirmed state discrepancy during reconciliation of ${pending.location_name || "location"}`
    ),
  };
  if (pending.source === "inventory_reconciliation") {
    payload.location_id = Number(pending.location_id);
    if (pending.policy_version !== null && pending.policy_version !== undefined) {
      payload.expected_policy_version = Number(pending.policy_version);
    }
    if (pending.session_id) {
      payload.reconciliation_session_id = String(pending.session_id);
    }
  }
  return payload;
}

function upsertDiscrepancy(list, entry) {
  const arr = Array.isArray(list) ? list : [];
  const lotId = Number(entry?.lot_nocopk);
  const filtered = arr.filter(item => Number(item?.lot_nocopk) !== lotId);
  return [...filtered, { ...entry, lot_nocopk: lotId }];
}

function markDiscrepancyResolved(list, lotNocopk, correctionResult) {
  const lotId = Number(lotNocopk);
  const arr = Array.isArray(list) ? list : [];
  const existing = arr.find(item => Number(item?.lot_nocopk) === lotId);
  const resolvedEntry = {
    ...(existing || {}),
    lot_nocopk: lotId,
    lot_id: correctionResult?.lot_id || existing?.lot_id || String(lotId),
    previous_status: correctionResult?.previous_status || existing?.current_status || "",
    current_status: correctionResult?.corrected_status || existing?.expected_status || "",
    expected_status: correctionResult?.corrected_status || existing?.expected_status || "",
    resolution: "resolved",
    correction_id: correctionResult?.correction_id || null,
    resolved_at: correctionResult?.corrected_at || new Date().toISOString(),
  };
  return upsertDiscrepancy(arr, resolvedEntry);
}

function unresolvedDiscrepancies(list) {
  return (Array.isArray(list) ? list : []).filter(
    item => item && item.resolution !== "resolved"
  );
}

function formatDiscrepancySummaryLines(list) {
  const unresolved = unresolvedDiscrepancies(list);
  if (!unresolved.length) return [];
  const lines = [`Unresolved lot lifecycle state discrepancies (${unresolved.length}):`];
  for (const d of unresolved) {
    const label = d.lot_id || `Lot #${d.lot_nocopk}`;
    const tag = d.resolution === "incompatible" ? "Incompatible" : "Deferred";
    lines.push(
      `- ${label}: recorded as ${d.current_status || "(blank)"}, expected ${d.expected_status || "(none)"} [${tag}${d.reason ? ": " + d.reason : ""}]`
    );
  }
  return lines;
}

module.exports = {
  HARVEST_COMPATIBLE_CATEGORIES,
  TERMINAL_LOT_STATUS_TOKENS,
  normalizeToken,
  parseJsonResult,
  newCorrectionKey,
  isTerminalLotRow,
  isHarvestColonizingCandidate,
  buildPromptMessage,
  buildCorrectionDetails,
  buildCorrectionPayload,
  upsertDiscrepancy,
  markDiscrepancyResolved,
  unresolvedDiscrepancies,
  formatDiscrepancySummaryLines,
};
