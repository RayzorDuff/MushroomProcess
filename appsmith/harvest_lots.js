export default {
  // Dedicated Harvest page (#102): single- and multi-lot same-strain harvest
  // with deterministic conserved weight allocation, independent per-lot flush
  // derivation, stale-selection protection, and idempotent atomic submission.
  sql: {
    str(v) {
      if (v === undefined || v === null || v === "") return "NULL";
      return "'" + String(v).replace(/'/g, "''") + "'";
    },
    num(v) {
      const n = Number(v);
      return Number.isFinite(n) ? String(n) : "NULL";
    },
    arrBigint(arr) {
      if (!arr || arr.length === 0) return "ARRAY[]::bigint[]";
      const vals = arr
        .map(x => {
          const n = Number(x);
          return Number.isFinite(n) ? String(n) : "NULL";
        })
        .filter(x => x !== "NULL");
      if (vals.length === 0) return "ARRAY[]::bigint[]";
      return "ARRAY[" + vals.join(", ") + "]::bigint[]";
    },
  },

  currentOperator() {
    const email = (appsmith.user?.email || "").trim().toLowerCase();
    const name = (appsmith.user?.name || "").trim();
    if (email) return email;
    if (name) return name;
    return "system";
  },

  newRequestKey() {
    return "hb-" + Date.now().toString(36) + "-" + Math.random().toString(36).slice(2, 10);
  },

  normalizeToken(value) {
    return String(value || "").toLowerCase().replace(/[^a-z0-9]/g, "");
  },

  parseNonNegInt(raw, fallback) {
    if (raw === undefined || raw === null || String(raw).trim() === "") {
      return fallback;
    }
    const text = String(raw).trim();
    if (!/^\d+$/.test(text)) return NaN;
    const count = Number(text);
    return Number.isInteger(count) && count >= 0 ? count : NaN;
  },

  parsePositiveWeight(raw) {
    if (raw === undefined || raw === null || String(raw).trim() === "") {
      return NaN;
    }
    const n = Number(String(raw).trim());
    return Number.isFinite(n) && n > 0 ? n : NaN;
  },

  weightScale(weightG) {
    const fixed = Number(weightG).toFixed(4).replace(/0+$/, "").replace(/\.$/, "");
    const parts = fixed.split(".");
    const decimals = parts.length === 2 ? parts[1].length : 0;
    return Math.max(2, Math.min(4, decimals));
  },

  // Mirrors public.mp_lots_harvest_allocate_weights(total, parts) exactly.
  allocateWeights(totalWeightG, parts) {
    const count = Number(parts);
    if (!Number.isFinite(totalWeightG) || totalWeightG <= 0 || !Number.isInteger(count) || count < 1) {
      return null;
    }
    const scale = this.weightScale(totalWeightG);
    const factor = Math.pow(10, scale);
    const totalUnits = Math.round(totalWeightG * factor);
    const baseUnits = Math.floor(totalUnits / count);
    const remainder = totalUnits - baseUnits * count;
    if (baseUnits <= 0) return null;
    const out = [];
    for (let i = 0; i < count; i += 1) {
      const units = baseUnits + (i < remainder ? 1 : 0);
      out.push(Number((units / factor).toFixed(scale)));
    }
    return out;
  },

  filteredLots() {
    const qrCtx = appsmith.store.harvest_qr_context;
    if (qrCtx && qrCtx.active === true) {
      return qQrCandidates.data || [];
    }
    const rows = qLots.data || [];
    const selectedStrain = inpStrains.selectedOptionValue || "All";
    const regulated = !!chkRegulated.isChecked;
    const unregulated = !!chkUnRegulated.isChecked;
    const showAllRegulation = (regulated && unregulated) || (!regulated && !unregulated);

    return rows.filter(row => {
      if (selectedStrain !== "All" && row?.strain_species_strain_mat !== selectedStrain) {
        return false;
      }
      if (showAllRegulation) return true;

      const raw = row?.is_regulated;
      const normalized = String(raw ?? "").trim().toLowerCase();
      const isRegulated = raw === true || normalized === "true" || normalized === "t" || normalized === "1";

      return regulated ? isRegulated : !isRegulated;
    });
  },

  selectedLotRows() {
    const visible = this.filteredLots();
    const visibleById = new Map();
    for (const row of visible) {
      const id = Number(row?.nocopk);
      if (Number.isFinite(id) && id > 0) {
        visibleById.set(id, row);
      }
    }

    const rawRows = Array.isArray(tblLots.selectedRows) ? tblLots.selectedRows : [];
    const seen = new Set();
    const picked = [];
    for (const row of rawRows) {
      const id = Number(row?.nocopk);
      if (!Number.isFinite(id) || id <= 0 || seen.has(id)) continue;
      const current = visibleById.get(id);
      if (!current) continue;
      seen.add(id);
      picked.push(current);
    }

    picked.sort((a, b) => Number(a.nocopk) - Number(b.nocopk));
    return picked;
  },

  selectedLotIds() {
    return this.selectedLotRows().map(r => Number(r.nocopk)).filter(id => Number.isFinite(id) && id > 0);
  },

  selectionKey(ids) {
    const list = Array.isArray(ids) ? ids : this.selectedLotIds();
    return list.map(Number).filter(n => Number.isFinite(n) && n > 0).sort((a, b) => a - b).join(",");
  },

  lotIsRetired(row) {
    if (row?.retired_at) return true;
    const status = this.normalizeToken(row?.status);
    return ["consumed", "expired", "retired", "contaminated", "compost", "composted", "compose", "destroyed", "inviable"].some(s => status.includes(s));
  },

  lotIsFruiting(row) {
    return this.normalizeToken(row?.status) === "fruiting" && !this.lotIsRetired(row);
  },

  lotModalValidation(actionOrOptions = {}) {
    const rows = this.selectedLotRows();
    const action = typeof actionOrOptions === "string" ? actionOrOptions : null;
    const options = typeof actionOrOptions === "object" && actionOrOptions !== null ? actionOrOptions : {};

    const rulesByAction = {
      harvest: {
        requireAny: true,
        requireFruiting: true,
        requireSameStrain: true,
        allowedCategories: ["fruiting_block", "cordyceps_substrate", "all_in_one_bag"],
        allowRetired: false,
        message: "Select one or more currently fruiting lots of the same strain to harvest.",
      },
    };

    const rules = {
      ...(action ? (rulesByAction[action] || {}) : {}),
      ...options,
    };

    if (rules.requireSingle && rows.length !== 1) {
      return { ok: false, message: rules.message || "Select exactly one valid lot." };
    }
    if ((rules.requireAny || !rules.requireSingle) && rows.length === 0) {
      return { ok: false, message: rules.message || "Select one or more currently fruiting lots of the same strain to harvest." };
    }

    const strainIds = new Set();
    for (const row of rows) {
      const label = row.lot_id || row.nocopk || "Selected lot";
      const category = String(row.item_category_mat || "");
      const normCat = this.normalizeToken(category);
      const allowedNorm = (rules.allowedCategories || []).map(c => this.normalizeToken(c));

      if (allowedNorm.length > 0 && !allowedNorm.includes(normCat)) {
        return {
          ok: false,
          message: `${label} has category ${category || "(blank)"}; expected ${rules.allowedCategories.join(", ")}.`,
        };
      }

      if (!rules.allowRetired && this.lotIsRetired(row)) {
        return {
          ok: false,
          message: `${label} is terminal or unavailable (${row.status || "retired"}) and cannot be harvested.`,
        };
      }

      if (rules.requireFruiting && !this.lotIsFruiting(row)) {
        return {
          ok: false,
          message: `${label} has status ${row.status || "(blank)"}; only currently Fruiting lots are eligible for harvest.`,
        };
      }

      if (rules.requireSameStrain) {
        const sid = Number(row.strain_id);
        if (!Number.isFinite(sid) || sid <= 0) {
          return {
            ok: false,
            message: `${label} is missing a canonical strain and cannot be harvested.`,
          };
        }
        strainIds.add(sid);
      }
    }

    if (rules.requireSameStrain && strainIds.size > 1) {
      return {
        ok: false,
        message: "Mixed strains are not permitted; select currently fruiting blocks of one canonical strain.",
      };
    }

    return { ok: true, message: "" };
  },

  canOpenLotModal(actionOrOptions = {}) {
    return this.lotModalValidation(actionOrOptions).ok;
  },

  validateAndWarnLotModal(actionOrOptions = {}, fallbackMessage = "Invalid lot selection for this action.") {
    const result = this.lotModalValidation(actionOrOptions);
    if (!result.ok) {
      showAlert(result.message || fallbackMessage, "warning");
      return false;
    }
    return true;
  },

  storedPreview() {
    const raw = appsmith.store.harvest_preview;
    if (!raw) return null;
    if (typeof raw === "string") {
      try {
        return JSON.parse(raw);
      } catch (_e) {
        return null;
      }
    }
    return raw;
  },

  previewMatchesCurrentSelection() {
    const ids = this.selectedLotIds();
    if (!ids.length) return false;
    const key = this.selectionKey(ids);
    const preview = this.storedPreview();
    return !!preview && appsmith.store.harvest_preview_key === key && preview.ok === true;
  },

  formatSelectedLots() {
    const rows = this.selectedLotRows();
    if (!rows.length) return "No lots selected. Check one or more currently Fruiting lots of the same strain.";

    const preview = this.previewMatchesCurrentSelection() ? this.storedPreview() : null;
    const flushById = new Map();
    if (preview && Array.isArray(preview.lots)) {
      for (const item of preview.lots) {
        flushById.set(Number(item.lot_nocopk), item.next_flush_no);
      }
    }

    const header = rows.length === 1
      ? "Selected 1 fruiting lot:"
      : `Selected ${rows.length} fruiting lots (${rows[0].strain_species_strain_mat || "same strain"}):`;

    const lines = rows.map(r => {
      const lotId = r.lot_id ?? r.nocopk;
      const item = r.item_name_mat || "";
      const strain = r.strain_species_strain_mat || "";
      const status = r.status || "";
      const nextFlush = flushById.get(Number(r.nocopk));
      const flushPart = nextFlush ? ` | next flush #${nextFlush}` : "";
      return `${lotId} | ${status} | ${item} | ${strain}${flushPart}`.trim();
    });
    return [header, ...lines].join("\n");
  },

  previewSummary() {
    const rows = this.selectedLotRows();
    if (!rows.length) {
      return "Select one or more Fruiting blocks of the same strain to preview per-lot flush numbers and weight allocation.";
    }

    const validation = this.lotModalValidation("harvest");
    if (!validation.ok) {
      return "Selection invalid: " + validation.message;
    }

    const key = this.selectionKey(rows.map(r => r.nocopk));
    const preview = this.storedPreview();
    if (!preview || appsmith.store.harvest_preview_key !== key) {
      return "Loading authoritative per-lot flush history...";
    }
    if (preview.ok !== true) {
      return "Preview error: " + (preview.error || "Selected lots are not eligible for harvest.");
    }

    const weightG = this.parsePositiveWeight(inpHarvestWeightG.text);
    const freshCount = this.parseNonNegInt(inpHarvestFreshTrayCount.text, 0);
    const frozenCount = this.parseNonNegInt(inpHarvestFrozenTrayCount.text, 1);
    const countsValid = Number.isInteger(freshCount) && Number.isInteger(frozenCount) && (freshCount + frozenCount) > 0;
    const totalTrays = countsValid ? freshCount + frozenCount : 0;

    const lotAlloc = Number.isFinite(weightG) ? this.allocateWeights(weightG, rows.length) : null;
    const trayAlloc = Number.isFinite(weightG) && countsValid ? this.allocateWeights(weightG, totalTrays) : null;

    const lines = [];
    if (rows.length === 1) {
      lines.push("Single-lot harvest (measured yield)");
    } else {
      lines.push(`Multi-lot batch (${rows.length} blocks; per-lot weights are evenly allocated estimates)`);
    }

    if (preview.mixed_flushes) {
      lines.push("Product flush: Mixed histories — per-lot flushes recorded individually; shared tray flush left blank.");
    } else if (preview.common_flush_no) {
      lines.push(`Product flush: #${preview.common_flush_no}`);
    }

    const previewLots = Array.isArray(preview.lots) ? preview.lots : [];
    for (let i = 0; i < previewLots.length; i += 1) {
      const item = previewLots[i];
      const allocText = lotAlloc
        ? ` · ${lotAlloc[i].toFixed(this.weightScale(weightG))} g${rows.length > 1 ? " (est.)" : ""}`
        : "";
      lines.push(`- ${item.lot_id}: Flush #${item.next_flush_no}${allocText}`);
    }

    if (!countsValid) {
      lines.push("Trays: enter at least one whole fresh or freezer tray count.");
    } else if (Number.isFinite(weightG) && !trayAlloc) {
      lines.push("Weight is too small to split across the selected lots/trays at 0.01 g precision.");
    } else if (trayAlloc) {
      const uniqueTrayWeights = Array.from(new Set(trayAlloc.map(w => w.toFixed(this.weightScale(weightG)))));
      const trayWeightText = uniqueTrayWeights.length === 1
        ? `${uniqueTrayWeights[0]} g each`
        : uniqueTrayWeights.join(" / ") + " g";
      lines.push(`Physical trays: ${freshCount} fresh + ${frozenCount} freezer = ${totalTrays} total (${trayWeightText})`);
    } else {
      lines.push(`Physical trays: ${freshCount} fresh + ${frozenCount} freezer = ${totalTrays} total (enter total weight in g)`);
    }

    return lines.join("\n");
  },

  submitButtonText() {
    if (appsmith.store.harvest_submitting === true) return "Harvesting...";
    const count = this.selectedLotIds().length;
    if (count > 1) return `Harvest ${count} Lots`;
    return "Harvest Lot";
  },

  harvestFreshTrayCount() {
    const count = this.parseNonNegInt(inpHarvestFreshTrayCount.text, 0);
    return Number.isInteger(count) && count > 0 ? count : 0;
  },

  harvestFrozenTrayCount() {
    const count = this.parseNonNegInt(inpHarvestFrozenTrayCount.text, 1);
    return Number.isInteger(count) && count > 0 ? count : 0;
  },

  selectedHarvestItem() {
    return null;
  },

  selectedHarvestCategory() {
    const freshCount = this.harvestFreshTrayCount();
    const frozenCount = this.harvestFrozenTrayCount();

    if (freshCount > 0 && frozenCount > 0) return "mixed_trays";
    if (freshCount > 0) return "fresh_tray";
    if (frozenCount > 0) return "freezer_tray";

    return null;
  },

  freshHarvestLocationOptions() {
    const invalidNameParts = [
      "shipped",
      "shipping",
      "expired",
      "compost",
      "consumed",
      "retired",
      "freeze",
      "freezer",
      "frozen",
      "lab",
      "dark room",
    ];

    return (qProductLocations.data || [])
      .filter(l => {
        const name = String(l.name || "").trim();
        const lower = name.toLowerCase();

        if (!name) return false;
        if (l.active === false) return false;
        if (invalidNameParts.some(part => lower.includes(part))) return false;

        return lower.includes("fulfillment")
          || lower.includes("product-ready")
          || lower.includes("product ready")
          || lower.includes("products storage")
          || lower.includes("product storage");
      })
      .map(l => ({
        label: l.name,
        value: l.nocopk,
      }));
  },

  defaultFreshHarvestLocationId() {
    const opts = this.freshHarvestLocationOptions();
    const fulfillment = opts.find(o => String(o.label || "").trim().toLowerCase() === "fulfillment");
    return (fulfillment || opts[0])?.value || "";
  },

  frozenHarvestLocationOptions() {
    const invalidNameParts = [
      "shipped",
      "shipping",
      "expired",
      "compost",
      "consumed",
      "retired",
      "fulfillment",
      "products storage",
      "product storage",
      "product-ready",
      "product ready",
      "lab",
      "dark room",
    ];

    return (qProductLocations.data || [])
      .filter(l => {
        const name = String(l.name || "").trim();
        const lower = name.toLowerCase();

        if (!name) return false;
        if (l.active === false) return false;
        if (invalidNameParts.some(part => lower.includes(part))) return false;

        return lower.includes("freezer") || lower.includes("frozen") || lower.includes("freeze");
      })
      .map(l => ({
        label: l.name,
        value: l.nocopk,
      }));
  },

  defaultFrozenHarvestLocationId() {
    const opts = this.frozenHarvestLocationOptions();
    const freezer = opts.find(o => {
      const label = String(o.label || "").trim().toLowerCase();
      return label === "freezer" || label.includes("freezer");
    });
    return (freezer || opts[0])?.value || "";
  },

  async resetHarvestForm() {
    await storeValue("harvest_request_key", this.newRequestKey());
    await storeValue("harvest_flush_no", "");
    await storeValue("harvest_preview", null);
    await storeValue("harvest_preview_key", "");
    await resetWidget("inpHarvestFlushNo", false);
    await inpHarvestWeightG.setValue("");
    await inpHarvestFreshTrayCount.setValue("0");
    await inpHarvestFrozenTrayCount.setValue("1");
    await inpHarvestNotes.setValue("");
    await this.onHarvestCountsChanged();
  },

  async onFormChanged() {
    await storeValue("harvest_request_key", this.newRequestKey());
  },

  async onHarvestCountsChanged() {
    await storeValue("harvest_request_key", this.newRequestKey());
    if (this.harvestFreshTrayCount() > 0) {
      const freshDefault = this.defaultFreshHarvestLocationId();
      await selHarvestFreshStorageLocation.setSelectedOption(freshDefault || "");
    } else {
      await selHarvestFreshStorageLocation.setSelectedOption("");
    }

    if (this.harvestFrozenTrayCount() > 0) {
      const frozenDefault = this.defaultFrozenHarvestLocationId();
      await selHarvestFrozeStorageLocation.setSelectedOption(frozenDefault || "");
    } else {
      await selHarvestFrozeStorageLocation.setSelectedOption("");
    }
  },

  async loadPreviewForSelection(ids) {
    const key = this.selectionKey(ids);
    const seq = (Number(appsmith.store.harvest_preview_seq) || 0) + 1;
    await storeValue("harvest_preview_seq", seq);
    await storeValue("harvest_preview", null);
    await storeValue("harvest_preview_key", "");
    await storeValue("harvest_flush_no", "");

    if (!ids.length) {
      await resetWidget("inpHarvestFlushNo", false);
      return null;
    }

    const rows = await qHarvestFlushNo.run({ lotIdsJson: JSON.stringify(ids) });
    if (Number(appsmith.store.harvest_preview_seq) !== seq) {
      return null;
    }
    if (this.selectionKey() !== key) {
      return null;
    }

    const raw = (rows || [])[0]?.preview;
    const preview = typeof raw === "string" ? JSON.parse(raw) : (raw || null);
    await storeValue("harvest_preview", preview);
    await storeValue("harvest_preview_key", key);

    let flushDisplay = "";
    if (preview && preview.ok) {
      if (preview.mixed_flushes) {
        const distinct = Array.from(new Set((preview.lots || []).map(l => l.next_flush_no).filter(Boolean))).sort((a, b) => a - b);
        flushDisplay = "Mixed (" + distinct.join(", ") + ")";
      } else if (preview.common_flush_no) {
        flushDisplay = String(preview.common_flush_no);
      }
    }
    await storeValue("harvest_flush_no", flushDisplay);
    await resetWidget("inpHarvestFlushNo", false);
    if (flushDisplay) {
      await inpHarvestFlushNo.setValue(flushDisplay);
    }
    return preview;
  },

  async onSelectionChanged(explicitIds) {
    const ids = Array.isArray(explicitIds)
      ? explicitIds.map(Number).filter(n => Number.isFinite(n) && n > 0).sort((a, b) => a - b)
      : this.selectedLotIds();
    const key = this.selectionKey(ids);
    if (!Array.isArray(explicitIds) && key === (appsmith.store.harvest_selection_key || "")) {
      return;
    }

    await storeValue("harvest_selection_key", key);
    await storeValue("harvest_selected_lot_ids", ids);
    await storeValue("harvest_submitting", false);
    await this.resetHarvestForm();

    if (!ids.length) {
      return;
    }

    if (!Array.isArray(explicitIds)) {
      const validation = this.lotModalValidation("harvest");
      if (!validation.ok) {
        showAlert(validation.message, "warning");
        return;
      }
    }

    await Promise.allSettled([qHarvestItems.run(), qProductLocations.run()]);
    await this.loadPreviewForSelection(ids);
  },

  async onFilterChanged() {
    if (appsmith.store.harvest_qr_context?.active === true) {
      await storeValue("harvest_qr_context", null);
    }
    await resetWidget("tblLots", false);
    await storeValue("harvest_selection_key", "");
    await storeValue("harvest_selected_lot_ids", []);
    await this.resetHarvestForm();
  },

  // Retained name for compatibility; never falls back to qLots.data[0].
  async openHarvestModal() {
    await this.onSelectionChanged();
  },

  async refresh(options = {}) {
    const qrCtx = appsmith.store.harvest_qr_context;
    const preserveQr = options && options.preserveQrContext === true && qrCtx && qrCtx.active === true;
    if (preserveQr) {
      await qQrCandidates.run({ contextJson: JSON.stringify(qrCtx) });
    } else {
      await storeValue("harvest_qr_context", null);
      await qLots.run();
    }
    await resetWidget("tblLots", false);
    await storeValue("harvest_selection_key", "");
    await storeValue("harvest_selected_lot_ids", []);
    await storeValue("harvest_submitting", false);
    await this.resetHarvestForm();
  },

  canSubmitHarvest() {
    if (appsmith.store.harvest_submitting === true) return false;
    const rows = this.selectedLotRows();
    if (!rows.length) return false;
    if (!this.lotModalValidation("harvest").ok) return false;
    if (!this.previewMatchesCurrentSelection()) return false;

    const weightG = this.parsePositiveWeight(inpHarvestWeightG.text);
    if (!Number.isFinite(weightG) || weightG <= 0) return false;

    const freshCount = this.parseNonNegInt(inpHarvestFreshTrayCount.text, 0);
    const frozenCount = this.parseNonNegInt(inpHarvestFrozenTrayCount.text, 1);
    if (!Number.isInteger(freshCount) || !Number.isInteger(frozenCount)) return false;
    const totalTrays = freshCount + frozenCount;
    if (totalTrays <= 0) return false;

    if (!this.allocateWeights(weightG, rows.length) || !this.allocateWeights(weightG, totalTrays)) {
      return false;
    }

    const freshLocationId = selHarvestFreshStorageLocation.selectedOptionValue || this.defaultFreshHarvestLocationId();
    const frozenLocationId = selHarvestFrozeStorageLocation.selectedOptionValue || this.defaultFrozenHarvestLocationId();
    const validFreshIds = this.freshHarvestLocationOptions().map(o => String(o.value));
    const validFrozenIds = this.frozenHarvestLocationOptions().map(o => String(o.value));

    if (freshCount > 0 && (!freshLocationId || !validFreshIds.includes(String(freshLocationId)))) {
      return false;
    }
    if (frozenCount > 0 && (!frozenLocationId || !validFrozenIds.includes(String(frozenLocationId)))) {
      return false;
    }

    return true;
  },

  async verifyHarvestableLot() {
    return this.validateAndWarnLotModal(
      "harvest",
      "Select one or more currently fruiting lots of the same strain to harvest."
    );
  },

  async harvestSelectedLot() {
    if (!this.validateAndWarnLotModal("harvest", "Select one or more currently fruiting lots of the same strain to harvest.")) {
      return null;
    }

    const rows = this.selectedLotRows();
    const ids = rows.map(r => Number(r.nocopk));
    if (!this.previewMatchesCurrentSelection()) {
      showAlert("Selection changed or flush preview is still loading. Review the preview before submitting.", "warning");
      return null;
    }

    const preview = this.storedPreview();
    const weightG = this.parsePositiveWeight(inpHarvestWeightG.text);
    const freshTrayCount = this.parseNonNegInt(inpHarvestFreshTrayCount.text, 0);
    const frozenTrayCount = this.parseNonNegInt(inpHarvestFrozenTrayCount.text, 1);

    if (!Number.isFinite(weightG) || weightG <= 0) {
      showAlert("Enter total harvest weight in grams.", "warning");
      return null;
    }
    if (!Number.isInteger(freshTrayCount) || !Number.isInteger(frozenTrayCount) || freshTrayCount + frozenTrayCount <= 0) {
      showAlert("Enter whole non-negative tray counts with at least one fresh or freezer tray.", "warning");
      return null;
    }
    if (!this.allocateWeights(weightG, rows.length) || !this.allocateWeights(weightG, freshTrayCount + frozenTrayCount)) {
      showAlert("Harvest weight is too small to split across the selected lots and trays at 0.01 g precision.", "warning");
      return null;
    }

    const freshLocationId = selHarvestFreshStorageLocation.selectedOptionValue || this.defaultFreshHarvestLocationId();
    const frozenLocationId = selHarvestFrozeStorageLocation.selectedOptionValue || this.defaultFrozenHarvestLocationId();
    const validFreshLocationIds = this.freshHarvestLocationOptions().map(o => String(o.value));
    const validFrozenLocationIds = this.frozenHarvestLocationOptions().map(o => String(o.value));

    if (freshTrayCount > 0 && (!freshLocationId || !validFreshLocationIds.includes(String(freshLocationId)))) {
      showAlert("Select a Fulfillment or product-ready destination for fresh harvest trays.", "warning");
      return null;
    }
    if (frozenTrayCount > 0 && (!frozenLocationId || !validFrozenLocationIds.includes(String(frozenLocationId)))) {
      showAlert("Select a freezer/frozen destination for freezer tray harvest output.", "warning");
      return null;
    }

    if (appsmith.store.harvest_submitting === true) return null;
    await storeValue("harvest_submitting", true);

    const requestKey = appsmith.store.harvest_request_key || this.newRequestKey();
    if (!appsmith.store.harvest_request_key) {
      await storeValue("harvest_request_key", requestKey);
    }

    const payload = {
      lot_ids: ids,
      harvest_weight_g: weightG,
      fresh_tray_count: freshTrayCount,
      frozen_tray_count: frozenTrayCount,
      fresh_storage_location_id: freshTrayCount > 0 ? Number(freshLocationId) : null,
      frozen_storage_location_id: frozenTrayCount > 0 ? Number(frozenLocationId) : null,
      station: "Harvest",
      notes: String(inpHarvestNotes.text || "").trim() || null,
      idempotency_key: requestKey,
      expected_flushes: preview.expected_flushes || null,
    };

    try {
      const res = await qHarvestLot.run({ payload: JSON.stringify(payload) });
      const raw = (res || [])[0]?.result;
      const result = typeof raw === "string" ? JSON.parse(raw) : (raw || {});
      const created = Number(result.created_count || 0);
      const lotCount = Number(result.lot_count || ids.length);
      const suffix = result.replayed ? " (duplicate request replayed safely)" : "";
      showAlert(
        `Harvest recorded for ${lotCount} lot(s): ${created} tray product(s) created.${suffix}`,
        "success"
      );
      const keepQr = appsmith.store.harvest_qr_context?.active === true;
      await this.refresh({ preserveQrContext: keepQr });
      return result;
    } catch (e) {
      showAlert(e?.message || String(e), "error");
      return null;
    } finally {
      await storeValue("harvest_submitting", false);
    }
  },
};
