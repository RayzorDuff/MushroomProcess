/**
 * Shared QR scanning parser, typed identity validator, eligibility rules,
 * duplicate/stale guards, and #91-compatible allowlisted context policy
 * contract for Issue #204.
 *
 * Used directly by Node.js unit/smoke tests and embedded into each target
 * Appsmith page's `QrScanContext` JSObject by `scripts/render_qr_scanning.py`.
 */

const QR_CONTEXT_POLICIES = Object.freeze({
  harvest: Object.freeze({
    settingKey: "qr_context.harvest",
    label: "Harvest",
    allowedEntityKinds: Object.freeze(["lot"]),
    defaultDimensions: Object.freeze(["strain_id"]),
    requiredDimensions: Object.freeze(["strain_id"]),
    allowedDimensions: Object.freeze(["strain_id", "item_category", "item_id", "location_id"]),
  }),
  lots: Object.freeze({
    settingKey: "qr_context.lots",
    label: "Lots",
    allowedEntityKinds: Object.freeze(["lot"]),
    defaultDimensions: Object.freeze(["strain_id", "status", "item_category", "location_id"]),
    requiredDimensions: Object.freeze(["strain_id"]),
    allowedDimensions: Object.freeze(["strain_id", "status", "item_category", "item_id", "location_id", "location_group"]),
  }),
  products: Object.freeze({
    settingKey: "qr_context.products",
    label: "Products",
    allowedEntityKinds: Object.freeze(["product", "lot"]),
    defaultDimensions: Object.freeze(["strain_id", "item_category", "location_id", "tray_state"]),
    requiredDimensions: Object.freeze(["strain_id"]),
    allowedDimensions: Object.freeze(["strain_id", "item_category", "item_id", "location_id", "tray_state"]),
  }),
  inoculate: Object.freeze({
    settingKey: "qr_context.inoculate",
    label: "Lab - Inoculate",
    allowedEntityKinds: Object.freeze(["lot"]),
    defaultDimensions: Object.freeze(["strain_id", "source_category"]),
    requiredDimensions: Object.freeze(["strain_id"]),
    allowedDimensions: Object.freeze(["strain_id", "source_category", "item_id", "location_id", "status"]),
  }),
  spawn_to_bulk: Object.freeze({
    settingKey: "qr_context.spawn_to_bulk",
    label: "Lab - Spawn to Bulk",
    allowedEntityKinds: Object.freeze(["lot"]),
    defaultDimensions: Object.freeze(["strain_id"]),
    requiredDimensions: Object.freeze(["strain_id"]),
    allowedDimensions: Object.freeze(["strain_id", "item_id", "location_id", "status"]),
  }),
  draw_syringes: Object.freeze({
    settingKey: "qr_context.draw_syringes",
    label: "Lab - Draw Syringes",
    allowedEntityKinds: Object.freeze(["lot"]),
    defaultDimensions: Object.freeze(["strain_id"]),
    requiredDimensions: Object.freeze(["strain_id"]),
    allowedDimensions: Object.freeze(["strain_id", "item_id", "location_id", "status"]),
  }),
});

function normalizeToken(value) {
  return String(value || "").trim().toLowerCase().replace(/[^a-z0-9]/g, "");
}

function locationGroupFromName(name) {
  const lower = String(name || "").trim().toLowerCase();
  if (!lower) return "unknown";
  if (["consumed", "retired", "compost", "expired", "contaminated", "invalid", "inviable"].some(t => lower.includes(t))) {
    return "terminal";
  }
  if (lower.includes("freeze dryer") || lower.includes("freeze-dryer")) return "freeze_dryer";
  if (lower.includes("freezer")) return "freezer";
  if (lower.includes("fridge") || lower.includes("refrigerat")) return "fridge";
  if (lower.includes("fruiting")) return "fruiting";
  if (lower.includes("dark room")) return "dark_room";
  if (["products storage", "product storage", "fulfillment", "shipping", "retail", "market"].some(t => lower.includes(t))) {
    return "product_storage";
  }
  if (["new", "receiving", "intake", "staging"].some(t => lower.includes(t))) return "new_lot";
  if (lower.includes("lab")) return "lab";
  return "other";
}

function inoculateSourceGroup(category) {
  const norm = normalizeToken(category);
  if (norm === "lcflask" || norm === "lcsyringe") return "liquid_culture";
  return norm || "unknown";
}

