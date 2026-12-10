export default {
  response() { return ShippingOps.result(qCarrierPickup.data); },
  pickup() {
    return (this.response().requests || []).find(row => row.id === tblPickupRequests.selectedRow?.id) || {};
  },
  dates() {
    return this.response().dates || [];
  },
  ready() {
    const response = this.response();
    return response.ready ? 'USPS TEM origin eligible. Dates shown are candidates until USPS confirms.'
      : 'USPS TEM pickup unavailable' + (response.error ? ' (' + response.error + ')' : '.');
  },
  issue(action) {
    if (!ShippingOps.context().site_key) return 'Select a storefront in Product Fulfillment.';
    if (qCarrierPickup.isLoading) return 'Wait for the current pickup request.';
    if (action === 'list') return '';
    const pickup = this.pickup();
    if (action === 'schedule' || action === 'reschedule') {
      if (!this.response().ready || !(this.response().dates || []).includes(selPickupDate.selectedOptionValue)) return 'Select a current candidate date.';
      if (action === 'schedule') return tblPickupBoxes.selectedRows?.length ? '' : 'Select eligible boxes.';
    }
    if (['reschedule', 'cancel'].includes(action)) return pickup.status === 'scheduled' ? '' : 'Select a scheduled pickup.';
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
  async run(action) {
    const issue = this.issue(action);
    if (issue) return showAlert(issue, 'warning');
    const packet = {action, site_key: ShippingOps.context().site_key};
    if (action !== 'list') Object.assign(packet, {
      id: this.pickup().id, boxes: (tblPickupBoxes.selectedRows || []).map(box => box.id),
      date: selPickupDate.selectedOptionValue || null, next_available: chkPickupNext.isChecked,
      reason: inpPickupEvidence.text?.trim(), confirmation: inpPickupConfirmation.text?.trim()
    });
    try {
      const result = ShippingOps.result(await qCarrierPickup.run({payload: JSON.stringify(packet)}));
      if (action === 'list') return result;
      if (!result.ok) throw new Error('Pickup request returned no save receipt.');
      showAlert(result.duplicate ? 'Pickup request already saved.' : 'Pickup record saved. Refresh to check the USPS result.', 'success');
      await qCarrierPickup.run({payload: JSON.stringify({action: 'list', site_key: packet.site_key})});
      await resetWidget('inpPickupEvidence', true);
      await resetWidget('inpPickupConfirmation', true);
    } catch (error) {
      showAlert(error.message || String(error), 'error');
    }
  }
};
