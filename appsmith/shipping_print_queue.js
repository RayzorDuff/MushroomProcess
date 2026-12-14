export default {
  boxId() { return appsmith.URL?.queryParams?.box_id || ''; },
  loading() {
    return !!appsmith.store.shipping_print_loading || !!appsmith.store.shipping_print_busy;
  },
  context() {
    const saved = appsmith.store.shipping_print_snapshot;
    if (saved?.scope !== this.boxId()) return {};
    const response = saved.response || {};
    return response.id && (!this.boxId() || response.id === this.boxId()) ? response : {};
  },
  async openCurrentBox() {
    if (!this.boxId()) return;
    await resetWidget('inpShippingReason', true);
    await showModal('modalShippingAttempts');
    return this.refresh();
  },
  result(rows) {
    const result = rows?.[0]?.result;
    return typeof result === 'string' ? JSON.parse(result) : result || {};
  },
  attempts() {
    if (appsmith.store.shipping_print_error) return [];
    return this.context().attempts || [];
  },
  status() {
    if (appsmith.store.shipping_print_loading) return 'Loading shipping attempts…';
    if (appsmith.store.shipping_print_error) return appsmith.store.shipping_print_error;
    if (!this.context().id) return 'No shipping box was loaded. Refresh attempts or reopen the box from Shipment Preparation.';
    const attempts = this.attempts();
    if (!attempts.length) return 'No print attempts yet. Open Shipment Preparation to queue the saved label.';
    const selected = this.selected();
    if (selected.confirmed) return 'Physical output confirmed.';
    if (selected.status === 'Printed') return 'Submitted to the printer. Inspect the physical label for this box before confirming output.';
    if (selected.status === 'Queued') return 'Queued for the shipping printer. Refresh attempts to check submission.';
    if (selected.status === 'Printing') return 'Claimed by the print daemon. Refresh to check submission or follow recovery for an interrupted attempt.';
    if (selected.status === 'Error') return 'Print submission failed. Check the error and printer before reprinting the saved label.';
    return 'Select a print attempt to see its status.';
  },
  defaultAttemptIndex() {
    const attempts = this.attempts();
    return attempts.findIndex(attempt => attempt.current && (attempt.label === 'carrier' ||
      !attempts.some(other => other.current && other.label === 'carrier')));
  },
  displayStatus(status) {
    return status === 'Printed' ? 'Submitted' : status;
  },
  async stage(page) {
    const box = this.context(), order = appsmith.store.shipping_context || {};
    if (!box.id) return;
    if (!this.boxId()) {
      await storeValue('shipping_context', {site_key: box.site_key, order_id: ''});
    } else if (order.site_key !== box.site_key) {
      return showAlert('Open the order in Product Fulfillment to reload shipment context.', 'warning');
    }
    return navigateTo(page, {box_id: box.id}, 'SAME_WINDOW');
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
    return {
      carrier: 'Saved carrier label',
      local_delivery: 'Local delivery label (no postage)',
      test: 'Internal test label (no postage)'
    }[kind] || kind;
  },
  selected() {
    const id = tblShippingAttempts.selectedRow?.queue_id;
    return this.attempts().find(attempt => attempt.queue_id === id) || {};
  },
  issue(action) {
    if (this.loading()) return 'Wait for the current operation.';
    if (action === 'open') {
      return tblPrintQueue.selectedRows?.length === 1 && tblPrintQueue.selectedRows[0].source_kind === 'shipping'
        ? '' : 'Select one shipping job above.';
    }
    const attempt = this.selected();
    if (!attempt.queue_id) return 'Select a shipping attempt.';
    if (!attempt.current) return 'Select the current attempt for the label.';
    if (action === 'confirm') {
      return attempt.status === 'Printed' && !attempt.confirmed && chkShippingInspected.isChecked
        ? '' : 'Select a submitted attempt and confirm that you inspected the output.';
    }
    if (!inpShippingReason.text?.trim()) return 'Enter a recovery or reprint reason.';
    if (!chkShippingInspected.isChecked) return 'Inspect the physical output and confirm the printer is idle.';
    if (action === 'recover') return attempt.status === 'Printing' ? '' : 'Select an interrupted Printing attempt.';
    return ['Printed', 'Error'].includes(attempt.status) ? '' : 'Select a Printed or Error attempt.';
  },
  async open() {
    const issue = this.issue('open');
    if (issue) return showAlert(issue, 'warning');
    await resetWidget('inpShippingReason', true);
    await showModal('modalShippingAttempts');
    return this.refresh({queue_id: tblPrintQueue.selectedRows[0].nocopk});
  },
  async refreshCurrent() {
    const current = this.context();
    return this.refresh(current.id
      ? {id: current.id, site_key: current.site_key}
      : this.boxId() ? {} : {queue_id: tblPrintQueue.selectedRows?.[0]?.nocopk});
  },
  async refresh(scope) {
    const boxId = this.boxId();
    const token = Date.now().toString(36) + '-' + Math.random().toString(36).slice(2, 8);
    await storeValue('shipping_print_loading', {scope: boxId, token}, false);
    await removeValue('shipping_print_snapshot');
    try {
      const rows = await qShippingAttempts.run(scope || {});
      if (appsmith.store.shipping_print_loading?.token !== token) return {};
      const response = this.result(rows);
      if (!response.id) throw new Error('No box was returned.');
      if (boxId !== this.boxId()) throw new Error('The selected box changed during refresh.');
      if (boxId && response.id !== boxId) throw new Error('The returned box does not match the selected box.');
      if (scope?.id && response.id !== scope.id) throw new Error('The returned box does not match the requested box.');
      if (scope?.queue_id && !(response.attempts || []).some(a => String(a.queue_id) === String(scope.queue_id))) {
        throw new Error('The returned box does not match the requested print job.');
      }
      await storeValue('shipping_print_snapshot', {scope: boxId, response}, false);
      await removeValue('shipping_print_error');
      await resetWidget('tblShippingAttempts', true);
      await resetWidget('chkShippingInspected', true);
      return response;
    } catch (error) {
      if (appsmith.store.shipping_print_loading?.token === token) {
        await removeValue('shipping_print_snapshot');
        const message = 'Could not load shipping attempts. Select Refresh attempts or reopen the shipping job. ' +
          (error?.message || String(error));
        await storeValue('shipping_print_error', message, false);
        showAlert(message, 'error');
      }
      throw error;
    } finally {
      if (appsmith.store.shipping_print_loading?.token === token) {
        await removeValue('shipping_print_loading');
      }
    }
  },
  async manage(action) {
    const issue = this.issue(action);
    if (issue) return showAlert(issue, 'warning');
    const attempt = this.selected(), current = this.context();
    const carrier = attempt.label === 'carrier';
    const actions = carrier
      ? {confirm: 'confirm_print', recover: 'recover_print', reprint: 'reprint'}
      : {confirm: 'confirm_internal', recover: 'recover_internal', reprint: 'reprint_internal'};
    await storeValue('shipping_print_busy', true, false);
    let receipt;
    try {
      receipt = this.result(await qShippingManage.run({
        payload: JSON.stringify({
          action: actions[action], site_key: current.site_key, id: current.id, queue_id: attempt.queue_id,
          reason: inpShippingReason.text, operator_confirmed_idle: chkShippingInspected.isChecked
        })
      }));
      if (!receipt.ok) throw new Error('No print operation receipt was returned.');
    } catch (error) {
      showAlert(error?.message || String(error), 'error');
      throw error;
    } finally {
      await removeValue('shipping_print_busy');
    }
    try {
      await this.refreshCurrent();
      await resetWidget('inpShippingReason', true);
      if (!this.boxId()) await qPrintQueue.run();
      showAlert('Print attempt updated.', 'success');
    } catch (error) {
      showAlert('Print attempt updated. Refresh failed: ' + (error?.message || String(error)), 'warning');
    }
    return receipt;
  }
};
