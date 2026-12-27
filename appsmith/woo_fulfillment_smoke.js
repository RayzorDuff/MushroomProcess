'use strict';
const fs=require('fs'),vm=require('vm'),assert=require('assert');
const flow=JSON.parse(fs.readFileSync('n8n/workflows/MushroomProcess - Woo Pack and Dispatch - PGSQL.json'));
const code=flow.nodes.find(n=>n.name==='Present Woo fulfillment orders').parameters.jsCode;
const ledger={order_id:'214',status:'processing',currency:'USD',total:'9.95',confirmed:true,lines:[{line_id:'96',quantity:2,erp_item_code:'BLUE',woo_product_id:'35',woo_variation_id:null,woo_sku:'BLUE'}],assigned_units:[]};
const woo={id:214,number:'214',status:'processing',currency:'USD',total:'9.95',date_created:'2026-11-28T01:59:20',billing:{first_name:'Synthetic',last_name:'Customer'},line_items:[{id:96,name:'Freeze Dried Blue Oyster',quantity:2,product_id:35,variation_id:0,sku:'BLUE'}],shipping_lines:[{method_title:'Free Local Delivery',method_id:'flat_rate'}],refunds:[]};
const present=(body,ledgerRows=[ledger])=>new Function('$json','$',code)({body},()=>({first:()=>({json:{orders:ledgerRows}})})).at(0).json.orders;

const presented=present([woo]);
assert.strictEqual(presented[0].customer_name,'Synthetic Customer');
assert.strictEqual(presented[0].lines[0].name,'Freeze Dried Blue Oyster');
assert.strictEqual(presented[0].delivery_method,'local_delivery');
// The production method identifiers decide, whatever the title says; assigned units decide before them.
for(const [method_id,wanted] of [['szbd-shipping-method','local_delivery'],['szbd-shipping-method:5','local_delivery'],['local_delivery','local_delivery'],['pickup_location','pickup'],['pickup_location:0','pickup'],['local_pickup:2','pickup'],['flat_rate','shipping'],['free_shipping:3','shipping']])
  assert.strictEqual(present([{...woo,shipping_lines:[{method_title:'Synthetic',method_id}]}])[0].delivery_method,wanted,method_id);
assert.strictEqual(present([woo],[{...ledger,assigned_units:[{line_id:'96',delivery_method:'pickup'}]}])[0].delivery_method,'pickup');
assert.strictEqual(presented[0].review_required,false);
assert.strictEqual(presented[0].assignment_status,'0 / 2 assigned');

// Unmatched brand-new Woo order reports Awaiting order intake (never misleading Order intake review).
const unmatched=present([{...woo,id:215}])[0];
assert.strictEqual(unmatched.review_required,true);
assert.deepStrictEqual(unmatched.review_reasons,['No matching MP intake order']);
assert.strictEqual(unmatched.assignment_status,'Awaiting order intake');

// Saved in MP but not yet confirmed (no mismatch) reports Processing order intake.
const processingOrder=present([woo],[{...ledger,confirmed:false}])[0];
assert.strictEqual(processingOrder.review_required,false);
assert.strictEqual(processingOrder.assignment_status,'Processing order intake');

// Genuine mismatches report Administrator review required.
assert(present([{...woo,line_items:[]}])[0].review_reasons.includes('Woo did not return purchased line items'));
assert.strictEqual(present([{...woo,line_items:[]}])[0].assignment_status,'Administrator review required');
assert(present([{...woo,line_items:[{...woo.line_items[0],quantity:3}]}])[0].review_reasons.includes('Purchased quantity differs from MP intake'));
assert.strictEqual(present([{...woo,line_items:[{...woo.line_items[0],quantity:3}]}])[0].assignment_status,'Administrator review required');
assert(present([{...woo,refunds:[{id:1}]}])[0].review_reasons.includes('Woo refund needs reconciliation'));
assert.strictEqual(present([{...woo,refunds:[{id:1}]}])[0].assignment_status,'Administrator review required');
assert.strictEqual(present([{...woo,line_items:[{...woo.line_items[0],quantity:3}]}])[0].review_required,true);
assert.strictEqual(present([{...woo,line_items:[{...woo.line_items[0],sku:'OTHER'}]}])[0].review_required,true);
assert.strictEqual(present([{...woo,refunds:[{id:1}]}])[0].review_required,true);

