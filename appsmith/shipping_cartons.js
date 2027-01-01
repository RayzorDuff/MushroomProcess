// Optional carton suggestion and carton stock on Shipment Preparation (#196, migration 123).
// Nothing here blocks packing: the package form, quote and postage work without a carton.
export default {
  box() {
    return ShippingOps.box();
  },
  // The last answer, and only while its box is still the open one.
  data() {
    const saved = appsmith.store.shipping_cartons;
    return saved?.box === (this.box().id || '') ? saved.data : {};
  },
  busy() {
    return !!appsmith.store.shipping_cartons_busy || ShippingOps.busy();
  },
  cartons() {
    return this.data().cartons || [];
  },
  carton(id) {
    return this.cartons().find(carton => carton.id === id) || {};
  },
  size(carton, side) {
    return ['length', 'width', 'height'].map(key => Number(carton[side + '_' + key])).join(' × ') + ' in';
  },
  name(carton) {
    return carton.stock_code + (carton.description ? ' · ' + carton.description : '');
  },
  options() {
    return this.cartons().filter(carton => carton.active).map(carton => ({
      value: carton.id,
      label: carton.stock_code + ' · inside ' + this.size(carton, 'inner') + ' · ' +
        (carton.on_hand > 0 ? carton.on_hand + ' in stock' : 'none in stock')
    }));
  },
  proposed() {
    return this.data().confirmed?.carton_id || this.data().suggestion?.carton_id || '';
  },
  productName(unit) {
    return unit.item_name + (unit.package_size ? ' (' + unit.package_size + ')' : '');
  },
  suggestion() {
    const hint = this.data().suggestion;
    if (!hint) return '';
    const manual = ' You can choose a carton yourself or continue without one.';
    if (hint.reason === 'fits') {
      const carton = this.carton(hint.carton_id);
      return 'Suggested carton: ' + this.name(carton) + ' · outside ' + this.size(carton, 'outer') +
        ' · empty ' + Number(carton.empty_weight_oz) + ' oz · ' + carton.on_hand + ' in stock.';
    }
    return {
      no_units: 'No suggestion: add units to this box first.',
      missing_sizes: 'No suggestion: the packed size is missing for ' +
        (hint.units || []).filter(unit => !unit.packed).map(unit => this.productName(unit)).join(', ') + '.' + manual,
      too_many_units: 'No suggestion: this box has more units than the check supports (30).' + manual,
      no_stock: 'No suggestion: no active carton is in stock.' + manual,
      no_fit: 'No suggestion: no arrangement was found for a carton in stock. A larger carton or a second box may be needed.' + manual
    }[hint.reason] || '';
  },
  summary() {
    if (!this.box().id) return '';
    const data = this.data();
    if (!data.cartons) return 'Optional: use Suggest carton to see which stocked carton holds this box.';
    const used = this.carton(data.confirmed?.carton_id);
    return [
      used.id ? 'Carton used: ' + this.name(used) + ' · outside ' + this.size(used, 'outer') + '.' +
        (used.on_hand < 0 ? ' Its stock count is below zero. Count this carton.' : '') : '',
      this.suggestion(),
      'After packing, measure the filled package and enter its outside size and total weight below.'
    ].filter(Boolean).join('\n');
  },
  editable() {
    const box = this.box();
    return box.preparation === 'draft' && ['none', 'cancelled', 'refunded'].includes(box.postage) && !box.handover_at;
  },
  issue(action) {
    if (this.busy()) return 'Wait for the current operation.';
    if (action === 'load') return this.box().id ? '' : 'Select a box.';
    if (action === 'new') return '';
    if (!this.data().cartons) return 'Use Suggest carton first.';
    if (action === 'use' || action === 'return') {
      if (!this.editable()) return 'Reopen the package before changing its carton.';
      if (action === 'return') return this.data().confirmed ? '' : 'No carton is recorded for this box.';
      if (!selCarton.selectedOptionValue) return 'Choose a carton.';
      return selCarton.selectedOptionValue === this.data().confirmed?.carton_id ? 'This carton is already recorded.' : '';
    }
    if (action === 'packed_size') {
      return !selPackedProduct.selectedOptionValue ? 'Choose a product of this box.'
        : [inpPackedLength, inpPackedWidth, inpPackedHeight].every(input => Number(input.text) > 0)
          ? '' : 'Enter the packed length, width and height in inches.';
    }
    if (action === 'save') {
      return String(inpCartonCode.text ?? '').trim() && [inpCartonInnerLength, inpCartonInnerWidth, inpCartonInnerHeight,
        inpCartonOuterLength, inpCartonOuterWidth, inpCartonOuterHeight, inpCartonWeight].every(input => Number(input.text) > 0)
        ? '' : 'Enter the stock code, all inside and outside measurements and the empty weight.';
    }
    if (!this.editing().id) return 'Select a carton in the table.';
    const quantity = String(inpCartonQuantity.text ?? '').trim();
    if (!/^\d{1,6}$/.test(quantity) || (action === 'receive' && Number(quantity) === 0)) return 'Enter a whole number of cartons.';
    return action === 'count' && !String(inpCartonReason.text ?? '').trim() ? 'Enter a reason for the count.' : '';
  },
  editing() {
    return this.carton(appsmith.store.shipping_carton_edit);
  },
  field(key) {
    const value = this.editing()[key];
    return value === undefined || value === null ? '' : typeof value === 'string' ? value : String(Number(value));
  },
  products() {
    return (this.data().suggestion?.units || []).map(unit => ({
      value: JSON.stringify([unit.item_id, unit.package_size]),
      label: this.productName(unit) + (unit.packed ? '' : ' · size missing')
    }));
  },
  firstProduct() {
    const units = this.data().suggestion?.units || [];
    const unit = units.find(row => !row.packed) || units[0];
    return unit ? JSON.stringify([unit.item_id, unit.package_size]) : '';
  },
  packed(key) {
    const units = this.data().suggestion?.units || [];
    const unit = units.find(row => JSON.stringify([row.item_id, row.package_size]) === selPackedProduct.selectedOptionValue);
    const value = unit?.packed?.[key];
    return key === 'keep_upright' ? value === true : value === undefined ? (key === 'padding' ? '0' : '') : String(Number(value));
  },
  async call(packet) {
    const box = this.box();
    const result = ShippingOps.result(await qShippingCarton.run({
      payload: JSON.stringify({site_key: ShippingOps.context().site_key || '', id: box.id, ...packet})
    }));
    return {box: box.id || '', result};
  },
  async read() {
    const {box, result} = await this.call({action: 'list'});
    if (!Array.isArray(result.cartons)) throw new Error('The carton list could not be read.');
    await storeValue('shipping_cartons', {box, data: result}, false);
  },
  async edit(id) {
    await storeValue('shipping_carton_edit', id || '', false);
    return this.resetForm();
  },
  async resetForm() {
    await Promise.all(['inpCartonCode', 'inpCartonDescription', 'inpCartonWeight', 'inpCartonInnerLength', 'inpCartonInnerWidth',
      'inpCartonInnerHeight', 'inpCartonOuterLength', 'inpCartonOuterWidth', 'inpCartonOuterHeight', 'inpCartonQuantity',
      'inpCartonReason', 'chkCartonActive'].map(name => resetWidget(name, true)));
  },
  packet(action) {
    const text = input => String(input.text ?? '').trim();
    if (action === 'use') return {carton_id: selCarton.selectedOptionValue};
    if (action === 'return') return {};
    if (action === 'packed_size') {
      const [item, size] = JSON.parse(selPackedProduct.selectedOptionValue);
      return {item_id: item, package_size: size, length: text(inpPackedLength), width: text(inpPackedWidth), height: text(inpPackedHeight),
        padding: text(inpPackedPadding) || '0', keep_upright: chkPackedUpright.isChecked};
    }
    const carton = this.editing();
    if (action === 'save') {
      return {carton_id: carton.id || '', version: carton.version, stock_code: text(inpCartonCode), description: text(inpCartonDescription),
        inner_length: text(inpCartonInnerLength), inner_width: text(inpCartonInnerWidth), inner_height: text(inpCartonInnerHeight),
        outer_length: text(inpCartonOuterLength), outer_width: text(inpCartonOuterWidth), outer_height: text(inpCartonOuterHeight),
        empty_weight_oz: text(inpCartonWeight), active: chkCartonActive.isChecked};
    }
    return {carton_id: carton.id, quantity: text(inpCartonQuantity), reason: text(inpCartonReason),
      ...(action === 'count' ? {expected_on_hand: carton.on_hand} : {})};
  },
  // The same entry keeps its reference after a lost answer, so a retry cannot count it twice.
  async reference(action, packet) {
    const key = JSON.stringify([action, packet]);
    const pending = appsmith.store.shipping_carton_reference;
    const reference = pending?.key === key ? pending.reference
      : 'carton-' + Date.now().toString(36) + '-' + Math.random().toString(36).slice(2, 10);
    await storeValue('shipping_carton_reference', {key, reference}, false);
    return reference;
  },
  async run(action) {
    const issue = this.issue(action);
    if (issue) return showAlert(issue, 'warning');
    if (action === 'new') return this.edit('');
    // Read the fields first: a store change can evaluate their bound defaults again.
    const packet = action === 'load' ? null : this.packet(action);
    await storeValue('shipping_cartons_busy', true, false);
    try {
      if (packet) {
        if (action === 'receive' || action === 'count') packet.reference = await this.reference(action, packet);
        const {result} = await this.call({...packet, action});
        if (!result.ok) throw new Error('The database returned no save receipt.');
        await removeValue('shipping_carton_reference');
        if (action === 'save') await storeValue('shipping_carton_edit', result.carton_id, false);
      }
    } catch (error) {
      await removeValue('shipping_cartons_busy');
      showAlert(ShippingOps.problem(error), 'error');
      return;
    }
    try {
      await this.read();
      if (['save', 'receive', 'count'].includes(action)) await this.resetForm();
      await resetWidget('selCarton', true);
      if (action !== 'load') showAlert('Saved.', 'success');
    } catch (error) {
      showAlert(action === 'load' ? 'The carton list could not be loaded. You can pack without it. ' + ShippingOps.problem(error)
        : 'Saved. Use Suggest carton to refresh the list.', 'warning');
    } finally {
      await removeValue('shipping_cartons_busy');
    }
  }
};
