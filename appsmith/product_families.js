export default {
  // Product families and package-to-order liquid culture specifications (#151, #152, #198).
  // Data bindings read only the store; every change goes through mp_product_family or mp_lc_admin.
  open() { return appsmith.store.families_open === true; },
  families() { return appsmith.store.families_list || []; },
  family() { return this.families().find(f => f.family_key === appsmith.store.families_key) || null; },
  familyOptions() {
    return [{label: 'New product family', value: ''}].concat(
      this.families().map(f => ({label: `${f.title} (${f.state})`, value: f.family_key})));
  },
  // What was typed for a request that was refused. Appsmith resets these inputs when page state is
  // written, so the typed values become their defaults until the request succeeds.
  draft(kind, id) {
    const d = appsmith.store.families_draft;
    return d && d.kind === kind && d.id === String(id) ? d.values : null;
  },
  familyDraft() { const f = this.family(); return this.draft('family', f ? f.family_key : ''); },
  field(name) {
    const d = this.familyDraft();
    if (d) return d[name] || '';
    const f = this.family();
    return f && f[name] ? f[name] : '';
  },
  attributeText() {
    const d = this.familyDraft();
    if (d) return d.attributes;
    const f = this.family();
    return f ? f.attributes.map(a => a.kind === 'weight' ? `${a.label}:${a.unit}` : a.label).join('; ') : 'Strain';
  },
  parseAttributes(text) {
    return String(text || '').split(';').map(p => p.trim()).filter(Boolean).map(part => {
      const [label, unit] = part.split(':').map(x => x.trim());
      return unit ? {label, kind: 'weight', unit: unit.toLowerCase()} : {label};
    });
  },
  parseValues(text, chosen) {
    const family = chosen || this.family();
    const keys = (family ? family.attributes : []).reduce((all, a) => {
      all[a.label.toLowerCase()] = a.key;
      return all;
    }, {});
    return String(text || '').split(';').map(p => p.trim()).filter(Boolean).reduce((values, part) => {
      const at = part.indexOf('=');
      if (at < 0) throw new Error(`Write each value as Attribute=value; "${part}" has no "="`);
      const name = part.slice(0, at).trim().toLowerCase();
      if (!keys[name]) throw new Error(`This family has no attribute "${part.slice(0, at).trim()}"`);
      values[keys[name]] = part.slice(at + 1).trim();
      return values;
    }, {});
  },
  mapping() { return CatalogMapping.selectedMapping() || null; },
  membership() {
    const m = this.mapping();
    if (!m) return null;
    for (const f of this.families()) {
      const v = f.variations.find(x => String(x.ecommerce_id) === String(m.ecommerce_id) && !x.retired);
      if (v) return {family: f, variation: v};
    }
    return null;
  },
  // Saved values arrive after the section opens. Until then the fields stay disabled, because a value
  // typed early would be replaced by the saved one.
  loading() { return appsmith.store.families_loading === true; },
  familyText() {
    if (this.loading()) return 'Loading product families and culture specifications…';
    const f = this.family();
    if (!f) {
      return 'A family groups separate store listings as options of one product page. It holds no stock. '
        + 'Attributes: names separated by ";", and "Weight:lb" for a weight. Save, then Approve.';
    }
    const rows = f.variations.filter(v => !v.retired).map(v =>
      `• ${v.label} — ${v.sku || 'no SKU'} — ${v.state || 'draft'} — available ${v.available == null ? 'unknown' : v.available}`
      + (v.woo_variation_id ? '' : ' — not yet in the store'));
    return `${f.title}: ${f.state}. Family key ${f.family_key} (made from the first title; it does not change). Only the combinations listed here are offered.\n`
      + (rows.join('\n') || 'No variations yet.');
  },
  memberText() {
    const m = this.mapping();
    if (!m) return 'Select a saved product in the table above to use it as a variation or a liquid culture listing.';
    const found = this.membership();
    return found
      ? `"${m.item_name || m.external_sku}" is the ${found.variation.label} variation of ${found.family.title}. `
        + 'Create and publish it with Publish & Activate as usual.'
      : `"${m.item_name || m.external_sku}" is not in a family. Choose an approved family and enter its values, `
        + 'for example "Weight=5". Strain is taken from the product.';
  },
  lcApplicable() {
    const m = this.mapping();
    return !!m && (!!this.spec() || /\blc\b|liquid culture|syringe/i.test(`${m.item_name || ''} ${m.item_code || ''}`));
  },
  spec() {
    const m = this.mapping();
    return m ? (appsmith.store.families_specs || []).find(s => String(s.ecommerce_id) === String(m.ecommerce_id)) || null : null;
  },
  specValue(name) {
    const m = this.mapping();
    const d = m ? this.draft('spec', m.ecommerce_id) : null;
    if (d) return d[name] || '';
    const s = this.spec();
    if (!s || s[name] == null) return '';
    return Array.isArray(s[name]) ? s[name].join(', ') : String(s[name]);
  },
  specText() {
    const s = this.spec();
    if (!s) {
      return 'Package-to-order is off for this listing: only packaged Products are counted. Every value below is a '
        + 'reviewed decision; none has a default. Use only for lawful gourmet or functional cultures.';
    }
    const flasks = s.flasks.map(f => `• ${f.lot_code}: ${f.remaining_ml == null ? '?' : f.remaining_ml} ml — `
      + (f.reason ? `not used (${f.reason})` : `${f.supportable} syringes, ${f.held} held`));
    return `${s.enabled ? 'Package-to-order is on' : 'Disabled'}. Can package ${s.capacity}; available to sell ${s.available}. `
      + `Reviewed by ${s.reviewed_by}.\n` + (flasks.join('\n') || 'No liquid culture flask of this strain.');
  },
  async toggle(open) {
    if (open === true) await storeValue('families_loading', true, false);
    await storeValue('families_open', open === true, false);
    if (open) await this.load();
  },
  parse(result) {
    const row = Array.isArray(result) ? result[0] : result;
    const value = row && row.result;
    return typeof value === 'string' ? JSON.parse(value) : value || {};
  },
  // Quiet reload for the product form's family list.
  async reload() {
    try {
      const families = this.parse(await qCatalogFamily.run({payload: JSON.stringify({action: 'list'})}));
      await CatalogMapping.keepForm();
      await storeValue('families_list', families.families || [], false);
    } catch (_) {
      /* a database without product families keeps the form working for standalone products */
    }
  },
  async load() {
    await storeValue('families_loading', true, false);
    try {
      const families = this.parse(await qCatalogFamily.run({payload: JSON.stringify({action: 'list'})}));
      await storeValue('families_list', families.families || [], false);
      const specs = this.parse(await qCatalogLc.run({payload: JSON.stringify({action: 'list'})}));
      await storeValue('families_specs', specs.specs || [], false);
    } catch (error) {
      showAlert(error.message || String(error), 'error');
    } finally {
      await storeValue('families_loading', false, false);
    }
  },
  async select(key) { await storeValue('families_key', key || '', false); },
  // Start the ordinary product form with this family chosen.
  async addToFamily() {
    const f = this.family();
    if (!f || f.state !== 'approved') return showAlert('Choose an approved product family', 'warning');
    await CatalogMapping.startNewProduct();
    await storeValue('catalog_form', {id: 0, values: {family: f.family_key}}, false);
    await this.toggle(false);
    showAlert(`New variation of ${f.title}: choose its inventory and strain, enter the price, then Publish & Activate Product.`, 'info');
  },
  async send(query, build, done, typed) {
    if (appsmith.store.families_busy) return;
    let payload;
    try {
      // Read the inputs before writing any page state.
      payload = JSON.stringify(build());
    } catch (error) {
      showAlert(error.message || String(error), 'error');
      return;
    }
    await storeValue('families_busy', true, false);
    try {
      const result = this.parse(await query.run({payload}));
      showAlert(done, 'success');
      await removeValue('families_draft');
      await this.load();
      return result;
    } catch (error) {
      const message = error.message || String(error);
      showAlert(message, 'error');
      // A record that someone else changed is read again; anything else keeps what was typed.
      if (/changed since it was loaded/.test(message)) {
        await removeValue('families_draft');
        await this.load();
      } else if (typed) {
        await storeValue('families_draft', typed, false);
      }
    } finally {
      await storeValue('families_busy', false, false);
    }
  },
  async saveFamily() {
    const f = this.family();
    const typed = {kind: 'family', id: f ? f.family_key : '', values: {
      title: inpFamilyTitle.text, short_description: inpFamilyShort.text, full_description: inpFamilyFull.text,
      catalog_visibility: selFamilyVisibility.selectedOptionValue, attributes: inpFamilyAttributes.text}};
    const result = await this.send(qCatalogFamily, () => ({
      action: 'save', family_key: f ? f.family_key : '', title: inpFamilyTitle.text,
      short_description: inpFamilyShort.text, full_description: inpFamilyFull.text,
      catalog_visibility: selFamilyVisibility.selectedOptionValue,
      attributes: this.parseAttributes(inpFamilyAttributes.text),
      expected_revision: f ? String(f.revision) : ''}), 'Family saved. Approve it before adding variations.', typed);
    if (result && result.family_key) await this.select(result.family_key);
  },
  async setState(action) {
    const f = this.family();
    if (!f) return showAlert('Choose a product family', 'warning');
    return this.send(qCatalogFamily, () => ({action, family_key: f.family_key, expected_revision: String(f.revision)}),
      action === 'approve' ? 'Family approved' : 'Family retired');
  },
  async addVariation() {
    const f = this.family();
    const m = this.mapping();
    if (!f || !m) return showAlert('Choose a product family and select a saved product', 'warning');
    return this.send(qCatalogFamily, () => ({action: 'add_variation', family_key: f.family_key,
      ecommerce_id: String(m.ecommerce_id), values: this.parseValues(inpVariationValues.text)}), 'Variation added');
  },
  async retireVariation() {
    const m = this.mapping();
    if (!this.membership()) return showAlert('This product is not a variation', 'warning');
    return this.send(qCatalogFamily, () => ({action: 'retire_variation', ecommerce_id: String(m.ecommerce_id)}),
      'Variation retired');
  },
  async saveSpec() {
    const m = this.mapping();
    if (!m) return showAlert('Select a saved product', 'warning');
    const s = this.spec();
    const typed = {kind: 'spec', id: String(m.ecommerce_id), values: {
      syringe_ml: inpLcSyringe.text, loss_ml: inpLcLoss.text, residual_ml: inpLcResidual.text,
      reserve_ml: inpLcReserve.text, shelf_life_days: inpLcShelf.text, flask_stages: inpLcStages.text,
      eligibility_category: selLcCategory.selectedOptionValue || '', eligibility_note: inpLcNote.text}};
    return this.send(qCatalogLc, () => ({
      action: 'save', ecommerce_id: String(m.ecommerce_id), expected_revision: s ? String(s.revision) : '',
      syringe_ml: String(inpLcSyringe.text).trim(), loss_ml: String(inpLcLoss.text).trim(),
      residual_ml: String(inpLcResidual.text).trim(), reserve_ml: String(inpLcReserve.text).trim(),
      shelf_life_days: String(inpLcShelf.text).trim(),
      flask_stages: String(inpLcStages.text).split(',').map(x => x.trim()).filter(Boolean),
      eligibility_category: selLcCategory.selectedOptionValue || '', eligibility_note: inpLcNote.text,
      eligibility_confirmed: String(chkLcEligibility.isChecked === true)}), 'Specification saved', typed);
  },
  async disableSpec() {
    const s = this.spec();
    if (!s) return showAlert('This listing has no specification', 'warning');
    return this.send(qCatalogLc, () => ({action: 'disable', ecommerce_id: String(s.ecommerce_id),
      expected_revision: String(s.revision)}), 'Package-to-order disabled. Existing order holds are kept.');
  },
}
