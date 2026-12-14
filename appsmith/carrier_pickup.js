export default {
  scope() {
    return String(ShippingOps.context().site_key || '');
  },
  loading() {
    return !!appsmith.store.carrier_pickup_loading || !!appsmith.store.carrier_pickup_busy;
  },
  response() {
    const saved = appsmith.store.carrier_pickup_snapshot;
    return saved?.scope === this.scope() ? (saved.response || {}) : {};
  },
  pickup() {
    return (this.response().requests || []).find(row => row.id === tblPickupRequests.selectedRow?.id) || {};
  },
  dates() {
    return this.response().dates || [];
  },
  environmentLabel() {
    const env = this.response().environment || ShippingOps.readiness().environment;
    return env === 'production' ? 'USPS production' : 'USPS TEM (test)';
  },
  ready() {
    if (appsmith.store.carrier_pickup_loading) return 'Loading USPS carrier pickup status…';
    if (appsmith.store.carrier_pickup_error?.scope === this.scope()) {
      return appsmith.store.carrier_pickup_error.message;
    }
    const response = this.response();
    const label = this.environmentLabel();
    if (response.ready) {
      return label + ' origin eligible. Dates shown are candidates until USPS confirms. Scheduled pickup is distinct from actual carrier custody.';
    }
    return label + ' automated pickup unavailable' +
      (response.error ? ' (' + response.error + ').' : '.') +
      ' Use the manual USPS pickup or drop-off controls above.';
  },
  issue(action) {
    if (!this.scope()) return 'Select a storefront in Product Fulfillment.';
    if (this.loading()) return 'Wait for the current pickup request.';
    if (action === 'list') return '';
    const pickup = this.pickup();
    if (action === 'schedule' || action === 'reschedule') {
      if (!this.response().ready || !(this.response().dates || []).includes(selPickupDate.selectedOptionValue)) {
        return 'Select a current candidate date.';
      }
      if (action === 'schedule') return tblPickupBoxes.selectedRows?.length ? '' : 'Select eligible boxes.';
    }
    if (['reschedule', 'cancel'].includes(action)) {
      return pickup.status === 'scheduled' ? '' : 'Select a scheduled pickup.';
    }
    if (action === 'withdraw') {
      return pickup.status === 'queued' && pickup.operation === 'schedule' ? '' : 'Select an unsubmitted pickup.';
    }
    const interrupted = pickup.status === 'running' && Date.now() - Date.parse(pickup.claimed_at) > 600000;
    if (action === 'inquire' && pickup.status === 'scheduled') return '';
    if (pickup.status !== 'uncertain' && !interrupted) return 'Select an uncertain or interrupted pickup.';
    if (!inpPickupEvidence.text?.trim()) return 'Enter reconciliation evidence from USPS.';
    if (action === 'inquire' && !pickup.confirmation && !inpPickupConfirmation.text?.trim()) {
      return 'Enter the confirmation number recovered from USPS.';
    }
    return '';
  },
  async refresh(quiet = false) {
    const scope = this.scope();
    if (!scope) return {};
    const token = Date.now().toString(36) + '-' + Math.random().toString(36).slice(2, 8);
    await storeValue('carrier_pickup_loading', {scope, token}, false);
    try {
      const response = ShippingOps.result(await qCarrierPickup.run({
        payload: JSON.stringify({action: 'list', site_key: scope})
      }));
      if (scope !== this.scope() || appsmith.store.carrier_pickup_loading?.token !== token) return response;
      await storeValue('carrier_pickup_snapshot', {scope, response}, false);
      await removeValue('carrier_pickup_error');
      return response;
    } catch (error) {
      if (scope === this.scope() && appsmith.store.carrier_pickup_loading?.token === token) {
        const message = 'Could not load USPS pickup status: ' + (error?.message || String(error));
        await storeValue('carrier_pickup_error', {scope, message}, false);
        if (!quiet) showAlert(message, 'error');
      }
      throw error;
    } finally {
      if (appsmith.store.carrier_pickup_loading?.token === token) {
        await removeValue('carrier_pickup_loading');
      }
    }
  },
  async run(action) {
    const issue = this.issue(action);
    if (issue) return showAlert(issue, 'warning');
    if (action === 'list') return this.refresh();
    const packet = {
      action,
      site_key: this.scope(),
      id: this.pickup().id,
      boxes: (tblPickupBoxes.selectedRows || []).map(box => box.id),
      date: selPickupDate.selectedOptionValue || null,
      next_available: chkPickupNext.isChecked,
      reason: inpPickupEvidence.text?.trim(),
      confirmation: inpPickupConfirmation.text?.trim()
    };
    await storeValue('carrier_pickup_busy', true, false);
    try {
      const result = ShippingOps.result(await qCarrierPickup.run({payload: JSON.stringify(packet)}));
      if (!result.ok) throw new Error('Pickup request returned no save receipt.');
      showAlert(result.duplicate
        ? 'Pickup request already saved.'
        : 'Pickup record saved. Refresh to check the USPS result.', 'success');
      await this.refresh(true);
      await resetWidget('inpPickupEvidence', true);
      await resetWidget('inpPickupConfirmation', true);
      return result;
    } catch (error) {
      showAlert(error?.message || String(error), 'error');
    } finally {
      await removeValue('carrier_pickup_busy');
    }
  }
};
