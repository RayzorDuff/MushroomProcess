export default {
  result(rows) {
    const result = rows?.[0]?.result;
    return typeof result === 'string' ? JSON.parse(result) : result || {};
  },
  context() { return appsmith.store.shipping_context || {}; },
  boxes(stage) {
    const boxes = this.result(qShippingList.data).boxes || [];
    if (stage === 'preparation') return boxes.filter(box => !box.handover_at);
    if (stage === 'carrier') return boxes.filter(box => box.method === 'shipping' && !box.handover_at);
    if (stage === 'delivery') return boxes.filter(box => box.handover_at ||
      (box.method !== 'shipping' && box.preparation === 'ready'));
    return boxes;
  },
  orderData() {
    const context = this.context();
    const box = this.box();
    return String(box.external_order_id || context.order_id) === String(context.order_id) ? context.order || {} : {};
  },
  scope() {
    const {site_key, order_id} = this.context();
    return JSON.stringify([appsmith.URL?.pathname, site_key, order_id, appsmith.URL?.queryParams?.box_id]);
  },
  selectedBoxId() {
    const selection = appsmith.store.shipping_selected_box;
    return selection?.scope === this.scope() ? selection.id : appsmith.URL?.queryParams?.box_id || '';
  },
  box() { return this.boxes().find(box => box.id === this.selectedBoxId()) || {}; },
  assignments() {
    const response = this.result(qShippingList.data);
    const lines = this.orderData().lines || [];
    const boxes = new Map((response.boxes || []).map(box => [box.id, box.reference]));
    return (response.assignments || []).map(unit => ({
      ...unit,
      size: this.unitSize(unit),
      item_name: lines.find(line => String(line.line_id) === String(unit.line_id))?.name || unit.item_name,
      box_reference: unit.box_id ? boxes.get(unit.box_id) || 'Already boxed' : 'Unboxed'
    }));
  },
  unitSize(unit) {
    const size = String(unit.size ?? '').trim();
    if (!size) return 'Unavailable';
    return unit.kind === 'lot' && /^\d+(\.\d+)?$/.test(size) ? size + ' lb' : size;
  },
  async selectBox(row, stage) {
    if (appsmith.store.shipping_busy || qShippingList.isLoading || !row?.id ||
        !this.boxes(stage).some(box => box.id === row.id)) return;
    const previous = this.selectedBoxId();
    if (row.id === previous) return;
    if (stage === 'preparation' && this.formDirty()) {
      await resetWidget('tblShippingBoxes', true);
      return showAlert('Save or discard the package edits before changing boxes.', 'warning');
    }
    await storeValue('shipping_selected_box', {scope: this.scope(), id: row.id}, false);
    if (stage === 'preparation') {
      await this.resetPackage();
      await this.startCarrierRefresh();
    }
    if (stage === 'carrier') await this.resetPickup();
  },
  async refresh(quiet = false) {
    try {
      const rows = await qShippingList.run();
      await removeValue('shipping_list_error');
      return rows;
    } catch (error) {
      const detail = error?.message || String(error);
      const message = /permission denied|authentication failed|not authorized|\b(401|403|42501|28P01)\b/i.test(detail)
        ? 'Shipping access failed. Ask the Appsmith administrator to verify the shipping datasource login and operator role, then refresh.'
        : 'Shipping datasource unavailable. Refresh package states. Ask the Appsmith administrator to check the connection if it persists.';
      await storeValue('shipping_list_error', {scope: this.scope(), message}, false);
      if (!quiet) showAlert(message, 'error');
      throw error;
    }
  },
  carrierGuidance() {
    if (qShippingList.isLoading) return 'Loading packages…';
    const error = appsmith.store.shipping_list_error;
    if (error?.scope === this.scope()) return error.message;
    if (!this.context().site_key) return 'Open an order in Product Fulfillment.';
    if (!qShippingList.data?.length) return 'Package states could not be loaded. Refresh package states to retry.';
    if (!this.boxes('carrier').length) return 'No shipping boxes awaiting handover in this order or facility queue.';
    if (!this.box().id) return 'Select a shipping box to check pickup eligibility.';
    return this.pickupIssue(this.box()) || 'Ready for manual pickup or drop-off. Record actual carrier handover after the carrier takes custody.';
  },
  pickupIssue(box) {
    if (box.method !== 'shipping' || box.handover_at) return 'Select a shipping box awaiting handover.';
    if (box.preparation !== 'ready' || !box.units?.length) return 'Save the package measurements and add assigned units.';
    if (box.print_pending) return 'Resolve the pending print in Print Queue.';
    if (box.postage === 'purchased' && box.carrier_environment === 'production') {
      if (box.last_error) return 'Resolve the carrier charge or label error in Shipment Preparation.';
      if (box.print_state !== 'confirmed') return 'Open this box in Print Queue and confirm the physical label.';
    }
    return this.handoverPostage(box) ? '' : 'Record actual manual postage or use a confirmed production carrier label.';
  },
  manualPickupIssue(box) {
    const blocker = this.pickupIssue(box);
    if (blocker) return blocker;
    const date = inpManualPickupDate.formattedDate || '';
    const parsed = new Date(date);
    if (!/^\d{4}-\d{2}-\d{2}$/.test(date) || !Number.isFinite(parsed.getTime()) ||
        parsed.toISOString().slice(0, 10) !== date) {
      return 'Select a pickup or drop-off date from the calendar.';
    }
    return inpManualPickupConfirmation.text?.trim() ? '' : 'Enter the pickup confirmation or drop-off details.';
  },
  savedPickupDate() {
    const date = /^(\d{4}-\d{2}-\d{2}) · /.exec(this.box().pickup_note || '')?.[1];
    return date ? date + 'T00:00:00' : '';
  },
  savedPickupConfirmation() {
    return (this.box().pickup_note || '').replace(/^\d{4}-\d{2}-\d{2} · /, '');
  },
  async resetPickup() {
    await Promise.all(['inpManualPickupDate', 'inpManualPickupConfirmation', 'inpShipNote']
      .map(name => resetWidget(name, true)));
  },
  carrierPending(box) {
    return !!(box.quote_requested || box.quote_processing ||
      ['approved', 'purchasing', 'cancel_requested', 'cancelling'].includes(box.postage));
  },
  async loadPreparation() {
    await this.refresh();
    await this.startCarrierRefresh();
  },
  async stopCarrierRefresh() {
    clearInterval('shipping-carrier-progress');
    await removeValue('shipping_carrier_refresh');
  },
  async startCarrierRefresh() {
    await this.stopCarrierRefresh();
    const box = this.box();
    if (!box.id || !this.carrierPending(box)) return;
    await storeValue('shipping_carrier_refresh', {
      scope: this.scope(), id: box.id, deadline: Date.now() + 60000
    }, false);
    setInterval(() => ShippingOps.pollCarrier(), 4000, 'shipping-carrier-progress');
  },
  async pollCarrier() {
    const watch = appsmith.store.shipping_carrier_refresh;
    const box = this.box();
    if (!watch || watch.scope !== this.scope() || watch.id !== box.id ||
        !this.carrierPending(box) || Date.now() >= watch.deadline) {
      await this.stopCarrierRefresh();
      return;
    }
    if (appsmith.store.shipping_busy || qShippingAction.isLoading || qShippingList.isLoading || this.formDirty()) return;
    try {
      await this.refresh(true);
      if (box.quote?.id !== this.box().quote?.id) await resetWidget('chkShipApproval', true);
      if (!this.carrierPending(this.box())) await this.stopCarrierRefresh();
    } catch {
      await this.stopCarrierRefresh();
    }
  },
  carrierProgress() {
    const watch = appsmith.store.shipping_carrier_refresh, box = this.box();
    const updating = watch?.id === box.id && watch?.scope === this.scope();
    return this.guidance() + (!this.carrierPending(box) || appsmith.store.shipping_list_error?.scope === this.scope() ? '' : updating
      ? '\nRefreshing for up to one minute while the package form is saved.'
      : '\nUse Refresh carrier status to check again.');
  },
  async resetPackage() {
    await Promise.all(['inpShipPounds', 'inpShipOunces', 'inpShipLength', 'inpShipWidth', 'inpShipHeight',
      'inpShipFirst', 'inpShipLast', 'inpShipStreet', 'inpShipApt', 'inpShipCity', 'inpShipState',
      'inpShipZip', 'inpShipDate', 'selShipService', 'selOperationalMethod', 'chkShipApproval']
      .map(name => resetWidget(name, true)));
  },
  selectedUnits() {
    const selection = appsmith.store.shipping_selected_units;
    return selection?.scope === this.scope() ? selection.references : [];
  },
  unboxedUnits() { return this.assignments().filter(unit => !unit.box_id); },
  async selectUnits(action, reference) {
    if (appsmith.store.shipping_busy || qShippingList.isLoading) return;
    const available = this.unboxedUnits().map(unit => unit.reference);
    const selected = this.selectedUnits().filter(ref => available.includes(ref));
    if (action === 'toggle' && !available.includes(reference)) return;
    const references = action === 'clear' ? [] : action === 'all' ? available :
      selected.includes(reference) ? selected.filter(ref => ref !== reference) : [...selected, reference];
    await storeValue('shipping_selected_units', {scope: this.scope(), references}, false);
  },
  unitSelectionSummary() {
    return this.selectedUnits().length + ' selected · ' + this.unboxedUnits().length +
      ' unboxed. Select all includes every page of this order.';
  },
  issue(action, stage) {
    const box = this.box();
    const context = this.context();
    if (appsmith.store.shipping_busy || qShippingAction.isLoading || qShippingList.isLoading) return 'Wait for the current operation.';
    if (action === 'discard') return this.formDirty() ? '' : 'No unsaved package changes.';
    if (stage === 'preparation' && action !== 'prepare' && this.formDirty()) {
      return 'Save or discard the package edits first.';
    }
    if (action === 'refresh') return context.site_key ? '' : 'Select an order in Product Fulfillment.';
    if (action === 'facility') return context.site_key ? '' : 'Select a storefront in Product Fulfillment.';
    const error = appsmith.store.shipping_list_error;
    if (error?.scope === this.scope()) return error.message;
    if (action === 'create') {
      if (!context.order_id) return 'Select an order in Product Fulfillment.';
      return this.selectionIssue(false);
    }
    if (!box.id) return 'Select a box.';
    if (action === 'queue') return '';
    if (action === 'manual_pickup') return this.manualPickupIssue(box);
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
      const blocker = this.carrierIssue(box);
      if (blocker) return blocker;
      if (box.quote_requested || box.quote_processing) return 'A quote is already in progress. Refresh to check its status.';
      if (action === 'quote') return this.currentQuote(box) ? 'Review the current quote.' : '';
      return this.currentQuote(box) && chkShipApproval.isChecked &&
        appsmith.store.shipping_reviewed_quote?.id === box.quote.id &&
        appsmith.store.shipping_reviewed_quote?.box === box.id ? '' : 'Review and acknowledge the current quote.';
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
      if (action === 'local_label') return box.method === 'local_delivery'
        ? this.packageIssue(box.details || {}, 'local_delivery') : 'Select a local delivery box.';
      return '';
    }
    if (action === 'handover') {
      if (!ready || !box.units?.length || box.handover_at || box.print_pending) return 'Select a prepared box with contents, awaiting handover and with no pending print.';
      if (stage === 'carrier' && this.pickupIssue(box)) return this.pickupIssue(box);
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
    const selected = this.selectedUnits();
    if (!selected.length) return 'Select one or more assigned units.';
    if (existing && String(this.box().external_order_id) !== String(this.context().order_id)) {
      return 'Open this order in Product Fulfillment to add units.';
    }
    const available = new Set(this.unboxedUnits().map(unit => unit.reference));
    return selected.some(reference => !available.has(reference))
      ? 'Some selected units are no longer unboxed. Clear the selection and choose again.' : '';
  },
  savedField(field) {
    const box = this.box(), details = box.details || {};
    if (field === 'service') return details.service || box.service || 'MANUAL';
    if (field === 'pounds') return String(details.pounds ?? Math.floor(Number(details.weight_oz || 0) / 16));
    if (field === 'ounces') return String(details.ounces ?? (Number(details.weight_oz || 0) % 16));
    return String(details[field] ?? '');
  },
  savedAddress() {
    const saved = this.box().details?.to_address || {};
    const checkout = this.orderData().shipping_address || {};
    return {
      firstName: saved.firstName ?? checkout.first_name ?? '', lastName: saved.lastName ?? checkout.last_name ?? '',
      streetAddress: saved.streetAddress ?? checkout.address_1 ?? '', secondaryAddress: saved.secondaryAddress ?? checkout.address_2 ?? '',
      city: saved.city ?? checkout.city ?? '', state: String(saved.state ?? checkout.state ?? '').toUpperCase(),
      ZIPCode: saved.ZIPCode ?? checkout.postcode ?? ''
    };
  },
  formDirty() {
    const box = this.box();
    if (!box.id || box.method === 'pickup' || box.postage !== 'none') return false;
    const input = this.packageDetails();
    const saved = this.savedAddress();
    if (Object.keys(saved).some(key => (input.to_address[key] || '') !== String(saved[key]).trim())) return true;
    if (box.method !== 'shipping') return false;
    return ['pounds', 'ounces', 'length', 'width', 'height', 'service', 'mailing_date'].some(key => {
      const value = this.savedField(key);
      if (['service', 'mailing_date'].includes(key) || !value || !input[key]) return input[key] !== value;
      return Number(input[key]) !== Number(value);
    });
  },
  packageDetails() {
    const order = this.orderData();
    const pounds = String(inpShipPounds.text || '0');
    const ounces = String(inpShipOunces.text || '0');
    return {
      pounds, ounces, weight_oz: (Number(pounds) * 16 + Number(ounces)).toFixed(2),
      length: String(inpShipLength.text || ''), width: String(inpShipWidth.text || ''),
      height: String(inpShipHeight.text || ''), service: selShipService.selectedOptionValue || 'MANUAL',
      mailing_date: inpShipDate.formattedDate || '',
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
  readiness() { return this.result(qShippingList.data).carrier_readiness || {}; },
  handoverPostage(box) {
    return (box.postage === 'manual' && box.carrier_environment === 'manual_actual') ||
      (box.postage === 'purchased' && box.carrier_environment === 'production' &&
        box.print_state === 'confirmed' && !box.last_error);
  },
  carrierIssue(box) {
    if (box.method !== 'shipping' || box.postage !== 'none') return 'Select an unpurchased shipping box.';
    const carrier = this.readiness();
    if (!carrier.configured) return 'USPS capability is disabled. Ask the shipping administrator to enable the approved environment.';
    if (carrier.environment === 'production' && !box.carrier_scope_allowed) {
      return 'This box is outside the authorized production scope. Ask the shipping administrator to review the box authorization.';
    }
    if (!carrier.worker_heartbeat_at) return 'USPS worker heartbeat is missing. Ask the shipping administrator to check the worker.';
    if (!Number.isFinite(Date.parse(carrier.worker_heartbeat_at)) ||
        Date.now() - Date.parse(carrier.worker_heartbeat_at) >= 180000) {
      return 'USPS worker heartbeat is stale. Ask the shipping administrator to check the worker, then refresh.';
    }
    if (!this.result(qShippingList.data).carrier_enabled) return carrier.environment === 'production'
      ? 'Production carrier authorization has expired or been paused. Ask the shipping administrator to review the scope, then refresh.'
      : 'USPS is unavailable. Ask the shipping administrator to check worker readiness, then refresh.';
    if (box.preparation !== 'ready') return 'Enter and save the package measurements and mailing address.';
    if (box.service === 'MANUAL') return 'Choose a USPS service and save the package, or record a manual postage purchase.';
    return '';
  },
  currentQuote(box) {
    return !!box.quote?.id && String(box.quote.version) === String(box.version) &&
      box.quote.service === box.service && box.quote.carrier_environment === this.readiness().environment &&
      Date.parse(box.quote.expires_at) > Date.now();
  },
  guidance() {
    const box = this.box();
    const error = appsmith.store.shipping_list_error;
    if (error?.scope === this.scope()) return error.message;
    if (qShippingList.isLoading && !qShippingList.data?.length) return 'Loading packages…';
    if (!box.id) return 'Select a box, or select unboxed units to create one.';
    if (this.formDirty()) return box.quote || box.quote_requested || box.quote_processing
      ? 'Unsaved package changes. Saving clears the existing quote or request. Request a new quote after saving.'
      : 'Unsaved package changes. Save the package or discard edits to refresh.';
    if (box.method !== 'shipping') {
      if (box.preparation !== 'ready') return 'Save the package before recording handover.';
      if (box.print_pending) return 'An internal label is pending. Check Print Queue.';
      return box.method === 'local_delivery'
        ? 'Ready for local delivery. Queue a local delivery label if needed, then record handover in Delivery and Completion.'
        : 'Ready for customer pickup. Record actual handover in Delivery and Completion.';
    }
    const environment = box.carrier_environment === 'tem' ? 'USPS TEM (test)' :
      box.carrier_environment === 'production' ? 'USPS production' : 'USPS';
    if (box.postage === 'uncertain') return environment + ' purchase outcome is uncertain. Ask the shipping administrator to reconcile the original purchase. Keep the same box and purchase.';
    if (box.postage === 'approved') return environment + ' postage approved. Purchase queued.';
    if (box.postage === 'purchasing') return environment + ' purchase in progress. If it stalls, ask the shipping administrator to reconcile the original purchase.';
    if (box.postage === 'purchased') {
      if (box.last_error) return 'Postage purchased. Review the carrier charge variance before printing.';
      if (!box.carrier_artifact) return 'Postage purchased. Ask the shipping administrator to check the saved label.';
      if (box.print_state === 'confirmed') return environment + ' label confirmed.' +
        (box.carrier_environment === 'production' ? ' Record actual handover in Carrier Pickup.' : '');
      return environment + ' label available. ' + (box.print_pending || box.print_state !== 'unqueued'
        ? 'Open Print Queue to inspect and confirm the output.' : 'Queue the saved carrier label.');
    }
    if (box.postage === 'cancel_requested') return 'Carrier cancellation queued.';
    if (box.postage === 'refund_pending') return 'Carrier cancellation submitted. Check the refund before replacing this shipment.';
    if (box.postage === 'manual') return 'Manual postage recorded. Record actual handover in Carrier Pickup.';
    if (box.postage !== 'none') return 'Carrier status: ' + this.words(box.postage) + '. Refresh to check for a carrier update.';
    const blocker = this.carrierIssue(box);
    if (box.quote_requested) return 'Quote queued. Waiting for the carrier worker.' + (blocker ? '\n' + blocker : '');
    if (box.quote_processing) return 'Retrieving quote from USPS. If the worker was interrupted, saving the package clears the request.' + (blocker ? '\n' + blocker : '');
    if (box.last_error) return 'Quote failed. ' + box.last_error + ' ' + (blocker || 'Check the package and request a new quote.');
    if (blocker) return blocker;
    const mode = this.readiness().environment === 'tem' ? 'USPS TEM (test)' : 'USPS production';
    if (this.currentQuote(box)) return mode + ' quote ready. Review the service and amount, then acknowledge and approve.';
    return mode + (box.quote ? ' quote expired or no longer matches this package. Request a fresh quote.' : ' available. Request a quote.');
  },
  words(value) {
    return String(value || '').replaceAll('_', ' ').replace(/^./, c => c.toUpperCase());
  },
  serviceName(service) {
    return {USPS_GROUND_ADVANTAGE: 'USPS Ground Advantage', PRIORITY_MAIL: 'USPS Priority Mail',
      PRIORITY_MAIL_EXPRESS: 'USPS Priority Mail Express', MANUAL: 'Manual carrier'}[service] || service || 'Unavailable';
  },
  money(cents) { return (cents < 0 ? '-$' : '$') + (Math.abs(cents) / 100).toFixed(2); },
  async acknowledgeQuote() {
    const box = this.box();
    if (chkShipApproval.isChecked && this.currentQuote(box)) {
      await storeValue('shipping_reviewed_quote', {box: box.id, id: box.quote.id}, false);
    } else {
      await removeValue('shipping_reviewed_quote');
    }
  },
  quoteDetails() {
    const box = this.box(), quote = box.quote;
    if (!this.currentQuote(box)) return '';
    const charge = box.details?.checkout_charge ?? this.orderData().shipping_charge;
    const cents = Math.round(Number(quote.amount) * 100);
    const difference = charge == null || charge === '' ? 'Unavailable'
      : this.money(Math.round(Number(charge) * 100) - cents);
    const expires = new Date(quote.expires_at).toLocaleString(undefined, {
      month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit', timeZoneName: 'short'
    });
    return (quote.carrier_environment === 'tem' ? 'USPS TEM (test)' : 'USPS') +
      ' · ' + this.serviceName(quote.service) + ' · Quoted postage ' + this.money(cents) +
      ' · Expires ' + expires + '\nOrder shipping charge minus this box quote: ' + difference;
  },
  postageSummary(box, order) {
    const charge = box.details?.checkout_charge ?? order.shipping_charge;
    const actual = this.boxes().filter(other => other.provider === box.provider &&
      other.external_order_id === box.external_order_id).flatMap(other => other.costs || [])
      .filter(cost => ['production', 'manual_actual'].includes(cost.carrier_environment) &&
        ['postage', 'refund'].includes(cost.kind));
    const total = actual.reduce((cents, cost) => cents +
      (cost.kind === 'refund' ? -1 : 1) * Math.round(Number(cost.amount) * 100), 0);
    const chargeCents = charge == null || charge === '' ? null : Math.round(Number(charge) * 100);
    return [
      'Customer shipping charge (order): ' + (chargeCents === null ? 'Unavailable' : this.money(chargeCents)),
      'Actual postage (order, after recorded refunds): ' + (actual.length ? this.money(total) : 'None recorded'),
      ...(actual.length && chargeCents !== null ? ['Customer charge minus actual postage: ' + this.money(chargeCents - total)] : [])
    ];
  },
  summary() {
    const box = this.box(), order = this.orderData();
    const contents = (box.units || []).map(unit => [unit.item_name, unit.product_code, unit.strain, unit.size].filter(Boolean).join(' · '));
    return [
      'Order: ' + (box.external_order_id || this.context().order_id || 'Select an order'),
      'Box: ' + (box.reference || 'Select a box') + (box.method ? ' · ' + this.words(box.method) : ''),
      'Woo checkout: ' + (box.details?.checkout_service || order.checkout_service || 'Unavailable'),
      ...(box.method === 'shipping' ? [
        'Carrier service: ' + this.serviceName(box.service),
        ...this.postageSummary(box, order),
      ] : []),
      'Contents: ' + (contents.join('; ') || 'No units'),
      ...(box.pickup_note ? ['Pickup / drop-off record: ' + box.pickup_note] : []),
      ...(box.costs?.length ? ['Postage accounting: ' + (box.costs.every(event => event.acknowledged_at)
        ? 'Acknowledged' : 'Awaiting ledger acknowledgment. See costs for event details.')] : []),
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
      if (action === 'create' && result.id) {
        await storeValue('shipping_selected_box', {scope: this.scope(), id: result.id}, false);
      }
      if (['create', 'add_units'].includes(action)) await removeValue('shipping_selected_units');
      await this.refresh();
      if (action === 'prepare' || action === 'create') await this.resetPackage();
      if (action === 'quote' || action === 'reopen') await resetWidget('chkShipApproval', true);
      const clearsQuote = ['prepare', 'reopen'].includes(action) && (box.quote || box.quote_requested || box.quote_processing);
      const queued = {quote: 'Quote queued.', approve: 'Postage approved. Purchase queued.', cancel: 'Cancellation queued.'};
      showAlert(clearsQuote ? 'Saved. The previous quote was cleared. Request a new quote when ready.' :
        result.duplicate ? 'Already saved.' : queued[action] || 'Saved. Package status is up to date.', 'success');
    } catch (error) {
      showAlert((action === 'prepare' ? 'Package saved. Use Discard package edits and reload to recover the saved values. '
        : 'Saved. Refresh failed. ') + (error?.message || String(error)), 'warning');
    }
    return result;
  },
  async run(action, stage) {
    const issue = this.issue(action, stage);
    if (issue) return showAlert(issue, 'warning');
    await storeValue('shipping_busy', true, false);
    try {
      return await this.dispatch(action, stage);
    } catch (error) {
      if (action === 'discard') showAlert(error?.message || String(error), 'error');
      throw error;
    } finally {
      await removeValue('shipping_busy');
      if (stage === 'preparation') await this.startCarrierRefresh();
    }
  },
  async dispatch(action, stage) {
    if (action === 'refresh' || action === 'discard') {
      const quoteId = this.box().quote?.id;
      const rows = await this.refresh();
      if (action === 'discard') await this.resetPackage();
      else if (stage === 'preparation' && quoteId !== this.box().quote?.id) await resetWidget('chkShipApproval', true);
      return rows;
    }
    if (action === 'facility') return this.facility();
    if (action === 'queue') {
      return this.stage('Print Queue');
    }
    if (action === 'create') return this.create();
    if (action === 'add_units') return this.units();
    if (action === 'prepare') return this.prepare();
    if (action === 'manual') return this.manual();
    if (action === 'manual_pickup') return this.action('note', {reason:
      inpManualPickupDate.formattedDate + ' · ' + inpManualPickupConfirmation.text.trim()});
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
    const references = [...this.selectedUnits()].sort();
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
    return this.action('add_units', {references: this.selectedUnits()});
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
  async note(action) {
    const result = await this.action(action, {reason: inpShipNote.text.trim()});
    if (result?.ok) await resetWidget('inpShipNote', true);
    return result;
  },
  async facility() {
    await storeValue('shipping_context', {...this.context(), order_id: ''}, false);
    return this.refresh();
  },
  async stage(page) { return navigateTo(page, this.box().id ? {box_id: this.box().id} : {}, 'SAME_WINDOW'); }
};
