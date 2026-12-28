export default {
  // Package-to-order syringe preparation (#153). All rules are enforced by mp_lc_fulfillment.
  lines() { return appsmith.store.lc_lines || []; },
  rows() {
    return this.lines().map(l => ({
      key: `${l.external_order_id}/${l.line_id}`, order: l.external_order_id, product: l.name,
      species: l.species_strain, status: l.status, confirmed: l.confirmed ? 'Yes' : 'No',
      ordered: l.ordered, to_prepare: l.to_prepare, in_stock: l.finished_in_stock, shortage: l.shortage,
    }));
  },
  line() { return this.lines().find(l => `${l.external_order_id}/${l.line_id}` === appsmith.store.lc_key) || null; },
  flaskOptions() {
    const l = this.line();
    return l ? l.flasks.filter(f => !f.problem || f.held_for_line > 0).map(f => ({
      label: `${f.lot_code} — ${f.remaining_ml} ml — ${f.held_for_line} held for this line`, value: f.lot_code})) : [];
  },
  defaultFlask() {
    const l = this.line();
    const held = l ? l.flasks.find(f => f.held_for_line > 0 && !f.problem) : null;
    return held ? held.lot_code : '';
  },
  detail() {
    const l = this.line();
    if (!l) return 'Select an order line. Packaging creates real Products for that line; then assign and pack them on Fulfillment.';
    const units = l.prepared_units.map(u => `${u.product_code} (use by ${u.use_by})`).join(', ');
    const problems = l.flasks.filter(f => f.problem).map(f => `${f.lot_code}: ${f.problem}`).join(', ');
    return `Order ${l.external_order_id}, ${l.name}: ${l.ordered} ordered, ${l.to_prepare} to prepare.`
      + (units ? `\nPrepared for this line: ${units}. Print labels, then assign them on Fulfillment.` : '')
      + (problems ? `\nUnusable flasks: ${problems}.` : '')
      + (l.shortage > 0 ? `\nSHORTAGE of ${l.shortage}: resolve with the customer. Never substitute another strain.` : '')
      + (l.confirmed ? '' : '\nThe order reservation is not confirmed yet; do not package.');
  },
  parse(result) {
    const row = Array.isArray(result) ? result[0] : result;
    const value = row && row.result;
    return typeof value === 'string' ? JSON.parse(value) : value || {};
  },
  async load() {
    try {
      const result = this.parse(await qLcFulfillment.run({payload: JSON.stringify({action: 'queue', site_key: 'danks.store'})}));
      await storeValue('lc_lines', result.lines || [], false);
      await storeValue('lc_locations', await qLcLocations.run(), false);
    } catch (error) {
      showAlert(error.message || String(error), 'error');
    }
  },
  // One request identity per intended packaging run: kept until it succeeds, so a repeated click or a
  // retry after a lost response never draws a second time.
  newRequest() {
    return 'xxxxxxxx-xxxx-4xxx-8xxx-xxxxxxxxxxxx'.replace(/x/g, () => Math.floor(Math.random() * 16).toString(16));
  },
  async select(key) {
    await storeValue('lc_key', key, false);
    await storeValue('lc_request', this.newRequest(), false);
  },
  async send(build, done, query) {
    if (appsmith.store.lc_busy) return;
    // Read the inputs before writing any page state, which can reset them.
    const payload = JSON.stringify(build());
    await storeValue('lc_busy', true, false);
    try {
      const result = this.parse(await (query || qLcFulfillment).run({payload}));
      showAlert(done(result), 'success');
      return result;
    } catch (error) {
      showAlert(error.message || String(error), 'error');
    } finally {
      await this.load();
      await storeValue('lc_busy', false, false);
    }
  },
  async prepare() {
    const l = this.line();
    if (!l) return showAlert('Select an order line', 'warning');
    const result = await this.send(() => ({
      action: 'prepare', site_key: 'danks.store', request_id: appsmith.store.lc_request,
      external_order_id: l.external_order_id, line_id: l.line_id, lot_code: selLcFlask.selectedOptionValue || '',
      count: String(inpLcCount.text).trim(), location_id: selLcLocation.selectedOptionValue || null,
    }), r => r.status === 'duplicate' ? 'Already prepared; nothing was drawn again' : 'Syringes prepared',
      qLcPrepare);
    if (result) await storeValue('lc_request', this.newRequest(), false);
  },
  async reconcile() {
    return this.send(() => ({action: 'reconcile', site_key: 'danks.store'}), () => 'Order holds recalculated');
  },
  async recordLoss() {
    return this.send(() => ({action: 'record_loss', site_key: 'danks.store', lot_code: String(inpLossFlask.text).trim(),
      remaining_ml: String(inpLossRemaining.text).trim(), note: inpLossNote.text}), () => 'Measured volume recorded');
  },
}
