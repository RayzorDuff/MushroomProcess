export default {
  result(rows) {
    const result = rows?.[0]?.result;
    return typeof result === 'string' ? JSON.parse(result) : result || {};
  },
  context() {
    return appsmith.store.shipping_context || {};
  },
  listRows() {
    const saved = appsmith.store.shipping_delivery_snapshot;
    return saved?.scope === this.scope() ? saved.rows : [];
  },
  listLoading() {
    return appsmith.store.shipping_delivery_loading?.scope === this.scope();
  },
  busy() {
    return !!appsmith.store.shipping_busy || this.listLoading();
  },
  boxes(stage) {
    const boxes = this.result(this.listRows()).boxes || [];
    if (stage === 'delivery') {
      return boxes.filter(box => box.handover_at || (box.method !== 'shipping' && box.preparation === 'ready'));
    }
    if (stage === 'preparation') return boxes.filter(box => !box.handover_at);
    if (stage === 'carrier') return boxes.filter(box => box.method === 'shipping' && !box.handover_at);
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
  box() {
    return this.boxes().find(box => box.id === this.selectedBoxId()) || {};
  },
  readiness() {
    return this.result(this.listRows()).carrier_readiness || {};
  },
  trackingUrl(box = this.box()) {
    if (box?.method && box.method !== 'shipping') return '';
    if (box?.tracking_url) return box.tracking_url;
    const tracking = String(box?.tracking || '').trim();
    if (!tracking) return '';
    const carrier = String(box?.carrier || 'USPS').trim().toUpperCase();
    if (carrier === 'USPS') return 'https://tools.usps.com/go/TrackConfirmAction?tLabels=' + encodeURIComponent(tracking);
    if (carrier === 'UPS') return 'https://www.ups.com/track?tracknum=' + encodeURIComponent(tracking);
    if (carrier === 'FEDEX') return 'https://www.fedex.com/fedextrack/?trknbr=' + encodeURIComponent(tracking);
    return '';
  },
  facilityTooltip(stage) {
    const blocker = this.issue('facility', stage);
    if (blocker) return blocker;
    return this.context().order_id
      ? 'Show all commercial shipping, local delivery, and customer pickup packages awaiting completion across every order.'
      : (this.context().last_order_id ? 'Return to order #' + this.context().last_order_id : 'Currently showing the facility queue for all orders. Click to refresh.');
  },
  scopeSummary() {
    const context = this.context();
    if (!context.site_key) {
      return 'Scope: No storefront selected · Open an order in Product Fulfillment, then use "Show facility queue for all orders" to view all packages.';
    }
    if (context.order_id) {
      return 'Scope: Order #' + context.order_id +
        ' only · Use "Show facility queue for all orders" to view all commercial shipments, local deliveries, and customer pickups across every order.';
    }
    return 'Scope: Facility queue (all orders on ' + context.site_key +
      ') · Showing commercial shipments with carrier custody, ready/active local deliveries, and ready/collected customer pickups.';
  },
  primaryActionLabel(box = this.box()) {
    if (box.method === 'local_delivery') return box.handover_at ? '✓ Out for local delivery' : 'Start local delivery (departed facility)';
    if (box.method === 'pickup') return box.delivered_at ? '✓ Collected by customer' : 'Confirm customer collection';
    return 'Start local delivery / customer collection';
  },
  deliveryActionLabel(box = this.box()) {
    if (box.method === 'local_delivery') return box.delivered_at ? '✓ Local delivery completed' : 'Confirm local delivery completed';
    if (box.method === 'pickup') return 'Customer collection completes pickup';
    return box.delivered_at ? '✓ Carrier delivery confirmed' : 'Confirm carrier delivery';
  },
  noteLabel(box = this.box()) {
    if (box.method === 'local_delivery') {
      return box.handover_at ? 'Local delivery completion evidence' : 'Local delivery departure note';
    }
    if (box.method === 'pickup') return 'Customer collection evidence or note';
    return 'Delivery evidence or exception note';
  },
  notePlaceholder(box = this.box()) {
    if (box.method === 'local_delivery') {
      return box.handover_at
        ? 'Recipient name or authorized drop location (for example, Left on covered front porch)'
        : 'Driver or route departure note (for example, Departed Johnstown facility)';
    }
    if (box.method === 'pickup') {
      return 'Who collected the order or pickup note (completes customer pickup in one step)';
    }
    return 'Verified carrier delivery evidence or exception details';
  },
  deliveryGuidance() {
    if (this.listLoading()) return 'Loading packages…';
    const error = appsmith.store.shipping_list_error;
    if (error?.scope === this.scope()) return error.message;
    if (!this.context().site_key) return 'Open an order in Product Fulfillment.';
    if (!this.listRows()?.length) return 'Package states could not be loaded. Refresh package states to retry.';
    const box = this.box();
    if (!box.id) {
      return 'Draft packages stay in Shipment Preparation until marked ready. Shipping also requires carrier handover. Select an eligible package here.';
    }
    if (box.method === 'pickup') {
      if (box.delivered_at) return 'Customer pickup completed. No separate delivery confirmation is required.';
      if (box.handover_at) return 'Legacy pickup handover recorded. Enter a collection note to finish completion if needed.';
      if (box.preparation !== 'ready' || !box.units?.length) return 'Save the package and assigned units in Shipment Preparation.';
      if (CashDesk.blocker(box.cash)) return 'Ready for customer pickup. ' + CashDesk.blocker(box.cash) + ' Then confirm the collection.';
      return 'Ready for customer pickup. Enter collection evidence and click "Confirm customer collection" to complete physical fulfillment in one step.';
    }
    if (box.method === 'local_delivery') {
      if (box.delivered_at) return 'Local delivery completed.';
      if (box.handover_at) {
        if (CashDesk.blocker(box.cash)) return 'Out for local delivery. ' + CashDesk.blocker(box.cash) + ' Then confirm the delivery.';
        return 'Out for local delivery. Enter recipient or authorized drop-location evidence and click "Confirm local delivery completed".';
      }
      if (box.preparation !== 'ready' || !box.units?.length) return 'Save the package and assigned units in Shipment Preparation.';
      if (CashDesk.due(box.cash)) return 'Ready for local delivery, NOT PAID: the driver collects $' + box.cash.amount_due + ' in cash. Enter a departure note and start the local delivery.';
      return 'Ready for local delivery. Enter a departure note and click "Start local delivery (departed facility)".';
    }
    if (this.manualIssue(box)) return this.manualIssue(box);
    if (box.delivered_at) return 'Commercial carrier delivery confirmed.';
    if (!box.handover_at) return 'Record carrier custody on the Carrier Pickup page before recording carrier delivery.';
    return 'In carrier transit. Enter verified delivery evidence to confirm delivery, or wait for USPS tracking.';
  },
  async selectBox(row, stage) {
    // The rows stay valid during a background refresh, so only a running change stops a selection.
    if (appsmith.store.shipping_busy || !row?.id || !this.boxes(stage).some(box => box.id === row.id)) return;
    if (row.id === this.selectedBoxId()) return;
    await storeValue('shipping_selected_box', {scope: this.scope(), id: row.id}, false);
  },
  async refresh(quiet = false) {
    const scope = this.scope();
    if (this.listLoading()) return;
    const token = Date.now().toString(36) + '-' + Math.random().toString(36).slice(2, 8);
    await storeValue('shipping_delivery_loading', {scope, token}, false);
    try {
      const rows = await qShippingList.run();
      if (scope !== this.scope() || appsmith.store.shipping_delivery_loading?.token !== token) return rows;
      if (!Array.isArray(rows)) throw new Error('Invalid package-state response.');
      await storeValue('shipping_delivery_snapshot', {scope, rows}, false);
      await removeValue('shipping_list_error');
      await this.loadCompletions(scope);
      return rows;
    } catch (error) {
      const detail = error?.message || String(error);
      const message = /permission denied|authentication failed|not authorized|\b(401|403|42501|28P01)\b/i.test(detail)
        ? 'Shipping access failed. Ask the Appsmith administrator to verify the shipping datasource login and operator role, then refresh.'
        : 'Shipping datasource unavailable. Refresh package states. Ask the Appsmith administrator to check the connection if it persists.';
      if (scope === this.scope() && appsmith.store.shipping_delivery_loading?.token === token) {
        await removeValue('shipping_delivery_snapshot');
        await storeValue('shipping_list_error', {scope, message}, false);
        if (!quiet) showAlert(message, 'error');
      }
      throw error;
    } finally {
      if (appsmith.store.shipping_delivery_loading?.token === token) {
        await removeValue('shipping_delivery_loading');
      }
    }
  },
  async loadDelivery() {
    return this.refresh();
  },
  // Read only. The shipping pages work without it, for example before migration 103 is installed.
  async loadCompletions(scope) {
    let rows = [], error = '';
    try {
      const result = this.result(await qOrderCompletion.run());
      rows = Array.isArray(result) ? result : [];
    } catch (failure) {
      error = 'Order completion status is unavailable. Shipping is not affected.';
    }
    if (scope === this.scope()) await storeValue('order_completion', {scope, rows, error}, false);
  },
  completion() {
    const saved = appsmith.store.order_completion;
    return saved?.scope === this.scope() ? saved : {rows: [], error: ''};
  },
  completionSummary() {
    return this.completion().error || 'Automatic completion of orders that need no payment. ' +
      'Waiting orders need no action unless a review is shown.';
  },
  completionReason(reason) {
    const reasons = {
      order_status_review: 'The WooCommerce order status needs review.',
      payment_evidence_required: 'This is a paid order. It is completed after the payment review.',
      unexpected_payment_evidence: 'A payment is recorded for an order that needs none. Review it in ERPNext.',
      refund_or_dispute_review: 'A refund or dispute is recorded. Review it before completion.',
      order_totals_review: 'The order total, tax, shipping or currency is not an exact $0.00 USD.',
      erp_financial_evidence: 'Waiting for the ERPNext order and invoice.',
      erp_financial_mismatch: 'ERPNext evidence does not match this order. Review the invoice and treatment.',
      reservation_confirmation: 'Waiting for the reservation confirmation.',
      delivery_or_collection: 'Waiting for every unit to be delivered or collected.',
      erp_shipment_acknowledgment: 'Waiting for ERPNext to accept the shipment.',
      woo_shipment_acknowledgment: 'Waiting for WooCommerce to accept the shipment.',
      policy_exception: 'Held by a reviewed exception in the completion policy.',
      policy_treatment: 'The completion policy does not cover this accounting treatment.',
      policy_not_current: 'The completion policy is not valid today. An administrator must renew it.',
      policy_order_predates: 'The order is older than the completion policy. An administrator reviews it individually.',
      woo_package_receipts: 'Waiting for WooCommerce to record every package.',
      woo_policy_not_ready: 'WooCommerce does not hold the same completion policy yet.',
      woo_refused: 'WooCommerce refused the completion. An administrator must review it.',
      woo_partial_completion: 'WooCommerce started a completion that did not finish. An administrator must review it.',
      completion_conflict: 'WooCommerce holds a different completion record. An administrator must review it.'
    };
    return reason ? reasons[reason] || this.words(reason) : '';
  },
  completionRows() {
    const states = {waiting: 'Waiting', authorized: 'Completing', completed: 'Completed', review: 'Needs review'};
    return this.completion().rows.map(row => ({
      order_id: row.order_id,
      state: states[row.state] || this.words(row.state),
      reason: this.completionReason(row.reason),
      updated_at: row.updated_at
    }));
  },
  reasonIssue(box = this.box(), kind = 'note') {
    if (inpShipNote.text?.trim()) return '';
    if (kind === 'handover' && box.method === 'local_delivery') return 'Enter a local delivery departure note.';
    if (kind === 'handover' && box.method === 'pickup') return 'Enter customer collection evidence.';
    if (kind === 'delivered' && box.method === 'local_delivery') return 'Enter recipient or authorized drop-location delivery evidence.';
    if (kind === 'delivered') return 'Enter verified delivery evidence.';
    return 'Enter delivery, collection, or exception note.';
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
      showAlert(CashDesk.problem(error), 'error');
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
  issue(action) {
    const box = this.box(), context = this.context();
    if (this.busy()) return 'Wait for the current operation.';
    if (action === 'refresh') return context.site_key ? '' : 'Select an order in Product Fulfillment or click Show facility queue for all orders.';
    if (action === 'facility') return '';
    if (action === 'open_tracking') {
      if (box.method && box.method !== 'shipping') return 'Carrier tracking only applies to commercial shipping packages.';
      return this.trackingUrl(box) ? '' : 'Available once a carrier tracking number is recorded.';
    }
    const error = appsmith.store.shipping_list_error;
    if (error?.scope === this.scope()) return error.message;
    if (!this.listRows()?.length) return 'Refresh package states before continuing.';
    if (!box.id) return 'Select a box.';
    if (action === 'queue') return '';
    if (action === 'handover') {
      if (box.method === 'shipping') return 'Record carrier custody on the Carrier Pickup page.';
      if (box.method === 'pickup') {
        if (box.delivered_at) return 'Customer collection is already recorded for this pickup package.';
        if (box.preparation !== 'ready' || !box.units?.length) return 'Save the package and assigned units in Shipment Preparation.';
        return CashDesk.blocker(box.cash) || CashDesk.earlierIssue() || this.reasonIssue(box, 'handover');
      }
      if (box.handover_at) return 'Local delivery departure is already recorded for this package.';
      if (box.preparation !== 'ready' || !box.units?.length) return 'Save the package and assigned units in Shipment Preparation.';
      return CashDesk.earlierIssue() || this.reasonIssue(box, 'handover');
    }
    if (action === 'cash') return this.cashOpen(box) ? CashDesk.issue(box.cash) : 'Start the local delivery first.';
    if (action === 'cash_resume') return CashDesk.canResume(box.cash) ? '' : 'Nothing to repeat.';
    if (action === 'delivered') {
      if (box.method === 'pickup' && !box.handover_at) {
        return 'Customer pickup completes in one step via Confirm customer collection.';
      }
      if (box.delivered_at) {
        return box.method === 'pickup'
          ? 'Customer collection is already completed for this pickup package.'
          : 'Delivery is already recorded for this package.';
      }
      if (!box.handover_at) {
        return box.method === 'local_delivery'
          ? 'Start local delivery before confirming delivery completion.'
          : 'Record carrier custody on the Carrier Pickup page before recording verified delivery.';
      }
      if (box.method !== 'shipping') return CashDesk.blocker(box.cash) || CashDesk.earlierIssue() || this.reasonIssue(box, 'delivered');
      return this.reasonIssue(box, 'delivered');
    }
    if (action === 'correct_manual') return this.correctionIssue(box);
    if (action === 'note') return this.reasonIssue(box, 'note');
    return 'Unsupported delivery action.';
  },
  // The customer pays at the counter or at the door, so the driver leaves first.
  cashOpen(box = this.box()) {
    return CashDesk.due(box.cash) && (box.method !== 'local_delivery' || !!box.handover_at);
  },
  earlierAllowed(box = this.box()) {
    return !!box.id && box.method !== 'shipping' && !box.delivered_at;
  },
  words(value) {
    return String(value || '').replaceAll('_', ' ').replace(/^./, c => c.toUpperCase());
  },
  milestoneLabel(box = this.box()) {
    const map = {
      draft: 'Draft',
      ready_for_carrier: 'Ready for carrier',
      with_carrier: 'With carrier',
      carrier_delivered: 'Delivered by carrier',
      ready_for_local_delivery: 'Ready for local delivery',
      out_for_local_delivery: 'Out for local delivery',
      local_delivery_completed: 'Local delivery completed',
      ready_for_customer_pickup: 'Ready for customer pickup',
      customer_collected: 'Collected by customer'
    };
    const key = box.fulfillment_milestone || '';
    if (map[key]) return map[key];
    if (box.method === 'pickup') return (box.delivered_at || box.handover_at) ? 'Collected by customer' : 'Ready for customer pickup';
    if (box.method === 'local_delivery') return box.delivered_at ? 'Local delivery completed' : (box.handover_at ? 'Out for local delivery' : 'Ready for local delivery');
    return box.delivered_at ? 'Delivered by carrier' : (box.handover_at ? 'With carrier' : 'Ready for carrier');
  },
  serviceName(service) {
    return {
      USPS_GROUND_ADVANTAGE: 'USPS Ground Advantage',
      PRIORITY_MAIL: 'USPS Priority Mail',
      PRIORITY_MAIL_EXPRESS: 'USPS Priority Mail Express',
      MANUAL: 'Manual carrier'
    }[service] || service || 'Unavailable';
  },
  formatEventTime(occurredAt, occurredDate, precision, tz, fallbackAt) {
    if (precision === 'exact' && occurredAt) {
      return new Date(occurredAt).toLocaleString() + (tz ? ' (' + tz + ')' : '');
    }
    if (precision === 'date_only' && occurredDate) {
      return occurredDate + ' (date only)';
    }
    return fallbackAt ? new Date(fallbackAt).toLocaleString() : '';
  },
  summary() {
    const box = this.box(), order = this.orderData();
    const addr = box.details?.to_address || {};
    const recipient = box.recipient_name || [addr.firstName, addr.lastName].filter(Boolean).join(' ');
    const billing = order.customer_name || '';
    const contents = (box.units || []).map(unit =>
      [unit.item_name, unit.product_code, unit.strain, unit.size].filter(Boolean).join(' · '));
    const dispatchTime = this.formatEventTime(
      box.handover_occurred_at, box.handover_occurred_date,
      box.handover_time_precision, box.handover_timezone, box.handover_at
    );
    const recordedDispatch = box.handover_recorded_at
      ? new Date(box.handover_recorded_at).toLocaleString()
      : '';
    const deliveredTime = this.formatEventTime(
      box.delivered_occurred_at, box.delivered_occurred_date,
      box.delivered_time_precision, box.delivered_timezone, box.delivered_at
    );
    const recordedDelivered = box.delivered_recorded_at
      ? new Date(box.delivered_recorded_at).toLocaleString()
      : '';
    const lines = [
      'Order: ' + (box.external_order_id || this.context().order_id || 'Select an order') +
        (billing ? ' · Billing customer: ' + billing : '') +
        (recipient ? ' · ' + (box.method === 'pickup' ? 'Pickup contact: ' : 'Recipient: ') + recipient : ''),
      'Box: ' + (box.reference || 'Select a box') +
        (box.method ? ' · Saved method: ' + this.words(box.method) : '') +
        (box.id ? ' · ' + this.milestoneLabel(box) : ''),
      'Contents: ' + (contents.join('; ') || 'No units')
    ];
    if (box.method === 'shipping') {
      if (box.tracking) lines.push('Carrier: ' + (box.carrier || 'USPS') + ' · Tracking ' + box.tracking);
      if (box.tracking_status && box.tracking_status !== 'none') {
        lines.push('Carrier tracking status: ' + this.words(box.tracking_status) +
          (box.tracking_status_detail ? ' · ' + box.tracking_status_detail : ''));
      }
      if (dispatchTime) {
        lines.push('Handed over (carrier event): ' + dispatchTime +
          (box.handover_source ? ' · Source: ' + this.words(box.handover_source) : ''));
      }
      if (recordedDispatch) lines.push('Custody recorded in MushroomProcess: ' + recordedDispatch);
      if (deliveredTime) {
        lines.push('Delivered: ' + deliveredTime +
          (box.delivered_source ? ' · Source: ' + this.words(box.delivered_source) : ''));
      }
    } else if (box.method === 'local_delivery') {
      if (dispatchTime) {
        lines.push('Local delivery started (departed facility): ' + dispatchTime);
      }
      if (recordedDispatch) lines.push('Departure recorded in MushroomProcess: ' + recordedDispatch);
      if (deliveredTime) lines.push('Local delivery completed: ' + deliveredTime);
      if (recordedDelivered) lines.push('Delivery recorded in MushroomProcess: ' + recordedDelivered);
    } else if (box.method === 'pickup') {
      const collectedTime = deliveredTime || dispatchTime;
      const recordedCollection = recordedDelivered || recordedDispatch;
      if (collectedTime) lines.push('Customer collected: ' + collectedTime);
      if (recordedCollection) lines.push('Collection recorded in MushroomProcess: ' + recordedCollection);
    }
    if (box.delivery_note) {
      const notePrefix = box.method === 'pickup'
        ? 'Collection note: '
        : (box.method === 'local_delivery' ? 'Local delivery note: ' : 'Delivery / handover note: ');
      lines.push(notePrefix + box.delivery_note);
    }
    if (box.last_error) lines.push(box.last_error);
    return lines.join('\n');
  },
  async action(action, extra = {}) {
    if (this.listLoading()) return;
    const context = this.context(), box = this.box();
    let result;
    try {
      result = this.result(await qShippingAction.run({
        payload: JSON.stringify({
          provider: 'woocommerce', site_key: context.site_key || '', external_order_id: context.order_id || '',
          id: box.id, action, ...extra
        })
      }));
      if (!result.ok) throw new Error('The database returned no save receipt.');
    } catch (error) {
      showAlert(CashDesk.problem(error), 'error');
      throw error;
    }
    try {
      await this.refresh();
      const savedMsg = action === 'confirm_customer_collection'
        ? 'Saved. Customer pickup completed.'
        : (action === 'start_local_delivery'
          ? 'Saved. Local delivery started.'
          : 'Saved. Delivery status is up to date.');
      showAlert(result.duplicate ? 'Already saved.' : savedMsg, 'success');
    } catch (error) {
      showAlert('Saved. Refresh failed. ' + (error?.message || String(error)), 'warning');
    }
    return result;
  },
  async run(action, stage) {
    const issue = this.issue(action, stage);
    if (issue) return showAlert(issue, 'warning');
    // Reading the list changes nothing, so rows that appear can be chosen at once.
    if (action === 'refresh' || action === 'facility') return action === 'refresh' ? this.refresh() : this.facility();
    await storeValue('shipping_busy', true, false);
    try {
      if (action === 'open_tracking') {
        const url = this.trackingUrl();
        if (url) return navigateTo(url, {}, 'NEW_WINDOW');
        return;
      }
      if (action === 'queue') return await this.stage('Print Queue');
      if (action === 'correct_manual') return await this.correct();
      if (action === 'cash' || action === 'cash_resume') {
        const box = this.box(), site = this.context().site_key || '';
        const result = action === 'cash' ? await CashDesk.collect(site, box.external_order_id, box.cash)
          : await CashDesk.resume(site, box.external_order_id);
        await this.refresh(true).catch(() => showAlert('Refresh package states before you continue.', 'warning'));
        return result;
      }
      if (['handover', 'delivered', 'note'].includes(action)) {
        const box = this.box();
        let dbAction = action;
        if (action === 'handover') {
          if (box.method === 'local_delivery') dbAction = 'start_local_delivery';
          else if (box.method === 'pickup') dbAction = 'confirm_customer_collection';
        }
        const result = await this.action(dbAction, {reason: inpShipNote.text.trim(),
          ...(action !== 'note' && box.method !== 'shipping' ? CashDesk.occurrence() : {})});
        if (result?.ok) for (const name of ['inpShipNote', 'chkWooCashEarlier', 'inpWooCashDay']) await resetWidget(name, true);
        return result;
      }
      throw new Error('Unsupported delivery action.');
    } finally {
      await removeValue('shipping_busy');
    }
  },
  async facility() {
    const ctx = this.context();
    const siteKey = ctx.site_key || this.readiness().allowed_site_key || 'danks.store';
    await storeValue('shipping_context', {...ctx, site_key: siteKey, last_order_id: ctx.order_id || '', order_id: ctx.order_id ? '' : (ctx.last_order_id || '')}, false);
    return this.refresh();
  },
  async stage(page) {
    return navigateTo(page, this.box().id ? {box_id: this.box().id} : {}, 'SAME_WINDOW');
  }
};
