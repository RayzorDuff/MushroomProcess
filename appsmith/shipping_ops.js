export default {
  result(rows) { const r=rows?.[0]?.result; return typeof r==='string' ? JSON.parse(r) : r || {}; },
  context() { return appsmith.store.shipping_context || {}; },
  boxes(stage) {
    const boxes=this.result(qShippingList.data).boxes || [];
    if (stage==='preparation') return boxes.filter(b=>!b.handover_at);
    if (stage==='carrier') return boxes.filter(b=>b.method==='shipping' && b.preparation==='ready' && !b.handover_at &&
      (b.postage==='manual' || (b.postage==='purchased' && b.print_state==='confirmed')));
    if (stage==='delivery') return boxes.filter(b=>b.handover_at || (b.method!=='shipping' && b.preparation==='ready'));
    return boxes;
  },
  orderData() { const c=this.context(),b=this.box(); return c.order_id && (!b.id || b.external_order_id===String(c.order_id)) ? c.order || {} : {}; },
  box() { return this.boxes().find(b=>b.id===tblShippingBoxes.selectedRow?.id) || {}; },
  assignments() { return this.result(qShippingList.data).assignments || []; },
  async refresh() { return qShippingList.run(); },
  async selectBox() { await resetWidget('chkShipApproval',true); },
  async action(action, extra={}) {
    const context=this.context(), box=this.box();
    if (action==='quote') await resetWidget('chkShipApproval',true);
    const result=this.result(await qShippingAction.run({payload:JSON.stringify({
      provider:'woocommerce',site_key:context.site_key || '',external_order_id:context.order_id || '',id:box.id,action,...extra})}));
    if (!result.ok) throw new Error('Operation did not return a durable receipt. Refresh before retrying.');
    await this.refresh();
    showAlert('Saved. Review the package state below.','success');
    return result;
  },
  async create() {
    if (!this.context().order_id) throw new Error('Select an assigned order in Product Fulfillment first.');
    // Keep a pending reference across errors so an ambiguous save is safe to repeat.
    if (!appsmith.store.shipping_new_reference) await storeValue('shipping_new_reference','box-'+Date.now().toString(36)+'-'+Math.random().toString(36).slice(2));
    const receipt=await this.action('create',{reference:appsmith.store.shipping_new_reference,method:this.context().method || 'shipping'});
    await storeValue('shipping_new_reference','');
    return receipt;
  },
  async units() {
    const refs=(tblShippingUnits.selectedRows || []).map(u=>u.reference);
    if (!refs.length) throw new Error('Select at least one assigned unit for this box.');
    return this.action('units',{references:refs});
  },
  async prepare() {
    const order=this.orderData();
    if (String(order.order_id || '')!==String(this.box().external_order_id || '')) throw new Error('Select this order in Product Fulfillment before editing its destination/package details.');
    if (order.shipping_address?.country && order.shipping_address.country!=='US') throw new Error('Domestic US shipping only.');
    const weight=Number(inpShipPounds.text || 0)*16+Number(inpShipOunces.text || 0);
    return this.action('prepare',{details:{weight_oz:weight,length:Number(inpShipLength.text),width:Number(inpShipWidth.text),height:Number(inpShipHeight.text),
      service:selShipService.selectedOptionValue,mailing_date:inpShipDate.text,
      checkout_service:order.checkout_service || '',checkout_charge:String(order.shipping_charge || '0.00'),
      address_source:'authorized_woo:'+String(order.order_id || ''),
      to_address:{firstName:inpShipFirst.text,lastName:inpShipLast.text,streetAddress:inpShipStreet.text,secondaryAddress:inpShipApt.text,
        city:inpShipCity.text,state:inpShipState.text,ZIPCode:inpShipZip.text}}});
  },
  quoteText() {
    const b=this.box(), q=b.quote || {}, c=this.orderData();
    return `Checkout service: ${b.details?.checkout_service || c.checkout_service || 'review required'} · Customer shipping charge: $${b.details?.checkout_charge || c.shipping_charge || '0.00'}\n`+
      `Actual USPS quote: ${q.amount ? '$'+q.amount : 'not quoted'} · Service: ${q.service || b.service || ''}\n`+
      `Validated destination: ${JSON.stringify(q.validated_address || b.details?.to_address || {})}\n`+
      `Postage: ${b.postage || ''} · Print: ${b.print_state || ''} · ${b.last_error || ''}`;
  },
  async approve() {
    const b=this.box(),q=b.quote;
    if (!q) throw new Error('Request and review a quote first.');
    if (!chkShipApproval.isChecked) throw new Error('Approve the actual carrier charge, destination, service and difference from customer payment.');
    return this.action('approve',{quote_id:q.id,amount:q.amount,service:q.service,reviewed_rate_difference:true});
  },
  async manual() { return this.action('manual',{carrier:inpManualCarrier.text,service:inpManualService.text,
    tracking:inpManualTracking.text,amount:inpManualAmount.text,purchase_reference:inpManualReceipt.text}); },
  async note(action) { return this.action(action,{reason:inpShipNote.text,operator_confirmed_idle:chkShipIdle.isChecked}); },
  async facility() { await storeValue('shipping_context',{...this.context(),order_id:''}); return this.refresh(); },
  async stage(page) { await navigateTo(page,{},'SAME_WINDOW'); }
};
