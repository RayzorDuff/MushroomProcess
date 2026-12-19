export default {
  // Heat Treatment – In (page identity "Sterilizer – In"). Creates a sterilize
  // or pasteurize run from the configured treatment, or a reviewed override.
  currentOperator() {
    const email = (appsmith.user?.email || "").trim().toLowerCase();
    const name = (appsmith.user?.name || "").trim();
    if (email) return email;
    if (name) return name;
    return "";
  },

  async init() {
    await storeValue("ster_in_error", "");
    await storeValue("ster_in_submitting", false);
    await storeValue("ster_in_last_success_signature", "");
    await storeValue("ster_in_last_created_run_id", "");
    await storeValue("ht_default", null);
    await storeValue("ht_request_key", this.newRequestKey());

    await qItems.run();
    const options = await qRecipes.run();
    const optionValues = (options || []).map(option => String(option.option_value));
    const storedSelection = String(appsmith.store.ster_in_selected_recipe || "");

    if (storedSelection && optionValues.includes(storedSelection)) {
      await selPlannedRecipe.setSelectedOption(storedSelection);
    } else if (storedSelection) {
      await storeValue("ster_in_selected_recipe", "");
    }
    await this.loadDefault();
  },

  newRequestKey() {
    return "ht-" + Date.now().toString(36) + "-" + Math.random().toString(36).slice(2, 10);
  },

  selectedItem() {
    return (qItems.data || []).find(
      i => String(i.nocopk) === String(selPlannedItem.selectedOptionValue)
    ) || null;
  },

  componentMode() {
    return String(this.selectedItem()?.component_mode || "single_recipe").trim().toLowerCase();
  },

  treatmentLabel(value) {
    const v = String(value || "").trim().toLowerCase();
    if (v === "sterilize") return "Sterilize";
    if (v === "pasteurize") return "Pasteurize";
    if (v === "none") return "None";
    return "";
  },

  selectedTreatment() {
    return this.treatmentLabel(selProcessType.selectedOptionValue);
  },

  resolved() {
    const value = appsmith.store.ht_default;
    if (!value) return null;
    return typeof value === "string" ? JSON.parse(value) : value;
  },

  configuredTreatment() {
    const r = this.resolved();
    return r && r.treatment ? r.treatment : null;
  },

  sourceText(source) {
    return {
      recipe: "recipe default",
      component_recipes: "component recipe defaults",
      item: "item default",
      fallback: "standard fallback",
      unresolved_mixed: "component recipes disagree",
      not_applicable: "no heat treatment needed",
    }[source] || "configuration";
  },

  defaultText() {
    const r = this.resolved();
    if (!r) {
      return "Select an item, recipe or component set and unit size to see the configured treatment.";
    }
    if (r.source === "unresolved_mixed") {
      const parts = (r.components || [])
        .map(c => (c.recipe_name || c.recipe_id) + ": " + (c.treatment || "unset"))
        .join("; ");
      return "Mixed treatments (" + parts + "). Choose the treatment explicitly and record why.";
    }
    if (r.treatment === "None") {
      return "Configured as needing no heat treatment. Treating it is an override that needs a reason.";
    }
    return "Configured treatment: " + r.treatment + " (" + this.sourceText(r.source) + ").";
  },

  isOverride() {
    const selected = this.selectedTreatment();
    return !!selected && selected !== this.configuredTreatment();
  },

  overrideIssue() {
    if (!this.isOverride()) return "";
    if (String(inpOverrideReason.text || "").trim().length < 5) {
      return "Record why this run differs from the configured treatment.";
    }
    if (chkConfirmOverride.isChecked !== true) {
      return "Confirm the treatment override.";
    }
    return "";
  },

  async loadDefault() {
    const item = this.selectedItem();
    const size = Number(inpPlannedUnitSize.text);
    const recipe = selPlannedRecipe.selectedOptionValue;
    if (!item || !recipe || !Number.isFinite(size) || size <= 0) {
      await storeValue("ht_default", null);
      return null;
    }
    const multi = this.componentMode() === "multi_recipe";
    const rows = await qHeatTreatmentDefault.run({
      item: Number(item.nocopk),
      recipe: multi ? null : Number(recipe),
      size,
      component_set: multi ? String(recipe) : null,
    });
    const raw = (rows || [])[0]?.result;
    const resolved = typeof raw === "string" ? JSON.parse(raw) : (raw || null);
    await storeValue("ht_default", resolved);
    const configured = resolved && resolved.treatment;
    if (configured === "Sterilize" || configured === "Pasteurize") {
      await selProcessType.setSelectedOption(configured.toLowerCase());
    } else {
      await selProcessType.setSelectedOption("");
    }
    await inpOverrideReason.setValue("");
    await chkConfirmOverride.setValue(false);
    return resolved;
  },

  validate({ show = true } = {}) {
    const errs = [];

    if (!selPlannedItem.selectedOptionValue) {
      errs.push("Select a planned item.");
    }

    if (!selPlannedRecipe.selectedOptionValue) {
      errs.push(this.componentMode() === "multi_recipe"
        ? "Select a component set for this multi-recipe item."
        : "Select a planned recipe for this single-recipe item.");
    }

    const unit = Number(inpPlannedUnitSize.text);
    const cnt = Number(inpPlannedCount.text);

    if (!Number.isFinite(unit) || unit <= 0) {
      errs.push("Planned unit size must be > 0.");
    }

    if (!Number.isFinite(cnt) || cnt <= 0 || cnt !== Math.trunc(cnt)) {
      errs.push("Planned count must be a whole number > 0.");
    }

    if (!this.resolved()) {
      errs.push("Wait for the configured treatment to load.");
    }

    if (!this.selectedTreatment()) {
      errs.push("Choose Sterilize or Pasteurize.");
    }

    const issue = this.overrideIssue();
    if (issue) {
      errs.push(issue);
    }

    if (!this.currentOperator()) {
      errs.push("Sign in before creating a run.");
    }

    if (show) {
      errs.forEach(msg => showAlert(msg, "error"));
    }

    return errs;
  },

  localTimestamp(d) {
    const parsed = d ? new Date(d) : new Date();
    if (Number.isNaN(parsed.getTime())) return null;
    const pad = n => String(n).padStart(2, "0");
    return parsed.getFullYear() + "-" + pad(parsed.getMonth() + 1) + "-" + pad(parsed.getDate()) + " " +
      pad(parsed.getHours()) + ":" + pad(parsed.getMinutes()) + ":" + pad(parsed.getSeconds());
  },

  createPayload() {
    const multi = this.componentMode() === "multi_recipe";
    const recipe = selPlannedRecipe.selectedOptionValue;
    const treatment = this.selectedTreatment();
    const override = this.isOverride();
    return {
      planned_item_id: Number(selPlannedItem.selectedOptionValue),
      planned_recipe_id: multi ? null : Number(recipe),
      planned_component_set: multi ? String(recipe) : null,
      planned_count: Number(inpPlannedCount.text),
      planned_unit_size: Number(inpPlannedUnitSize.text),
      treatment,
      expected_default: this.configuredTreatment(),
      override_reason: override ? String(inpOverrideReason.text || "").trim() : null,
      confirm_override: override && chkConfirmOverride.isChecked === true,
      start_time: this.localTimestamp(dpStartTime.selectedDate),
      target_temp_c: treatment === "Sterilize" ? 121 : 74,
      pressure_mode: treatment === "Sterilize" ? "Closed" : "Open",
      notes: String(inpRunNotes.text || "").trim() || null,
      request_key: appsmith.store.ht_request_key || this.newRequestKey(),
    };
  },

  formSignature() {
    const p = this.createPayload();
    delete p.request_key;
    return JSON.stringify(p);
  },

  isSubmitting() {
    return appsmith.store.ster_in_submitting === true;
  },

  isDuplicateOfLastSuccess() {
    const current = this.formSignature();
    return !!current && current === appsmith.store.ster_in_last_success_signature;
  },

  canCreateRun() {
    return !this.isSubmitting()
      && this.validate({ show: false }).length === 0
      && !this.isDuplicateOfLastSuccess();
  },

  async markFormChanged() {
    await storeValue("ster_in_last_success_signature", "");
    await storeValue("ster_in_error", "");
    await storeValue("ht_request_key", this.newRequestKey());
  },

  async resetCreateRunForm() {
    await selPlannedItem.setSelectedOption("");
    await selPlannedRecipe.setSelectedOption("");
    await selProcessType.setSelectedOption("");
    await inpPlannedCount.setValue("");
    await inpPlannedUnitSize.setValue("");
    await inpRunNotes.setValue("");
    await inpOverrideReason.setValue("");
    await chkConfirmOverride.setValue(false);
    await dpStartTime.setValue(new Date());
    await storeValue("ster_in_default_size", "");
    await storeValue("ster_in_selected_item", "");
    await storeValue("ster_in_selected_recipe", "");
    await storeValue("ster_in_unit_size", "");
    await storeValue("ht_default", null);
    await storeValue("ht_request_key", this.newRequestKey());
  },

  async createRun() {
    if (this.isSubmitting()) {
      return;
    }

    await storeValue("ster_in_submitting", true);
    await storeValue("ster_in_error", "");

    try {
      const errs = this.validate({ show: true });
      if (errs.length) {
        await storeValue("ster_in_error", errs.join(" "));
        return;
      }

      const signature = this.formSignature();

      if (signature === appsmith.store.ster_in_last_success_signature) {
        showAlert(
          "This run was already created. Change the inputs before creating another run.",
          "warning"
        );
        return;
      }

      const rows = await qCreateRun.run({ payload: JSON.stringify(this.createPayload()) });
      const raw = (rows || [])[0]?.result;
      const created = typeof raw === "string" ? JSON.parse(raw) : (raw || {});
      const runId = String(created.steri_run_id || "").trim();
      const what = (created.treatment || "heat-treatment") + " run " + runId;
      const msg = created.duplicate
        ? "Run " + runId + " was already created for this submission."
        : "Created " + what + (created.override ? " (override recorded)." : ".");

      await storeValue("ster_in_last_success_signature", signature);
      await storeValue("ster_in_last_created_run_id", runId);
      await storeValue("ster_in_error", msg);

      showAlert(msg, "success");

      await this.resetCreateRunForm();

      await Promise.allSettled([
        qItems.run(),
        qRecipes.run()
      ]);
    } catch (e) {
      const msg = e && e.message ? e.message : String(e);
      showAlert("Error creating run: " + msg, "error");
      await storeValue("ster_in_error", msg);
    } finally {
      await storeValue("ster_in_submitting", false);
    }
  },

  async setSelectedItemSize({ resetSize = true } = {}) {
    const selectedValue = selPlannedItem.selectedOptionValue;
    const selectedItem = this.selectedItem();
    const componentMode = this.componentMode();
    const previousSelection = String(
      selPlannedRecipe.selectedOptionValue
      || appsmith.store.ster_in_selected_recipe
      || ""
    );

    await storeValue("ster_in_selected_item", selectedValue || "");

    if (resetSize) {
      await selPlannedRecipe.setSelectedOption("");
      await storeValue("ster_in_selected_recipe", "");
      const defaultSize = selectedItem
        ? (selectedItem.default_unit_size_lb ||
          selectedItem.default_unit_size_ml ||
          selectedItem.default_unit_size_g ||
          selectedItem.default_unit_size_oz ||
          "")
        : "";
      const defaultSizeText = defaultSize === "" ? "" : String(defaultSize);
      await storeValue("ster_in_default_size", defaultSize);
      await storeValue("ster_in_unit_size", defaultSizeText);
      await inpPlannedUnitSize.setValue(defaultSizeText);
    } else {
      await storeValue(
        "ster_in_unit_size",
        String(inpPlannedUnitSize.text || "").trim()
      );
    }

    if (!resetSize && componentMode !== "multi_recipe") {
      await this.loadDefault();
      return;
    }

    const options = await qRecipes.run();
    const optionValues = (options || []).map(option => String(option.option_value));

    if (!resetSize && previousSelection && optionValues.includes(previousSelection)) {
      await selPlannedRecipe.setSelectedOption(previousSelection);
      await storeValue("ster_in_selected_recipe", previousSelection);
    } else if (componentMode === "multi_recipe" && optionValues.length === 1) {
      await selPlannedRecipe.setSelectedOption(optionValues[0]);
      await storeValue("ster_in_selected_recipe", optionValues[0]);
    } else if (!resetSize && previousSelection) {
      await selPlannedRecipe.setSelectedOption("");
      await storeValue("ster_in_selected_recipe", "");
    }
    await this.loadDefault();
  },

  async onRecipeChanged() {
    await storeValue("ster_in_selected_recipe", selPlannedRecipe.selectedOptionValue || "");
    await this.markFormChanged();
    await this.loadDefault();
  },

  async refresh() {
    await this.init();
  },
};
