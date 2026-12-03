'use strict';
// Carrier PDF passthrough: no product rendering and no shared 4x2 scaling options.
const crypto = require('crypto');
const fs = require('fs');
const path = require('path');
const { PDFDocument } = require('pdf-lib');

async function validateArtifact(job) {
  const bytes = Buffer.from(job.pdf_base64 || '', 'base64');
  if (bytes.length > 2 * 1024 * 1024 || crypto.createHash('sha256').update(bytes).digest('hex') !== job.sha256) {
    throw new Error('Shipping label artifact checksum/size mismatch');
  }
  const pdf = await PDFDocument.load(bytes);
  const pages = pdf.getPages();
  if (pages.length !== 1 || Math.abs(pages[0].getWidth() - 288) > 1 ||
      Math.abs(pages[0].getHeight() - 432) > 1 || pages[0].getRotation().angle % 360 !== 0) {
    throw new Error('Carrier label must be a single portrait 4x6 PDF; no scaling is allowed');
  }
  return bytes;
}

async function pollShipping({ call, submit, archiveDir, daemon, dryRun = false }) {
  const job = await call({ action: 'claim', daemon });
  if (!job?.queue_id) return;
  let result = 'failed', error = '';
  try {
    const bytes = await validateArtifact(job);
    const file = path.join(archiveDir, `shipping-${Number(job.queue_id)}-${job.sha256}.pdf`);
    fs.writeFileSync(file, bytes, { mode: 0o600 });
    if (dryRun) throw new Error('Dry run: saved label; no physical print submitted');
    if (!(await submit(file))) throw new Error('Shipping printer submission failed; inspect output before reprint');
    result = 'submitted';
  } catch (e) {
    error = String(e.message || e).slice(0, 500);
  }
  // If this acknowledgement fails, the durable claim stays Printing. It is NEVER
  // reclaimed automatically: an operator checks physical output before recovery.
  await call({ action: 'result', daemon, queue_id: job.queue_id, token: job.token, result, error });
  return { result, error };
}

module.exports = { validateArtifact, pollShipping };