// Assigned progress labels preserved.
const partialLedger={...ledger,assigned_units:[{line_id:'96',code:'PROD-0'}]};
assert.strictEqual(present([woo],[partialLedger])[0].assignment_status,'1 / 2 assigned');
const fullLedger={...ledger,assigned_units:[{line_id:'96',code:'PROD-0'},{line_id:'96',code:'PROD-1'}]};
assert.strictEqual(present([woo],[fullLedger])[0].assignment_status,'All assigned');

let assigned=0,request,searchRequest,openRequest;
const alerts=[], navigations=[];
const intervals=new Map();
const store={woo_order:presented[0],woo_orders:presented,woo_line_id:'96'};
let admissionHandler=async ({orderId})=>({
  admission_stage:'fulfillment',
  operational_state:'ready_for_fulfillment',
  summary:`Order ${orderId} verified.`,
  fulfillment_prerequisites_verified:true,
  inventory:{reservation_confirmed:true},
  erp_links:{sales_order:true,sales_invoice:true,payment_entry:true}
});
let ordersHandler=async()=>({orders:[{...presented[0],assigned_units:Array.from({length:assigned},(_,i)=>({line_id:'96',code:'PROD-'+i}))}]});

const context={
  appsmith:{store,user:{email:'operator@example.invalid'}},
  storeValue:async(k,v)=>{store[k]=v;},
  removeValue:async k=>{delete store[k];},
  resetWidget:async()=>{},
  showAlert:(...args)=>alerts.push(args),
  setInterval:(fn,ms,id)=>{intervals.set(id,{fn,ms});},
  clearInterval:id=>{intervals.delete(id);},
  inpWooScan:{text:''},selWooMethod:{selectedOptionValue:'local_delivery'},tblWooCandidates:{selectedRow:{product_code:'PROD-SYNTHETIC-A'}},
  apiWooAdmission:{run:async p=>admissionHandler(p)},
  qWooInventorySearch:{run:async p=>{searchRequest=p;return [{result:{ok:true,products:[{product_code:'PROD-SYNTHETIC-A'}]}}];}},
  qWooAssign:{run:async p=>{assigned++;request=p;return [{result:{ok:true,status:'assigned'}}];}},
  apiWooOrders:{run:async()=>ordersHandler()},
  qFulfillmentStage:{run:async()=>[{result:{boxes:[],assignments:[]}}]},
  apiWooOpenOrder:{run:async p=>{openRequest=p;throw Error('Unexpected legacy WordPress navigation');}},
  navigateTo:async url=>{navigations.push(url);return url;}
};
vm.createContext(context);
context.CashDesk=vm.runInContext('('+fs.readFileSync('appsmith/cash_desk.js','utf8').replace('export default','').replace(/;\s*$/,'')+')',context);
const ui=vm.runInContext('('+fs.readFileSync('appsmith/woo_fulfillment_ui.js','utf8').replace('export default','').replace(/;\s*$/,'')+')',context);
context.WooFulfillment=ui;