/**
 * Parse a scanned QR payload or manually entered Lot/Product identifier.
 * Supports:
 *  - canonical business IDs (including migration 101 extended collision IDs)
 *  - label footers ("Lot: LOT-...", "Product: PROD-...")
 *  - QR resolver URLs ("https://qr.danks.store/r?i=LOT-...")
 *  - deep-link query params (?lot=..., ?product=...) and legacy paths
 *  - legacy Airtable record IDs (recXXXXXXXXXXXXXX)
 * Rejects blank, malformed, arbitrary non-inventory URLs, and ambiguous
 * multi-identifier payloads. Never navigates.
 */
function parseQrScanInput(raw) {
  const text = String(raw || "").trim();
  if (!text) {
    return { ok: false, error: "No Product or Lot identifier was entered or scanned." };
  }

  let decoded = text;
  try {
    decoded = decodeURIComponent(text);
  } catch (_e) {
    decoded = text;
  }

  const businessMatches = decoded.match(/\b(?:PROD|LOT)-[A-Za-z0-9]+(?:-[A-Za-z0-9]+)*\b/gi) || [];
  const legacyMatches = decoded.match(/\brec[A-Za-z0-9]{14,}\b/g) || [];
  const uniqueByLower = new Map();
  for (const m of businessMatches) {
    const upper = m.toUpperCase();
    const key = upper.toLowerCase();
    if (!uniqueByLower.has(key)) {
      uniqueByLower.set(key, {
        code: m,
        kindHint: upper.startsWith("PROD-") ? "product" : "lot",
      });
    }
  }
  if (uniqueByLower.size === 0) {
    for (const m of legacyMatches) {
      const key = m.toLowerCase();
      if (!uniqueByLower.has(key)) {
        uniqueByLower.set(key, { code: m, kindHint: "legacy" });
      }
    }
  }

  if (uniqueByLower.size === 0) {
    return {
      ok: false,
      error: "Scanned or entered value does not contain a valid LOT-*, PROD-*, or legacy record identifier.",
    };
  }
  if (uniqueByLower.size > 1) {
    return {
      ok: false,
      error: "Ambiguous QR payload containing multiple distinct inventory identifiers.",
    };
  }

  const only = Array.from(uniqueByLower.values())[0];
  return {
    ok: true,
    code: only.code,
    kindHint: only.kindHint,
    raw: text,
  };
}

/**
 * Resolve effective allowlisted grouping dimensions for an interface,
 * preserving future #91 Administration -> Settings compatibility without
 * requiring public.application_settings to exist yet.
 */
function resolveQrContextDimensions(interfaceKey, configuredOverride) {
  const policy = QR_CONTEXT_POLICIES[interfaceKey];
  if (!policy) return ["strain_id"];

  const allowed = new Set(policy.allowedDimensions);
  const required = policy.requiredDimensions || ["strain_id"];
  let requested = null;

  if (configuredOverride && typeof configuredOverride === "object") {
    if (Array.isArray(configuredOverride.grouping_dimensions)) {
      requested = configuredOverride.grouping_dimensions;
    }
  } else if (typeof configuredOverride === "string" && configuredOverride.trim()) {
    try {
      const parsed = JSON.parse(configuredOverride);
      if (parsed && Array.isArray(parsed.grouping_dimensions)) {
        requested = parsed.grouping_dimensions;
      }
    } catch (_e) {
      requested = null;
    }
  }

  if (!Array.isArray(requested) || requested.length === 0) {
    return Array.from(policy.defaultDimensions);
  }

  const cleaned = [];
  for (const dim of requested) {
    const key = String(dim || "").trim();
    if (!allowed.has(key)) {
      return Array.from(policy.defaultDimensions);
    }
    if (!cleaned.includes(key)) cleaned.push(key);
  }
  for (const req of required) {
    if (!cleaned.includes(req)) cleaned.unshift(req);
  }
  return cleaned;
}

function isTerminalLot(record) {
  if (record?.retired_at) return true;
  const st = normalizeToken(record?.status);
  return [
    "consumed", "expired", "retired", "contaminated",
    "compost", "composted", "compose", "destroyed", "inviable", "deleted", "spoiled",
  ].some(t => st.includes(t));
}

function numericOrNull(val) {
  if (val === null || val === undefined || String(val).trim() === "") return null;
  const n = Number(val);
  return Number.isFinite(n) ? n : null;
}

