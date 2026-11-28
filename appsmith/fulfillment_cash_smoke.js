#!/usr/bin/env node
'use strict';
const fs=require('fs'),vm=require('vm'),assert=require('assert');
// Cash receipt UI is retained as legacy source, not installed on the Woo page.
const source=fs.readFileSync('appsmith/fulfillment_ui.js','utf8');
const overlay=JSON.parse(fs.readFileSync('appsmith/fulfillment_cash_overlay.json','utf8'));
const flow=JSON.parse(fs.readFileSync('n8n/workflows/MushroomProcess - Cash Receipts - PGSQL.json'));
assert.equal(flow.active,false);assert.equal(flow.nodes.find(n=>n.name==='Receive cash').parameters.authentication,'headerAuth');
assert.equal(overlay.datasource.datasourceConfiguration.headers[0].value,'');
let receipts=0,refreshes=0;
const context={appsmith:{store:{fulfillment_selected_order_id:'cash-order'}},chkCashReceived:{isChecked:false},storeValue:async(k,v)=>context.appsmith.store[k]=v,resetWidget:async()=>{},showAlert:()=>{},apiFulfillmentCashReceived:{run:async()=>{receipts++;return {ok:true};}}};
vm.createContext(context);const ui=vm.runInContext('('+source.replace('export default','')+')',context);context.FulfillmentUI=ui;
ui.selectedOrderIsCashLike=()=>true;ui.refreshSelectedOrder=async()=>refreshes++;
(async()=>{await ui.recordCashReceived();assert.equal(receipts,0);context.chkCashReceived.isChecked=true;await ui.recordCashReceived();assert.equal(receipts,1);assert.equal(refreshes,1);assert.equal(context.appsmith.store.fulfillment_selected_order_id,'cash-order');assert.equal(context.appsmith.store.fulfillment_cash_busy,false);console.log('Cash UI: explicit receipt separate from allocation/dispatch, private authenticated workflow, preserved order.');})().catch(e=>{console.error(e);process.exitCode=1;});
