export default {
  // Heat Treatment – Out (page identity "Sterilizer – Out"). Completes or
  // cancels runs and applies reviewed historical treatment corrections.
  currentOperator() {
    const email = (appsmith.user?.email || "").trim().toLowerCase();
    const name = (appsmith.user?.name || "").trim();
    if (email) return email;
    if (name) return name;
    return "";
  },

  async init() {
    await storeValue("ster_out_error", "");
    await storeValue("ster_out_submitting", false);
    await storeValue("ht_correction_preview", null);
    await qOpenRuns.run();
  },

  sql: {
    str(v) {
      if (v === undefined || v === null) return "NULL";
      return "'" + String(v).replace(/'/g, "''") + "'";
    },
  },

  sterilizedLocationOptions() {
    return (qNonFridgeFruitRetLocations.data || [])
      .filter(l => l && l.nocopk && l.name && l.active !== false)
      .map(l => ({ label: l.name, value: l.nocopk }));
  },

  defaultSterilizedLocationId() {
    const opts = this.sterilizedLocationOptions();
    const newLots = opts.find(o =>
      String(o.label || "").trim().toLowerCase() === "new lots"
    );
    return (newLots || opts[0])?.value || "";
  },

  selectedSterilizedLocationId() {
    const selected = selSterilizedLocation.selectedOptionValue;
    const validIds = this.sterilizedLocationOptions().map(o => String(o.value));
    return validIds.includes(String(selected)) ? selected : null;
  },

  treatedStatus(treatment) {
    return String(treatment || "").trim().toLowerCase() === "pasteurize" ? "Pasteurized" : "Sterilized";
  },

  runTreatmentText() {
    const run = this.selectedRun();
    if (!run) {
      return "Select an open run to see its recorded treatment.";
    }
    const configured = run.treatment_default
      ? " Configured: " + run.treatment_default + "."
      : " Created before configured defaults.";
    const override = run.treatment_override_reason
      ? " Override reason: " + run.treatment_override_reason + "."
      : "";
    return "Run " + (run.steri_run_id || run.nocopk) + " records " + (run.process_type || "an unknown treatment") +
      "." + configured + override + " Good units become " + this.treatedStatus(run.process_type) +
      " lots; destroyed units create no lots.";
  },

  canCompleteRun() {
    return appsmith.store.ster_out_submitting !== true
      && !!this.selectedRun()
      && !!this.selectedSterilizedLocationId()
      && !!this.currentOperator();
  },

  canOpenCancelRun() {
    return appsmith.store.ster_out_submitting !== true
      && !!this.selectedRun();
  },

  canConfirmCancelRun() {
    return this.canOpenCancelRun()
      && String(inpCancelRunReason.text || "").trim().length > 0;
  },

  async openCancelRun() {
    const run = this.ensureRunSelected();
    if (!run || appsmith.store.ster_out_submitting === true) {
      return;
    }
    inpCancelRunReason.setValue("");
    showModal(modalCancelSterilizerRun.name);
  },

  async cancelRun() {
    const run = this.ensureRunSelected();
    if (!run) {
      return;
    }
    const reason = String(inpCancelRunReason.text || "").trim();
    if (!reason) {
      showAlert("Enter a cancellation reason.", "error");
      return;
    }
    if (appsmith.store.ster_out_submitting === true) {
      return;
    }
    const runNo = run.steri_run_id || String(run.nocopk);
    await storeValue("ster_out_submitting", true);
    try {
      await qCancelRunMP.run();
      closeModal(modalCancelSterilizerRun.name);
      const msg = "Cancelled and archived run " + runNo + ". No lots were created.";
      showAlert(msg, "success");
      await storeValue("ster_out_error", msg);
      await this.refresh();
    } catch (e) {
      const msg = e && e.message ? e.message : String(e);
      showAlert("Error cancelling run: " + msg, "error");
      await storeValue("ster_out_error", msg);
    } finally {
      await storeValue("ster_out_submitting", false);
    }
  },

  selectedRun() {
    const r = tblOpenRuns.selectedRow;
    return r && Object.keys(r).length && r.nocopk ? r : null;
  },

  ensureRunSelected() {
    const r = this.selectedRun();
    if (!r) {
      showAlert("Select a run in the table first.", "error");
      return null;
    }
    return r;
  },

  async onRunSelected() {
    await storeValue("ster_out_error", "");
    const r = this.selectedRun();
    if (r) {
      await storeValue("selected_ster_run", r);
    }
  },

  async refresh() {
    await storeValue("ster_out_error", "");
    inpGoodCount.setValue("");
    inpDestroyedCount.setValue("");
    dpEndTime.setValue(null);
    return qOpenRuns.run();
  },

  count(text) {
    return (text === "" || text === null || text === undefined) ? 0 : Number(text);
  },

  localTimestamp(d) {
    if (!d) return null;
    const parsed = new Date(d);
    if (Number.isNaN(parsed.getTime())) return null;
    const pad = n => String(n).padStart(2, "0");
    return parsed.getFullYear() + "-" + pad(parsed.getMonth() + 1) + "-" + pad(parsed.getDate()) + " " +
      pad(parsed.getHours()) + ":" + pad(parsed.getMinutes()) + ":" + pad(parsed.getSeconds());
  },

  completePayload() {
    const run = this.selectedRun();
    return {
      run_id: Number(run.nocopk),
      expected_treatment: run.process_type,
      good_count: this.count(inpGoodCount.text),
      destroyed_count: this.count(inpDestroyedCount.text),
      end_time: this.localTimestamp(dpEndTime.selectedDate),
      location_id: Number(this.selectedSterilizedLocationId()),
    };
  },

  async completeRun() {
    const errs = this.validate();
    if (errs.length) {
      await storeValue("ster_out_error", errs.join(" "));
      return;
    }

    if (appsmith.store.ster_out_submitting === true) {
      return;
    }

    await storeValue("ster_out_submitting", true);

    try {
      const rows = await qCompleteRunMP.run({ payload: JSON.stringify(this.completePayload()) });
      const raw = (rows || [])[0]?.result;
      const done = typeof raw === "string" ? JSON.parse(raw) : (raw || {});
      const msg = "Created " + done.lots_created + " " + done.status + " lots from " + done.steri_run_id +
        " and generated print job " + done.print_queue_id;
      showAlert(msg, "success");
      await storeValue("ster_out_error", msg);
      await this.refresh();
    } catch (e) {
      const msg = e && e.message ? e.message : String(e);
      showAlert("Error completing run: " + msg, "error");
      await storeValue("ster_out_error", msg);
    } finally {
      await storeValue("ster_out_submitting", false);
    }
  },

  validate() {
    const errs = [];
    const run = this.selectedRun();
    if (!run) {
      showAlert("Select an open run.", "error");
      errs.push("Select an open run.");
      return errs;
    }

    if (dpEndTime.selectedDate && new Date(run.start_time) > new Date(dpEndTime.selectedDate)) {
      errs.push("End time cannot be before start time.");
    }

    const planned = Number(run.planned_count);
    const good = this.count(inpGoodCount.text);
    const bad = this.count(inpDestroyedCount.text);

    if (!Number.isFinite(good) || good < 0 || good !== Math.trunc(good)) errs.push("Good count must be a whole number >= 0.");
    if (!Number.isFinite(bad) || bad < 0 || bad !== Math.trunc(bad)) errs.push("Destroyed count must be a whole number >= 0.");
    if (Number.isFinite(good) && Number.isFinite(bad) && (good + bad) !== planned) {
      errs.push(`Good (${good}) + Destroyed (${bad}) must equal Planned Count (${planned}).`);
    }
    if (!this.selectedSterilizedLocationId()) {
      errs.push("Select a valid Storage Location.");
    }
    if (!this.currentOperator()) {
      errs.push("Sign in before completing a run.");
    }
    errs.forEach(msg => showAlert(msg, "error"));
    return errs;
  },

  // Reviewed historical correction.
  parseLotIds(text) {
    return String(text || "")
      .split(/[\s,;]+/)
      .map(code => code.trim())
      .filter(Boolean);
  },

  correctionTarget() {
    const expected = selCorrectionExpected.selectedOptionValue;
    if (expected === "Sterilized") return "Pasteurized";
    if (expected === "Pasteurized") return "Sterilized";
    return "";
  },

  correctionPayload(action) {
    return {
      action,
      lot_ids: this.parseLotIds(inpCorrectionLots.text),
      expected_status: selCorrectionExpected.selectedOptionValue,
      corrected_status: this.correctionTarget(),
    };
  },

  correctionPreview() {
    const value = appsmith.store.ht_correction_preview;
    if (!value) return null;
    return typeof value === "string" ? JSON.parse(value) : value;
  },

  correctionRows() {
    const preview = this.correctionPreview();
    return ((preview && preview.lots) || []).map(row => ({
      lot_code: row.lot_code,
      item_name: row.item_name || "",
      unit_size: row.unit_size == null ? "" : String(row.unit_size) + " lb",
      current_status: row.current_status || "",
      steri_run_id: row.steri_run_id || "",
      eligibility: row.eligible ? "Eligible" : "Refused: " + row.reason,
    }));
  },

  correctionSummary() {
    const preview = this.correctionPreview();
    if (!preview) {
      return "Enter exact Lot IDs, choose the recorded status and preview. Nothing changes until you apply.";
    }
    const lots = preview.lots || [];
    if (!preview.eligible) {
      const refused = lots.filter(row => !row.eligible).length;
      return refused + " of " + lots.length + " lots cannot be corrected; resolve them or remove them and preview again.";
    }
    return "All " + lots.length + " lots can change from " + preview.expected_status + " to " +
      preview.corrected_status + ". To apply, type: " + preview.confirmation;
  },

  previewMatchesInputs() {
    const preview = this.correctionPreview();
    if (!preview) return false;
    const codes = this.parseLotIds(inpCorrectionLots.text);
    return preview.expected_status === selCorrectionExpected.selectedOptionValue
      && JSON.stringify((preview.lots || []).map(row => row.lot_code)) === JSON.stringify(Array.from(new Set(codes)))
      && codes.length === (preview.lots || []).length;
  },

  canPreviewCorrection() {
    const codes = this.parseLotIds(inpCorrectionLots.text);
    return appsmith.store.ster_out_submitting !== true
      && codes.length > 0 && codes.length <= 200
      && !!this.correctionTarget();
  },

  canApplyCorrection() {
    const preview = this.correctionPreview();
    return appsmith.store.ster_out_submitting !== true
      && !!preview && preview.eligible === true
      && this.previewMatchesInputs()
      && String(inpCorrectionReason.text || "").trim().length >= 10
      && String(inpCorrectionConfirm.text || "").trim() === preview.confirmation
      && !!(appsmith.user?.email || "").trim();
  },

  async openCorrection() {
    await storeValue("ht_correction_preview", null);
    await storeValue("ht_correction_key", "");
    inpCorrectionLots.setValue("");
    inpCorrectionReason.setValue("");
    inpCorrectionConfirm.setValue("");
    showModal(modalTreatmentCorrection.name);
  },

  async onCorrectionInputChanged() {
    await storeValue("ht_correction_preview", null);
    await storeValue("ht_correction_key", "");
    inpCorrectionConfirm.setValue("");
  },

  async previewCorrection() {
    if (!this.canPreviewCorrection()) {
      showAlert("Enter 1 to 200 exact Lot IDs and the recorded status.", "error");
      return;
    }
    try {
      const rows = await qTreatmentCorrection.run({ payload: JSON.stringify(this.correctionPayload("preview")) });
      const raw = (rows || [])[0]?.result;
      const preview = typeof raw === "string" ? JSON.parse(raw) : raw;
      await storeValue("ht_correction_preview", preview);
      await storeValue("ht_correction_key", "htc-" + Date.now().toString(36) + "-" + Math.random().toString(36).slice(2, 10));
    } catch (e) {
      const msg = e && e.message ? e.message : String(e);
      await storeValue("ht_correction_preview", null);
      showAlert("Preview failed: " + msg, "error");
    }
  },

  async applyCorrection() {
    if (!this.canApplyCorrection()) {
      showAlert("Preview eligible lots, record a reason and type the confirmation exactly.", "error");
      return;
    }
    const preview = this.correctionPreview();
    const payload = Object.assign(this.correctionPayload("apply"), {
      reason: String(inpCorrectionReason.text || "").trim(),
      confirm: true,
      confirmation: String(inpCorrectionConfirm.text || "").trim(),
      state_fingerprint: preview.state_fingerprint,
      idempotency_key: appsmith.store.ht_correction_key,
    });
    await storeValue("ster_out_submitting", true);
    try {
      const rows = await qTreatmentCorrection.run({ payload: JSON.stringify(payload) });
      const raw = (rows || [])[0]?.result;
      const result = typeof raw === "string" ? JSON.parse(raw) : (raw || {});
      const msg = result.duplicate
        ? "This correction was already applied (correction " + result.correction_id + ")."
        : "Corrected " + result.lots_corrected + " lots to " + result.corrected_status +
          " (correction " + result.correction_id + ").";
      showAlert(msg, "success");
      await storeValue("ster_out_error", msg);
      await storeValue("ht_correction_preview", null);
      closeModal(modalTreatmentCorrection.name);
    } catch (e) {
      const msg = e && e.message ? e.message : String(e);
      showAlert("Correction refused: " + msg, "error");
    } finally {
      await storeValue("ster_out_submitting", false);
    }
  },
};
