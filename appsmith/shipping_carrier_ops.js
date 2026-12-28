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
        ' only · Use "Show facility queue for all orders" to view all packages awaiting carrier pickup across every order.';
    }
    return 'Scope: Facility queue (all orders on ' + context.site_key +
      ') · Showing all packages awaiting carrier pickup regardless of prior order selection.';
  },
  eligibleBulkBoxes() {
    return this.boxes('carrier').filter(box => !this.pickupIssue(box));
  },
  bulkSelectedIds() {
    const saved = appsmith.store.shipping_bulk_handover;
    if (saved?.scope !== this.scope() || !Array.isArray(saved.ids)) return [];
    const eligible = new Set(this.eligibleBulkBoxes().map(box => box.id));
    return saved.ids.filter(id => eligible.has(id));
  },
  async selectBulk(action, boxId) {
    if (appsmith.store.shipping_busy) return;
    const eligible = this.eligibleBulkBoxes().map(box => box.id);
    const current = this.bulkSelectedIds();
    let ids = current;
    if (action === 'clear') ids = [];
    else if (action === 'all') ids = eligible;
    else if (action === 'toggle') {
      if (!eligible.includes(boxId)) return;
      ids = current.includes(boxId) ? current.filter(id => id !== boxId) : [...current, boxId];
    }
    await storeValue('shipping_bulk_handover', {scope: this.scope(), ids}, false);
  },
  async pruneBulkSelection() {
    const saved = appsmith.store.shipping_bulk_handover;
    if (!saved) return;
    if (saved.scope !== this.scope()) {
      await removeValue('shipping_bulk_handover');
      return;
    }
    const eligible = new Set(this.eligibleBulkBoxes().map(box => box.id));
    const next = (saved.ids || []).filter(id => eligible.has(id));
    if (next.length !== (saved.ids || []).length) {
      await storeValue('shipping_bulk_handover', {scope: this.scope(), ids: next}, false);
    }
  },
  bulkSummary() {
    const eligible = this.eligibleBulkBoxes();
    const selectedIds = new Set(this.bulkSelectedIds());
    const selected = eligible.filter(box => selectedIds.has(box.id));
    const orders = [...new Set(selected.map(box => String(box.external_order_id || '')).filter(Boolean))];
    const last = appsmith.store.shipping_bulk_last_result;
    const parts = [
      selected.length + ' of ' + eligible.length + ' eligible box(es) selected for shared manual carrier custody' +
      (orders.length ? ' across ' + orders.length + ' order(s) (#' + orders.join(', #') + ')' : '') + '.'
    ];
    parts.push('Confirmed boxes move automatically to Delivery and Completion. Actual event time is stored separately from recorded-at time.');
    if (last?.message) parts.push('Last bulk result: ' + last.message);
    return parts.join('\n');
  },
  localDateTimeToIso(dateStr, timeStr, timeZone) {
    if (!/^\d{4}-\d{2}-\d{2}$/.test(dateStr || '')) return '';
    const match = /^(\d{1,2}):(\d{2})$/.exec(String(timeStr || '').trim());
    if (!match) return '';
    const hour = Number(match[1]), minute = Number(match[2]);
    if (hour < 0 || hour > 23 || minute < 0 || minute > 59) return '';
    const [year, month, day] = dateStr.split('-').map(Number);
    const check = new Date(Date.UTC(year, month - 1, day, hour, minute, 0));
    if (!Number.isFinite(check.getTime()) || check.toISOString().slice(0, 10) !== dateStr) return '';
    if (!timeZone || timeZone === 'UTC') {
      return `${dateStr}T${String(hour).padStart(2, '0')}:${String(minute).padStart(2, '0')}:00+00:00`;
    }
    // Compute exact offset for the target IANA zone at that wall-clock date/time.
    const fmt = new Intl.DateTimeFormat('en-US', {
      timeZone, year: 'numeric', month: '2-digit', day: '2-digit',
      hour: '2-digit', minute: '2-digit', second: '2-digit', hourCycle: 'h23'
    });
    const partsOf = d => Object.fromEntries(fmt.formatToParts(d).map(p => [p.type, p.value]));
    const approxUtc = Date.UTC(year, month - 1, day, hour, minute, 0);
    const p1 = partsOf(new Date(approxUtc));
    const asUtc1 = Date.UTC(Number(p1.year), Number(p1.month) - 1, Number(p1.day),
      Number(p1.hour), Number(p1.minute), Number(p1.second));
    let offsetMin = Math.round((asUtc1 - approxUtc) / 60000);
    const refinedUtc = approxUtc - offsetMin * 60000;
    const p2 = partsOf(new Date(refinedUtc));
    const asUtc2 = Date.UTC(Number(p2.year), Number(p2.month) - 1, Number(p2.day),
      Number(p2.hour), Number(p2.minute), Number(p2.second));
    offsetMin = Math.round((asUtc2 - refinedUtc) / 60000);
    const sign = offsetMin < 0 ? '-' : '+';
    const abs = Math.abs(offsetMin);
    const offStr = `${sign}${String(Math.floor(abs / 60)).padStart(2, '0')}:${String(abs % 60).padStart(2, '0')}`;
    return `${dateStr}T${String(hour).padStart(2, '0')}:${String(minute).padStart(2, '0')}:00${offStr}`;
  },
  bulkHandoverIssue() {
    const ids = this.bulkSelectedIds();
    if (!ids.length) return 'Select one or more eligible boxes in the table above.';
    const precision = (typeof selBulkPrecision !== 'undefined' && selBulkPrecision?.selectedOptionValue) || 'date_only';
    if (!['exact', 'date_only'].includes(precision)) return 'Choose exact date/time or date-only precision.';
    const rawDate = (typeof inpBulkDate !== 'undefined' && inpBulkDate?.formattedDate) || '';
    const parsed = new Date(rawDate);
    if (!/^\d{4}-\d{2}-\d{2}$/.test(rawDate) || !Number.isFinite(parsed.getTime()) ||
        parsed.toISOString().slice(0, 10) !== rawDate) {
      return 'Select a valid actual carrier pickup date.';
    }
    if (precision === 'exact') {
      const rawTime = (typeof inpBulkTime !== 'undefined' && inpBulkTime?.text) || '';
      const tz = (typeof selBulkTimezone !== 'undefined' && selBulkTimezone?.selectedOptionValue) || 'America/Denver';
      if (!this.localDateTimeToIso(rawDate, rawTime, tz)) {
        return 'Enter actual pickup time in 24-hour HH:MM format (for example, 15:13).';
      }
    }
    const source = (typeof selBulkSource !== 'undefined' && selBulkSource?.selectedOptionValue) || '';
    if (!['carrier_tracking', 'direct_observation', 'carrier_receipt', 'post_office_dropoff'].includes(source)) {
      return 'Select the carrier custody evidence source.';
    }
    return '';
  },
  async selectBox(row, stage) {
    // The rows stay valid during a background refresh, so only a running change stops a selection.
    if (appsmith.store.shipping_busy || !row?.id || !this.boxes(stage).some(box => box.id === row.id)) return;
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
      await this.pruneBulkSelection();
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
    if (box.cash && box.cash.collection !== 'collected') return 'This cash order is not paid. Record the cash in Product Fulfillment before the carrier takes it.';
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
    if (!this.boxes('carrier').length) {
      return 'No commercial carrier shipping boxes awaiting handover in this order or facility queue. Local delivery and customer pickup are managed in Delivery and Completion.';
    }
    if (!this.box().id) return 'Select a shipping box to check pickup eligibility, or select eligible boxes for bulk manual custody confirmation.';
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
    if (action === 'refresh') return context.site_key ? '' : 'Select an order in Product Fulfillment or click Show facility queue for all orders.';
    if (action === 'facility') return '';
    if (action === 'open_tracking') return this.trackingUrl(box) ? '' : 'Available once a carrier tracking number is recorded.';
    const error = appsmith.store.shipping_list_error;
    if (error?.scope === this.scope()) return error.message;
    if (!this.listRows()?.length) return 'Refresh package states before continuing.';
    if (action === 'bulk_handover') return this.bulkHandoverIssue();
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
    const recipient = box.recipient_name || [addr.firstName, addr.lastName].filter(Boolean).join(' ');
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
      'Carrier service: ' + this.serviceName(box.service) + (box.tracking ? ' · Tracking ' + box.tracking : ''),
      ...(box.tracking_status && box.tracking_status !== 'none'
        ? ['Carrier tracking status: ' + this.words(box.tracking_status) +
           (box.tracking_status_detail ? ' · ' + box.tracking_status_detail : '')] : []),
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
      if (!result.ok && action !== 'bulk_handover') throw new Error('The database returned no save receipt.');
    } catch (error) {
      showAlert(this.problem(error), 'error');
      throw error;
    }
    try {
      await this.refresh();
      if (action === 'bulk_handover') {
        const msg = `Confirmed ${result.confirmed_count || 0}, already confirmed ${result.duplicate_count || 0}, rejected ${result.rejected_count || 0}.`;
        const firstConfirmed = (result.results || []).find(item => item.status === 'confirmed')?.id || '';
        await storeValue('shipping_bulk_last_result', {message: msg, box_id: firstConfirmed, results: result.results || []}, false);
        showAlert(result.rejected_count ? msg + ' Review rejected boxes.' : msg + ' Moved to Delivery and Completion.',
          result.rejected_count ? 'warning' : 'success');
      } else {
        showAlert(result.duplicate ? 'Already saved.' : 'Saved. Package status is up to date.', 'success');
      }
    } catch (error) {
      showAlert('Saved. Refresh failed. ' + (error?.message || String(error)), 'warning');
    }
    return result;
  },
  async run(action, stage) {
    const issue = this.issue(action, stage);
    if (issue) return showAlert(issue, 'warning');
    // Reading the list changes nothing, so rows that appear can be chosen at once.
    if (action === 'refresh' || action === 'facility') return this.dispatch(action);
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
    if (action === 'open_tracking') {
      const url = this.trackingUrl();
      if (url) return navigateTo(url, {}, 'NEW_WINDOW');
      return;
    }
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
    if (action === 'bulk_handover') {
      const precision = selBulkPrecision.selectedOptionValue || 'date_only';
      const rawDate = inpBulkDate.formattedDate;
      const tz = selBulkTimezone.selectedOptionValue || 'America/Denver';
      const payload = {
        box_ids: this.bulkSelectedIds(),
        time_precision: precision,
        occurred_date: rawDate,
        event_timezone: tz,
        evidence_source: selBulkSource.selectedOptionValue,
        evidence_ref: (inpBulkRef.text || '').trim() || undefined,
        reason: (inpShipNote.text || '').trim() || undefined
      };
      if (precision === 'exact') {
        payload.occurred_at = this.localDateTimeToIso(rawDate, inpBulkTime.text, tz);
      }
      const result = await this.action('bulk_handover', payload);
      if (result?.confirmed_count) {
        await removeValue('shipping_bulk_handover');
        try { await resetWidget('inpBulkRef', true); } catch (_) {}
      }
      return result;
    }
    throw new Error('Unsupported carrier pickup action.');
  },
  async facility() {
    const ctx = this.context();
    const siteKey = ctx.site_key || this.readiness().allowed_site_key || 'danks.store';
    await storeValue('shipping_context', {...ctx, site_key: siteKey, last_order_id: ctx.order_id || '', order_id: ctx.order_id ? '' : (ctx.last_order_id || '')}, false);
    const rows = await this.refresh();
    try { await CarrierPickup.refresh(true); } catch (_) {}
    return rows;
  },
  async stage(page) {
    const targetBoxId = this.box().id || appsmith.store.shipping_bulk_last_result?.box_id || '';
    return navigateTo(page, targetBoxId ? {box_id: targetBoxId} : {}, 'SAME_WINDOW');
  }
};