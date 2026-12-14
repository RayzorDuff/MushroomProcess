import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const script = fileURLToPath(new URL("../pretty-json.mjs", import.meta.url));
const fixture = () => ({
  actionList: [
    {id:"Page_a", unpublishedAction:{name:"a", actionConfiguration:{body:"SELECT 1"}}},
    {id:"Page_b", unpublishedAction:{name:"b", actionConfiguration:{body:"SELECT 2"}}},
  ],
  actionCollectionList:[{id:"Page_JS", body:"original"}],
  pageList:[{id:"Page", unpublishedPage:{layouts:[{dsl:{children:[{widgetId:"a"},{widgetId:"b"}]}}]}}],
  datasourceList:[{name:"db", datasourceConfiguration:{url:"placeholder"}}],
});
function run(t, baseline, deployed, options = []) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "pretty-json-test-"));
  t.after(() => fs.rmSync(dir, {recursive:true, force:true}));
  const a=path.join(dir,"baseline.json"), b=path.join(dir,"export.json"), c=path.join(dir,"candidate.json");
  fs.writeFileSync(a,JSON.stringify(baseline,null,2)+"\n");
  fs.writeFileSync(b,JSON.stringify(deployed));
  const result=spawnSync(process.execPath,[script,"--in",b,"--out",c,"--baseline",a,...options],{encoding:"utf8"});
  assert.equal(result.status,0,result.stderr);
  assert.equal(fs.statSync(c).mode & 0o777,0o600);
  return {result, candidate:JSON.parse(fs.readFileSync(c,"utf8")), bytes:fs.readFileSync(c,"utf8"), a,b,c};
}
test("baseline eliminates record and object key ordering churn",t=>{
  const original=fixture(), exported=structuredClone(original);
  exported.actionList.reverse();
  exported.actionList[0]={unpublishedAction:exported.actionList[0].unpublishedAction,id:"Page_b"};
  const {result,bytes}=run(t,original,exported);
  assert.equal(bytes,JSON.stringify(original,null,2)+"\n");
  assert.match(result.stdout,/Structural difference groups: 0/);
});
test("keeps new fields, removed records, changed SQL, datasource and nested order",t=>{
  const original=fixture(), exported=structuredClone(original);
  exported.actionList.pop();
  exported.actionList[0].unpublishedAction.actionConfiguration.body="SELECT 99";
  exported.actionList[0].newField=true;
  exported.pageList[0].unpublishedPage.layouts[0].dsl.children.reverse();
  exported.datasourceList[0].datasourceConfiguration.url="private-example-value";
  const {result,candidate}=run(t,original,exported);
  assert.deepEqual(candidate,exported);
  assert.match(result.stdout,/removed record/);
  assert.match(result.stdout,/actionConfiguration.body/);
  assert.doesNotMatch(result.stdout,/SELECT 99|private-example-value/);
});
test("ambiguous identities retain original array order",t=>{
  const original=fixture(), exported=structuredClone(original);
  exported.actionList[1].id=exported.actionList[0].id;
  const {result,candidate}=run(t,original,exported);
  assert.deepEqual(candidate,exported);
  assert.match(result.stdout,/missing or duplicate identities/);
});
test("refuses to overwrite input or canonical baseline",t=>{
  const original=fixture(), {a,b}=run(t,original,original);
  for(const output of [a,b]){
    const result=spawnSync(process.execPath,[script,"--in",b,"--out",output,"--baseline",a],{encoding:"utf8"});
    assert.notEqual(result.status,0);
  }
});
test("retains generic formatter behavior",t=>{
  const {a,c}=run(t,fixture(),fixture());
  const result=spawnSync(process.execPath,[script,"--in",a,"--out",c,"--sort-keys"],{encoding:"utf8"});
  assert.equal(result.status,0,result.stderr);
  assert.deepEqual(JSON.parse(fs.readFileSync(c,"utf8")),fixture());
});

test("page records without top-level IDs align by unique logical page name",t=>{
  const original=fixture();
  original.pageList=[{unpublishedPage:{name:"First"}},{unpublishedPage:{name:"Second"}}];
  const exported=structuredClone(original);
  exported.pageList.reverse();
  const {bytes,result}=run(t,original,exported);
  assert.equal(bytes,JSON.stringify(original,null,2)+"\n");
  assert.match(result.stdout,/Structural difference groups: 0/);
});
test("creation metadata remains visible rather than silently discarded",t=>{
  const original=fixture(), exported=structuredClone(original);
  exported.actionList[0].unpublishedAction.createdAt="2026-12-13T00:00:00Z";
  const {result,candidate}=run(t,original,exported);
  assert.deepEqual(candidate,exported);
  assert.match(result.stdout,/createdAt \[added\]/);
});
