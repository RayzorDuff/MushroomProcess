'use strict';
const fs=require('fs'),vm=require('vm'),assert=require('assert');
const flow=JSON.parse(fs.readFileSync('n8n/workflows/MushroomProcess - Woo Pack and Dispatch - PGSQL.json'));
const code=flow.nodes.find(n=>n.name==='Present Woo fulfillment orders').parameters.jsCode;
const ledger={order_id:'214',status:'processing',currency:'USD',total:'9.95',confirmed:true,lines:[{line_id:'96',quantity:2,erp_item_code:'BLUE',woo_product_id:'35',woo_variation_id:null,woo_sku:'BLUE'}],assigned_units:[]};
const woo={id:214,number:'214',status:'processing',currency:'USD',total:'9.95',date_created:'2026-11-28T01:59:20',billing:{first_name:'Synthetic',last_name:'Customer'},line_items:[{id:96,name:'Freeze Dried Blue Oyster',quantity:2,product_id:35,variation_id:0,sku:'BLUE'}],shipping_lines:[{method_title:'Free Local Delivery',method_id:'flat_rate'}],refunds:[]};
const present=body=>new Function('$json','$',code)({body},()=>({first:()=>({json:{orders:[ledger]}})})).at(0).json.orders;
const presented=present([woo]);assert.strictEqual(presented[0].customer_name,'Synthetic Customer');assert.strictEqual(presented[0].lines[0].name,'Freeze Dried Blue Oyster');assert.strictEqual(presented[0].delivery_method,'local_delivery');assert.strictEqual(presented[0].review_required,false);
assert.strictEqual(present([{...woo,id:215}])[0].review_required,true);
assert(present([{...woo,id:215}])[0].review_reasons.includes('No matching MP intake order'));
assert(present([{...woo,line_items:[]}])[0].review_reasons.includes('Woo did not return purchased line items'));
assert(present([{...woo,line_items:[{...woo.line_items[0],quantity:3}]}])[0].review_reasons.includes('Purchased quantity differs from MP intake'));
assert(present([{...woo,refunds:[{id:1}]}])[0].review_reasons.includes('Woo refund needs reconciliation'));
assert.strictEqual(present([{...woo,line_items:[{...woo.line_items[0],quantity:3}]}])[0].review_required,true);
assert.strictEqual(present([{...woo,line_items:[{...woo.line_items[0],sku:'OTHER'}]}])[0].review_required,true);
assert.strictEqual(present([{...woo,refunds:[{id:1}]}])[0].review_required,true);
let assigned=0,request,searchRequest,openRequest;
const alerts=[], navigations=[];
const store={woo_order:presented[0],woo_orders:presented,woo_line_id:'96'};
const context={appsmith:{store,user:{email:'operator@example.invalid'}},storeValue:async(k,v)=>store[k]=v,resetWidget:async()=>{},showAlert:(...args)=>alerts.push(args),
 inpWooScan:{text:''},selWooMethod:{selectedOptionValue:'local_delivery'},tblWooCandidates:{selectedRow:{product_code:'PROD-SYNTHETIC-A'}},
 qWooInventorySearch:{run:async p=>{searchRequest=p;return [{result:{ok:true,products:[{product_code:'PROD-SYNTHETIC-A'}]}}];}},
 qWooAssign:{run:async p=>{assigned++;request=p;return [{result:{ok:true,status:'assigned'}}];}},
 apiWooOrders:{run:async()=>({orders:[{...presented[0],assigned_units:Array.from({length:assigned},(_,i)=>({line_id:'96',code:'PROD-'+i}))}]})},
 apiWooOpenOrder:{run:async p=>{openRequest=p;return {id:214,edit_url:'https://dankmushrooms.net/wp-admin/admin.php?page=wc-orders&action=edit&id=214'};}},navigateTo:async url=>{navigations.push(url);return url;}};
