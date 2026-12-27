export default {
  result(rows) {
    const result = rows?.[0]?.result;
    return typeof result === 'string' ? JSON.parse(result) : result || {};
  },
  // A sentence for the employee. Database text and SQL stay out of the page.
  problem(error) {
    const text = String(error?.message || error || '');
    const match = /ERROR:\s*([^\n]+)/.exec(text) || /^([^\n]+)/.exec(text);
    const line = (match?.[1] || '').split(/\s(?:Where|Detail|Hint|Position|Call getNextException)\b/)[0].trim();
    return !line || line === 'Error' || line.length > 240 || /PL\/pgSQL|\bSELECT\b|relation|column|function|syntax|constraint|null value|operator does not exist|permission denied|connect|timeout|timed out|datasource|JDBC|SQLSTATE/i.test(line)
      ? 'The step could not be confirmed. Refresh and check the state before you try again. If it happens again, tell an administrator.'
      : line;
  },
  context() {
    return appsmith.store.shipping_context || {};
  },
  listRows() {
    const saved = appsmith.store.shipping_preparation_snapshot;
    return saved?.scope === this.scope() ? saved.rows : [];
  },
  listLoading() {
    return appsmith.store.shipping_preparation_loading?.scope === this.scope();
  },
  busy() {
    return !!appsmith.store.shipping_busy || this.listLoading();
  },
  boxes(stage) {
    const boxes = this.result(this.listRows()).boxes || [];
    if (stage === 'preparation') return boxes.filter(box => !box.handover_at);
    if (stage === 'carrier') return boxes.filter(box => box.method === 'shipping' && !box.handover_at);
    if (stage === 'delivery') {
      return boxes.filter(box => box.handover_at || (box.method !== 'shipping' && box.preparation === 'ready'));
    }
    return boxes;
  },
  orderData() {
    const context = this.context(), box = this.box();
    return String(box.external_order_id || context.order_id) === String(context.order_id || context.last_order_id) ? context.order || {} : {};
  },
  scope() {
    const {site_key, order_id} = this.context();
    return JSON.stringify([appsmith.URL?.pathname, site_key, order_id, appsmith.URL?.queryParams?.box_id]);
  },
  selectedBoxId() {
    const selection = appsmith.store.shipping_selected_box;
    return selection?.scope === this.scope() ? selection.id : appsmith.URL?.queryParams?.box_id || '';
  },
  // Appsmith resets the selector to the box's method when the confirmation is stored, so the
  // confirming click uses the method that the prompt named.
  wantedMethod(box) {
    const chosen = selOperationalMethod.selectedOptionValue, pending = appsmith.store.shipping_method_confirmation;
    return chosen === box.method && pending?.box_id === box.id && pending.until >= Date.now() ? pending.method : chosen;
  },
  box() {
    return this.boxes().find(box => box.id === this.selectedBoxId()) || {};
  },
  assignments() {
    const response = this.result(this.listRows()), lines = this.orderData().lines || [];
    const boxes = new Map((response.boxes || []).map(box => [box.id, box.reference]));
    const boxUnitSizes = new Map();
    for (const box of (response.boxes || [])) {
      for (const unit of (box.units || [])) {
        if (unit.product_code && unit.size) boxUnitSizes.set(unit.product_code, unit.size);
      }
    }
    return (response.assignments || []).map(unit => ({
      ...unit,
      size: this.unitSize({...unit, size: unit.size || boxUnitSizes.get(unit.product_code) || ''}),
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
    // The rows stay valid during a background refresh, so only a running change stops a selection.
    if (appsmith.store.shipping_busy || !row?.id || !this.boxes(stage).some(box => box.id === row.id)) return;
    const previous = this.selectedBoxId();
    if (row.id === previous) return;
    if (stage === 'preparation' && this.formDirty()) {
      await resetWidget('tblShippingBoxes', true);
      return showAlert('Save or discard the package edits before changing boxes.', 'warning');
    }
    await storeValue('shipping_selected_box', {scope: this.scope(), id: row.id}, false);
    if (stage === 'preparation') {
      await this.resetPackage();
      const selected = this.boxes().find(box => box.id === row.id) || {};
      if (this.carrierPending(selected)) await this.startCarrierRefresh();
      else await this.stopCarrierRefresh();
    }
  },
  async refresh(quiet = false) {
    const scope = this.scope();
    if (this.listLoading()) return;
    const token = Date.now().toString(36) + '-' + Math.random().toString(36).slice(2, 8);
    await storeValue('shipping_preparation_loading', {scope, token}, false);
    try {
      const rows = await qShippingList.run();
      if (scope !== this.scope() || appsmith.store.shipping_preparation_loading?.token !== token) return rows;
      if (!Array.isArray(rows)) throw new Error('Invalid package-state response.');
      await storeValue('shipping_preparation_snapshot', {scope, rows}, false);
      await removeValue('shipping_list_error');
      return rows;
    } catch (error) {
      const detail = error?.message || String(error);
      const message = /permission denied|authentication failed|not authorized|\b(401|403|42501|28P01)\b/i.test(detail)
        ? 'Shipping access failed. Ask the Appsmith administrator to verify the shipping datasource login and operator role, then refresh.'
        : 'Shipping datasource unavailable. Refresh package states. Ask the Appsmith administrator to check the connection if it persists.';
      if (scope === this.scope() && appsmith.store.shipping_preparation_loading?.token === token) {
        await removeValue('shipping_preparation_snapshot');
        await storeValue('shipping_list_error', {scope, message}, false);
        if (!quiet) showAlert(message, 'error');
      }
      throw error;
    } finally {
      if (appsmith.store.shipping_preparation_loading?.token === token) {
        await removeValue('shipping_preparation_loading');
      }
    }
  },
  carrierPending(box) {
    return !!(box.quote_requested || box.quote_processing ||
      ['approved', 'purchasing', 'cancel_requested', 'cancelling'].includes(box.postage));
  },
  async loadPreparation() {
    const rows = await this.refresh();
    if (this.carrierPending(this.box())) await this.startCarrierRefresh();
    else await this.stopCarrierRefresh();
    return rows;
  },
  async stopCarrierRefresh() {
    clearInterval('shipping-carrier-progress');
    await removeValue('shipping_carrier_refresh');
  },
  async startCarrierRefresh() {
    const box = this.box();
    if (!box.id || !this.carrierPending(box)) return this.stopCarrierRefresh();
    const state = {scope: this.scope(), box: box.id, deadline: Date.now() + 60000};
    await storeValue('shipping_carrier_refresh', state, false);
    clearInterval('shipping-carrier-progress');
    setInterval(() => this.pollCarrier(), 4000, 'shipping-carrier-progress');
  },
  async pollCarrier() {
    const state = appsmith.store.shipping_carrier_refresh;
    if (!state || state.scope !== this.scope() || state.box !== this.box().id ||
        Date.now() >= state.deadline || !this.carrierPending(this.box())) {
      return this.stopCarrierRefresh();
    }
    if (this.busy() || this.formDirty()) return;
    try {
      await this.refresh(true);
    } catch {
      return this.stopCarrierRefresh();
    }
    if (!this.carrierPending(this.box())) return this.stopCarrierRefresh();
  },
  carrierProgress() {
    const state = appsmith.store.shipping_carrier_refresh;
    const active = state && state.scope === this.scope() && state.box === this.box().id &&
      Date.now() < state.deadline && this.carrierPending(this.box());
    return this.guidance() + (active
      ? '\nChecking carrier status automatically for up to one minute. Use Refresh carrier status at any time.'
      : this.carrierPending(this.box()) ? '\nUse Refresh carrier status to check carrier progress.' : '');
  },
  async resetPackage() {
    await Promise.all([
      'inpShipPounds', 'inpShipOunces', 'inpShipLength', 'inpShipWidth', 'inpShipHeight',
      'inpShipFirst', 'inpShipLast', 'inpShipStreet', 'inpShipApt', 'inpShipCity', 'inpShipState',
      'inpShipZip', 'inpShipDate', 'selShipService', 'selOperationalMethod', 'chkShipApproval'
    ].map(name => resetWidget(name, true)));
  },
  selectedUnits() {
    const selection = appsmith.store.shipping_selected_units;
    return selection?.scope === this.scope() ? selection.references : [];
  },
  unboxedUnits() {
    return this.assignments().filter(unit => !unit.box_id);
  },
  // The orders of the selected units. The facility queue lists open units of every order.
  selectedOrders() {
    const selected = this.selectedUnits();
    return [...new Set(this.assignments().filter(unit => selected.includes(unit.reference))
      .map(unit => String(unit.external_order_id || this.context().order_id || '')))].filter(Boolean);
  },
  activeOrder() {
    const orders = this.selectedOrders();
    return String(this.context().order_id || (orders.length === 1 ? orders[0] : ''));
  },
  // The saved box first, then the units as they were assigned, then the checkout.
  proposedMethod() {
    if (this.box().method) return this.box().method;
    const order = this.activeOrder();
    const methods = [...new Set(this.unboxedUnits().filter(unit => String(unit.external_order_id || order) === order)
      .map(unit => unit.delivery_method).filter(Boolean))];
    return methods.length === 1 ? methods[0] : this.context().order_id ? this.context().method || '' : '';
  },
  async selectUnits(action, reference) {
    if (appsmith.store.shipping_busy) return;
    const available = this.unboxedUnits().map(unit => unit.reference);
    const selected = this.selectedUnits().filter(ref => available.includes(ref));
    if (action === 'toggle' && !available.includes(reference)) return;
    const references = action === 'clear' ? []
      : action === 'all' ? available
        : selected.includes(reference) ? selected.filter(ref => ref !== reference) : [...selected, reference];
    await storeValue('shipping_selected_units', {scope: this.scope(), references}, false);
  },
  unitSelectionSummary() {
    return this.selectedUnits().length + ' selected · ' + this.unboxedUnits().length +
      ' unboxed. ' + (this.context().order_id
        ? 'Select all includes every page of this order.' : 'Units of every order are listed. Select the units of one order.');
  },
  facilityTooltip(stage) {
    const blocker = this.issue('facility', stage);
    if (blocker) return blocker;
    return this.context().order_id
      ? 'Show all packages awaiting this fulfillment stage, regardless of which order you were previously working on.'
      : (this.context().last_order_id ? 'Return to order #' + this.context().last_order_id : 'Currently showing the facility queue for all orders. Click to refresh.');
  },
  scopeSummary() {
    const context = this.context();
    if (!context.site_key) {
      return 'Scope: No storefront selected · Open an order in Product Fulfillment, then use "Show facility queue for all orders" to work across all orders.';
    }
    if (context.order_id) {
      return 'Scope: Order #' + context.order_id +
        ' only · Use "Show facility queue for all orders" to see all packages awaiting this stage across every order.';
    }
    return 'Scope: Facility queue (all orders on ' + context.site_key +
      ') · Showing all packages awaiting this stage regardless of prior order selection.';
  },
  trackingUrl(box = this.box()) {
    if (box?.tracking_url) return box.tracking_url;
    const tracking = String(box?.tracking || '').trim();
    if (!tracking) return '';
    const carrier = String(box?.carrier || 'USPS').trim().toUpperCase();
    if (carrier === 'USPS') return 'https://tools.usps.com/go/TrackConfirmAction?tLabels=' + encodeURIComponent(tracking);
    if (carrier === 'UPS') return 'https://www.ups.com/track?tracknum=' + encodeURIComponent(tracking);
    if (carrier === 'FEDEX') return 'https://www.fedex.com/fedextrack/?trknbr=' + encodeURIComponent(tracking);
    return '';
  },
  issue(action, stage) {
    const box = this.box(), context = this.context();
    if (this.busy()) return 'Wait for the current operation.';
    if (action === 'discard') return this.formDirty() ? '' : 'No unsaved package changes.';
    if (stage === 'preparation' && action !== 'prepare' && this.formDirty()) {
      return 'Save or discard the package edits first.';
    }
    if (action === 'refresh') return context.site_key ? '' : 'Select an order in Product Fulfillment or click Show facility queue for all orders.';
    if (action === 'facility') return '';
    if (action === 'open_tracking') return this.trackingUrl(box) ? '' : 'Available once a carrier tracking number is recorded.';
    const error = appsmith.store.shipping_list_error;
    if (error?.scope === this.scope()) return error.message;
    if (!this.listRows()?.length) return 'Refresh package states before continuing.';
    if (action === 'create') {
      const blocker = this.selectionIssue(false);
      if (blocker) return blocker;
      if (!this.activeOrder()) return 'Select units of one order. A box holds one order.';
      return selOperationalMethod.selectedOptionValue || this.proposedMethod() ? '' : 'Choose shipping, pickup or local delivery.';
    }
    if (!box.id) return 'Select a box.';
    if (action === 'queue') return '';
    if (action === 'next') return this.nextStep(box) ? '' : 'Finish preparing this package first.';
    const editable = !box.handover_at && box.postage === 'none';
    const ready = box.preparation === 'ready';
    const draft = editable && !ready && !box.print_pending;
    if (action === 'add_units') return draft ? this.selectionIssue(true) : 'Open an unpurchased draft box with no pending print.';
    if (action === 'change_method') {
      if (!draft) return 'Open an unpurchased draft box with no pending print.';
      const method = this.wantedMethod(box);
      if (!method || box.method === method) {
        return 'Choose a different operational method.';
      }
      return this.reasonIssue();
    }
    if (action === 'prepare') {
      if (!editable || box.print_pending) return 'Resolve postage or pending printing before editing.';
      if (box.method !== 'pickup' && this.orderData().shipping_address?.country &&
          this.orderData().shipping_address.country !== 'US') {
        return 'Enter a domestic delivery destination.';
      }
      if (!box.units?.length) return 'Add assigned units to the box.';
      if (this.prepared(box)) return 'This package is already ready. Use Reopen ready package for edits to change its contents.';
      return this.packageIssue(this.packageDetails(), box.method);
    }
    if (action === 'reopen') {
      return editable && ready && !box.print_pending ? '' : 'Select a prepared unpurchased box with no pending print.';
    }
    if (action === 'quote' || action === 'approve') {
      const blocker = this.carrierIssue(box);
      if (blocker) return blocker;
      if (box.quote_requested || box.quote_processing) {
        return 'A quote is already in progress. Refresh to check its status.';
      }
      if (action === 'quote') return this.currentQuote(box) ? 'Review the current quote.' : '';
      const limitIssue = this.spendLimitIssue(box);
      if (limitIssue) return limitIssue;
      return this.currentQuote(box) && chkShipApproval.isChecked &&
        appsmith.store.shipping_reviewed_quote?.id === box.quote.id &&
        appsmith.store.shipping_reviewed_quote?.box === box.id
        ? '' : 'Review and acknowledge the current quote.';
    }
    if (action === 'manual') {
      if (!editable || !ready || box.method !== 'shipping') return 'Select a prepared shipping box without postage.';
      const issue = this.trackingIssue(selManualCarrier.selectedOptionValue, this.manualTracking());
      if (issue) return issue;
      if (!String(inpManualReceipt.text ?? '').trim()) return 'Enter the receipt or purchase reference.';
      if (!/^\d+(\.\d{1,2})?$/.test(this.manualAmount())) return 'Enter the amount paid. Enter 0 if this shipment had no postage cost.';
      return Number(this.manualAmount()) > 0 || inpShipNote.text?.trim()
        ? '' : 'Enter the reason for $0 postage in the reason field, for example a prepaid label.';
    }
    if (action === 'correct_manual') return this.correctionIssue(box);
    if (action === 'print') {
      return box.postage === 'purchased' && box.carrier_artifact && box.print_state === 'unqueued' &&
        !box.last_error && !box.print_pending && !box.handover_at
        ? '' : 'An unused, purchased carrier label with no pending print is required.';
    }
    if (action === 'local_label' || action === 'test_label') {
      if (!ready || box.handover_at) return 'Select a prepared box awaiting handover.';
      if (box.print_pending) return 'Resolve pending printing in Print Queue.';
      if (action === 'local_label') {
        return box.method === 'local_delivery'
          ? this.packageIssue(box.details || {}, 'local_delivery')
          : 'Select a local delivery box.';
      }
      return '';
    }
    if (action === 'cancel' && (box.postage !== 'purchased' || box.handover_at || box.print_pending)) {
      return 'Select an unused purchased label with no pending print.';
    }
    if (action === 'accept_variance' && (box.postage !== 'purchased' || !box.last_error)) {
      return 'Select a purchased label with a carrier charge variance.';
    }
    if (action === 'release_box' &&
        (box.handover_at || box.print_pending || !['none', 'cancelled', 'refunded'].includes(box.postage))) {
      return 'Resolve postage and printing before releasing an unused box.';
    }
    return this.reasonIssue();
  },
  // Ready, and saving again would change nothing. (Saving again clears an unfinished or failed quote.)
  prepared(box = this.box()) {
    return box.preparation === 'ready' && !this.formDirty() &&
      !(box.method === 'shipping' && (box.quote || box.quote_requested || box.quote_processing || box.last_error));
  },
  prepareLabel(box = this.box()) {
    const done = this.prepared(box);
    if (box.method === 'pickup') return done ? '✓ Ready for customer pickup' : 'Mark ready for customer pickup';
    if (box.method === 'local_delivery') return done ? '✓ Ready for local delivery' : 'Confirm address and mark ready for delivery';
    return done ? '✓ Package saved' : 'Save package';
  },
  // The page where this package continues, once its preparation is finished.
  nextStep(box = this.box()) {
    if (!box.id || box.preparation !== 'ready' || this.formDirty()) return null;
    if (box.method === 'pickup') return {page: 'Delivery and Completion', label: 'Next: confirm customer collection'};
    if (box.method === 'local_delivery') return {page: 'Delivery and Completion', label: 'Next: start local delivery'};
    return box.postage === 'manual' || (box.postage === 'purchased' && box.print_state === 'confirmed')
      ? {page: 'Carrier Pickup', label: 'Next: hand over to the carrier'} : null;
  },
  manualAmount() {
    // Appsmith number inputs return a number, so 0 must not be treated as blank.
    return String(inpManualAmount.text ?? '').trim();
  },
  trackingIssue(carrier, tracking) {
    const formats = {
      USPS: [/^[A-Z0-9]{10,34}$/, 'USPS tracking must be 10 to 34 letters or digits.'],
      UPS: [/^1Z[A-Z0-9]{16}$/, 'UPS tracking must be 1Z followed by 16 letters or digits.'],
      FEDEX: [/^[0-9]{12,22}$/, 'FedEx tracking must be 12 to 22 digits.']
    };
    if (!formats[carrier]) return 'Choose USPS, UPS or FedEx.';
    return formats[carrier][0].test(tracking) ? '' : formats[carrier][1];
  },
  manualTracking() {
    return String(inpManualTracking.text ?? '').replace(/\s/g, '').toUpperCase();
  },
  manualIssue(box) {
    return box.method === 'shipping' && box.postage === 'manual' && this.trackingIssue(box.carrier, String(box.tracking || ''))
      ? 'Customers cannot be notified about this shipment: ' + this.trackingIssue(box.carrier, String(box.tracking || '')) +
        ' Correct the carrier or tracking number.' : '';
  },
  correctionIssue(box) {
    if (box.method !== 'shipping' || box.postage !== 'manual') return 'Select a box with manually recorded postage.';
    const issue = this.trackingIssue(selManualCarrier.selectedOptionValue, this.manualTracking());
    if (issue) return issue;
    if (selManualCarrier.selectedOptionValue === box.carrier && this.manualTracking() === box.tracking) {
      return 'Change the carrier or tracking number first.';
    }
    return inpShipNote.text?.trim() ? '' : 'Enter the reason for the correction.';
  },
  async correct() {
    const box = this.box(), context = this.context();
    const packet = {site_key: context.site_key || '', id: box.id, expected_carrier: box.carrier, expected_tracking: box.tracking,
      carrier: selManualCarrier.selectedOptionValue, tracking: this.manualTracking(), reason: inpShipNote.text.trim()};
    const key = JSON.stringify([this.scope(), packet]);
    const pending = appsmith.store.shipping_correction_confirmation;
    if (pending?.key !== key || pending.until < Date.now()) {
      await storeValue('shipping_correction_confirmation', {key, until: Date.now() + 30000}, false);
      return showAlert('Order #' + box.external_order_id + ' · ' + box.reference + ' — change ' + box.carrier + ' ' + box.tracking +
        ' to ' + packet.carrier + ' ' + packet.tracking + '? Click Correct carrier or tracking again within 30 seconds to confirm.', 'warning');
    }
    await removeValue('shipping_correction_confirmation');
    let result;
    try {
      result = this.result(await qShippingCorrect.run({payload: JSON.stringify(packet)}));
      if (!result.ok) throw new Error('The database returned no save receipt.');
    } catch (error) {
      showAlert(this.problem(error), 'error');
      throw error;
    }
    try {
      await this.refresh();
      for (const name of ['selManualCarrier', 'inpManualTracking', 'inpShipNote']) await resetWidget(name, true);
      showAlert(result.duplicate ? 'Already saved.' : result.woo_updates_queued
        ? 'Correction saved. WooCommerce will show the new tracking after the next synchronization.'
        : 'Correction saved.', 'success');
    } catch (error) {
      showAlert('Correction saved. Refresh failed. ' + (error?.message || String(error)), 'warning');
    }
    return result;
  },
  reasonIssue() {
    return inpShipNote.text?.trim() ? '' : 'Enter a reason or handover evidence.';
  },
  selectionIssue(existing) {
    const selected = this.selectedUnits();
    if (!selected.length) return 'Select one or more assigned units.';
    if (existing && this.selectedOrders().some(order => order !== String(this.box().external_order_id))) {
      return 'Select units of order #' + this.box().external_order_id + ' for this box.';
    }
    const available = new Set(this.unboxedUnits().map(unit => unit.reference));
    return selected.some(reference => !available.has(reference))
      ? 'Some selected units are no longer unboxed. Clear the selection and choose again.' : '';
  },
  savedField(field) {
    const box = this.box(), details = box.details || {};
    if (field === 'service') {
      return details.service || box.service || (box.method === 'shipping' ? 'USPS_GROUND_ADVANTAGE' : 'MANUAL');
    }
    if (field === 'pounds') return String(details.pounds ?? Math.floor(Number(details.weight_oz || 0) / 16));
    if (field === 'ounces') return String(details.ounces ?? (Number(details.weight_oz || 0) % 16));
    return String(details[field] ?? '');
  },
  savedAddress() {
    const saved = this.box().details?.to_address || {}, checkout = this.orderData().shipping_address || {};
    return {
      firstName: saved.firstName ?? checkout.first_name ?? '',
      lastName: saved.lastName ?? checkout.last_name ?? '',
      streetAddress: saved.streetAddress ?? checkout.address_1 ?? '',
      secondaryAddress: saved.secondaryAddress ?? checkout.address_2 ?? '',
      city: saved.city ?? checkout.city ?? '',
      state: String(saved.state ?? checkout.state ?? '').toUpperCase(),
      ZIPCode: saved.ZIPCode ?? checkout.postcode ?? ''
    };
  },
  formDirty() {
    const box = this.box();
    if (!box.id || box.method === 'pickup' || box.postage !== 'none') return false;
    const input = this.packageDetails(), saved = this.savedAddress();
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
    const pounds = String(inpShipPounds.text || '0'), ounces = String(inpShipOunces.text || '0');
    return {
      pounds, ounces,
      weight_oz: (Number(pounds) * 16 + Number(ounces)).toFixed(2),
      length: String(inpShipLength.text || ''),
      width: String(inpShipWidth.text || ''),
      height: String(inpShipHeight.text || ''),
      service: selShipService.selectedOptionValue || 'MANUAL',
      mailing_date: inpShipDate.formattedDate || '',
      checkout_service: order.checkout_service ?? this.box().details?.checkout_service ?? '',
      checkout_charge: String(order.shipping_charge ?? this.box().details?.checkout_charge ?? '0.00'),
      address_source: 'operator:' + this.box().external_order_id,
      to_address: {
        firstName: inpShipFirst.text?.trim(),
        lastName: inpShipLast.text?.trim(),
        streetAddress: inpShipStreet.text?.trim(),
        secondaryAddress: inpShipApt.text?.trim(),
        city: inpShipCity.text?.trim(),
        state: inpShipState.text?.trim().toUpperCase(),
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
    if (!Number.isFinite(date.getTime()) || date.toISOString().slice(0, 10) !== details.mailing_date) {
      return 'Select a valid mailing date.';
    }
    return '';
  },
  readiness() {
    return this.result(this.listRows()).carrier_readiness || {};
  },
  spendLimitIssue(box) {
    const carrier = this.readiness();
    if (carrier.environment !== 'production' || !this.currentQuote(box)) return '';
    const quoteCents = Math.round(Number(box.quote.amount) * 100);
    if (carrier.max_box_postage_cents && quoteCents > Number(carrier.max_box_postage_cents)) {
      return 'Quoted postage exceeds the configured per-package limit (' + this.money(carrier.max_box_postage_cents) + ').';
    }
    if (carrier.max_daily_postage_cents &&
        Number(carrier.daily_spend_cents || 0) + quoteCents > Number(carrier.max_daily_postage_cents)) {
      return 'Quoted postage exceeds the configured daily production limit (' + this.money(carrier.max_daily_postage_cents) + ').';
    }
    return '';
  },
  carrierIssue(box) {
    if (box.method !== 'shipping' || box.postage !== 'none') return 'Select an unpurchased shipping box.';
    const carrier = this.readiness();
    if (!carrier.configured) {
      return 'USPS capability is disabled. Ask the shipping administrator to enable the approved environment.';
    }
    if (carrier.paused) {
      return 'USPS shipping is paused' + (carrier.pause_reason ? ': ' + carrier.pause_reason : '. Ask the shipping administrator to resume.');
    }
    if (box.preparation !== 'ready') return 'Enter and save the package measurements and mailing address.';
    if (carrier.environment === 'production' && !box.carrier_scope_allowed) {
      return carrier.policy_mode === 'ordinary_production'
        ? 'This box is not yet eligible under the production shipping policy. Confirm the order admission and assigned units, then refresh.'
        : 'This box is outside the authorized production scope. Ask the shipping administrator to review the box authorization.';
    }
    if (!carrier.worker_heartbeat_at) {
      return 'USPS worker heartbeat is missing. Ask the shipping administrator to check the worker.';
    }
    if (!Number.isFinite(Date.parse(carrier.worker_heartbeat_at)) ||
        Date.now() - Date.parse(carrier.worker_heartbeat_at) >= 180000) {
      return 'USPS worker heartbeat is stale. Ask the shipping administrator to check the worker, then refresh.';
    }
    if (!this.result(this.listRows()).carrier_enabled) {
      return carrier.environment === 'production'
        ? 'Production carrier authorization has expired or been paused. Ask the shipping administrator to review the policy, then refresh.'
        : 'USPS is unavailable. Ask the shipping administrator to check worker readiness, then refresh.';
    }
    if (box.service === 'MANUAL') {
      return 'Choose a USPS service and save the package, or record a manual postage purchase.';
    }
    return '';
  },
  currentQuote(box) {
    return !!box.quote?.id &&
      String(box.quote.version) === String(box.version) &&
      box.quote.service === box.service &&
      box.quote.carrier_environment === this.readiness().environment &&
      Date.parse(box.quote.expires_at) > Date.now();
  },
  guidance() {
    const box = this.box();
    const error = appsmith.store.shipping_list_error;
    if (error?.scope === this.scope()) return error.message;
    if (this.listLoading()) return 'Loading packages…';
    if (!this.listRows()?.length) return 'Use Refresh package states to load this order.';
    if (!box.id) return 'Select a box, or select unboxed units to create one.';
    if (this.formDirty()) {
      return box.quote || box.quote_requested || box.quote_processing
        ? 'Unsaved package changes. Saving clears the existing quote or request. Request a new quote after saving.'
        : 'Unsaved package changes. Save the package or discard edits to refresh.';
    }
    if (box.method !== 'shipping') {
      if (box.preparation !== 'ready') {
        return box.method === 'local_delivery'
          ? 'Save the package before starting local delivery.'
          : 'Save the package to mark it ready for customer pickup.';
      }
      if (box.print_pending) return 'An internal label is pending. Check Print Queue.';
      return box.method === 'local_delivery'
        ? 'Ready for local delivery. Queue a local delivery label if needed, then start local delivery in Delivery and Completion.'
        : 'Ready for customer pickup. Confirm customer collection in Delivery and Completion when the customer picks up the order.';
    }
    const environment = box.carrier_environment === 'tem' ? 'USPS TEM (test)'
      : box.carrier_environment === 'production' ? 'USPS production' : 'USPS';
    if (box.postage === 'uncertain') {
      return environment + ' purchase outcome is uncertain. Ask the shipping administrator to reconcile the original purchase. Keep the same box and purchase.';
    }
    if (box.postage === 'approved') return environment + ' postage approved. Purchase queued.';
    if (box.postage === 'purchasing') {
      return environment + ' purchase in progress. If it stalls, ask the shipping administrator to reconcile the original purchase.';
    }
    if (box.postage === 'purchased') {
      if (box.last_error) return 'Postage purchased. Review the carrier charge variance before printing.';
      if (!box.carrier_artifact) return 'Postage purchased. Ask the shipping administrator to check the saved label.';
      if (box.print_state === 'confirmed') {
        return environment + ' label confirmed.' +
          (box.carrier_environment === 'production' ? ' Schedule pickup or record actual handover in Carrier Pickup.' : '');
      }
      return environment + ' label available. ' +
        (box.print_pending || box.print_state !== 'unqueued'
          ? 'Open Print Queue to inspect and confirm the output.'
          : 'Queue the saved carrier label.');
    }
    if (box.postage === 'cancel_requested') return 'Carrier cancellation queued.';
    if (box.postage === 'refund_pending') return 'Carrier cancellation submitted. Check the refund before replacing this shipment.';
    if (box.postage === 'manual') return this.manualIssue(box) || 'Manual postage recorded. Record pickup or actual handover in Carrier Pickup.';
    if (box.postage !== 'none') return 'Carrier status: ' + this.words(box.postage) + '. Refresh to check for a carrier update.';
    const blocker = this.carrierIssue(box);
    if (box.quote_requested) return 'Quote queued. Waiting for the carrier worker.' + (blocker ? '\n' + blocker : '');
    if (box.quote_processing) {
      return 'Retrieving quote from USPS. If the worker was interrupted, saving the package clears the request.' +
        (blocker ? '\n' + blocker : '');
    }
    if (box.last_error) return 'Quote failed. ' + box.last_error + ' ' + (blocker || 'Check the package and request a new quote.');
    if (blocker) return blocker;
    const mode = this.readiness().environment === 'tem' ? 'USPS TEM (test)' : 'USPS production';
    if (this.currentQuote(box)) {
      const limitIssue = this.spendLimitIssue(box);
      return limitIssue || (mode + ' quote ready. Review the service and amount, then acknowledge and approve.');
    }
    return mode + (box.quote ? ' quote expired or no longer matches this package. Request a fresh quote.' : ' available. Request a quote.');
  },
  words(value) {
    return String(value || '').replaceAll('_', ' ').replace(/^./, c => c.toUpperCase());
  },
  serviceName(service) {
    return {
      USPS_GROUND_ADVANTAGE: 'USPS Ground Advantage',
      PRIORITY_MAIL: 'USPS Priority Mail',
      PRIORITY_MAIL_EXPRESS: 'USPS Priority Mail Express',
      MANUAL: 'Manual carrier'
    }[service] || service || 'Unavailable';
  },
  money(cents) {
    return (cents < 0 ? '-$' : '$') + (Math.abs(cents) / 100).toFixed(2);
  },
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
    const difference = charge == null || charge === ''
      ? 'Unavailable'
      : this.money(Math.round(Number(charge) * 100) - cents);
    const expires = new Date(quote.expires_at).toLocaleString(undefined, {
      month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit', timeZoneName: 'short'
    });
    return (quote.carrier_environment === 'tem' ? 'USPS TEM (test)' : 'USPS') +
      ' · ' + this.serviceName(quote.service) +
      ' · Quoted postage ' + this.money(cents) +
      ' · Expires ' + expires +
      '\nOrder shipping charge minus this box quote: ' + difference;
  },
  postageSummary(box, order) {
    const charge = box.details?.checkout_charge ?? order.shipping_charge;
    const actual = this.boxes()
      .filter(other => other.provider === box.provider && other.external_order_id === box.external_order_id)
      .flatMap(other => other.costs || [])
      .filter(cost => ['production', 'manual_actual'].includes(cost.carrier_environment) &&
        ['postage', 'refund'].includes(cost.kind));
    const total = actual.reduce((cents, cost) =>
      cents + (cost.kind === 'refund' ? -1 : 1) * Math.round(Number(cost.amount) * 100), 0);
    const chargeCents = charge == null || charge === '' ? null : Math.round(Number(charge) * 100);
    return [
      'Customer shipping charge (order): ' + (chargeCents === null ? 'Unavailable' : this.money(chargeCents)),
      'Actual postage (order, after recorded refunds): ' + (actual.length ? this.money(total) : 'None recorded'),
      ...(actual.length && chargeCents !== null
        ? ['Customer charge minus actual postage: ' + this.money(chargeCents - total)] : [])
    ];
  },
  summary() {
    const box = this.box(), order = this.orderData();
    const addr = this.savedAddress();
    const recipient = [addr.firstName, addr.lastName].filter(Boolean).join(' ');
    const billing = order.customer_name || '';
    const contents = (box.units || []).map(unit =>
      [unit.item_name, unit.product_code, unit.strain, unit.size].filter(Boolean).join(' · '));
    const pickupText = box.active_pickup?.confirmed_date
      ? 'Scheduled USPS pickup: ' + box.active_pickup.confirmed_date +
        (box.active_pickup.confirmation ? ' · Confirmation ' + box.active_pickup.confirmation : '')
      : box.pickup_note ? 'Pickup / drop-off record: ' + box.pickup_note : '';
    return [
      'Order: ' + (box.external_order_id || this.context().order_id || 'Select an order') +
        (billing ? ' · Billing customer: ' + billing : '') +
        (recipient ? ' · Shipping recipient: ' + recipient : ''),
      'Box: ' + (box.reference || 'Select a box') + (box.method ? ' · Saved method: ' + this.words(box.method) : ''),
      'Woo checkout: ' + (box.details?.checkout_service || order.checkout_service || 'Unavailable'),
      ...(box.method === 'shipping'
        ? ['Carrier service: ' + this.serviceName(box.service) + (box.tracking ? ' · Tracking ' + box.tracking : ''),
           ...(box.tracking_status && box.tracking_status !== 'none'
             ? ['Carrier tracking status: ' + this.words(box.tracking_status) +
                (box.tracking_status_detail ? ' · ' + box.tracking_status_detail : '')] : []),
           ...this.postageSummary(box, order)] : []),
      'Contents: ' + (contents.join('; ') || 'No units'),
      ...(pickupText ? [pickupText] : []),
      ...(box.costs?.length ? ['Postage accounting: ' + (box.costs.every(event => event.acknowledged_at)
        ? 'Acknowledged' : 'Awaiting ledger acknowledgment. See costs for event details.')] : []),
      ...(box.last_error ? [box.last_error] : [])
    ].join('\n');
  },
  async action(action, extra = {}) {
    if (this.listLoading()) return;
    const context = this.context(), box = this.box();
    let result;
    try {
      result = this.result(await qShippingAction.run({
        payload: JSON.stringify({
          provider: 'woocommerce', site_key: context.site_key || '', external_order_id: action === 'create' ? this.activeOrder() : context.order_id || box.external_order_id || '',
          id: box.id, action, ...extra
        })
      }));
      if (!result.ok) throw new Error('The database returned no save receipt.');
    } catch (error) {
      showAlert(this.problem(error), 'error');
      throw error;
    }
    try {
      if (action === 'create' && result.id) {
        await storeValue('shipping_selected_box', {scope: this.scope(), id: result.id}, false);
      }
      if (['create', 'add_units'].includes(action)) await removeValue('shipping_selected_units');
      await this.refresh();
      if (['prepare', 'create', 'change_method'].includes(action)) await this.resetPackage();
      if (action === 'quote' || action === 'reopen') await resetWidget('chkShipApproval', true);
      if (['quote', 'approve', 'cancel'].includes(action)) await this.startCarrierRefresh();
      else if (['prepare', 'reopen', 'release_box'].includes(action)) await this.stopCarrierRefresh();
      const clearsQuote = ['prepare', 'reopen'].includes(action) &&
        (box.quote || box.quote_requested || box.quote_processing);
      const queued = {
        quote: 'Quote queued.',
        approve: 'Postage approved. Purchase queued.',
        cancel: 'Cancellation queued.'
      };
      showAlert(clearsQuote
        ? 'Saved. The previous quote was cleared. Request a new quote when ready.'
        : result.duplicate ? 'Already saved.' : queued[action] || 'Saved. Package status is up to date.', 'success');
    } catch (error) {
      showAlert((action === 'prepare'
        ? 'Package saved. Use Discard package edits and reload to recover the saved values. '
        : 'Saved. Refresh failed. ') + (error?.message || String(error)), 'warning');
    }
    return result;
  },
  async run(action, stage) {
    const issue = this.issue(action, stage);
    if (issue) return showAlert(issue, 'warning');
    // Reading the list changes nothing, so rows that appear can be chosen at once.
    if (action === 'refresh' || action === 'facility') return this.dispatch(action, stage);
    await storeValue('shipping_busy', true, false);
    try {
      return await this.dispatch(action, stage);
    } catch (error) {
      if (action === 'discard') showAlert(this.problem(error), 'error');
      throw error;
    } finally {
      await removeValue('shipping_busy');
    }
  },
  async dispatch(action, stage) {
    if (action === 'refresh' || action === 'discard') {
      const quoteId = this.box().quote?.id;
      const rows = await this.refresh();
      if (action === 'discard') await this.resetPackage();
      else if (stage === 'preparation' && quoteId !== this.box().quote?.id) await resetWidget('chkShipApproval', true);
      if (this.carrierPending(this.box())) await this.startCarrierRefresh();
      else await this.stopCarrierRefresh();
      return rows;
    }
    if (action === 'facility') return this.facility();
    if (action === 'open_tracking') {
      const url = this.trackingUrl();
      if (url) return navigateTo(url, {}, 'NEW_WINDOW');
      return;
    }
    if (action === 'queue') return this.stage('Print Queue');
    if (action === 'next') return this.stage(this.nextStep().page);
    if (action === 'create') return this.create();
    if (action === 'add_units') return this.units();
    if (action === 'prepare') return this.prepare();
    if (action === 'manual') return this.manual();
    if (action === 'correct_manual') return this.correct();
    if (action === 'approve') return this.approve();
    if (action === 'local_label' || action === 'test_label') {
      return this.action('internal_label', {kind: action === 'local_label' ? 'local_delivery' : 'test'});
    }
    if (action === 'change_method') {
      const box = this.box(), method = this.wantedMethod(box);
      const reason = inpShipNote.text.trim();
      const context = this.context();
      const target = {id: box.id, site_key: context.site_key, external_order_id: box.external_order_id || context.order_id,
        expected_method: box.method, method, reason};
      const key = JSON.stringify([this.scope(), target]);
      const pending = appsmith.store.shipping_method_confirmation;
      if (pending?.key !== key || pending.until < Date.now()) {
        await storeValue('shipping_method_confirmation', {key, box_id: box.id, method, until: Date.now() + 30000}, false);
        return showAlert('Order #' + box.external_order_id + ' · ' + box.reference + ' — change ' +
          this.words(box.method) + ' to ' + this.words(method) + '? Click Change box method again within 30 seconds to confirm.', 'warning');
      }
      await removeValue('shipping_method_confirmation');
      if (key !== JSON.stringify([this.scope(), target]) || this.box().id !== target.id ||
          this.box().method !== target.expected_method) throw new Error('Selection changed. Confirm again.');
      return this.action(action, target);
    }
    if (['note', 'cancel', 'accept_variance', 'release_box'].includes(action)) return this.note(action);
    if (['quote', 'print', 'reopen'].includes(action)) return this.action(action);
    throw new Error('Unsupported shipment preparation action.');
  },
  async create() {
    const context = this.context(), references = [...this.selectedUnits()].sort();
    const method = selOperationalMethod.selectedOptionValue || this.proposedMethod();
    const key = [context.site_key, this.activeOrder(), method, ...references].join('|');
    const pending = appsmith.store.shipping_new_reference;
    const reference = pending?.key === key
      ? pending.reference
      : 'Box-' + Date.now().toString(36) + '-' + Math.random().toString(36).slice(2, 8);
    await storeValue('shipping_new_reference', {key, reference}, false);
    const receipt = await this.action('create', {reference, method, references});
    if (receipt?.ok) await removeValue('shipping_new_reference');
    return receipt;
  },
  async units() {
    return this.action('add_units', {references: this.selectedUnits()});
  },
  async prepare() {
    return this.action('prepare', {details: this.packageDetails()});
  },
  async approve() {
    const quote = this.box().quote;
    return this.action('approve', {
      quote_id: quote.id, amount: quote.amount, service: quote.service, reviewed_rate_difference: true
    });
  },
  async manual() {
    return this.action('manual', {
      carrier: selManualCarrier.selectedOptionValue, service: String(inpManualService.text ?? '').trim(),
      tracking: this.manualTracking(), amount: this.manualAmount(),
      purchase_reference: String(inpManualReceipt.text ?? '').trim(), reason: inpShipNote.text?.trim() || ''
    });
  },
  async note(action) {
    const result = await this.action(action, {reason: inpShipNote.text.trim()});
    if (result?.ok) await resetWidget('inpShipNote', true);
    return result;
  },
  async facility() {
    await this.stopCarrierRefresh();
    const ctx = this.context();
    const siteKey = ctx.site_key || this.readiness().allowed_site_key || 'danks.store';
    await storeValue('shipping_context', {...ctx, site_key: siteKey, last_order_id: ctx.order_id || '', order_id: ctx.order_id ? '' : (ctx.last_order_id || '')}, false);
    return this.refresh();
  },
  async stage(page) {
    await this.stopCarrierRefresh();
    return navigateTo(page, this.box().id ? {box_id: this.box().id} : {}, 'SAME_WINDOW');
  }
};
