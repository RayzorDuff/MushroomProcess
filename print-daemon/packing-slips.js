'use strict';
// Packing slips (US Letter) for the sheet printer. The PDF is complete; this file checks it and hands it over.
const crypto = require('crypto');
const fs = require('fs');
const path = require('path');
const { PDFDocument } = require('pdf-lib');

async function validateSlip(job) {
  const bytes = Buffer.from(job.pdf_base64 || '', 'base64');
  if (bytes.length > 4 * 1024 * 1024 || crypto.createHash('sha256').update(bytes).digest('hex') !== job.sha256) {
    throw new Error('Packing slip checksum/size mismatch');
  }
  const pages = (await PDFDocument.load(bytes)).getPages();
  if (!pages.length || pages.length > 40 || pages.some(page => Math.abs(page.getWidth() - 612) > 1 ||
      Math.abs(page.getHeight() - 792) > 1 || page.getRotation().angle % 360 !== 0)) {
    throw new Error('Packing slip must be a portrait US Letter PDF');
  }
  return bytes;
}

async function pollPackingSlips({ call, submit, tempDir, daemon, dryRun = false }) {
  const job = await call({ action: 'claim', daemon });
  if (!job?.job_id) return;
  let result = 'failed', error = '', file;
  try {
    const bytes = await validateSlip(job);
    file = path.join(tempDir, `packing-slip-${Number(job.job_id)}.pdf`);
    fs.writeFileSync(file, bytes, { mode: 0o600 });
    if (dryRun) throw new Error('Dry run: nothing was printed');
    if (!(await submit(file))) throw new Error('The sheet printer did not accept the packing slip');
    result = 'submitted';
  } catch (e) {
    error = String(e.message || e).slice(0, 500);
  } finally {
    // The database keeps the document. No customer address stays on the print computer.
    if (file) fs.rmSync(file, { force: true });
  }
  // Without this answer the job stays "printing". It is never claimed again: an operator checks the printer first.
  await call({ action: 'result', daemon, job_id: job.job_id, token: job.token, result, error });
  return { result, error };
}

module.exports = { validateSlip, pollPackingSlips };
