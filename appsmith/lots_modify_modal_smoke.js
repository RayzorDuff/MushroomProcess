'use strict';
// Modify Lots modal: reopening resets the form, and every action it offers is one
// that public.mp_lots_modify recognizes (#76).
const fs=require('fs'),assert=require('assert');
const app=JSON.parse(fs.readFileSync('appsmith/MushroomProcess.json','utf8'));
const sql=fs.readFileSync('schema/pgsql/history/bootstrap/008_lot_actions.sql','utf8');
const fn=sql.slice(sql.indexOf('FUNCTION public.mp_lots_modify('));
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
  const LotsPage=new Function('resetWidget','inpModifyNotes','txtModifyContent','showModal','modalModifyLots',body)(
    async name=>calls.push(`reset ${name}`),
    {setValue:async v=>calls.push(`notes "${v}"`)},
    {setText:async()=>calls.push('summary')},
    async name=>calls.push(`show ${name}`),
    {name:'modalModifyLots'});
  LotsPage.validateAndWarnLotModal=()=>true;
  LotsPage.formatSelectedLots=()=>'';
  await LotsPage.openModifyModal();
  await LotsPage.openModifyModal();
  const once=['reset chkbxgrpModifyAction','notes ""','summary','show modalModifyLots'];
  assert.deepStrictEqual(calls,[...once,...once],`${collectionKey}: reopening does not reset the modal`);
}

(async()=>{
  await check('unpublishedPage','unpublishedCollection');
  await check('publishedPage','publishedCollection');
  console.log('Modify Lots modal checks passed');
})().catch(e=>{console.error(e);process.exit(1);});
