'use strict';
const fs=require('fs'),assert=require('assert'),cp=require('child_process'),os=require('os'),path=require('path'),vm=require('vm');
const temp=fs.mkdtempSync(path.join(os.tmpdir(),'woo-page-'));
try {
 const before=JSON.parse(fs.readFileSync('appsmith/MushroomProcess.json'));
 cp.execFileSync('python3',['scripts/render_woo_fulfillment_page.py','--output',path.join(temp,'app.json')]);
 const app=JSON.parse(fs.readFileSync(path.join(temp,'app.json')));
 for(const page of before.pageList.filter(p=>p.unpublishedPage.name!=='Fulfillment')) assert.deepStrictEqual(app.pageList.find(p=>p.unpublishedPage.name===page.unpublishedPage.name),page);
 assert.deepStrictEqual(app.datasourceList,before.datasourceList);
 const page=app.pageList.find(p=>p.unpublishedPage.name==='Fulfillment');
 for(const side of ['publishedPage','unpublishedPage']) {
  const layout=page[side].layouts[0], widgets=Object.fromEntries(layout.dsl.children.map(w=>[w.widgetName,w]));
  assert.deepStrictEqual(layout.layoutOnLoadActions,[]);
  for(const name of ['tblFulfillmentOrders','btnManualReconcile','btnMarkAccounted','btnWooCashReceived','btnWooDispatch','btnWooTracking','inpWooCarrier','inpWooPackage']) assert.strictEqual(widgets[name].isVisible,false,name);
  assert.strictEqual(widgets.scnWooInventory.type,'CODE_SCANNER_WIDGET');
  assert(widgets.scnWooInventory.onCodeDetected.includes('WooFulfillment.scan'));
  assert(widgets.btnWooLabel.onClick.includes('WooFulfillment.openOrder'));
  for(const name of ['tblWooOrders','tblWooLines','tblWooCandidates','tblWooAssigned']) {
   const table=widgets[name];assert.strictEqual(table.isVisible,true);
   const aliases=Object.values(table.primaryColumns).map(c=>c.alias);
   assert.strictEqual(new Set(aliases).size,aliases.length);
   for(const [key,c] of Object.entries(table.primaryColumns)) assert.strictEqual(c.alias,key);
  }
 }
 const collection=app.actionCollectionList.find(c=>c.id==='Fulfillment_WooFulfillment');
 assert.strictEqual(collection.unpublishedCollection.body,fs.readFileSync('appsmith/woo_fulfillment_ui.js','utf8'));
 require('./woo_workflow_configuration_smoke');
 console.log('Woo page: legacy controls hidden, no Ecwid autoload, scanner, named columns and unrelated pages preserved.');
}finally{fs.rmSync(temp,{recursive:true,force:true});}