/**
 * Validate whether a resolved Lot or Product record is eligible for the target
 * interface and build the typed cohort context payload sent to qQrCandidates.
 */
function evaluateScanForInterface(interfaceKey, record, configuredOverride) {
  const policy = QR_CONTEXT_POLICIES[interfaceKey];
  if (!policy) {
    return { ok: false, error: `Unsupported QR scan interface: ${interfaceKey}` };
  }
  if (!record || record.nocopk == null) {
    return { ok: false, error: "Inventory record could not be resolved." };
  }

  const kind = normalizeToken(record.inventory_type) === "product" ? "product" : "lot";
  const label = record.lot_id || record.product_id || record.inventory_id || String(record.nocopk);

  if (!policy.allowedEntityKinds.includes(kind)) {
    const expected = policy.allowedEntityKinds.map(k => (k === "product" ? "Product (PROD-*)" : "Lot (LOT-*)")).join(" or ");
    return {
      ok: false,
      error: `${policy.label} requires a ${expected} label; scanned ${kind === "product" ? "Product" : "Lot"} ${label}.`,
    };
  }

  const normCat = normalizeToken(record.item_category_mat);
  const normStatus = normalizeToken(record.status);
  const strainId = numericOrNull(record.strain_id);
  const dimensions = resolveQrContextDimensions(interfaceKey, configuredOverride);

  if (interfaceKey === "harvest") {
    if (!["fruitingblock", "cordycepssubstrate", "allinonebag"].includes(normCat)) {
      return {
        ok: false,
        error: `${label} has category ${record.item_category_mat || "(blank)"}; Harvest requires fruiting_block, cordyceps_substrate, or all_in_one_bag.`,
      };
    }
    if (isTerminalLot(record)) {
      return {
        ok: false,
        error: `${label} is terminal/unavailable (${record.status || "retired"}) and cannot be harvested.`,
      };
    }
    if (normStatus !== "fruiting") {
      if (normStatus === "colonizing" && strainId) {
        return {
          ok: false,
          needsStateCorrection: true,
          recommendedStatus: "Fruiting",
          currentStatus: record.status || "Colonizing",
          error: `${label} is still recorded as ${record.status || "Colonizing"}; confirm changing its state to Fruiting before harvesting.`,
        };
      }
      return {
        ok: false,
        error: `${label} has status ${record.status || "(blank)"}; Harvest requires a currently Fruiting lot.`,
      };
    }
    if (!strainId) {
      return {
        ok: false,
        error: `${label} is missing a canonical strain and cannot establish a Harvest cohort.`,
      };
    }
  } else if (interfaceKey === "spawn_to_bulk") {
    if (normCat !== "grain") {
      return {
        ok: false,
        error: `${label} has category ${record.item_category_mat || "(blank)"}; Spawn to Bulk source scans require colonized grain spawn.`,
      };
    }
    if (isTerminalLot(record)) {
      return {
        ok: false,
        error: `${label} is terminal/unavailable (${record.status || "retired"}) and cannot be used as grain spawn.`,
      };
    }
    if (!["colonizing", "colonized", "fullycolonized", "fridge", "colonizedfridge"].includes(normStatus)) {
      return {
        ok: false,
        error: `${label} has status ${record.status || "(blank)"}; Spawn to Bulk requires colonized/fridge grain spawn.`,
      };
    }
    if (!strainId) {
      return {
        ok: false,
        error: `${label} is missing a canonical strain and cannot be used as colonized spawn.`,
      };
    }
  } else if (interfaceKey === "inoculate") {
    const allowedCats = ["grain", "lcflask", "lcsyringe", "plate", "agarflask", "untrackedsource"];
    if (!allowedCats.includes(normCat)) {
      return {
        ok: false,
        error: `${label} has category ${record.item_category_mat || "(blank)"}; not an eligible inoculation source category.`,
      };
    }
    if (isTerminalLot(record)) {
      return {
        ok: false,
        error: `${label} is terminal/unavailable (${record.status || "retired"}) and cannot be used as an inoculation source.`,
      };
    }
    if (!["inoculated", "colonizing", "fullycolonized", "fridge", "coldshock"].includes(normStatus)) {
      return {
        ok: false,
        error: `${label} has status ${record.status || "(blank)"}; not an eligible active inoculation source status.`,
      };
    }
    if (["lcflask", "lcsyringe", "agarflask"].includes(normCat)) {
      const vol = numericOrNull(record.remaining_volume_ml)
        ?? numericOrNull(record.lc_volume_ml)
        ?? numericOrNull(record.total_volume_ml)
        ?? 0;
      if (vol <= 0) {
        return {
          ok: false,
          error: `${label} has no remaining liquid volume (${vol} mL) and cannot be used to inoculate.`,
        };
      }
    }
    if (!strainId) {
      return {
        ok: false,
        error: `${label} is missing a canonical strain and cannot establish an Inoculate source cohort.`,
      };
    }
  } else if (interfaceKey === "draw_syringes") {
    if (normCat !== "lcflask") {
      return {
        ok: false,
        error: `${label} has category ${record.item_category_mat || "(blank)"}; Draw Syringes requires an LC flask (lc_flask).`,
      };
    }
    if (isTerminalLot(record)) {
      return {
        ok: false,
        error: `${label} is terminal/unavailable (${record.status || "retired"}) and cannot be drawn.`,
      };
    }
    const allowedStatuses = [
      "planned", "sterilized", "pasteurized", "sealed", "inoculated", "spawned",
      "colonizing", "fullycolonized", "fridge", "coldshock", "fruiting", "frozen",
    ];
    if (!allowedStatuses.includes(normStatus)) {
      return {
        ok: false,
        error: `${label} has status ${record.status || "(blank)"}; not eligible for Draw Syringes.`,
      };
    }
    const remVol = numericOrNull(record.remaining_volume_ml) ?? 0;
    if (remVol <= 0) {
      return {
        ok: false,
        error: `${label} has 0 mL remaining volume and cannot be used to draw syringes.`,
      };
    }
    if (!strainId) {
      return {
        ok: false,
        error: `${label} is missing a canonical strain and cannot be used to draw syringes.`,
      };
    }
  }

  const context = {
    active: true,
    interface_key: interfaceKey,
    setting_key: policy.settingKey,
    scanned_kind: kind,
    scanned_nocopk: Number(record.nocopk),
    scanned_code: label,
    scanned_entity_key: `${kind}:${Number(record.nocopk)}`,
    strain_id: strainId,
    species_strain: record.species_strain || record.strain_species_strain_mat || null,
    item_id: numericOrNull(record.item_id),
    item_category_mat: record.item_category_mat || null,
    source_group: interfaceKey === "inoculate" ? inoculateSourceGroup(record.item_category_mat) : null,
    status: record.status || null,
    location_id: numericOrNull(record.location_id ?? record.storage_location_id),
    location_name: record.location_name || record.storage_location || null,
    location_group: locationGroupFromName(record.location_name || record.storage_location || ""),
    tray_state: record.tray_state || null,
    grouping_dimensions: dimensions,
  };

  return { ok: true, context };
}

