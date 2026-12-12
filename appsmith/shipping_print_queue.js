export default {
  context() { return appsmith.store.shipping_print_context || {}; },
  result(rows) {
    const result = rows?.[0]?.result;
    return typeof result === 'string' ? JSON.parse(result) : result || {};
  },
  attempts() {
    if (appsmith.store.shipping_print_error) return [];
    return this.result(qShippingAttempts.data).attempts || [];
  },
  status() {
    if (qShippingAttempts.isLoading) return 'Loading shipping attempts…';
    if (appsmith.store.shipping_print_error) return appsmith.store.shipping_print_error;
    if (!this.context().id) return 'Select one shipping job above or open a box from Shipment Preparation.';
    const response = this.result(qShippingAttempts.data);
    if (response.id !== this.context().id) return 'Shipping attempts could not be loaded. Select Refresh attempts to retry.';
    return this.attempts().length ? 'Select the current Printed attempt and inspect the existing physical output.' :
      'No shipping attempts are recorded for this box.';
  },
  stage(page) {
    return navigateTo(page, this.context().id ? {box_id: this.context().id} : {}, 'SAME_WINDOW');
  },
  selectedPath() {
    const rows = tblPrintQueue.selectedRows || [];
    return rows.length === 1 ? rows[0].pdf_path || '' : '';
  },
  shortPath(path) {
    const value = String(path || '');
    return value.length > 36 ? '…' + value.slice(-35) : value;
  },
  labelName(kind) {
    return {carrier: 'Saved carrier label', local_delivery: 'Local delivery label (no postage)',
      test: 'Internal test label (no postage)'}[kind] || kind;
  },
  selected() {
    const id = tblShippingAttempts.selectedRow?.queue_id;
    return this.attempts().find(attempt => attempt.queue_id === id) || {};
  },
  issue(action) {
    if (qShippingAttempts.isLoading || qShippingManage.isLoading) return 'Wait for the current operation.';
    if (action === 'open') {
      return tblPrintQueue.selectedRows?.length === 1 && tblPrintQueue.selectedRows[0].source_kind === 'shipping'
        ? '' : 'Select one shipping job above.';
    }
    const attempt = this.selected();
    if (!attempt.queue_id) return 'Select a shipping attempt.';
    if (!attempt.current) return 'Select the current attempt for the label.';
    if (action === 'confirm') return attempt.status === 'Printed' && !attempt.confirmed && chkShippingInspected.isChecked
      ? '' : 'Select a submitted attempt and confirm that you inspected the output.';
    if (!inpPQStatusReason.text?.trim()) return 'Enter a reason in the Print Queue status controls.';
    if (!chkShippingInspected.isChecked) return 'Inspect the physical output and confirm the printer is idle.';
    if (action === 'recover') return attempt.status === 'Printing' ? '' : 'Select an interrupted Printing attempt.';
    return ['Printed', 'Error'].includes(attempt.status) ? '' : 'Select a Printed or Error attempt.';
  },
  async open() {
    const issue = this.issue('open');
    if (issue) return showAlert(issue, 'warning');
    return this.refresh({queue_id: tblPrintQueue.selectedRows[0].nocopk});
  },
  async refresh(scope) {
    try {
      const rows = await qShippingAttempts.run(scope || {});
      const response = this.result(rows);
      if (response.id) await storeValue('shipping_print_context', {
        id: response.id, site_key: response.site_key, box: response.box
      }, false);
      await removeValue('shipping_print_error');
      await resetWidget('chkShippingInspected', true);
      return response;
    } catch (error) {
      const message = 'Could not load shipping attempts. Select Refresh attempts or reopen the shipping job. ' +
        (error?.message || String(error));
      await storeValue('shipping_print_error', message, false);
      showAlert(message, 'error');
      throw error;
    }
  },
  async manage(action) {
    const issue = this.issue(action);
    if (issue) return showAlert(issue, 'warning');
    const attempt = this.selected();
    const current = this.result(qShippingAttempts.data);
    const carrier = attempt.label === 'carrier';
    const actions = carrier
      ? {confirm: 'confirm_print', recover: 'recover_print', reprint: 'reprint'}
      : {confirm: 'confirm_internal', recover: 'recover_internal', reprint: 'reprint_internal'};
    let receipt;
    try {
      receipt = this.result(await qShippingManage.run({payload: JSON.stringify({
        action: actions[action], site_key: current.site_key, id: current.id, queue_id: attempt.queue_id,
        reason: inpPQStatusReason.text, operator_confirmed_idle: chkShippingInspected.isChecked
      })}));
      if (!receipt.ok) throw new Error('No print operation receipt was returned.');
    } catch (error) {
      showAlert(error?.message || String(error), 'error');
      throw error;
    }
    try {
      await this.refresh();
      await qPrintQueue.run();
      showAlert('Print attempt updated.', 'success');
    } catch (error) {
      showAlert('Print attempt updated. Refresh failed: ' + (error?.message || String(error)), 'warning');
    }
    return receipt;
  }
};
