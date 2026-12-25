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
  hasGenuineReviewMismatch() {
    const order = this.order();
    if (!order.review_required) return false;
    const reasons = order.review_reasons || [];
    if (!reasons.length) return true;
    return reasons.some(reason => reason !== 'No matching MP intake order');
  },
  isAwaitingOrderIntakeReason() {
    const order = this.order();
    const reasons = order.review_reasons || [];
    return !!order.review_required && reasons.length > 0 && reasons.every(reason => reason === 'No matching MP intake order');
  },
  operationalState() {
    const order = this.order();
    if (!order.order_id) return '';
    const review = this.admission();
    if (review.error) return 'status_unavailable';
    const status = review.status;
    if (status) {
      if (status.operational_state === 'awaiting_order_intake' || status.admission_stage === 'awaiting_order_intake' || status.next_step === 'await_order_intake') {
        return 'awaiting_order_intake';
      }
      if (status.operational_state === 'decision_required') return 'decision_required';
      if (status.operational_state === 'administrator_review_required') return 'administrator_review_required';
      if (status.operational_state === 'automatic_retry_pending') return 'automatic_retry_pending';
      if (status.operational_state === 'processing' || status.operational_state === 'processing_order_intake') {
        return 'processing_order_intake';
      }
      if (status.operational_state === 'ready_for_fulfillment' || status.fulfillment_prerequisites_verified) {
        return this.hasGenuineReviewMismatch() ? 'administrator_review_required' : 'ready_for_fulfillment';
      }
      if (status.delivery === 'leased' || status.next_step === 'await_completed_checkout') {
        return 'processing_order_intake';
      }
      if (status.safe_retry_event_id) return 'automatic_retry_pending';
      if (status.delivery === 'pending') return 'processing_order_intake';
      return 'administrator_review_required';
    }
    if (this.hasGenuineReviewMismatch()) return 'administrator_review_required';
    if (order.confirmed) return 'ready_for_fulfillment';
    if (review.awaitingReceipt || this.isAwaitingOrderIntakeReason()) return 'awaiting_order_intake';
    return 'processing_order_intake';
  },
  operationalLabel() {
    const labels = {
      awaiting_order_intake: 'Awaiting order intake',
      processing_order_intake: 'Processing order intake',
      automatic_retry_pending: 'Processing order intake',
      ready_for_fulfillment: 'Ready for fulfillment',
      decision_required: 'Operator decision required',
      administrator_review_required: 'Administrator review required',
      status_unavailable: 'Status unavailable'
    };
    return labels[this.operationalState()] || 'Awaiting order intake';
  },
  isNonTerminalIntakeState(state) {
    const op = state || this.operationalState();
    return (
      op === 'awaiting_order_intake' ||
      op === 'processing_order_intake' ||
      op === 'automatic_retry_pending' ||
      (op === 'ready_for_fulfillment' && !this.order().confirmed && !this.hasGenuineReviewMismatch())
    );
  },
  nextAdmissionToken() {
    const seq = Number(appsmith.store.woo_admission_seq || 0) + 1;
    return { seq, token: `${seq}-${Date.now().toString(36)}` };
  },
  isCurrentAdmissionRequest(token, orderId) {
    return appsmith.store.woo_admission_token === token && String(this.order().order_id || '') === String(orderId);
  },
  async stopAdmissionPolling() {
    if (typeof clearInterval === 'function') {
      try { clearInterval('woo-admission-poll'); } catch {}
    }
    if (typeof removeValue === 'function') {
      await removeValue('woo_admission_poll');
    } else {
      await storeValue('woo_admission_poll', null, false);
    }
  },
  async startAdmissionPolling() {
    const orderId = String(this.order().order_id || '');
    if (!/^[1-9][0-9]{0,18}$/.test(orderId) || !this.isNonTerminalIntakeState()) {
      return this.stopAdmissionPolling();
    }
    const deadline = Date.now() + 60000;
    await storeValue('woo_admission_poll', { orderId, deadline }, false);
    if (typeof clearInterval === 'function') {
      try { clearInterval('woo-admission-poll'); } catch {}
    }
    if (typeof setInterval === 'function') {
      setInterval(() => this.pollAdmission(), 6000, 'woo-admission-poll');
    }
  },
  async pollAdmission() {
    const state = appsmith.store.woo_admission_poll;
    const orderId = String(this.order().order_id || '');
    if (!state || state.orderId !== orderId || Date.now() >= state.deadline || !this.isNonTerminalIntakeState()) {
      return this.stopAdmissionPolling();
    }
    if (appsmith.store.woo_busy || appsmith.store.woo_decision_busy) return;
    if (appsmith.store.woo_admission_loading?.orderId === orderId) return;
    try {
      await this.fetchAdmissionAndOrders({ silent: true });
    } catch {
      return this.stopAdmissionPolling();
    }
    const after = appsmith.store.woo_admission_poll;
    if (!after || after.orderId !== orderId || Date.now() >= after.deadline || String(this.order().order_id || '') !== orderId || !this.isNonTerminalIntakeState()) {
      return this.stopAdmissionPolling();
    }
  },
  admissionSummary() {
    if (!this.order().order_id) return '';
    const { status, error, refreshedAt } = this.admission();
    const loading = appsmith.store.woo_admission_loading;
    if (loading?.orderId === String(this.order().order_id) && !loading?.silent) {
      return 'Checking order admission…';
    }
    const stateLabel = this.operationalLabel();
    const updatedLine = refreshedAt ? `Last refreshed: ${this.formatLocalTime(refreshedAt)}` : '';
    if (error) {
      return [`Status: ${stateLabel} — ${error}`, updatedLine].filter(Boolean).join('\n');
    }
    if (!status) {
      const op = this.operationalState();
      const headline = op === 'awaiting_order_intake'
        ? 'Authenticated order receipt has not reached MushroomProcess yet.'
        : op === 'processing_order_intake'
          ? 'Order intake and inventory reservation are being processed in the background.'
          : op === 'administrator_review_required'
            ? ((this.order().review_reasons || ['Woo order differs from the MP ledger']).filter(r => r !== 'No matching MP intake order').join('; ') || 'Woo order differs from the MP ledger')
            : op === 'ready_for_fulfillment'
              ? 'Order intake and inventory reservation are confirmed.'
              : 'Refresh admission to inspect order readiness and any required business decision.';
      return [`Status: ${stateLabel} — ${headline}`, updatedLine].filter(Boolean).join('\n');
    }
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
    return [`Status: ${stateLabel} — ${headline}`, moneyLine, detailLine, updatedLine].filter(Boolean).join('\n');
  },
  admissionHeadline() {
    return this.admissionSummary().split('\n')[0];
  },
  assignTitle() {
    const line = this.line();
    return line.line_id ? `3. Assign physical inventory: ${line.name || 'selected item'} · ${line.remaining} of ${line.quantity} remaining`
      : '3. Assign physical inventory';
  },
  // The customer emails WooCommerce recorded for this order. Read only; the notification worker sends them.
  customerUpdates() {
    const order = this.order();
    if (!order.order_id || !Array.isArray(order.customer_updates)) return '';
    const names = {preparing: 'Preparing order', packaged: 'Packed', ready_for_pickup: 'Ready for shipment',
      ready_for_local_delivery: 'Ready for local delivery', ready_for_customer_pickup: 'Ready for customer pickup',
      carrier_handover: 'Shipped', local_delivery_started: 'Out for delivery', delivered: 'Delivered',
      local_delivery_completed: 'Delivered', customer_collected: 'Pickup completed'};
    const results = {sent: 'sent', failed: 'FAILED, retried automatically', sending: 'RESULT UNKNOWN, not repeated automatically'};
    const shown = order.customer_updates.filter(u => names[u.milestone]).map(u =>
      `${names[u.milestone]}: ${results[u.status] || (u.withheld ? 'no email, the step was already past' : 'recorded, no email')} (${this.formatLocalTime(u.at)})`);
    const first = (order.assigned_units || []).map(u => Date.parse(u.assigned_at)).filter(Number.isFinite).sort((a, b) => a - b)[0];
    if (!shown.length && first && order.status === 'processing' && Date.now() - first > 15 * 60000) {
      // Neutral: this page cannot see whether customer emails are switched on or whether the order is older than their start.
      return 'No customer email is recorded, although preparation started ' + this.formatLocalTime(new Date(first).toISOString()) +
        '. If customer emails are switched on, ask the administrator to check the customer notification service.';
    }
    return 'Customer emails after the order confirmation: ' + (shown.join(' · ') ||
      (order.status === 'processing' ? 'none yet. The first is sent after a unit is assigned.' : 'none recorded.'));
  },
  cash() {
    const saved = appsmith.store.woo_cash;
    return saved?.orderId === String(this.order().order_id) ? saved.state : null;
  },
  cashDue() { return Number(this.cash()?.amount_due || 0) > 0 && this.cash().status === 'processing'; },
  cashSummary() {
    const cash = this.cash();
    if (!cash) return '';
    const receipt = cash.receipt;
    if (receipt) {
      const posted = receipt.woo_acknowledged_at ? 'Recorded in ERPNext and WooCommerce.'
        : cash.status !== 'processing' && cash.status !== 'completed'
          ? 'The order is ' + cash.status + '. An administrator must settle this cash in ERPNext.'
          : receipt.last_error ? 'Posting to ERPNext or WooCommerce did not succeed yet and is retried automatically. Do not record the cash again.'
            : 'Posting to ERPNext and WooCommerce…';
      return `Cash received: $${receipt.amount} on ${this.formatLocalTime(receipt.received_at)}. ${posted}`;
    }
    if (cash.status !== 'processing') return `Cash order, not paid. The order is ${cash.status}.`;
    const next = cash.deferred
      ? 'It can be prepared now. Collect and record the full amount before you confirm delivery or collection.'
      : cash.preparation_released ? '' : 'Record the cash to release this order for preparation.';
    return `CASH DUE: $${cash.amount_due}. This order is not paid. ${next}`.trim();
  },
  canRecordCash() {
    return this.cashDue() && chkWooCashReceived.isChecked && !appsmith.store.woo_busy &&
      Number(inpWooCashAmount.text) === Number(this.cash().amount_due);
  },
  async loadCash() {
    const orderId = String(this.order().order_id || '');
    if (!/^[1-9][0-9]{0,18}$/.test(orderId) || typeof qWooCash === 'undefined') return;
    try {
      const rows = await qWooCash.run({ external_order_id: orderId });
      if (String(this.order().order_id || '') !== orderId) return;
      const value = rows?.[0]?.result;
      await storeValue('woo_cash', { orderId, state: (typeof value === 'string' ? JSON.parse(value) : value) || null }, false);
    } catch { if (String(this.order().order_id || '') === orderId) await storeValue('woo_cash', null, false); }
  },
  async recordCash() {
    if (!this.canRecordCash()) return showAlert('Count the cash, enter the full amount due and confirm that you received it.', 'warning');
    const orderId = String(this.order().order_id), amount = Number(this.cash().amount_due).toFixed(2);
    await storeValue('woo_busy', true);
    try {
      const rows = await qWooCashReceive.run({ external_order_id: orderId, amount, operator: appsmith.user.email || appsmith.user.name || '' });
      const result = typeof rows?.[0]?.result === 'string' ? JSON.parse(rows[0].result) : rows?.[0]?.result;
      if (result?.ok !== true) throw new Error('No receipt was returned.');
      showAlert(`Cash received for order #${orderId}: $${amount}. ERPNext and WooCommerce are updated automatically.`, 'success');
      await resetWidget('chkWooCashReceived', true);
      await resetWidget('inpWooCashAmount', true);
    } catch (error) {
      showAlert(`The cash receipt for order #${orderId} could not be confirmed. Refresh the order before you try again. ${error?.message || ''}`.trim(), 'error');
      throw error;
    } finally {
      await storeValue('woo_busy', false);
      await this.loadCash();
    }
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
            ? `Authorization: Authorized principal ${auth.actor} (${(auth.actor_roles || []).join(', ')}) — authorized.`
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
  async fetchAdmissionAndOrders(opts) {
    const orderId = String(this.order().order_id || '');
    if (!/^[1-9][0-9]{0,18}$/.test(orderId)) {
      await this.stopAdmissionPolling();
      return { completed: false, orderId, admissionStatus: null };
    }
    // Not awaited: a slow answer must not renew the token of an order that is no longer selected.
    const cashLoaded = this.loadCash();
    const silent = !!opts?.silent;
    const { seq, token } = this.nextAdmissionToken();
    await storeValue('woo_admission_seq', seq, false);
    await storeValue('woo_admission_token', token, false);
    await storeValue('woo_admission_loading', { orderId, token, silent }, false);

    let admissionStatus = null;
    let admissionPayload = null;
    try {
      try {
        if (typeof apiWooAdmission === 'undefined') throw new Error('Admission API unavailable');
        const status = await apiWooAdmission.run({ orderId });
        if (!this.isCurrentAdmissionRequest(token, orderId)) return { completed: false, orderId, admissionStatus: null };
        const refreshedAt = new Date().toISOString();
        if (status && (status.operational_state === 'awaiting_order_intake' || status.found === false || status.not_found === true)) {
          admissionStatus = status.admission_stage ? status : null;
          admissionPayload = { orderId, status: admissionStatus, awaitingReceipt: !admissionStatus, refreshedAt };
        } else if (!status?.admission_stage) {
          throw new Error('Missing admission response');
        } else {
          admissionStatus = status;
          admissionPayload = { orderId, status, refreshedAt };
        }
      } catch (error) {
        if (!this.isCurrentAdmissionRequest(token, orderId)) return { completed: false, orderId, admissionStatus: null };
        const refreshedAt = new Date().toISOString();
        const statusCode = typeof apiWooAdmission !== 'undefined' ? String(apiWooAdmission?.responseMeta?.statusCode || '') : '';
        const respData = typeof apiWooAdmission !== 'undefined' ? apiWooAdmission?.data : null;
        const bodyDetail = typeof respData === 'string' ? respData : (respData ? JSON.stringify(respData) : '');
        const message = [String(error?.message || error || ''), statusCode, bodyDetail].filter(Boolean).join(' ');
        const accessIssue = /unauthorized|forbidden|\b(401|403)\b/i.test(message);
        const notFound = !accessIssue && /\b404\b|not[_\s-]?found|receipt[_\s-]?not[_\s-]?found/i.test(message);
        if (notFound) {
          admissionPayload = { orderId, status: null, awaitingReceipt: true, refreshedAt };
        } else {
          admissionPayload = {
            orderId,
            error: accessIssue
              ? 'Admission access failed. Ask the Appsmith administrator to verify the admission datasource and operator access.'
              : 'Admission backend unavailable. Refresh admission. Ask the administrator to check the admission datasource if it persists.',
            refreshedAt
          };
        }
      }

      if (!this.isCurrentAdmissionRequest(token, orderId)) return { completed: false, orderId, admissionStatus: null };

      let refreshedOrders = null;
      if (!appsmith.store.woo_busy && typeof apiWooOrders !== 'undefined') {
        try {
          const response = await apiWooOrders.run();
          if (!this.isCurrentAdmissionRequest(token, orderId)) return { completed: false, orderId, admissionStatus: null };
          if (Array.isArray(response?.orders)) {
            refreshedOrders = response.orders;
          }
        } catch {
          if (!this.isCurrentAdmissionRequest(token, orderId)) return { completed: false, orderId, admissionStatus: null };
        }
      }

      if (!this.isCurrentAdmissionRequest(token, orderId)) return { completed: false, orderId, admissionStatus: null };

      if (refreshedOrders) {
        await storeValue('woo_orders', refreshedOrders);
        const matched = refreshedOrders.find(r => String(r.order_id) === orderId);
        if (matched) {
          await storeValue('woo_order', matched);
          const currentLineId = String(appsmith.store.woo_line_id || '');
          if (currentLineId && !(matched.lines || []).some(l => String(l.line_id) === currentLineId)) {
            await storeValue('woo_line_id', '');
            await storeValue('woo_candidates', []);
          }
        }
      }

      if (!this.isCurrentAdmissionRequest(token, orderId)) return { completed: false, orderId, admissionStatus: null };
      await storeValue('woo_admission', admissionPayload, false);
      await cashLoaded;
      return { completed: true, orderId, admissionStatus };
    } finally {
      if (appsmith.store.woo_admission_loading?.token === token) {
        if (typeof removeValue === 'function') {
          await removeValue('woo_admission_loading');
        } else {
          await storeValue('woo_admission_loading', null, false);
        }
      }
    }
  },
  async refreshAdmission(opts) {
    const result = await this.fetchAdmissionAndOrders(opts);
    if (!result?.completed) return;
    if (this.isNonTerminalIntakeState()) {
      if (opts?.fromPoll) {
        const poll = appsmith.store.woo_admission_poll;
        if (!poll || poll.orderId !== result.orderId || Date.now() >= poll.deadline) {
          await this.stopAdmissionPolling();
        }
      } else {
        await this.startAdmissionPolling();
      }
    } else {
      await this.stopAdmissionPolling();
      // The order was selected before its intake finished.
      if (opts?.fromPoll && !appsmith.store.woo_line_id) await this.selectOnlyOpenLine();
    }
    return result.admissionStatus;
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
    const reason = typeof inpWooDecisionReason !== 'undefined' ? String(inpWooDecisionReason?.text || '').trim() : '';
    const supportingReference = typeof inpWooDecisionRef !== 'undefined' ? String(inpWooDecisionRef?.text || '').trim() : '';
    if (!/^[1-9][0-9]{0,18}$/.test(orderId || '') || !/^[a-f0-9]{64}$/.test(eventId) || !revision || !opt) return;
    // Do not send browser-claimed actor or role identity; the operator API derives
    // the authorized principal strictly from its server-side datasource credential.
    const payload = {
      event_id: eventId,
      revision,
      commercial_sha256: identity.commercial_sha256 ?? null,
      decision: opt.decision,
      policy_id: opt.policy_id,
      policy_version: opt.policy_version,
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
        try { await resetWidget('chkWooCashReceived', true); } catch {}
    try { await resetWidget('inpWooCashAmount', true); } catch {}
    try { await resetWidget('inpWooDecisionReason', true); } catch {}
        try { await resetWidget('inpWooDecisionRef', true); } catch {}
      }
      if (String(this.order().order_id) === orderId) {
        await this.refreshAdmission();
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
  selectionChanged() {
    const id = typeof tblWooOrders !== 'undefined' && tblWooOrders.selectedRow?.order_id;
    return !!id && String(id) !== String(this.order().order_id);
  },
  canAssign() { return !this.selectionChanged() && !!this.order().confirmed && this.line().remaining > 0 && !appsmith.store.woo_busy && !this.order().review_required; },
  progress() {
    if (this.selectionChanged()) return 'Loaded order #' + this.order().order_id + ' differs from the highlighted row. Select the intended order again.';
    if (!this.order().order_id) return 'Choose a Woo order above.';
    const remaining = this.lines().reduce((n, l) => n + l.remaining, 0);
    const status = this.admission().status;
    const op = this.operationalState();
    if (this.hasGenuineReviewMismatch()) {
      const reasons = (this.order().review_reasons || ['Woo order differs from the MP ledger'])
        .filter(r => r !== 'No matching MP intake order');
      return `Administrator review required: ${(reasons.length ? reasons : ['Woo order differs from the MP ledger']).join('; ')}. Reconcile before assigning.`;
    }
    if (!this.order().confirmed) {
      if (op === 'status_unavailable') {
        return `Status unavailable: ${this.admission().error}`;
      }
      if (op === 'decision_required') {
        return `Operator decision required: ${status?.blocker?.question || 'Review the business decision below before assigning products.'}`;
      }
      if (op === 'administrator_review_required') {
        return `Administrator review required: ${status?.blocker?.explanation || status?.summary || 'Review details below.'}`;
      }
      if (op === 'automatic_retry_pending') {
        return 'Processing order intake: temporary error occurred; automatic retry is pending while existing holds and ERP documents are preserved.';
      }
      if (op === 'processing_order_intake') {
        return 'Processing order intake: automatic admission and inventory reservation are underway. Status refreshes automatically.';
      }
      if (op === 'awaiting_order_intake') {
        return 'Awaiting order intake: waiting for the authenticated WooCommerce order receipt to reach MushroomProcess. Status refreshes automatically or click Refresh admission.';
      }
      if (op === 'ready_for_fulfillment') {
        return 'Processing order intake: admission verified; refreshing order assignment eligibility.';
      }
      return 'Awaiting order intake: waiting for confirmed admission and inventory reservation before assigning products.';
    }
    if (!this.lines().length) return 'This order has no purchased items in the Woo response. Check the workflow order fields and reload.';
    return remaining ? `${remaining} unit(s) remaining. Select an ordered item, then scan or search matching inventory.` : 'All products assigned in MP. ' + ({pickup: 'Next: pack the order for customer pickup.', local_delivery: 'Next: pack the order for local delivery.'}[this.order().delivery_method] || 'Next: pack the order for shipping.');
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
    if (!selected) await this.stopAdmissionPolling();
    if (!selected || !(selected.lines || []).some(l => String(l.line_id) === String(appsmith.store.woo_line_id))) await storeValue('woo_line_id', '');
    await storeValue('woo_search_token', '', false);
    await storeValue('woo_candidates', []);
    return response;
  },
  async selectOrder(row) {
    if (appsmith.store.woo_busy) return;
    await this.stopAdmissionPolling();
    const { seq, token } = this.nextAdmissionToken();
    await storeValue('woo_admission_seq', seq, false);
    await storeValue('woo_admission_token', token, false);
    // Table selectedRow may omit nested line items; always resolve the complete record by stable order_id.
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
    if (selected?.order_id && this.isCurrentAdmissionRequest(token, selected.order_id)) {
      await this.refreshAdmission();
      if (String(this.order().order_id) === String(selected.order_id)) await this.selectOnlyOpenLine();
    }
  },
  // One open item leaves nothing to choose.
  async selectOnlyOpenLine() {
    const open = this.lines().filter(line => line.remaining > 0);
    const eligible = !!this.order().confirmed && !this.order().review_required;
    if (!eligible || open.length !== 1) return;
    await storeValue('woo_line_id', String(open[0].line_id));
    try { await this.search(''); } catch { showAlert('Matching stock could not be loaded. Scanning still works; use Search matching stock to try again.', 'warning'); }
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
  codeIn(value) {
    let text = String(value || '').trim();
    try { text = decodeURIComponent(text); } catch { /* not a link: use the text as scanned */ }
    return text.match(/(?:PROD|LOT)-[A-Za-z0-9-]+/)?.[0] || '';
  },
  parseCode(value) {
    const code = this.codeIn(value);
    if (!code) throw new Error('Scan a Product or whole Lot QR, or select a matching search result.');
    return code;
  },
  // The result of the last scan stays on the page; an alert alone is easily missed while packing.
  async scanResult(ok, message) {
    await storeValue('woo_scan_result', {order_id: String(this.order().order_id || ''), ok, message, at: new Date().toISOString()}, false);
    showAlert(message, ok ? 'success' : 'warning');
    return undefined;
  },
  scanStatus() {
    const last = appsmith.store.woo_scan_result;
    if (!last || last.order_id !== String(this.order().order_id || '')) return '';
    return `${last.ok ? 'Last scan' : last.ok === null ? 'NOT VERIFIED' : 'NOT ASSIGNED'} (${this.formatLocalTime(last.at)}): ${last.message}`;
  },
  async scan(value) {
    if (appsmith.store.woo_busy) return this.scanResult(false, 'The previous unit is still being assigned. Scan again in a moment.');
    const code = this.codeIn(value);
    if (!code) {
      return this.scanResult(false, String(value || '').trim()
        ? 'This is not a Product or Lot QR code. Scan the label on the unit, or search for its number.'
        : 'Nothing was read. Hold the QR code steady and scan again.');
    }
    const has = order => (order?.assigned_units || []).some(unit => unit.code === code);
    if (has(this.order())) return this.scanResult(true, `${code} is already assigned to this order. Nothing was changed.`);
    if (!this.canAssign()) return this.scanResult(false, 'Select an order and an item with remaining units first.');
    let found;
    const orderId = String(this.order().order_id), lineId = String(this.line().line_id);
    try {
      const rows = await qWooInventorySearch.run({external_order_id: orderId, line_id: lineId, query: code});
      found = typeof rows?.[0]?.result === 'string' ? JSON.parse(rows[0].result) : rows?.[0]?.result;
      if (found?.ok !== true) throw new Error('No search result');
    } catch {
      return this.scanResult(false, `${code} could not be checked. Nothing was changed; scan it again.`);
    }
    if (String(this.order().order_id) !== orderId || String(this.line().line_id) !== lineId) {
      return this.scanResult(false, `The selected order or item changed while ${code} was checked. Nothing was changed; scan it again.`);
    }
    if (found.diagnostic?.reason === 'picked') {
      // The unit may belong to this order, when an earlier assignment was saved but the page could not be reloaded.
      let fresh;
      try { fresh = await apiWooOrders.run(); } catch { /* handled below */ }
      const current = Array.isArray(fresh?.orders) && fresh.orders.find(r => String(r.order_id) === orderId);
      if (!current) return this.scanResult(false, `${code} is already assigned, perhaps to this order. Refresh orders and check the assigned units.`);
      if (has(current) && String(this.order().order_id) === orderId) {
        await storeValue('woo_orders', fresh.orders);
        await storeValue('woo_order', current);
        await this.scanResult(true, `${code} is already assigned to this order. ${this.line().remaining || 0} more needed for this item.`);
        if (!this.line().remaining) await this.selectOnlyOpenLine();
        return;
      }
    }
    if (!(found.products || []).some(unit => unit.product_code === code)) {
      return this.scanResult(false, found.diagnostic ? this.inventoryDiagnostic(found.diagnostic)
        : `${code} does not match "${this.line().name || 'the selected item'}". Select the item it belongs to, or scan another unit.`);
    }
    return this.assign(code);
  },
  async assign(code) {
    if (!this.canAssign()) return showAlert('Select a confirmed order and a line with remaining units.', 'warning');
    const order = this.order(), line = this.line();
    const productCode = this.parseCode(code || tblWooCandidates.selectedRow?.product_code);
    if (!productCode) return showAlert('Scan a product QR code or select available stock.', 'warning');
    const method = selWooMethod.selectedOptionValue;
    if (!['shipping', 'pickup', 'local_delivery'].includes(method)) throw new Error('Select the delivery method.');
    await storeValue('woo_search_token', '', false);
    await storeValue('woo_busy', true);
    let response;
    try {
      const rows = await qWooAssign.run({
        external_order_id: String(order.order_id), line_id: String(line.line_id), product_code: productCode, method,
        operator: appsmith.user.email || appsmith.user.name || ''
      });
      response = typeof rows?.[0]?.result === 'string' ? JSON.parse(rows[0].result) : rows?.[0]?.result;
      if (response?.ok !== true) throw new Error(response?.error || 'Assignment did not return a receipt. Refresh before retrying.');
      // Reload while keeping the same order and purchased line selected.
      const list = await apiWooOrders.run();
      if (!Array.isArray(list?.orders)) throw new Error('Assignment saved; refresh the order list before scanning again.');
      await storeValue('woo_orders', list.orders);
      await storeValue('woo_order', list.orders.find(r => String(r.order_id) === String(order.order_id)) || {});
      await storeValue('woo_candidates', []);
      await resetWidget('inpWooScan', true);
      await this.scanResult(true, `${productCode} assigned. ${this.line().remaining || 0} more needed for this item.`);
    } catch (error) {
      await storeValue('woo_scan_result', {order_id: String(order.order_id), ok: null, at: new Date().toISOString(),
        message: `${productCode}: the unit may be assigned. Refresh orders and check the assigned units before scanning again.`}, false);
      showAlert('Assignment could not be verified. Refresh order #' + order.order_id +
        ' and check assigned units, item and stock availability before rescanning.', 'error');
      throw error;
    } finally { await storeValue('woo_busy', false); }
    if (!this.line().remaining) await this.selectOnlyOpenLine();
    return response;
  },
  openOrder: async function () {
    if (this.selectionChanged()) return showAlert('Select the intended order again.', 'warning');
    const o = this.order();
    if (!o.order_id || !o.assigned_units?.length) return showAlert('Assign at least one product first.', 'warning');
    await this.stopAdmissionPolling();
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
