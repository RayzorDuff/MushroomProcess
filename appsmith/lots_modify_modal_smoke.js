'use strict';
// Modify Lots modal: reopening resets the form, every action it offers is one that
// PostgreSQL recognizes, and a casing source is optional (#76).
const fs=require('fs'),assert=require('assert');
const app=JSON.parse(fs.readFileSync('appsmith/MushroomProcess.json','utf8'));
const sql=fs.readFileSync('schema/pgsql/migrations/119_inventory_transitions.sql','utf8');
const fn=sql.slice(sql.indexOf('FUNCTION public.mp_lots_modify_with_casing('));
const known=[...fn.slice(0,fn.indexOf('ELSE v_action')).matchAll(/WHEN '(\w+)' THEN '\w+'/g)].map(m=>m[1]);
assert(known.includes('ApplyCasing'),'action list not found in mp_lots_modify');

const collection=app.actionCollectionList.find(c=>c.unpublishedCollection.name==='LotsPage');
const page=key=>app.pageList.find(p=>p[key].name==='Lots')[key];
function widget(node,name){
  if(node.widgetName===name)return node;
  for(const child of node.children||[]){const found=widget(child,name);if(found)return found;}
}

async function check(pageKey,collectionKey){
  const dsl=page(pageKey).layouts[0].dsl;
  const actions=widget(dsl,'chkbxgrpModifyAction');
  assert.deepStrictEqual(JSON.parse(actions.defaultSelectedValues),[],`${pageKey}: an action is preselected`);
  assert.strictEqual(widget(dsl,'inpModifyNotes').defaultText,'');
  assert.strictEqual(widget(dsl,'btnModifyLots').onClick,'{{ LotsPage.openModifyModal() }}');
  const offered=(actions.options||actions.sourceData).map(o=>o.value);
  assert.deepStrictEqual(offered.filter(v=>!known.includes(v)),[],`${pageKey}: actions unknown to mp_lots_modify`);

  const calls=[];
  const body=collection[collectionKey].body.replace(/^\s*export default/,'return');
  const actionBox={selectedValues:[]},source={selectedOptionValue:''};
  const qCasingSourceLots={data:[{nocopk:7,label:'LOT-C'}],run:async()=>{calls.push('sources');throw new Error('offline');}};
  const LotsPage=new Function('chkbxgrpModifyAction','selModifyCasingLot','qCasingSourceLots','showAlert','resetWidget','inpModifyNotes','txtModifyContent','showModal','modalModifyLots',body)(
    actionBox,source,qCasingSourceLots,()=>{},
    async name=>calls.push(`reset ${name}`),
    {setValue:async v=>calls.push(`notes "${v}"`)},
    {setText:async()=>calls.push('summary')},
    async name=>calls.push(`show ${name}`),
    {name:'modalModifyLots'});
  LotsPage.validateAndWarnLotModal=()=>true;
  LotsPage.formatSelectedLots=()=>'';
  await LotsPage.openModifyModal();
  await LotsPage.openModifyModal();
  const once=['reset chkbxgrpModifyAction','reset selModifyCasingLot','notes ""','sources','summary','show modalModifyLots'];
  assert.deepStrictEqual(calls,[...once,...once],`${collectionKey}: reopening does not reset the modal`);

  // The source is sent only with Apply Casing, and casing needs none.
  const picker=widget(dsl,'selModifyCasingLot');
  assert.strictEqual(picker.defaultOptionValue,'');
  assert.strictEqual(picker.isVisible,'{{ LotsPage.modifyAppliesCasing() }}');
  assert.deepStrictEqual(LotsPage.casingSourceOptions().map(o=>o.value),['','7']);
  LotsPage.canOpenLotModal=()=>true;
  const sent=()=>LotsPage.sql.num(LotsPage.modifyCasingLotId());
  source.selectedOptionValue='7'; actionBox.selectedValues=['ModifyFAE'];
  assert.strictEqual(sent(),'NULL',`${collectionKey}: a hidden casing source would be saved`);
  actionBox.selectedValues=['ApplyCasing'];
  assert.strictEqual(sent(),'7');
  source.selectedOptionValue='';
  assert.strictEqual(sent(),'NULL'); assert.strictEqual(LotsPage.canSubmitModify(),true);
  const query=app.actionList.find(a=>a.id==='Lots_qModifyLots')[collectionKey.replace('Collection','Action')].actionConfiguration.body;
  assert(query.includes('p_casing_lot_id => {{ LotsPage.sql.num(LotsPage.modifyCasingLotId()) }}::bigint'));
}

(async()=>{
  await check('unpublishedPage','unpublishedCollection');
  await check('publishedPage','publishedCollection');
  console.log('Modify Lots modal checks passed');
})().catch(e=>{console.error(e);process.exit(1);});
