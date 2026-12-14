export default {
  order() { return appsmith.store.woo_order || {}; },
  line() { return this.lines().find(r => String(r.line_id) === String(appsmith.store.woo_line_id)) || {}; },
  formatLocalTime(value) {
    if (!value) return '—';
    const raw = String(value).trim();
    // WooCommerce GMT timestamps may omit a trailing Z; treat offset-free ISO stamps as UTC.
    const iso = /^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}(:\d{2}(\.\d+)?)?$/.test(raw)
      ? raw.replace(' ', 'T') + 'Z' : raw;
    const parsed = new Date(iso);
    if (Number.isNaN(parsed.getTime())) return raw;
    return parsed.toLocaleString(undefined, {
      month: 'short', day: 'numeric', year: 'numeric',
      hour: 'numeric', minute: '2-digit', timeZoneName: 'short'
    });
  },
  orders() {
    return (appsmith.store.woo_orders || []).map(order => {
      const shipping = order.shipping_address || {};
      const shippingName = [shipping.first_name, shipping.last_name].filter(Boolean).join(' ').trim();
      const billingName = String(order.customer_name || '').trim() || 'Guest';
      return {
        ...order,
        customer_name: billingName,
        recipient_name: shippingName || '—',
        order_date_display: this.formatLocalTime(order.order_date)
      };
    });
  },
  admission() {
    const review = appsmith.store.woo_admission;
    return review?.orderId === String(this.order().order_id) ? review : {};
  },
  admissionSummary() {
    if (!this.order().order_id) return '';
    const { status, error } = this.admission();
    if (appsmith.store.woo_admission_loading?.orderId === String(this.order().order_id)) {
      return 'Checking order admission…';
    }
    if (!status) return error || 'Refresh admission to see the earliest blocked prerequisite.';
    const label = value => String(value || 'pending').replace(/[_:]/g, ' ');
    const reservation = status.inventory?.reservation_confirmed ? 'confirmed' : 'pending';
    const eligibility = status.fulfillment_prerequisites_verified ? 'prerequisites verified' : 'held for review';
    return `Next step: ${label(status.next_step)} · Stage: ${label(status.admission_stage)}\nTax: ${label(status.tax_evidence)} · Payment: ${label(status.payment_evidence)} · Reservation: ${reservation} · Fulfillment: ${eligibility}`;
  },
  async refreshAdmission() {
    const orderId = String(this.order().order_id || '');
    if (!/^[1-9][0-9]{0,18}$/.test(orderId)) return;
    const token = Date.now().toString(36) + '-' + Math.random().toString(36).slice(2, 8);
    await storeValue('woo_admission_loading', {orderId, token}, false);
    try {
      const status = await apiWooAdmission.run({orderId});
      if (appsmith.store.woo_admission_loading?.token !== token) return;
      if (!status?.admission_stage) throw new Error('Missing admission response');
      if (String(this.order().order_id) === orderId) await storeValue('woo_admission', {orderId, status}, false);
    } catch (error) {
      if (appsmith.store.woo_admission_loading?.token === token && String(this.order().order_id) === orderId) {
        const accessIssue = /unauthorized|forbidden|\b(401|403)\b/i.test(error?.message || String(error));
        await storeValue('woo_admission', {
          orderId,
          error: accessIssue
            ? 'Admission access failed. Ask the Appsmith administrator to verify the admission datasource and operator access.'
            : 'Admission backend unavailable. Refresh admission. Ask the administrator to check the admission datasource if it persists.'
        }, false);
      }
    } finally {
      if (appsmith.store.woo_admission_loading?.token === token) {
        await removeValue('woo_admission_loading');
      }
    }
  },
  async retryAdmission() {
    const { orderId, status } = this.admission();
    const eventId = status?.safe_retry_event_id || '';
    if (!/^[1-9][0-9]{0,18}$/.test(orderId || '') || !/^[a-f0-9]{64}$/.test(eventId)) return;
    try {
      await apiWooAdmissionRetry.run({orderId, eventId});
      showAlert('The existing receipt was queued for the admission worker.', 'success');
    } catch {
      showAlert('The receipt could not be queued. Check the refreshed admission status.', 'warning');
    }
    if (String(this.order().order_id) === orderId) await this.refreshAdmission();
  },
  openAdmissionDocument(key) {
    const url = this.admission().status?.erp_documents?.[key];
    if (url?.startsWith('https://erp.danks.store/app/')) return navigateTo(url, {}, 'NEW_WINDOW');
  },
  lines() {
    return (this.order().lines || []).map(line => ({
      ...line,
      assigned: (this.order().assigned_units || []).filter(u => String(u.line_id) === String(line.line_id)).length,
      remaining: Math.max(0, Number(line.quantity) - (this.order().assigned_units || []).filter(u => String(u.line_id) === String(line.line_id)).length)
    }));
  },
  assigned() {
    const order = this.order();
    return (order.assigned_units || [])
      .filter(unit => !appsmith.store.woo_line_id || String(unit.line_id) === String(appsmith.store.woo_line_id))
      .map(unit => {
        const line = (order.lines || []).find(line => String(line.line_id) === String(unit.line_id));
        return {
          ...unit,
          name: line?.name || unit.name,
          strain: unit.strain || unit.species_strain || '—',
          size: unit.size || '—'
        };
      });
  },
  canAssign() { return !!this.order().confirmed && this.line().remaining > 0 && !appsmith.store.woo_busy && !this.order().review_required; },
  progress() {
    if (!this.order().order_id) return 'Choose a Woo order above.';
    const remaining = this.lines().reduce((n, l) => n + l.remaining, 0);
    if (!this.order().confirmed && this.admission().status?.next_step &&
        !this.admission().status.fulfillment_prerequisites_verified) {
      return 'Admission is pending. Review the next step below before assigning products.';
    }
    if (!this.order().confirmed && this.admission().error) return this.admission().error;
    if (this.order().review_reasons?.includes('No matching MP intake order')) {
      return 'Order intake review: No matching MP intake order. Refresh admission to check intake before reviewing mappings.';
    }
    if (this.order().review_required) return `Order intake review: ${(this.order().review_reasons || ['Woo order differs from the MP ledger']).join('; ')}. Correct or reconcile intake before assigning.`;
    if (!this.order().confirmed) return 'Payment/accounting review pending. Product assignment is unavailable.';
    if (!this.lines().length) return 'This order has no purchased items in the Woo response. Check the workflow order fields and reload.';
    return remaining ? `${remaining} unit(s) remaining. Select an ordered item, then scan or search matching inventory.` : 'All products assigned in MP. Ready for shipping, pickup or local delivery; carrier handoff is separate.';
  },
  async loadOrders() {
    if (appsmith.store.woo_busy) return;
    const response = await apiWooOrders.run();
    if (!Array.isArray(response?.orders)) throw new Error('Woo order list did not return orders.');
    await storeValue('woo_search_token', '', false);
    await storeValue('woo_orders', response.orders);
    if (response.truncated) showAlert('Showing the newest 100 Woo orders. Older orders remain accessible in WordPress.', 'info');
    const selected = response.orders.find(r => String(r.order_id) === String(this.order().order_id));
    await storeValue('woo_order', selected || {});
    if (!selected || !(selected.lines || []).some(l => String(l.line_id) === String(appsmith.store.woo_line_id))) await storeValue('woo_line_id', '');
    await storeValue('woo_search_token', '', false);
    await storeValue('woo_candidates', []);
    return response;
  },
  async selectOrder(row) {
    if (appsmith.store.woo_busy) return;
    // Table selectedRow may omit nested line items; always resolve the complete record.
    const selected = this.orders().find(r => String(r.order_id) === String(row?.order_id));
    await storeValue('woo_order', selected || {});
    await storeValue('woo_line_id', '');
    await storeValue('woo_candidates', []);
    await resetWidget('inpWooScan', true);
    await resetWidget('tblWooLines', true);
    await resetWidget('selWooMethod', true);
    if (selected?.order_id && !selected.confirmed) await this.refreshAdmission();
  },
  async selectLine(row) {
    if (appsmith.store.woo_busy) return;
    await storeValue('woo_search_token', '', false);
    await storeValue('woo_line_id', String(row?.line_id || ''));
    await resetWidget('inpWooScan', true);
    return this.search('');
  },
  inventoryDiagnostic(detail) {
    const guidance = {
      unit_missing: 'No Product or Lot has that exact ID.',
      reservation_pending: 'Check admission and the remaining reservation for this purchased line.',
      order_review: 'Review the order status or refund before assigning.',
      mapping_review: 'Review this listing in Inventory & Commerce Mapping.',
      shipped: 'This unit was shipped. Choose another eligible unit.',
      picked: 'This unit is already picked or assigned. Choose another eligible unit.',
      retired: 'This Lot is retired. Choose another eligible unit.',
      expired: 'This unit is expired. Choose another eligible unit.',
      location: 'The storage location is ineligible. Check the Product or Lot record.',
      item: 'The unit is a different item from the purchased listing.',
      strain: 'The unit strain differs from the purchased listing.',
      eligible: 'This unit matches the reserved pool. Refine the search if its result was outside the first page.',
      pool: 'This unit matches a different inventory pool. Review the purchased listing in Inventory & Commerce Mapping.',
      ambiguous_pool: 'Multiple inventory specifications claim this unit. Review the mapping before assigning.',
      size: 'The Lot size differs from the purchased listing.',
      pool_spec: 'The unit is outside the reserved pool specification. Review package size, recipe, Lot stage and pool configuration.',
    };
    return [detail.code, detail.size, detail.weight, detail.location, guidance[detail.reason]].filter(Boolean).join(' · ');
  },
  async search(query) {
    if (!this.canAssign()) { await storeValue('woo_candidates', []); return; }
    const orderId = this.order().order_id, lineId = this.line().line_id;
    const term = String(query ?? inpWooScan.text ?? '').trim();
    const token = Date.now().toString(36) + Math.random().toString(36);
    await storeValue('woo_search_token', token, false);
    const rows = await qWooInventorySearch.run({external_order_id: String(orderId), line_id: String(lineId), query: term});
    if (appsmith.store.woo_search_token !== token) return;
    const response = typeof rows?.[0]?.result === 'string' ? JSON.parse(rows[0].result) : rows?.[0]?.result;
    if (String(this.order().order_id) !== String(orderId) || String(this.line().line_id) !== String(lineId)) return;
    if (response?.ok !== true) throw new Error('Could not search eligible inventory.');
    await storeValue('woo_candidates', response.products || []);
    if (response.diagnostic) showAlert(this.inventoryDiagnostic(response.diagnostic), 'info');
    else if (!response.products?.length) {
      showAlert('No eligible matches. Search for the exact Product or Lot ID to check why a unit is missing.', 'info');
    }
    await resetWidget('tblWooCandidates', true);
    if (response.has_more) showAlert('Showing 50 matches. Enter more of the product number or name.', 'info');
    return response;
  },
  parseCode(value) {
    const code = decodeURIComponent(String(value || '').trim()).match(/(?:PROD|LOT)-[A-Za-z0-9-]+/);
    if (!code) throw new Error('Scan a Product or whole Lot QR, or select a matching search result.');
    return code[0];
  },
  async scan(value) {
    if (!this.canAssign()) return showAlert('Select an order and an item with remaining units first.', 'warning');
    return this.assign(this.parseCode(value));
  },
  async assign(code) {
    if (!this.canAssign()) return;
    const order = this.order(), line = this.line();
    const productCode = this.parseCode(code || tblWooCandidates.selectedRow?.product_code);
    const method = selWooMethod.selectedOptionValue;
    if (!['shipping', 'pickup', 'local_delivery'].includes(method)) throw new Error('Select the delivery method.');
    await storeValue('woo_search_token', '', false);
    await storeValue('woo_busy', true);
    try {
      const rows = await qWooAssign.run({
        external_order_id: String(order.order_id), line_id: String(line.line_id), product_code: productCode, method,
        operator: appsmith.user.email || appsmith.user.name || ''
      });
      const response = typeof rows?.[0]?.result === 'string' ? JSON.parse(rows[0].result) : rows?.[0]?.result;
      if (response?.ok !== true) throw new Error(response?.error || 'Assignment did not return a receipt. Refresh before retrying.');
      // Reload while keeping the same order and purchased line selected.
      const list = await apiWooOrders.run();
      if (!Array.isArray(list?.orders)) throw new Error('Assignment saved; refresh the order list before scanning again.');
      await storeValue('woo_orders', list.orders);
      await storeValue('woo_order', list.orders.find(r => String(r.order_id) === String(order.order_id)) || {});
      await storeValue('woo_candidates', []);
      await resetWidget('inpWooScan', true);
      showAlert(`${productCode} assigned. MP stock updated; delivery remains separate.`, 'success');
      return response;
    } finally { await storeValue('woo_busy', false); }
  },
  openOrder: async function () {
    const o = this.order();
    if (!o.order_id || !o.assigned_units?.length) return showAlert('Assign at least one product first.', 'warning');
    await storeValue('shipping_context', {site_key: o.site_key, order_id: String(o.order_id), method: o.delivery_method || 'shipping', order: o}, false);
    const rows = await qFulfillmentStage.run();
    const r = typeof rows?.[0]?.result === 'string' ? JSON.parse(rows[0].result) : rows?.[0]?.result;
    const boxes = r?.boxes || [];
    const pending = boxes.filter(b => !b.handover_at);
    const unboxed = (r?.assignments || []).some(u => !u.box_id);
    const page = unboxed ? 'Shipment Preparation'
      : boxes.length && !pending.length ? 'Delivery and Completion'
        : pending.some(b => b.method === 'shipping' && (b.postage === 'manual' || (b.postage === 'purchased' && b.print_state === 'confirmed'))) ? 'Carrier Pickup'
          : pending.some(b => b.method !== 'shipping' && b.preparation === 'ready') ? 'Delivery and Completion'
            : 'Shipment Preparation';
    return navigateTo(page, {}, 'SAME_WINDOW');
  }
};
