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
  reasonIssue() {
    return inpShipNote.text?.trim() ? '' : 'Enter delivery, handover or exception evidence.';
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
    if (action === 'handover') {
      if (box.handover_at) return 'Handover is already recorded for this box.';
      if (box.method === 'shipping') return 'Record carrier handover on the Carrier Pickup page.';
      if (box.preparation !== 'ready' || !box.units?.length) return 'Save the package and assigned units in Shipment Preparation.';
      return this.reasonIssue();
    }
    if (action === 'delivered') {
      if (!box.handover_at) return 'Record actual handover before recording verified delivery.';
      if (box.delivered_at) return 'Delivery is already recorded for this box.';
      return this.reasonIssue();
    }
    if (action === 'note') return this.reasonIssue();
    return 'Unsupported delivery action.';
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
  summary() {
    const box = this.box(), order = this.orderData();
    const addr = box.details?.to_address || {};
    const recipient = [addr.firstName, addr.lastName].filter(Boolean).join(' ');
    const billing = order.customer_name || '';
    const contents = (box.units || []).map(unit =>
      [unit.item_name, unit.product_code, unit.strain, unit.size].filter(Boolean).join(' · '));
    return [
      'Order: ' + (box.external_order_id || this.context().order_id || 'Select an order') +
        (billing ? ' · Billing customer: ' + billing : '') +
        (recipient ? ' · Shipping recipient: ' + recipient : ''),
      'Box: ' + (box.reference || 'Select a box') + (box.method ? ' · ' + this.words(box.method) : ''),
      ...(box.tracking ? ['Carrier: ' + (box.carrier || 'USPS') + ' · Tracking ' + box.tracking] : []),
      'Contents: ' + (contents.join('; ') || 'No units'),
      ...(box.handover_at ? ['Handed over: ' + new Date(box.handover_at).toLocaleString()] : []),
      ...(box.delivered_at ? ['Delivered: ' + new Date(box.delivered_at).toLocaleString()] : []),
      ...(box.delivery_note ? ['Delivery / handover note: ' + box.delivery_note] : []),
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
      showAlert(result.duplicate ? 'Already saved.' : 'Saved. Delivery status is up to date.', 'success');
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
      if (action === 'refresh') return await this.refresh();
      if (action === 'facility') return await this.facility();
      if (action === 'queue') return await this.stage('Print Queue');
      if (['handover', 'delivered', 'note'].includes(action)) {
        const result = await this.action(action, {reason: inpShipNote.text.trim()});
        if (result?.ok) await resetWidget('inpShipNote', true);
        return result;
      }
      throw new Error('Unsupported delivery action.');
    } finally {
      await removeValue('shipping_busy');
    }
  },
  async facility() {
    await storeValue('shipping_context', {...this.context(), order_id: ''}, false);
    return this.refresh();
  },
  async stage(page) {
    return navigateTo(page, this.box().id ? {box_id: this.box().id} : {}, 'SAME_WINDOW');
  }
};
