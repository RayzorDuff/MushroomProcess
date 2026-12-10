export default {
  result(rows) {
    const result = rows?.[0]?.result;
    return typeof result === 'string' ? JSON.parse(result) : result || {};
  },
  context() { return appsmith.store.shipping_context || {}; },
  boxes(stage) {
    const boxes = this.result(qShippingList.data).boxes || [];
    if (stage === 'preparation') return boxes.filter(box => !box.handover_at);
    if (stage === 'carrier') return boxes.filter(box => box.method === 'shipping' && !box.handover_at &&
      box.preparation === 'ready' && (box.postage === 'manual' ||
        (box.postage === 'purchased' && box.print_state === 'confirmed')));
    if (stage === 'delivery') return boxes.filter(box => box.handover_at ||
      (box.method !== 'shipping' && box.preparation === 'ready'));
    return boxes;
  },
  orderData() {
    const context = this.context();
    const box = this.box();
    return String(box.external_order_id || context.order_id) === String(context.order_id) ? context.order || {} : {};
  },
  box() { return this.boxes().find(box => box.id === tblShippingBoxes.selectedRow?.id) || {}; },
  assignments() {
    const response = this.result(qShippingList.data);
    const lines = this.orderData().lines || [];
    const boxes = new Map((response.boxes || []).map(box => [box.id, box.reference]));
    return (response.assignments || []).map(unit => ({
      ...unit,
      item_name: lines.find(line => String(line.line_id) === String(unit.line_id))?.name || unit.item_name,
      box_reference: boxes.get(unit.box_id) || 'Unboxed'
    }));
  },
  async refresh() { return qShippingList.run(); },
  async selectBox() { await resetWidget('chkShipApproval', true); },
  issue(action, stage) {
    const box = this.box();
    const context = this.context();
    if (appsmith.store.shipping_busy || qShippingAction.isLoading || qShippingList.isLoading) return 'Wait for the current operation.';
    if (action === 'refresh') return context.site_key ? '' : 'Select an order in Product Fulfillment.';
    if (action === 'facility') return context.site_key ? '' : 'Select a storefront in Product Fulfillment.';
    if (action === 'create') {
      if (!context.order_id) return 'Select an order in Product Fulfillment.';
      return this.selectionIssue(false);
    }
    if (!box.id) return 'Select a box.';
    if (action === 'queue') return '';
    const editable = !box.handover_at && box.postage === 'none';
    const ready = box.preparation === 'ready';
    const draft = editable && !ready && !box.print_pending;
    if (action === 'add_units') return draft ? this.selectionIssue(true) : 'Open an unpurchased draft box with no pending print.';
    if (action === 'change_method') {
      if (!draft) return 'Open an unpurchased draft box with no pending print.';
      if (!selOperationalMethod.selectedOptionValue || box.method === selOperationalMethod.selectedOptionValue) return 'Choose a different operational method.';
      return this.reasonIssue();
    }
    if (action === 'prepare') {
      if (!editable || box.print_pending) return 'Resolve postage or pending printing before editing.';
      if (box.method !== 'pickup' && this.orderData().shipping_address?.country &&
        this.orderData().shipping_address.country !== 'US') return 'Enter a domestic delivery destination.';
      if (!box.units?.length) return 'Add assigned units to the box.';
      return this.packageIssue(this.packageDetails(), box.method);
    }
    if (action === 'reopen') return editable && ready && !box.print_pending ? '' : 'Select a prepared unpurchased box with no pending print.';
    if (action === 'quote' || action === 'approve') {
      if (!this.result(qShippingList.data).carrier_enabled) return 'USPS is disabled.';
      if (box.method !== 'shipping' || !ready || box.postage !== 'none') return 'Select a prepared shipping box without postage.';
      if (action === 'quote') return box.service === 'MANUAL' || box.quote_requested ? 'Choose a USPS service and wait for any pending quote.' : '';
      return box.quote?.id && Date.parse(box.quote.expires_at) > Date.now() && chkShipApproval.isChecked ? '' : 'Review and acknowledge a current quote.';
    }
    if (action === 'manual') {
      if (!editable || !ready || box.method !== 'shipping') return 'Select a prepared shipping box without postage.';
      return inpManualCarrier.text?.trim() && inpManualTracking.text?.trim() && inpManualReceipt.text?.trim() &&
        /^\d+(\.\d{1,2})?$/.test(inpManualAmount.text || '') ? '' : 'Enter carrier, tracking, receipt and the paid amount.';
    }
    if (action === 'print') return box.postage === 'purchased' && box.carrier_artifact && box.print_state === 'unqueued' &&
      !box.last_error && !box.print_pending && !box.handover_at ? '' : 'An unused, purchased carrier label with no pending print is required.';
    if (action === 'local_label' || action === 'test_label') {
      if (!ready || box.handover_at) return 'Select a prepared box awaiting handover.';
      if (box.print_pending) return 'Resolve pending printing in Print Queue.';
      return action === 'local_label' ? this.packageIssue(box.details || {}, 'local_delivery') : '';
    }
    if (action === 'handover') {
      if (!ready || !box.units?.length || box.handover_at || box.print_pending) return 'Select a prepared box with contents, awaiting handover and with no pending print.';
      if (stage === 'carrier' && (box.method !== 'shipping' || !(box.postage === 'manual' ||
          (box.postage === 'purchased' && box.print_state === 'confirmed')))) return 'Record manual postage or confirm the purchased carrier label.';
      if (stage === 'delivery' && box.method === 'shipping') return 'Record shipping handover in Carrier Pickup.';
    }
    if (action === 'delivered' && (!box.handover_at || box.delivered_at)) return 'Select a handed-over box awaiting delivery confirmation.';
    if (action === 'cancel' && (box.postage !== 'purchased' || box.handover_at || box.print_pending)) return 'Select an unused purchased label with no pending print.';
    if (action === 'accept_variance' && (box.postage !== 'purchased' || !box.last_error)) return 'Select a purchased label with a carrier charge variance.';
    if (action === 'release_box' && (box.handover_at || box.print_pending ||
      !['none', 'cancelled', 'refunded'].includes(box.postage))) return 'Resolve postage and printing before releasing an unused box.';
    return this.reasonIssue();
  },
  reasonIssue() { return inpShipNote.text?.trim() ? '' : 'Enter a reason or handover evidence.'; },
  selectionIssue(existing) {
    const selected = tblShippingUnits.selectedRows || [];
    if (!selected.length) return 'Select one or more assigned units.';
    return selected.some(unit => unit.box_id && (!existing || unit.box_id !== this.box().id))
      ? 'Choose unboxed units or units already in the selected box.' : '';
  },
  packageDetails() {
    const order = this.orderData();
    const pounds = String(inpShipPounds.text || '0');
    const ounces = String(inpShipOunces.text || '0');
    return {
      pounds, ounces, weight_oz: (Number(pounds) * 16 + Number(ounces)).toFixed(2),
      length: String(inpShipLength.text || ''), width: String(inpShipWidth.text || ''),
      height: String(inpShipHeight.text || ''), service: selShipService.selectedOptionValue || 'MANUAL',
      mailing_date: String(inpShipDate.selectedDate || '').slice(0, 10),
      checkout_service: order.checkout_service ?? this.box().details?.checkout_service ?? '',
      checkout_charge: String(order.shipping_charge ?? this.box().details?.checkout_charge ?? '0.00'),
      address_source: 'operator:' + this.box().external_order_id,
      to_address: {
        firstName: inpShipFirst.text?.trim(), lastName: inpShipLast.text?.trim(),
        streetAddress: inpShipStreet.text?.trim(), secondaryAddress: inpShipApt.text?.trim(),
        city: inpShipCity.text?.trim(), state: inpShipState.text?.trim().toUpperCase(),
        ZIPCode: inpShipZip.text?.trim()
      }
    };
  },
  packageIssue(details, method) {
    if (method === 'pickup') return '';
    const address = details.to_address || {};
    if (!['firstName', 'lastName', 'streetAddress', 'city'].every(key => address[key]?.trim()) ||
      !/^[A-Z]{2}$/.test(address.state || '')) {
      return 'Enter the recipient, street, city and two-letter state.';
    }
    if (typeof address.ZIPCode !== 'string' || !/^[0-9]{5}(-[0-9]{4})?$/.test(address.ZIPCode)) {
      return 'Enter a five-digit ZIP code or ZIP+4 (for example, 01234-0056).';
    }
    if (method === 'local_delivery') return '';
    if (!/^\d{1,3}$/.test(details.pounds) || !/^\d{1,2}(\.\d{1,2})?$/.test(details.ounces) ||
      Number(details.ounces) >= 16 || Number(details.weight_oz) <= 0 || Number(details.weight_oz) > 1120) {
      return 'Enter 0–70 whole pounds and fewer than 16 ounces, with a positive total up to 70 lb.';
    }
    if (!['length', 'width', 'height'].every(key => /^\d{1,3}(\.\d{1,2})?$/.test(details[key]) && Number(details[key]) > 0)) {
      return 'Enter positive dimensions in inches with up to two decimal places.';
    }
    const date = new Date(details.mailing_date);
    if (!Number.isFinite(date.getTime()) || date.toISOString().slice(0, 10) !== details.mailing_date) return 'Select a valid mailing date.';
    return '';
  },
  summary() {
    const box = this.box(), order = this.orderData();
    const contents = (box.units || []).map(unit => [unit.item_name, unit.product_code, unit.strain, unit.size].filter(Boolean).join(' · '));
    return [
      'Order: ' + (box.external_order_id || this.context().order_id || 'Select an order'),
      'Box: ' + (box.reference || 'Select a box'),
      'Woo checkout: ' + (box.details?.checkout_service || order.checkout_service || 'Unavailable') +
        ' · Charge: ' + (box.details?.checkout_charge ?? order.shipping_charge ?? 'Unavailable'),
      'Operational method: ' + (box.method || this.context().method || 'Select a method').replaceAll('_', ' '),
      ...(box.quote?.amount ? ['USPS quote: $' + box.quote.amount + ' · ' + box.quote.service] : []),
      'Contents: ' + (contents.join('; ') || 'No units'),
      ...(box.last_error ? [box.last_error] : [])
    ].join('\n');
  },
  async action(action, extra = {}) {
    if (qShippingAction.isLoading || qShippingList.isLoading) return;
    const context = this.context(), box = this.box();
    let result;
    try {
      result = this.result(await qShippingAction.run({payload: JSON.stringify({
        provider: 'woocommerce', site_key: context.site_key || '', external_order_id: context.order_id || '',
        id: box.id, action, ...extra
      })}));
      if (!result.ok) throw new Error('The database returned no save receipt.');
    } catch (error) {
      showAlert(error?.message || String(error), 'error');
      throw error;
    }
    try {
      await this.refresh();
      showAlert(result.duplicate ? 'Already saved.' : 'Saved. Package status is up to date.', 'success');
    } catch (error) {
      showAlert('Saved. Refresh failed: ' + (error?.message || String(error)), 'warning');
    }
    return result;
  },
  async run(action, stage) {
    const issue = this.issue(action, stage);
    if (issue) return showAlert(issue, 'warning');
    await storeValue('shipping_busy', true, false);
    try {
      return await this.dispatch(action);
    } catch (error) {
      if (action === 'refresh' || action === 'facility') showAlert(error?.message || String(error), 'error');
      throw error;
    } finally {
      await removeValue('shipping_busy');
    }
  },
  async dispatch(action) {
    if (action === 'refresh') return this.refresh();
    if (action === 'facility') return this.facility();
    if (action === 'queue') {
      await storeValue('shipping_print_context', {site_key: this.context().site_key, id: this.box().id, box: this.box().reference}, false);
      return this.stage('Print Queue');
    }
    if (action === 'create') return this.create();
    if (action === 'add_units') return this.units();
    if (action === 'prepare') return this.prepare();
    if (action === 'manual') return this.manual();
    if (action === 'approve') return this.approve();
    if (action === 'local_label' || action === 'test_label') {
      return this.action('internal_label', {kind: action === 'local_label' ? 'local_delivery' : 'test'});
    }
    if (action === 'change_method') {
      return this.action(action, {method: selOperationalMethod.selectedOptionValue, reason: inpShipNote.text});
    }
    if (['handover', 'delivered', 'note', 'cancel', 'accept_variance', 'release_box'].includes(action)) return this.note(action);
    return this.action(action);
  },
  async create() {
    const context = this.context();
    const references = (tblShippingUnits.selectedRows || []).map(unit => unit.reference).sort();
    const method = selOperationalMethod.selectedOptionValue || context.method || 'shipping';
    const key = [context.site_key, context.order_id, method, ...references].join('|');
    const pending = appsmith.store.shipping_new_reference;
    const reference = pending?.key === key ? pending.reference : 'Box-' + Date.now().toString(36) + '-' + Math.random().toString(36).slice(2, 8);
    await storeValue('shipping_new_reference', {key, reference}, false);
    const receipt = await this.action('create', {reference, method, references});
    if (receipt?.ok) await removeValue('shipping_new_reference');
    return receipt;
  },
  async units() {
    return this.action('add_units', {references: (tblShippingUnits.selectedRows || []).map(unit => unit.reference)});
  },
  async prepare() { return this.action('prepare', {details: this.packageDetails()}); },
  async approve() {
    const quote = this.box().quote;
    return this.action('approve', {quote_id: quote.id, amount: quote.amount, service: quote.service, reviewed_rate_difference: true});
  },
  async manual() {
    return this.action('manual', {carrier: inpManualCarrier.text, service: inpManualService.text,
      tracking: inpManualTracking.text, amount: inpManualAmount.text, purchase_reference: inpManualReceipt.text});
  },
  async note(action) { return this.action(action, {reason: inpShipNote.text}); },
  async facility() {
    await storeValue('shipping_context', {...this.context(), order_id: ''}, false);
    return this.refresh();
  },
  async stage(page) { return navigateTo(page, {}, 'SAME_WINDOW'); }
};
