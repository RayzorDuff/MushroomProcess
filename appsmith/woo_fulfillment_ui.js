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
  operationalState() {
    const status = this.admission().status;
    if (!status) return this.order().confirmed ? 'ready_for_fulfillment' : '';
    if (status.operational_state) return status.operational_state;
    if (status.fulfillment_prerequisites_verified) return 'ready_for_fulfillment';
    if (status.delivery === 'leased' || status.next_step === 'await_completed_checkout') return 'processing';
    if (status.safe_retry_event_id) return 'automatic_retry_pending';
    return 'administrator_review_required';
  },
  operationalLabel() {
    const status = this.admission().status;
    if (status?.operational_label) return status.operational_label;
    const labels = {
      processing: 'Processing',
      decision_required: 'Decision required',
      ready_for_fulfillment: 'Ready for fulfillment',
      automatic_retry_pending: 'Automatic retry pending',
      administrator_review_required: 'Administrator review required'
    };
    return labels[this.operationalState()] || 'Checking status';
  },
  admissionSummary() {
    if (!this.order().order_id) return '';
    const { status, error } = this.admission();
    if (appsmith.store.woo_admission_loading?.orderId === String(this.order().order_id)) {
      return 'Checking order admission…';
    }
    if (!status) return error || 'Refresh admission to inspect order readiness and any required business decision.';
    const stateLabel = this.operationalLabel();
    const headline = status.summary || `Next step: ${String(status.next_step || 'pending').replace(/[_:]/g, ' ')}`;
    const amt = status.amounts;
    const moneyLine = amt
      ? `Amounts (${amt.currency || 'USD'}): Subtotal $${amt.subtotal} · Discount -$${amt.discount_total}${amt.coupon_codes?.length ? ` (${amt.coupon_codes.join(', ')})` : ''} · Shipping $${amt.shipping_total} · Tax $${amt.tax_total} · Total $${amt.total}`
      : '';
    const reservation = status.inventory?.reservation_confirmed ? 'confirmed' : 'pending';
    const so = status.erp_links?.sales_order ? 'linked' : 'pending';
    const si = status.erp_links?.sales_invoice ? 'linked' : 'pending';
    const pe = status.erp_links?.payment_entry
      ? 'linked'
      : (amt && Number(amt.total) === 0 ? 'none (zero balance)' : 'pending');
    const detailLine = `Reservation: ${reservation} · Sales Order: ${so} · Sales Invoice: ${si} · Payment Entry: ${pe}`;
    return [`Status: ${stateLabel} — ${headline}`, moneyLine, detailLine].filter(Boolean).join('\n');
  },
  showDecisionPanel() {
    if (!this.order().order_id) return false;
    const status = this.admission().status;
    if (!status) return false;
    return (
      status.operational_state === 'decision_required' ||
      !!status.active_decision ||
      status.blocker?.category === 'administrator_review' ||
      status.blocker?.category === 'automatic_retry'
    );
  },
  hasActionableDecision() {
    const status = this.admission().status;
    return status?.operational_state === 'decision_required' &&
      Array.isArray(status?.blocker?.allowed_decisions) &&
      status.blocker.allowed_decisions.length > 0;
  },
  decisionOptions() {
    if (!this.hasActionableDecision()) return [];
    return (this.admission().status?.blocker?.allowed_decisions || []).map(opt => ({
      label: opt.actor_authorized ? opt.label : `${opt.label} (authority required)`,
      value: opt.decision
    }));
  },
  defaultDecisionValue() {
    if (!this.hasActionableDecision()) return '';
    const allowed = this.admission().status?.blocker?.allowed_decisions || [];
    const preferred = allowed.find(opt => opt.actor_authorized) || allowed[0];
    return preferred?.decision || '';
  },
  selectedDecisionOption() {
    if (!this.hasActionableDecision()) return null;
    const allowed = this.admission().status?.blocker?.allowed_decisions || [];
    const chosen = typeof selWooDecision !== 'undefined' ? selWooDecision?.selectedOptionValue : '';
    return allowed.find(opt => opt.decision === chosen) || allowed.find(opt => opt.actor_authorized) || allowed[0] || null;
  },
  selectedDecisionTooltip() {
    const opt = this.selectedDecisionOption();
    if (opt?.tooltip) return opt.tooltip;
    const blocker = this.admission().status?.blocker;
    if (blocker?.next_action) return blocker.next_action;
    return 'Select an eligible operational decision to review its accounting consequences.';
  },
  decisionSubmitLabel() {
    if (appsmith.store.woo_decision_busy) return 'Submitting decision…';
    return this.selectedDecisionOption()?.label || 'Submit operational decision';
  },
  canSubmitDecision() {
    if (!this.hasActionableDecision() || appsmith.store.woo_decision_busy || appsmith.store.woo_busy) return false;
    const opt = this.selectedDecisionOption();
    if (!opt || opt.actor_authorized !== true) return false;
    const reason = typeof inpWooDecisionReason !== 'undefined' ? String(inpWooDecisionReason?.text || '').trim() : '';
    return reason.length >= 3;
  },
  decisionActionHint() {
    const status = this.admission().status;
    if (!status) return '';
    if (status.active_decision && !this.hasActionableDecision()) {
      const d = status.active_decision;
      return `Recorded decision: ${d.decision.replace(/_/g, ' ')} by ${d.actor} (${d.outcome}).`;
    }
    if (!this.hasActionableDecision()) {
      return status.blocker?.authorization?.denial_reason || status.blocker?.next_action || '';
    }
    const opt = this.selectedDecisionOption();
    if (!opt?.actor_authorized) {
      return status.blocker?.authorization?.denial_reason ||
        `Requires ${(opt?.required_roles || []).join(' or ')} delegated authority. Fulfillment staff can assign inventory once approved.`;
    }
    const reason = typeof inpWooDecisionReason !== 'undefined' ? String(inpWooDecisionReason?.text || '').trim() : '';
    if (reason.length < 3) {
      return 'Enter a brief reason (at least 3 characters) to record with this decision.';
    }
    return opt.confirm_text || 'Submitting records your decision and resumes automatic admission.';
  },
  decisionDetails() {
    const status = this.admission().status;
    if (!status) return '';
    const lines = [];
    const blocker = status.blocker;
    const active = status.active_decision;
    if (status.operational_state === 'decision_required' && blocker) {
      lines.push(`Question: ${blocker.question || blocker.title}`);
      if (blocker.explanation) lines.push(blocker.explanation);
      if (blocker.policy) {
        const p = blocker.policy;
        const limit = p.max_discount ? ` · Max discount $${p.max_discount}` : (p.max_shipping_variance ? ` · Max variance $${p.max_shipping_variance}` : '');
        lines.push(`Policy: ${p.policy_id} (v${p.version}) · Ref ${p.review_reference}${limit}`);
      }
      if (blocker.proposed_accounting_consequences?.length) {
        lines.push('Accounting effect: ' + blocker.proposed_accounting_consequences.join('; '));
      }
      if (blocker.required_evidence?.length) {
        lines.push('Required evidence: ' + blocker.required_evidence.join('; '));
      }
      if (blocker.authorization) {
        const auth = blocker.authorization;
        const rolesText = (auth.required_roles || []).join(', ') || 'delegated approver';
        lines.push(
          auth.actor_authorized
            ? `Authorization: Signed in as ${auth.actor} (${(auth.actor_roles || []).join(', ')}) — authorized.`
            : `Authorization required: ${rolesText}. ${auth.denial_reason || ''}`.trim()
        );
      }
    } else if (active) {
      lines.push(`Recorded decision: ${active.decision.replace(/_/g, ' ')} (${active.status} / ${active.outcome})`);
      lines.push(`Policy: ${active.policy_id} (v${active.policy_version}) · Ref ${active.policy_reference}`);
      lines.push(`Actor: ${active.actor} · Decided: ${this.formatLocalTime(active.decided_at)}`);
      if (active.reason) lines.push(`Reason: ${active.reason}${active.supporting_reference ? ` · Ref: ${active.supporting_reference}` : ''}`);
    } else if (blocker) {
      lines.push(`${blocker.title || this.operationalLabel()}`);
      if (blocker.explanation) lines.push(blocker.explanation);
      if (blocker.next_action) lines.push(`Next action: ${blocker.next_action}`);
      if (blocker.category === 'administrator_review') {
        lines.push('Guided approval is disabled for this exception to protect tax, payment, and inventory integrity.');
      }
    }
    return lines.join('\n');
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
      return status;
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
  async submitDecision() {
    if (!this.canSubmitDecision()) {
      showAlert(this.decisionActionHint() || 'Select an authorized decision and enter a brief reason first.', 'warning');
      return;
    }
    const { orderId, status } = this.admission();
    const opt = this.selectedDecisionOption();
    const identity = status?.order_identity || {};
    const eventId = identity.event_id || status?.event_id || '';
    const revision = Number(identity.revision ?? status?.revision ?? 0);
    const actor = String(appsmith.user?.email || '').trim().toLowerCase();
    const reason = typeof inpWooDecisionReason !== 'undefined' ? String(inpWooDecisionReason?.text || '').trim() : '';
    const supportingReference = typeof inpWooDecisionRef !== 'undefined' ? String(inpWooDecisionRef?.text || '').trim() : '';
    if (!/^[1-9][0-9]{0,18}$/.test(orderId || '') || !/^[a-f0-9]{64}$/.test(eventId) || !revision || !opt) return;
    if (!actor) {
      showAlert('A signed-in operator email is required to record an admission decision.', 'error');
      return;
    }
    const payload = {
      event_id: eventId,
      revision,
      commercial_sha256: identity.commercial_sha256 ?? null,
      decision: opt.decision,
      policy_id: opt.policy_id,
      policy_version: opt.policy_version,
      actor,
      reason,
      supporting_reference: supportingReference
    };
    await storeValue('woo_decision_busy', true, false);
    try {
      const result = await apiWooAdmissionDecision.run({orderId, payload});
      if (result?.idempotent) {
        showAlert('This decision was already recorded for the current order revision.', 'info');
      } else if (opt.decision === 'escalate_administrator') {
        showAlert('Order flagged for administrator review.', 'info');
      } else {
        showAlert('Decision recorded. Automatic admission is resuming in the background.', 'success');
      }
      if (typeof resetWidget === 'function') {
        try { await resetWidget('inpWooDecisionReason', true); } catch {}
        try { await resetWidget('inpWooDecisionRef', true); } catch {}
      }
      const refreshed = await this.refreshAdmission();
      if (refreshed?.fulfillment_prerequisites_verified && String(this.order().order_id) === orderId) {
        await this.loadOrders();
      }
      return result;
    } catch (error) {
      const msg = String(error?.message || error || '');
      if (/\b403\b|unauthorized_actor|forbidden/i.test(msg)) {
        showAlert('Approval denied: your account does not have delegated authority for this decision.', 'error');
      } else if (/\b409\b|stale_order_revision|stale_commercial_digest|conflict|already_admitted/i.test(msg)) {
        showAlert('This order changed or was already decided. Refreshing admission status.', 'warning');
      } else {
        showAlert('Could not record the admission decision. Refresh status before retrying.', 'error');
      }
      if (String(this.order().order_id) === orderId) await this.refreshAdmission();
    } finally {
      await storeValue('woo_decision_busy', false, false);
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
    const status = this.admission().status;
    if (!this.order().confirmed && status && !status.fulfillment_prerequisites_verified) {
      const op = this.operationalState();
      if (op === 'decision_required') {
        return `Decision required: ${status.blocker?.question || 'Review the business decision below before assigning products.'}`;
      }
      if (op === 'processing') {
        return 'Processing: automatic admission is running. Refresh in a moment if assignment is not yet unlocked.';
      }
      if (op === 'automatic_retry_pending') {
        return 'Automatic retry pending: a temporary error occurred. Existing holds and ERP documents are preserved.';
      }
      if (op === 'administrator_review_required') {
        return `Administrator review required: ${status.blocker?.explanation || status.summary || 'Review details below.'}`;
      }
      return 'Admission is pending. Review the status below before assigning products.';
    }
    if (!this.order().confirmed && this.admission().error) return this.admission().error;
    if (this.order().review_reasons?.includes('No matching MP intake order')) {
      return 'Order intake review: No matching MP intake order. Refresh admission below to inspect status or any required decision.';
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
    try { await resetWidget('inpWooDecisionReason', true); } catch {}
    try { await resetWidget('inpWooDecisionRef', true); } catch {}
    try { await resetWidget('selWooDecision', true); } catch {}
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
