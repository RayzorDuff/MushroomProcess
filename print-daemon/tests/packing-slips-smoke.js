'use strict';
const assert = require('assert');
const crypto = require('crypto');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawnSync } = require('child_process');
const { PDFDocument } = require('pdf-lib');
const { validateSlip, pollPackingSlips } = require('../packing-slips');

const job = async sizes => {
  const pdf = await PDFDocument.create();
  sizes.forEach(size => pdf.addPage(size));
  const bytes = Buffer.from(await pdf.save());
  return { job_id: 7, token: 'synthetic', pdf_base64: bytes.toString('base64'), sha256: crypto.createHash('sha256').update(bytes).digest('hex') };
};
(async () => {
  const letter = await job([[612, 792], [612, 792]]);
  assert.ok((await validateSlip(letter)).length);
  await assert.rejects(validateSlip({ ...letter, sha256: 'bad' }), /checksum/);
  for (const size of [[288, 432], [792, 612]]) await assert.rejects(validateSlip(await job([size])), /US Letter/);

  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'mp-packing-slips-'));
  try {
    const run = async (claimed, submit, more = {}) => {
      const calls = [];
      await pollPackingSlips({ daemon: 'synthetic', tempDir: dir, submit, ...more,
        call: async packet => { calls.push(packet); return packet.action === 'claim' ? claimed : { ok: true }; } });
      assert.deepEqual(fs.readdirSync(dir).filter(name => name.endsWith('.pdf')), [], 'no customer document stays on disk');
      return calls;
    };
    let printed = 0;
    const print = async file => { assert.equal(fs.readFileSync(file).toString('base64'), letter.pdf_base64); printed++; return true; };
    assert.equal((await run({}, print)).length, 1);
    assert.deepEqual((await run(letter, print)).at(-1), { action: 'result', daemon: 'synthetic', job_id: 7, token: 'synthetic', result: 'submitted', error: '' });
    assert.equal(printed, 1);
    assert.equal((await run(letter, async () => false)).at(-1).result, 'failed');
    assert.equal((await run({ ...letter, sha256: 'bad' }, print)).at(-1).result, 'failed');
    assert.match((await run(letter, print, { dryRun: true })).at(-1).error, /Dry run/);
    assert.equal(printed, 1);

    // The daemon refuses an incomplete set-up before it claims anything.
    const check = extra => spawnSync(process.execPath, [path.resolve(__dirname, '../print-daemon.js'), '--env-file', path.join(dir, 'none.env'), '--check-config'], {
      cwd: dir, encoding: 'utf8', timeout: 10000, env: { ...process.env, LOG_DIR: dir, TEMP_DIR: dir, LOG_TO_FILE: 'false', LOG_TO_CONSOLE: 'true', ENV_FILE: '', DOTENV_CONFIG_PATH: '',
        PACKING_SLIPS_ENABLED: 'true', STERI_SHEET_PRINTER: 'SyntheticLaser', PACKING_SLIP_API_URL: 'https://invalid.example/slips', PACKING_SLIP_API_KEY: 'x'.repeat(32), ...extra } });
    fs.writeFileSync(path.join(dir, 'none.env'), '');
    const output = result => result.stdout + result.stderr;
    assert.match(output(check({})), /Packing slip configuration validated/);
    assert.match(output(check({ STERI_SHEET_PRINTER: '' })), /require STERI_SHEET_PRINTER/);
    assert.match(output(check({ PACKING_SLIP_API_KEY: 'short' })), /32 characters/);
    assert.match(output(check({ SHIPPING_ONLY: 'true', ENABLE_STERI_SHEETS: 'false' })), /not the shipping-only one/);
  } finally { fs.rmSync(dir, { recursive: true, force: true }); }
  console.log('Packing slip media, failure, dry run, clean-up and configuration tests passed.');
})().catch(error => { console.error(error); process.exit(1); });
