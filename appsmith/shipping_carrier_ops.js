export default {
  result(rows) {
    const result = rows?.[0]?.result;
    return typeof result === 'string' ? JSON.parse(result) : result || {};
  },
  context() {
    return appsmith.store.shipping_context || {};
  },
  listRows() {
    const saved = appsmith.store.shipping_carrier_snapshot;
    return saved?.scope === this.scope() ? saved.rows : [];
  },
  listLoading() {
    return appsmith.store.shipping_carrier_loading?.scope === this.scope();
  },
  busy() {
    return !!appsmith.store.shipping_busy || this.listLoading();
  },
  boxes(stage) {
    const boxes = this.result(this.listRows()).boxes || [];
    if (stage === 'carrier') return boxes.filter(box => box.method === 'shipping' && !box.handover_at);
    if (stage === 'preparation') return boxes.filter(box => !box.handover_at);
    if (stage === 'delivery') {
      return boxes.filter(box => box.handover_at || (box.method !== 'shipping' && box.preparation === 'ready'));
    }
    return boxes;
  },
  orderData() {
    const context = this.context(), box = this.box();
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
  box() {
    return this.boxes().find(box => box.id === this.selectedBoxId()) || {};
  },
  readiness() {
    return this.result(this.listRows()).carrier_readiness || {};
  },
  async selectBox(row, stage) {
    if (this.busy() || !row?.id || !this.boxes(stage).some(box => box.id === row.id)) return;
    if (row.id === this.selectedBoxId()) return;
    await storeValue('shipping_selected_box', {scope: this.scope(), id: row.id}, false);
    await this.resetPickup();
  },
  async refresh(quiet = false) {
    const scope = this.scope();
    if (this.listLoading()) return;
    const token = Date.now().toString(36) + '-' + Math.random().toString(36).slice(2, 8);
    await storeValue('shipping_carrier_loading', {scope, token}, false);
    try {
      const rows = await qShippingList.run();
      if (scope !== this.scope() || appsmith.store.shipping_carrier_loading?.token !== token) return rows;
      if (!Array.isArray(rows)) throw new Error('Invalid package-state response.');
      await storeValue('shipping_carrier_snapshot', {scope, rows}, false);
      await removeValue('shipping_list_error');
      return rows;
    } catch (error) {
      const detail = error?.message || String(error);
      const message = /permission denied|authentication failed|not authorized|\b(401|403|42501|28P01)\b/i.test(detail)
        ? 'Shipping access failed. Ask the Appsmith administrator to verify the shipping datasource login and operator role, then refresh.'
        : 'Shipping datasource unavailable. Refresh package states. Ask the Appsmith administrator to check the connection if it persists.';
      if (scope === this.scope() && appsmith.store.shipping_carrier_loading?.token === token) {
        await removeValue('shipping_carrier_snapshot');
        await storeValue('shipping_list_error', {scope, message}, false);
        if (!quiet) showAlert(message, 'error');
      }
      throw error;
    } finally {
      if (appsmith.store.shipping_carrier_loading?.token === token) {
        await removeValue('shipping_carrier_loading');
      }
    }
  },
  async loadCarrier() {
    const rows = await this.refresh();
    if (this.context().site_key) {
      try {
        await CarrierPickup.refresh(true);
      } catch (_) {}
    }
    return rows;
  },
  handoverPostage(box) {
    return (box.postage === 'manual' && box.carrier_environment === 'manual_actual') ||
      (box.postage === 'purchased' && box.carrier_environment === 'production' &&
        box.print_state === 'confirmed' && !box.last_error);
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
  carrierGuidance() {
    if (this.listLoading()) return 'Loading packages…';
    const error = appsmith.store.shipping_list_error;
    if (error?.scope === this.scope()) return error.message;
    if (!this.context().site_key) return 'Open an order in Product Fulfillment.';
    if (!this.listRows()?.length) return 'Package states could not be loaded. Refresh package states to retry.';
    if (!this.boxes('carrier').length) return 'No shipping boxes awaiting handover in this order or facility queue.';
    if (!this.box().id) return 'Select a shipping box to check pickup eligibility.';
    return this.pickupIssue(this.box()) ||
      'Ready for USPS pickup scheduling or drop-off. Record actual carrier handover only after the carrier takes custody.';
  },
  manualPickupIssue(box) {
    const blocker = this.pickupIssue(box);
    if (blocker) return blocker;
    const rawDate = inpManualPickupDate.formattedDate || '';
    const parsed = new Date(rawDate);
    if (!/^\d{4}-\d{2}-\d{2}$/.test(rawDate) || !Number.isFinite(parsed.getTime()) ||
        parsed.toISOString().slice(0, 10) !== rawDate) {
      return 'Select a valid pickup or drop-off date.';
    }
    if (!inpManualPickupConfirmation.text?.trim()) {
      return 'Enter the USPS pickup confirmation number or drop-off details.';
    }
    return '';
  },
  savedPickupDate() {
    const date = /^(\d{4}-\d{2}-\d{2}) · /.exec(this.box().pickup_note || '')?.[1];
    return date ? date + 'T00:00:00' : '';
  },
  savedPickupConfirmation() {
    return (this.box().pickup_note || '').replace(/^\d{4}-\d{2}-\d{2} · /, '');
  },
  async resetPickup() {
    await Promise.all(['inpManualPickupDate', 'inpManualPickupConfirmation'].map(name => resetWidget(name, true)));
  },
  reasonIssue() {
    return inpShipNote.text?.trim() ? '' : 'Enter actual carrier handover evidence.';
  },
  issue(action) {
    const box = this.box(), context = this.context();
    if (this.busy()) return 'Wait for the current operation.';
    if (action === 'refresh') return context.site_key ? '' : 'Select an order in Product Fulfillment.';
    if (action === 'facility') return context.site_key ? '' : 'Select a storefront in Product Fulfillment.';
    const error = appsmith.store.shipping_list_error;
    if (error?.scope === this.scope()) return error.message;
    if (!this.listRows()?.length) return 'Refresh package states before continuing.';
    if (!box.id) return 'Select a box.';
    if (action === 'queue') return '';
    if (action === 'manual_pickup') return this.manualPickupIssue(box);
    if (action === 'handover') {
      const blocker = this.pickupIssue(box);
      return blocker || this.reasonIssue();
    }
    return 'Unsupported carrier pickup action.';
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
    const addr = box.details?.to_address || {};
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
      'Box: ' + (box.reference || 'Select a box') + (box.method ? ' · ' + this.words(box.method) : ''),
      'Carrier service: ' + this.serviceName(box.service) + (box.tracking ? ' · Tracking ' + box.tracking : ''),
      ...this.postageSummary(box, order),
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
          provider: 'woocommerce', site_key: context.site_key || '', external_order_id: context.order_id || '',
          id: box.id, action, ...extra
        })
      }));
      if (!result.ok) throw new Error('The database returned no save receipt.');
    } catch (error) {
      showAlert(error?.message || String(error), 'error');
      throw error;
    }
    try {
      await this.refresh();
      showAlert(result.duplicate ? 'Already saved.' : 'Saved. Package status is up to date.', 'success');
    } catch (error) {
      showAlert('Saved. Refresh failed. ' + (error?.message || String(error)), 'warning');
    }
    return result;
  },
  async run(action, stage) {
    const issue = this.issue(action, stage);
    if (issue) return showAlert(issue, 'warning');
    await storeValue('shipping_busy', true, false);
    try {
      return await this.dispatch(action);
    } finally {
      await removeValue('shipping_busy');
    }
  },
  async dispatch(action) {
    if (action === 'refresh') {
      const rows = await this.refresh();
      try { await CarrierPickup.refresh(true); } catch (_) {}
      return rows;
    }
    if (action === 'facility') return this.facility();
    if (action === 'queue') return this.stage('Print Queue');
    if (action === 'manual_pickup') {
      const reason = inpManualPickupDate.formattedDate + ' · ' + inpManualPickupConfirmation.text.trim();
      const result = await this.action('note', {reason});
      if (result?.ok) await this.resetPickup();
      return result;
    }
    if (action === 'handover') {
      const result = await this.action('handover', {reason: inpShipNote.text.trim()});
      if (result?.ok) await resetWidget('inpShipNote', true);
      return result;
    }
    throw new Error('Unsupported carrier pickup action.');
  },
  async facility() {
    await storeValue('shipping_context', {...this.context(), order_id: ''}, false);
    const rows = await this.refresh();
    try { await CarrierPickup.refresh(true); } catch (_) {}
    return rows;
  },
  async stage(page) {
    return navigateTo(page, this.box().id ? {box_id: this.box().id} : {}, 'SAME_WINDOW');
  }
};
