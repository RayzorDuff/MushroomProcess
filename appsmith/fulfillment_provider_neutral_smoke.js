#!/usr/bin/env node
'use strict';
const fs=require('fs'),path=require('path'),assert=require('assert');
const app=JSON.parse(fs.readFileSync(path.resolve(__dirname,'MushroomProcess.json'),'utf8'));
const page=app.pageList.find(p=>p.unpublishedPage?.name==='Fulfillment');
assert(page);
const collection=app.actionCollectionList.find(c=>c.id==='Fulfillment_WooFulfillment');
assert(collection);
assert(!app.actionCollectionList.some(c=>c.id==='Fulfillment_FulfillmentUI'));
const actions=app.actionList.filter(a=>a.id.startsWith('Fulfillment_')&&!a.id.startsWith('Fulfillment_WooFulfillment.')&&!a.id.startsWith('Fulfillment_CashDesk.')&&!a.id.startsWith('Fulfillment_PackingSlips.'));
assert.deepStrictEqual(actions.map(a=>a.id).sort(),['Fulfillment_apiWooAdmission','Fulfillment_apiWooAdmissionDecision','Fulfillment_apiWooAdmissionRetry','Fulfillment_apiWooOpenOrder','Fulfillment_apiWooOrders','Fulfillment_qFulfillmentStage','Fulfillment_qPackingSlip','Fulfillment_qWooAssign','Fulfillment_qWooCash','Fulfillment_qWooCashCollect','Fulfillment_qWooCashResume','Fulfillment_qWooInventorySearch'].sort());
for(const side of ['publishedAction','unpublishedAction']){
 for(const a of actions){
  const d=a[side];assert.strictEqual(d.runBehaviour,'MANUAL');
  if(['Fulfillment_qWooCashCollect','Fulfillment_qWooCashResume'].includes(a.id)){
   assert.strictEqual(d.datasource.name,'mushroomprocess-postgres');
   assert.strictEqual(d.actionConfiguration.pluginSpecifiedTemplates[0].value,true);
   assert(d.actionConfiguration.body.includes(a.id==='Fulfillment_qWooCashCollect'?'public.mp_commerce_collect_cash(':'public.mp_commerce_cash_resume('));
   // The signed-in person is taken from Appsmith, never from the packet.
   assert(/\|\| jsonb_build_object\(\s*'operator',\{\{ String\(appsmith\.user\.email/.test(d.actionConfiguration.body));
  }else if(a.id.startsWith('Fulfillment_qWoo')){
   assert.strictEqual(a.pluginType,'DB');assert.strictEqual(d.datasource.name,'mushroomprocess-postgres');
   assert.strictEqual(d.actionConfiguration.pluginSpecifiedTemplates[0].value,true);
   assert(d.actionConfiguration.body.includes('this.params?.external_order_id'));
   if(a.id==='Fulfillment_qWooCash'){
    assert(d.actionConfiguration.body.includes("public.mp_commerce_operator_state('danks.store',"));
   }else{
    assert(d.actionConfiguration.body.includes("'provider','woocommerce','site_key','danks.store'"));
    assert(d.actionConfiguration.body.includes('this.params?.line_id'));
   }
  }else if(a.id==='Fulfillment_qFulfillmentStage'){
   assert.strictEqual(a.pluginType,'DB');
   assert.strictEqual(d.datasource.name,'mushroomprocess-shipping');
   assert.strictEqual(d.actionConfiguration.pluginSpecifiedTemplates[0].value,true);
   assert(d.actionConfiguration.body.includes('public.mp_shipping_list('));
  }else if(a.id==='Fulfillment_qPackingSlip'){
   assert.strictEqual(a.pluginType,'DB');
   assert.strictEqual(d.datasource.name,'mushroomprocess-shipping');
   assert.strictEqual(d.actionConfiguration.pluginSpecifiedTemplates[0].value,true);
   // The signed-in person is taken from Appsmith, never from the packet.
   assert(/public\.mp_packing_slip\([\s\S]*\|\| jsonb_build_object\(\s*'operator',\{\{ String\(appsmith\.user\.email/.test(d.actionConfiguration.body));
  }else if(a.id.startsWith('Fulfillment_apiWooAdmission')){
   const isMutation=a.id.endsWith('Retry')||a.id.endsWith('Decision');
   assert.strictEqual(d.datasource.name,'mushroomprocess-commerce-admission');
   assert.strictEqual(d.actionConfiguration.httpMethod,isMutation?'POST':'GET');
   assert.strictEqual(d.confirmBeforeExecute,isMutation);
   assert(d.actionConfiguration.path.includes('encodeURIComponent(this.params.orderId)'));
   const headers=d.actionConfiguration.headers||[];
   assert(headers.every(h=>h.key==='X-Operator-Actor'&&h.value.includes('appsmith.user.email')));
   if(a.id.endsWith('Decision')){
    assert(d.actionConfiguration.path.includes('/decision'));
    assert(d.actionConfiguration.body.includes('this.params.payload'));
    assert.strictEqual(d.actionConfiguration.pluginSpecifiedTemplates[0].value,false);
   }
  }else {
   assert.strictEqual(d.datasource.name,'mushroomprocess-commerce-n8n');
   if(a.id==='Fulfillment_apiWooOpenOrder'){
    assert(d.actionConfiguration.body.includes('this.params.external_order_id'));
    assert.strictEqual(d.actionConfiguration.pluginSpecifiedTemplates[0].value,false);
    assert(!d.actionConfiguration.body.includes('WooFulfillment.order()'));
   }
  }
 }
}
for(const side of ['publishedPage','unpublishedPage']){
 const layout=page[side].layouts[0],w=Object.fromEntries(layout.dsl.children.map(x=>[x.widgetName,x]));
 assert.strictEqual(layout.layoutOnLoadActions.length,0);
 assert(!JSON.stringify(layout.dsl).includes('FulfillmentUI.'));
 assert.strictEqual(w.inpWooScan.isRequired,false);
 assert.strictEqual(w.tblWooCandidates.onPageChange,'');
 assert(w.btnWooPick.isDisabled.includes('selectedRow?.product_code'));
}
const source=fs.readFileSync(path.resolve(__dirname,'woo_fulfillment_ui.js'),'utf8');
for(const side of ['publishedCollection','unpublishedCollection']) assert.strictEqual(collection[side].body,source);
console.log('Direct internal PostgreSQL and external n8n Fulfillment boundaries passed.');
