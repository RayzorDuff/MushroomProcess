'use strict';
const assert = require('assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const {spawnSync} = require('child_process');
const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'mp-ship-config-'));
const envFile = path.join(dir, 'synthetic.env');
fs.writeFileSync(envFile, '');
const script = path.resolve(__dirname, '../print-daemon.js');
const env = {...process.env, SHIPPING_ONLY:'true', SHIPPING_PRINT_ENABLED:'true', ENABLE_STERI_SHEETS:'false',
  SHIPPING_PRINTER_NAME:'SyntheticPrinter', SHIPPING_PRINT_API_URL:'https://invalid.example/webhook/print',
  SHIPPING_PRINT_API_KEY:'x'.repeat(32), LOG_DIR:dir, TEMP_DIR:dir, LOG_TO_FILE:'false', LOG_TO_CONSOLE:'true',
  DAEMON_INSTANCE_ID:'synthetic', ENV_FILE:'', DOTENV_CONFIG_PATH:''};
function run(extra) {
  return spawnSync(process.execPath, [script,'--env-file',envFile,'--check-config'], {
    env:{...env,...extra}, cwd:dir, encoding:'utf8', timeout:10000
  });
}
try {
  const good=run({});
  assert.equal(good.status,0,good.stdout+good.stderr);
  assert.match(good.stdout,/Shipping configuration validated/);
  assert.doesNotMatch(good.stdout,/Resolved NocoDB table|NocoDB config/);
  for (const extra of [
    {SHIPPING_PRINT_API_KEY:''},{SHIPPING_PRINT_API_URL:''},{SHIPPING_PRINT_API_URL:'file:///tmp/test'},
    {SHIPPING_PRINT_ENABLED:'false'},{ENABLE_STERI_SHEETS:'true'}
  ]) {
    const bad=run(extra);
    assert.equal(bad.status,1,JSON.stringify(extra)+bad.stdout+bad.stderr);
  }
  console.log('Shipping-only config is fail-closed and bypasses production queue resolution.');
} finally {fs.rmSync(dir,{recursive:true,force:true});}
