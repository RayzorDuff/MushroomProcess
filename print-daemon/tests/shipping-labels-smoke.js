'use strict';
const assert=require('assert');
const fs=require('fs');
const os=require('os');
const path=require('path');
const crypto=require('crypto');
const {PDFDocument}=require('pdf-lib');
const {validateArtifact,pollShipping,createTestArtifact}=require('../shipping-labels');

(async()=>{
  assert.ok((await validateArtifact(await createTestArtifact())).length > 0);
  const pdf=await PDFDocument.create();pdf.addPage([288,432]);
  const bytes=Buffer.from(await pdf.save());
  const job={queue_id:66,token:'synthetic',pdf_base64:bytes.toString('base64'),sha256:crypto.createHash('sha256').update(bytes).digest('hex')};
  assert.deepStrictEqual(await validateArtifact(job),bytes);
  await assert.rejects(()=>validateArtifact({...job,sha256:'bad'}),/checksum/);
  const bad=await PDFDocument.create();bad.addPage([288,144]);const small=Buffer.from(await bad.save());
  await assert.rejects(()=>validateArtifact({...job,pdf_base64:small.toString('base64'),sha256:crypto.createHash('sha256').update(small).digest('hex')}),/4x6/);
  const archiveDir=fs.mkdtempSync(path.join(os.tmpdir(),'mp-shipping-'));
  try {
    let calls=[],submissions=0;
    const call=async p=>{calls.push(p);return p.action==='claim'?job:{ok:true};};
    await pollShipping({call,archiveDir,daemon:'synthetic',submit:async file=>{assert.deepStrictEqual(fs.readFileSync(file),bytes);submissions++;return false;}});
    assert.equal(submissions,1);assert.equal(calls.at(-1).result,'failed');
    calls=[];
    await pollShipping({call,archiveDir,daemon:'synthetic',submit:async()=>{submissions++;return true;}});
    assert.equal(submissions,2);assert.equal(calls.at(-1).result,'submitted');
    calls=[];
    await pollShipping({call,archiveDir,daemon:'synthetic',dryRun:true,submit:async()=>{throw Error('Dry run submitted');}});
    assert.equal(calls.at(-1).result,'failed');
    await assert.rejects(()=>pollShipping({archiveDir,daemon:'synthetic',submit:async()=>true,
      call:async p=>{if(p.action==='claim')return job;throw Error('Lost print receipt');}}),/Lost print receipt/);
  } finally {fs.rmSync(archiveDir,{recursive:true,force:true});}
  console.log('Shipping label exact artifact, 4x6 media, failure/reprint, dry run and lost acknowledgement tests passed.');
})().catch(e=>{console.error(e);process.exit(1);});