vm.createContext(context);const ui=vm.runInContext('('+fs.readFileSync('appsmith/woo_fulfillment_ui.js','utf8').replace('export default','').replace(/;\s*$/,'')+')',context);context.WooFulfillment=ui;
(async()=>{
 await ui.selectOrder({order_id:'214',customer_name:'Synthetic Customer'});
 assert.strictEqual(ui.lines()[0].name,'Freeze Dried Blue Oyster');
 await context.storeValue('woo_line_id','96');
 await ui.search('');assert.strictEqual(store.woo_candidates.length,1);assert.strictEqual(searchRequest.query,'');assert.strictEqual(searchRequest.external_order_id,'214');assert.strictEqual(searchRequest.line_id,'96');
 await ui.search(' PROD ');assert.strictEqual(searchRequest.query,'PROD');
 await ui.scan('https://qr.example.invalid/PROD-SYNTHETIC-A');assert.strictEqual(request.line_id,'96');assert.strictEqual(request.product_code,'PROD-SYNTHETIC-A');assert.strictEqual(store.woo_line_id,'96');assert.strictEqual(ui.line().remaining,1);
 await ui.assign('PROD-SYNTHETIC-B');assert.strictEqual(ui.line().remaining,0);assert.strictEqual(ui.canAssign(),false);assert(ui.progress().includes('All products assigned'));
 assert((await ui.openOrder()).startsWith('https://dankmushrooms.net/wp-admin/'));
 assert.strictEqual(openRequest.external_order_id,'214');
 for(const invalid of [undefined, null, {}, {id:215,edit_url:'https://dankmushrooms.net/wp-admin/'}, {id:214,edit_url:'https://other.invalid/wp-admin/'}]){
   context.apiWooOpenOrder.run=async()=>invalid;
   await ui.openOrder();assert.strictEqual(navigations.length,1);assert.strictEqual(alerts.at(-1)[1],'error');
 }
 context.apiWooOpenOrder.run=async()=>{throw Error('HTTP 401');};
 await ui.openOrder();assert(alerts.at(-1)[0].includes('HTTP 401'));assert.strictEqual(navigations.length,1);
 context.apiWooOpenOrder.run=async()=>{store.woo_order={order_id:'215'};return {id:214,edit_url:'https://dankmushrooms.net/wp-admin/'};};
 await ui.openOrder();assert.strictEqual(navigations.length,1);assert.strictEqual(alerts.at(-1)[1],'warning');
 store.woo_order=presented[0];
 for(const host of ['', 'appsmith.dankmushrooms.net', 'appsmith-test3.dankmushrooms.net.evil.invalid', 'localhost.evil.invalid',
                    'appsmith-test3.dankmushrooms.net', '127.0.0.1', 'localhost']) {
   context.appsmith.URL={hostname:host};
   const test=['appsmith-test3.dankmushrooms.net','127.0.0.1','localhost'].includes(host);
   const expected=test?'https://shop-test3.dankmushrooms.net':'https://dankmushrooms.net';
   const wrong=test?'https://dankmushrooms.net':'https://shop-test3.dankmushrooms.net';
   for(const origin of [wrong,'https://other.invalid',expected+'.evil.invalid']) {
     const before=navigations.length;
     context.apiWooOpenOrder.run=async()=>({id:214,edit_url:origin+'/wp-admin/admin.php?id=214'});
     await ui.openOrder();assert.strictEqual(navigations.length,before);assert.strictEqual(alerts.at(-1)[1],'error');
   }
   context.apiWooOpenOrder.run=async()=>JSON.stringify({id:214,edit_url:expected+'/wp-admin/admin.php?id=214'});
   assert.strictEqual(await ui.openOrder(),expected+'/wp-admin/admin.php?id=214');
 }
 delete context.appsmith.URL;
 store.woo_order=present([{...woo,id:215}])[0];assert.strictEqual(ui.canAssign(),false);
 assert(ui.progress().includes('No matching MP intake order'));
 assert(ui.progress().includes('Order intake review'));
 store.woo_order=presented[0];context.qWooAssign.run=async()=>{throw Error('Unavailable product');};await assert.rejects(ui.assign('PROD-SYNTHETIC-C'),/Unavailable/);assert.strictEqual(store.woo_busy,false);
 // Delayed candidate queries cannot replace a newly selected order's results.
 let release;context.qWooInventorySearch.run=()=>new Promise(r=>release=r);const pending=ui.search('SYN');await new Promise(r=>setImmediate(r));store.woo_line_id='other';store.woo_candidates=[];release([{result:{ok:true,products:[{product_code:'STALE'}]}}]);await pending;assert.strictEqual(store.woo_candidates.length,0);
 console.log('Woo operator flow: metadata, intake review, QR assignment, partial/full progress, retained selection and stale-response guards passed.');
})().catch(e=>{console.error(e);process.exitCode=1;});
