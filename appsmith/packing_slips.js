// Packing slips on Product Fulfillment (#181, migration 125). Nothing here changes the order or its stock.
export default {
  order() {
    return WooFulfillment.order();
  },
  // The last answer, and only while its order is still the selected one.
  data() {
    const saved = appsmith.store.packing_slips;
    return saved?.order && saved.order === String(this.order().order_id || '') ? saved.data : {};
  },
  busy() {
    return !!appsmith.store.packing_slips_busy;
  },
  targets() {
    return [{value: 'order', label: 'Whole order'}].concat((this.data().boxes || []).map(box => ({value: box.id, label: 'Package ' + box.reference})));
  },
  name(slip) {
    return (slip.box_id ? 'Package ' + slip.box : 'Whole order') + ' · revision ' + slip.revision;
  },
  slips() {
    const newest = {};
    return (this.data().slips || []).map(slip => {
      const key = slip.box_id || 'order';
      const current = !newest[key];
      newest[key] = true;
      return {value: slip.id, label: this.name(slip) + (current ? ' (current)' : '')};
    });
  },
  lastPrint() {
    return (this.data().jobs || []).find(job => job.slip_id === selSlip.selectedOptionValue) || {};
  },
  summary() {
    if (!this.order().order_id) return 'Select an order to see its packing slips.';
    const data = this.data();
    if (!data.slips) return 'Use Show packing slips to see the documents of this order.';
    const waiting = data.request
      ? data.request.stopped ? 'The order facts could not be read. ' + (data.request.error || '') + ' Use Prepare to try again.'
        : 'Waiting for the order facts from the store. This normally takes a minute; then use Show packing slips.' + (data.request.error ? ' Last try: ' + data.request.error + '.' : '')
      : '';
    const states = {queued: 'waiting for the printer', printing: 'sent to the printer service, no answer yet', submitted: 'accepted by the printer; confirm the paper copy',
      failed: 'failed', confirmed: 'paper copy confirmed', void: 'not printed'};
    const slips = data.slips || [];
    const jobs = (data.jobs || []).slice(0, 3).map(job => 'Print ' + job.id + ' (' + (job.automatic ? 'automatic' : job.by) + ', ' +
      this.name(slips.find(slip => slip.id === job.slip_id) || {revision: '?'}) + '): ' + states[job.state] + (job.error ? ' – ' + job.error : '') + '.');
    return [
      waiting,
      slips.length ? '' : data.request ? '' : 'No packing slip yet. Use Prepare.',
      data.open ? '' : 'This order is cancelled or refunded. Do not pack from an older copy.',
      ...jobs,
      data.printing ? '' : 'Printing from this page is not set up here. Download the PDF and print it from your computer.'
    ].filter(Boolean).join('\n') || 'Choose a packing slip to download or print.';
  },
  issue(action) {
    if (this.busy()) return 'Wait for the current operation.';
    if (!this.order().order_id) return 'Select an order.';
    if (action === 'load') return '';
    if (!this.data().slips) return 'Use Show packing slips first.';
    if (action === 'prepare') {
      return selSlipFor.selectedOptionValue === 'order' || (this.data().slips || []).some(slip => !slip.box_id) ? '' : 'Prepare the slip of the whole order first.';
    }
    if (!selSlip.selectedOptionValue) return 'Choose a packing slip.';
    const state = this.lastPrint().state;
    if (action === 'print') {
      if (!this.data().printing) return 'Printing is not set up here. Download the PDF instead.';
      return ['queued', 'printing'].includes(state) ? 'A copy is already waiting for the printer.' : '';
    }
    if (action === 'confirm') return ['submitted', 'printing'].includes(state) ? '' : 'There is no sent copy to confirm.';
    if (action === 'recover') {
      return state !== 'printing' ? 'No print is without an answer.' : String(inpSlipReason.text ?? '').trim() ? '' : 'Enter what you found at the printer.';
    }
    return '';
  },
  async call(packet) {
    const order = String(this.order().order_id);
    const rows = await qPackingSlip.run({payload: JSON.stringify({site_key: 'danks.store', external_order_id: order, ...packet})});
    const result = rows?.[0]?.result;
    if (!result) throw new Error('The database returned no answer.');
    return {order, result: typeof result === 'string' ? JSON.parse(result) : result};
  },
  async read() {
    const {order, result} = await this.call({action: 'status'});
    await storeValue('packing_slips', {order, data: result}, false);
  },
  // The same click keeps its reference after a lost answer, so a retry cannot print twice.
  async reference(slip) {
    const pending = appsmith.store.packing_slip_reference;
    const reference = pending?.slip === slip ? pending.reference : 'slip-' + Date.now().toString(36) + '-' + Math.random().toString(36).slice(2, 10);
    await storeValue('packing_slip_reference', {slip, reference}, false);
    return reference;
  },
  async run(action) {
    const issue = this.issue(action);
    if (issue) return showAlert(issue, 'warning');
    // Read the fields first: a store change can evaluate their bound defaults again.
    const target = selSlipFor.selectedOptionValue;
    const slip = selSlip.selectedOptionValue;
    const job = this.lastPrint().id;
    const reason = String(inpSlipReason.text ?? '').trim();
    await storeValue('packing_slips_busy', true, false);
    try {
      if (action === 'download') {
        const {result} = await this.call({action: 'pdf', slip_id: slip});
        await download('data:application/pdf;base64,' + result.pdf_base64, result.name, 'application/pdf');
      } else if (action === 'prepare') {
        await this.call(target === 'order' ? {action: 'prepare'} : {action: 'package', box_id: target});
      } else if (action === 'print') {
        await this.call({action: 'print', slip_id: slip, reason, reference: await this.reference(slip)});
        await removeValue('packing_slip_reference');
      } else if (action !== 'load') {
        await this.call({action, job_id: job, reason});
      }
      await this.read();
      const done = {prepare: target === 'order' ? 'Requested. The slip is ready in about a minute.' : 'The package slip is ready.', print: 'Sent to the print queue.', confirm: 'Paper copy confirmed.', recover: 'Print closed. You can print again.'}[action];
      if (done) showAlert(done, 'success');
    } catch (error) {
      showAlert(String(error?.message || error || 'The packing slip request failed.'), 'error');
    } finally {
      await removeValue('packing_slips_busy');
    }
  }
};