function shouldSuppressDuplicateScan(state, scanKey, now) {
  const ts = Number(now) || Date.now();
  const lastKey = String(state?.lastKey || "");
  const lastAt = Number(state?.lastAt || 0);
  const processingAt = Number(state?.processingAt || 0);
  const processing = state?.processing === true && (ts - processingAt) < 5000;
  if (processing) return true;
  if (lastKey && lastKey === scanKey && (ts - lastAt) < 2000) return true;
  return false;
}

function findDisplayedRowIndex(rows, scannedKind, scannedNocopk) {
  const targetId = Number(scannedNocopk);
  if (!Array.isArray(rows) || !Number.isFinite(targetId)) return -1;
  return rows.findIndex(row => {
    if (!row) return false;
    const rowKind = normalizeToken(row.inventory_kind) === "product" || (row.product_id && !row.lot_id)
      ? "product"
      : "lot";
    if (scannedKind === "product") {
      const id = Number(row.product_nocopk ?? row.nocopk);
      return rowKind === "product" && id === targetId;
    }
    return rowKind === "lot" && Number(row.nocopk) === targetId;
  });
}

if (typeof module !== "undefined" && module.exports) {
  module.exports = {
    QR_CONTEXT_POLICIES,
    normalizeToken,
    locationGroupFromName,
    inoculateSourceGroup,
    parseQrScanInput,
    resolveQrContextDimensions,
    isTerminalLot,
    evaluateScanForInterface,
    shouldSuppressDuplicateScan,
    findDisplayedRowIndex,
  };
}