(async()=>{
  // Selecting even a confirmed order coherently refreshes admission and preserves lines.
  await ui.selectOrder({order_id:'214',customer_name:'Synthetic Customer'});
  assert.strictEqual(ui.lines()[0].name,'Freeze Dried Blue Oyster');
  assert.strictEqual(ui.operationalLabel(),'Ready for fulfillment');
  assert(ui.admissionSummary().includes('Last refreshed:'));
  await context.storeValue('woo_line_id','96');
  await ui.search('');assert.strictEqual(store.woo_candidates.length,1);assert.strictEqual(searchRequest.query,'');assert.strictEqual(searchRequest.external_order_id,'214');assert.strictEqual(searchRequest.line_id,'96');
  await ui.search(' PROD ');assert.strictEqual(searchRequest.query,'PROD');

  // Partial assignment preserved across coherent refreshAdmission().
  await ui.scan('https://qr.example.invalid/PROD-SYNTHETIC-A');
  assert.strictEqual(request.line_id,'96');assert.strictEqual(request.product_code,'PROD-SYNTHETIC-A');assert.strictEqual(store.woo_line_id,'96');assert.strictEqual(ui.line().remaining,1);
  await ui.refreshAdmission();
  assert.strictEqual(store.woo_line_id,'96','Partial assignment preserves selected line_id across refresh');
  assert.strictEqual(ui.line().assigned,1,'Partial assignment count preserved across refresh');
  assert.strictEqual(ui.line().remaining,1,'Partial remaining count preserved across refresh');
  assert.strictEqual(ui.canAssign(),true);

  // Full assignment completes order and disables further assignment.
  await ui.assign('PROD-SYNTHETIC-B');assert.strictEqual(ui.line().remaining,0);assert.strictEqual(ui.canAssign(),false);assert(ui.progress().includes('All products assigned'));
  assert.strictEqual(await ui.openOrder(),'Shipment Preparation');
  assert.strictEqual(openRequest,undefined);
  assert.strictEqual(store.shipping_context.order_id,'214');
  context.qFulfillmentStage.run=async()=>[{result:{boxes:[{method:'shipping',postage:'purchased',print_state:'confirmed'}]}}];
  assert.strictEqual(await ui.openOrder(),'Carrier Pickup');
  context.qFulfillmentStage.run=async()=>[{result:{boxes:[{handover_at:'synthetic'}]}}];
  assert.strictEqual(await ui.openOrder(),'Delivery and Completion');
  context.qFulfillmentStage.run=async()=>[{result:{boxes:[{method:'shipping',postage:'purchased',print_state:'confirmed'}],assignments:[{}]}}];
  assert.strictEqual(await ui.openOrder(),'Shipment Preparation');
  const beforeFailure=navigations.length;
  context.qFulfillmentStage.run=async()=>{throw Error('HTTP 401');};
  await assert.rejects(ui.openOrder(),/HTTP 401/);
  assert.strictEqual(navigations.length,beforeFailure);

  // Every scan ends with a result that stays on the page, and only a matching unit is assigned.
  {
    const saved={...store}, search=context.qWooInventorySearch.run, before=assigned;
    store.woo_order={...presented[0],assigned_units:[{code:'PROD-SYNTHETIC-A',assigned_at:'2026-01-01T00:00:00Z'}],
      lines:presented[0].lines.map(line=>({...line,assigned:0,remaining:line.quantity}))};
    store.woo_line_id='96';
    await ui.scan('OLD-LABEL-17');assert(ui.scanStatus().includes('not a Product or Lot QR code'));
    await ui.scan('%E0%A4%A');assert(ui.scanStatus().startsWith('NOT ASSIGNED'));
    await ui.scan('');assert(ui.scanStatus().includes('Nothing was read'));
    await ui.scan('PROD-SYNTHETIC-A');assert(ui.scanStatus().includes('already assigned to this order'));
    context.qWooInventorySearch.run=async()=>[{result:{ok:true,products:[{product_code:'PROD-OTHER'}]}}];
    await ui.scan('PROD-SYNTHETIC-C');assert(ui.scanStatus().includes('does not match'));
    context.qWooInventorySearch.run=async()=>{throw Error('offline');};
    await ui.scan('PROD-SYNTHETIC-C');assert(ui.scanStatus().includes('could not be checked'));

    // An assignment that was saved while the reload failed: the page says so, and scanning again finds the unit.
    const handler=ordersHandler, assign=context.qWooAssign.run, open=structuredClone(store.woo_order);
    context.qWooInventorySearch.run=async()=>[{result:{ok:true,products:[{product_code:'PROD-SYNTHETIC-C'}]}}];
    context.qWooAssign.run=async()=>[{result:{ok:true}}];
    ordersHandler=async()=>{throw Error('timeout');};
    await assert.rejects(ui.scan('PROD-SYNTHETIC-C'),/timeout/);
    assert(ui.scanStatus().startsWith('NOT VERIFIED')&&ui.scanStatus().includes('PROD-SYNTHETIC-C'));
    context.qWooAssign.run=assign;
    context.qWooInventorySearch.run=async()=>[{result:{ok:true,products:[],diagnostic:{code:'PROD-SYNTHETIC-C',reason:'picked'}}}];
    await ui.scan('PROD-SYNTHETIC-C');assert(ui.scanStatus().includes('Refresh orders and check the assigned units'));
    ordersHandler=async()=>({orders:[{...open,assigned_units:[...open.assigned_units,{line_id:'96',code:'PROD-SYNTHETIC-C'}]}]});
    await ui.scan('PROD-SYNTHETIC-C');assert(ui.scanStatus().startsWith('Last scan')&&ui.scanStatus().includes('already assigned to this order'));
    ordersHandler=async()=>({orders:[open]});store.woo_order=open;
    await ui.scan('PROD-SYNTHETIC-C');assert(ui.scanStatus().includes('Choose another eligible unit'));
    ordersHandler=handler;
    // The selection changed while the unit was checked.
    context.qWooInventorySearch.run=async()=>{store.woo_line_id='other';return [{result:{ok:true,products:[{product_code:'PROD-SYNTHETIC-C'}]}}];};
    await ui.scan('PROD-SYNTHETIC-C');assert(ui.scanStatus().includes('selected order or item changed'));
    store.woo_line_id='96';
    assert.strictEqual(assigned,before,'A rejected scan never assigns');
    // One open item is selected together with its matching stock.
    store.woo_line_id='';context.qWooInventorySearch.run=search;await ui.selectOnlyOpenLine();
    assert.strictEqual(store.woo_line_id,'96');assert.strictEqual(store.woo_candidates.length,1);

    // Customer emails: what WooCommerce recorded, and a warning when nothing followed the first assignment.
    const units=[{code:'PROD-SYNTHETIC-A',assigned_at:'2026-01-01T00:00:00Z'}];
    store.woo_order={order_id:'261',status:'processing',assigned_units:units,customer_updates:[]};
    assert(ui.customerUpdates().startsWith('No customer email is recorded, although preparation started'));
    store.woo_order.status='completed';assert(ui.customerUpdates().endsWith('none recorded.'));store.woo_order.status='processing';
    store.woo_order.assigned_units=[];assert(ui.customerUpdates().includes('none yet'));
    store.woo_order.assigned_units=units;
    store.woo_order.customer_updates=[{milestone:'preparing',status:'recorded',withheld:'late',at:'2026-01-01T01:00:00Z'},
      {milestone:'customer_collected',status:'sent',withheld:'',at:'2026-01-01T02:00:00Z'}];
    assert(ui.customerUpdates().includes('Preparing order: no email, the step was already past'));
    assert(ui.customerUpdates().includes('Pickup completed: sent'));
    const recorded=present([{...woo,meta_data:[{key:'_rootedops_mp_fulfillment_events',value:{a:{milestone:'preparing',status:'sent',
      recorded_at:'2026-01-01T01:00:00Z',recipient:'synthetic@example.invalid'},b:{milestone:'order_completed',status:'recorded'}}}]}])[0];
    assert.strictEqual(JSON.stringify(recorded.customer_updates),JSON.stringify([{milestone:'preparing',status:'sent',withheld:'',at:'2026-01-01T01:00:00Z'}]),
      'Only step, result and time reach the page');
    context.qWooInventorySearch.run=search;
    Object.keys(store).forEach(key=>delete store[key]);Object.assign(store,saved);
  }

  // New order awaiting intake -> Processing order intake -> Ready for fulfillment via coherent refresh (no manual loadOrders).
  const order215Awaiting=present([{...woo,id:215}])[0];
  const order215Processing=present([{...woo,id:215}],[{...ledger,order_id:'215',confirmed:false}])[0];
  const order215Ready=present([{...woo,id:215}],[{...ledger,order_id:'215',confirmed:true}])[0];
  store.woo_orders=[presented[0],order215Awaiting];
  let stage=0;
  admissionHandler=async()=>{
    if (stage===0) throw new Error('HTTP 404 order_not_found');
    if (stage===1) return {admission_stage:'intake',operational_state:'processing',summary:'Recording ERP documents and reservation.',fulfillment_prerequisites_verified:false,inventory:{reservation_confirmed:false},erp_links:{sales_order:false,sales_invoice:false,payment_entry:false}};
    return {admission_stage:'fulfillment',operational_state:'ready_for_fulfillment',summary:'Admission complete and reservation confirmed.',fulfillment_prerequisites_verified:true,inventory:{reservation_confirmed:true},erp_links:{sales_order:true,sales_invoice:true,payment_entry:true}};
  };
  ordersHandler=async()=>({orders:[presented[0],stage===0?order215Awaiting:stage===1?order215Processing:order215Ready]});

  await ui.selectOrder({order_id:'215'});
  await context.storeValue('woo_line_id','96');
  assert.strictEqual(ui.operationalState(),'awaiting_order_intake');
  assert.strictEqual(ui.operationalLabel(),'Awaiting order intake');
  assert(ui.progress().includes('Awaiting order intake'));
  assert(!ui.progress().includes('Order intake review'),'Must not render misleading Order intake review');
  assert.strictEqual(ui.canAssign(),false,'Cannot assign while awaiting order intake even if Woo status is processing');
  assert(intervals.has('woo-admission-poll'),'Non-terminal awaiting state starts bounded polling');
  assert.strictEqual(intervals.get('woo-admission-poll').ms,6000);

  stage=1;
  await intervals.get('woo-admission-poll').fn();
  assert.strictEqual(ui.operationalState(),'processing_order_intake');
  assert.strictEqual(ui.operationalLabel(),'Processing order intake');
  assert(ui.progress().includes('Processing order intake'));
  assert.strictEqual(ui.canAssign(),false,'Cannot assign while processing order intake');
  assert(intervals.has('woo-admission-poll'),'Polling continues during processing_order_intake');

  stage=2;
  await intervals.get('woo-admission-poll').fn();
  assert.strictEqual(ui.operationalState(),'ready_for_fulfillment');
  assert.strictEqual(ui.operationalLabel(),'Ready for fulfillment');
  assert.strictEqual(store.woo_order.confirmed,true,'Coherent refresh updated order confirmation without manual Load Woo orders');
  assert.strictEqual(store.woo_order.review_required,false);
  assert.strictEqual(ui.canAssign(),true,'Assignment unlocks once MP reservation confirmed');
  assert(!intervals.has('woo-admission-poll'),'Polling stops automatically on terminal ready_for_fulfillment');

  // Safety gate: canAssign() remains false while unconfirmed even if admission status claims ready.
  ordersHandler=async()=>({orders:[order215Processing]});
  await ui.refreshAdmission();
  assert.strictEqual(store.woo_order.confirmed,false);
  assert.strictEqual(ui.canAssign(),false,'canAssign() must remain false while order.confirmed is false');
  await ui.stopAdmissionPolling();

  // Genuine mismatch renders Administrator review required and blocks assignment.
  const mismatchOrder=present([{...woo,line_items:[{...woo.line_items[0],quantity:3}]}])[0];
  store.woo_order=mismatchOrder;
  delete store.woo_admission;
  assert.strictEqual(ui.canAssign(),false);
  assert.strictEqual(ui.operationalState(),'administrator_review_required');
  assert.strictEqual(ui.operationalLabel(),'Administrator review required');
  assert(ui.progress().includes('Administrator review required'));
  assert(ui.progress().includes('Purchased quantity differs from MP intake'));

  // Selected-order switch mid-refresh discards stale admission and order responses for previous order.
  const orderA=order215Awaiting;
  const orderB=presented[0];
  store.woo_orders=[orderA,orderB];
  store.woo_order=orderA;
  let releaseStaleAdmission;
  admissionHandler=async({orderId})=>{
    if (orderId==='215') return new Promise(resolve=>{releaseStaleAdmission=resolve;});
    return {admission_stage:'fulfillment',operational_state:'ready_for_fulfillment',summary:'Order 214 ready.',fulfillment_prerequisites_verified:true,inventory:{reservation_confirmed:true},erp_links:{sales_order:true,sales_invoice:true,payment_entry:true}};
  };
  ordersHandler=async()=>({orders:[orderA,orderB]});
  const pendingOrderA=ui.refreshAdmission();
  await new Promise(r=>setImmediate(r));
  await ui.selectOrder({order_id:'214'});
  assert.strictEqual(store.woo_order.order_id,'214');
  assert.strictEqual(store.woo_admission.orderId,'214');
  // Now resolve the delayed response for order 215; it must be discarded.
  releaseStaleAdmission({admission_stage:'operator_decision',operational_state:'decision_required',summary:'STALE 215',fulfillment_prerequisites_verified:false});
  await pendingOrderA;
  assert.strictEqual(store.woo_order.order_id,'214','Stale response must not overwrite newly selected order');
  assert.strictEqual(store.woo_admission.orderId,'214','Stale response must not overwrite newly selected order admission');
  assert.strictEqual(ui.operationalLabel(),'Ready for fulfillment');

  // Assign error leaves woo_busy false.
  store.woo_order=presented[0];
  store.woo_line_id='96';
  context.qWooAssign.run=async()=>{throw Error('Unavailable product');};
  await assert.rejects(ui.assign('PROD-SYNTHETIC-C'),/Unavailable/);
  assert.strictEqual(store.woo_busy,false);

  // Cash orders: Processing is not payment. The rules of the dialog itself are in cash_desk_smoke.js.
  const cashOf=state=>({delivery_method:'local_delivery',next_step:'assign',cash:state});
  let current=cashOf({status:'processing',collection:'due',accounting:'not_started',amount_due:'19.97',total:'19.97',preparation_released:true,receipt:null}),received=[];
  context.qWooCash={run:async()=>[{result:JSON.stringify(current)}]};
  context.qWooCashCollect={run:async({payload})=>{received.push(JSON.parse(payload));current=cashOf({...current.cash,collection:'collected',accounting:'pending',amount_due:'0.00',receipt:{amount:'19.97',tendered:'20.00',change_given:'0.03',received_at:'2026-12-24T12:00:00Z'}});return [{result:{ok:true,status:'cash_received',message:'Cash recorded: $19.97.'}}];}};
  Object.assign(context,{chkWooCashReceived:{isChecked:false},chkWooCashChange:{isChecked:false},chkWooCashEarlier:{isChecked:false},inpWooCashAmount:{text:'20'},inpWooCashDay:{text:''},inpWooCashEvidence:{text:''}});
  await ui.loadCash();
  assert(ui.cashSummary().startsWith('CASH DUE: $19.97'));
  assert.strictEqual(ui.deliveryMethod(),'local_delivery');
  assert.strictEqual(ui.canRecordCash(),false,'The operator must confirm the cash');
  context.chkWooCashReceived.isChecked=true;
  assert.strictEqual(ui.canRecordCash(),false,'The change must be confirmed');
  await ui.recordCash();assert.strictEqual(received.length,0);
  context.chkWooCashChange.isChecked=true;
  await ui.recordCash();
  assert.strictEqual(received.length,1);assert.strictEqual(received[0].external_order_id,'214');assert.strictEqual(received[0].tendered,'20.00');
  assert.strictEqual(store.woo_busy,false);assert.strictEqual(ui.cashDue(),false);assert(ui.cashSummary().startsWith('CASH COLLECTED: $19.97'));
  await ui.recordCash();assert.strictEqual(received.length,1,'A recorded receipt is not repeated');
  // What comes next follows the package, not only the assignment.
  for(const [next_step,text] of [['pack','pack the order for local delivery'],['prepare','finish the package'],['start_delivery','start the local delivery'],['confirm_delivery','confirm the delivery'],['done','Nothing left to do']]){
    current={...current,next_step};await ui.loadCash();assert(ui.packingStep().includes(text),next_step);
    assert.strictEqual(/pack the order/.test(ui.packingStep()),next_step==='pack');
  }
  // The WooCommerce list still shows an open unit; the database has them all.
  const older=store.woo_order;store.woo_order={...older,confirmed:true,review_required:false,review_reasons:[],assigned_units:[]};
  current={...current,next_step:'start_delivery',units:{ordered:3,assigned:2}};await ui.loadCash();assert(/remaining/.test(ui.progress()),ui.progress());
  current={...current,units:{ordered:3,assigned:3}};await ui.loadCash();assert(/start the local delivery/.test(ui.progress()),ui.progress());
  store.woo_order=older;
  // A failure to load is shown. It never looks like an order without cash.
  context.qWooCash={run:async()=>{throw Error('permission denied for function mp_commerce_operator_state');}};
  await ui.loadCash();assert(ui.cashSummary().includes('could not be loaded'));assert(!ui.cashSummary().includes('permission denied'));
  context.qWooCash={run:async()=>[{result:{delivery_method:'pickup',next_step:'assign',cash:null}}]};
  await ui.loadCash();assert.strictEqual(ui.cashSummary(),'','Card and zero-balance orders show no cash controls');

  // A slow cash answer for the previous order must not discard the admission status of the selected order.
  store.woo_orders=[orderA,orderB];store.woo_order=orderA;
  const slowCash=[];
  context.qWooCash={run:({external_order_id})=>external_order_id==='215'?new Promise(r=>slowCash.push(r)):Promise.resolve([{result:null}])};
  admissionHandler=async({orderId})=>({admission_stage:'fulfillment',operational_state:'ready_for_fulfillment',summary:`Order ${orderId} ready.`,fulfillment_prerequisites_verified:true});
  const slowOrderA=ui.refreshAdmission();
  await new Promise(r=>setImmediate(r));
  const selectedB=ui.selectOrder({order_id:'214'});
  slowCash.forEach(r=>r([{result:cashOf({status:'processing',collection:'due',amount_due:'99.00'})}]));
  await Promise.all([slowOrderA,selectedB]);
  assert.strictEqual(store.woo_admission.orderId,'214');
  assert.strictEqual(ui.cashDue(),false,'Cash of another order must not be shown');

  // Delayed candidate queries cannot replace a newly selected order's results.
  let release;context.qWooInventorySearch.run=()=>new Promise(r=>release=r);const pending=ui.search('SYN');await new Promise(r=>setImmediate(r));store.woo_line_id='other';store.woo_candidates=[];release([{result:{ok:true,products:[{product_code:'STALE'}]}}]);await pending;assert.strictEqual(store.woo_candidates.length,0);

  console.log('Woo operator flow: coherent refresh, 6-state wording, bounded polling, partial assignment, retained selection and stale-response guards passed.');
})().catch(e=>{console.error(e);process.exitCode=1;});
