// Combined native Appsmith CE 2.4.2 Playwright acceptance (#102, #204, #91, #208, #320).
let pw; try { pw = require('playwright'); } catch { pw = require('playwright-core'); }
const fs = require('fs'), {RO320_BASE: base, RO320_PASSWORD: password, RO320_OUT: out} = process.env;
const app = JSON.parse(fs.readFileSync(out + '/app.json'));
const need = (ok, what) => { console.log((ok ? 'ok   ' : 'FAIL ') + what); if (!ok) throw new Error(what); };
(async () => {
  const browser = await pw.chromium.launch({headless: true});
  const ctx = await browser.newContext({viewport: {width: 1600, height: 1100}, serviceWorkers: 'block'});
  await ctx.route('**/*', r => r.request().url().startsWith(base + '/') || /^(data|blob):/.test(r.request().url()) ? r.continue() : r.abort());
  const page = await ctx.newPage();
  let shot = 0; const snap = n => page.screenshot({path: `${out}/${String(++shot).padStart(2, '0')}-${n}.png`});
  const bad = {}; const watch = (p, n) => p.on('console', m => { if (/reactive dependency|cyclic dependenc|misuse/i.test(m.text())) (bad[n] ||= []).push(m.text().slice(0, 200)); });
  watch(page, 'Fulfillment');
  try {
    await page.goto(base + '/user/login');
    await page.fill('input[name="username"]', app.email); await page.fill('input[name="password"]', password);
    await page.click('button[type="submit"]'); await page.waitForURL(u => !/\/user\/login/.test(String(u)), {timeout: 60000});
    const url = n => { const p = app.pages.find(x => x.name === n); return `${base}/app/mushroomprocess/${p.slug}-${p.id}`; };
    const W = n => page.locator(`[data-widgetname-cy="${n}"]`), B = n => W(n).locator('button').first();
    const text = async n => (await W(n).count()) ? (await W(n).innerText().catch(() => '')).replace(/\s+/g, ' ').trim() : '';
    const until = async (f, what, ms = 40000) => { const end = Date.now() + ms; while (Date.now() < end) { if (await f().catch(() => false)) return need(true, what); await page.waitForTimeout(400); } await snap('timeout'); need(false, what); };
    const press = async (n, count = 1) => { await B(n).scrollIntoViewIfNeeded(); const b = await B(n).boundingBox(); await page.mouse.click(b.x + b.width / 2, b.y + b.height / 2, {clickCount: count, delay: 30}); };
    const visible = async n => (await W(n).count()) > 0 && await W(n).first().isVisible();
    const fillIn = async (n, v) => { const i = W(n).locator('input,textarea').first(); await i.scrollIntoViewIfNeeded(); await i.fill(v); await page.keyboard.press('Tab'); await page.waitForTimeout(600); };
    const clickTableCell = async (tbl, label) => { const c = W(tbl).getByText(label, {exact: true}).first(); await c.scrollIntoViewIfNeeded(); const b = await c.boundingBox(); await page.mouse.click(b.x + 4, b.y + b.height / 2); };

    // 1. Product Fulfillment cash controls (#320 / 109)
    const tick = async () => { const i = W('chkWooCashReceived').locator('input[type=checkbox]').first(); await i.click({force: true}); await page.waitForTimeout(700); need(await i.isChecked(), 'confirmation ticked'); };
    await page.goto(url('Fulfillment')); await W('btnWooRefresh').waitFor({timeout: 90000}); await page.waitForTimeout(3000);
    await press('btnWooRefresh'); await until(async () => await W('tblWooOrders').getByText('Synthetic Pickup', {exact: true}).count() > 0, 'orders listed');
    need(!await visible('btnWooCashRecord'), 'no cash control before an order is selected');

    await clickTableCell('tblWooOrders', 'Synthetic Pickup');
    await until(async () => /CASH DUE: \$20\.00/.test(await text('txtWooCash')), 'unpaid pickup order shows CASH DUE: $20.00');
    need(await B('btnWooCashRecord').isDisabled(), 'record button is off without amount and confirmation');
    await fillIn('inpWooCashAmount', '20.00'); need(await B('btnWooCashRecord').isDisabled(), 'still off without the confirmation');
    await tick(); await fillIn('inpWooCashAmount', '19.99'); need(await B('btnWooCashRecord').isDisabled(), 'still off for a partial amount');
    await fillIn('inpWooCashAmount', '20.00'); await until(async () => !await B('btnWooCashRecord').isDisabled(), 'on for the full amount with confirmation');
    await press('btnWooCashRecord', 2); await until(async () => /Cash received: \$20\.00/.test(await text('txtWooCash')), 'receipt shown after a double click');
    await until(async () => !await visible('btnWooCashRecord'), 'record controls are gone'); await snap('fulfillment-cash-recorded');

    await clickTableCell('tblWooOrders', 'Synthetic Prepaid Cash');
    await until(async () => /Record the cash to release this order/.test(await text('txtWooCash')), 'order without an approved method waits for the cash');
    await fillIn('inpWooCashAmount', '20.00'); await tick(); await until(async () => !await B('btnWooCashRecord').isDisabled(), 'record button on');
    await press('btnWooCashRecord'); await until(async () => /Cash received: \$20\.00/.test(await text('txtWooCash')), 'second order recorded');

    await clickTableCell('tblWooOrders', 'Synthetic Card'); await page.waitForTimeout(4000);
    need(!await visible('btnWooCashRecord') && !/cash/i.test(await text('txtWooCash')), 'card order shows no cash controls');
    await page.reload(); await W('btnWooRefresh').waitFor({timeout: 90000}); await page.waitForTimeout(3000); await press('btnWooRefresh'); await page.waitForTimeout(3000);
    await clickTableCell('tblWooOrders', 'Synthetic Pickup');
    await until(async () => /Cash received: \$20\.00/.test(await text('txtWooCash')) && !await visible('btnWooCashRecord'), 'after reload the receipt is still shown');

    // 2. Inventory Reconciliation lifecycle state discrepancy confirm & decline (#208 / 110)
    watch(page, 'Inventory - Reconcile');
    await page.goto(url('Inventory - Reconcile')); await W('btnReconStart').waitFor({timeout: 90000}); await page.waitForTimeout(3000);
    await W('selReconLocation').locator('button, .select-button').first().click();
    await page.getByText('Fruiting Chamber', {exact: true}).first().click();
    await page.waitForTimeout(600);
    await press('btnReconStart');
    await until(async () => /Expected lot state: Fruiting/.test(await text('txtReconStatus')), 'reconciliation shows Fruiting Chamber expected lot state');

    await fillIn('inpReconProductNumber', 'LOT-REH-REC1');
    await press('btnReconAddProduct');
    await until(async () => await visible('txtStateCorrectionPrompt') && /LOT-REH-REC1.*Colonizing.*Fruiting/i.test(await text('txtStateCorrectionPrompt')), 'reconciliation prompts for Colonizing lot in Fruiting Chamber');
    await snap('recon-state-modal');
    await press('btnStateCorrectionConfirm');
    await until(async () => !await visible('txtStateCorrectionPrompt') && /State corrections: 1/.test(await text('txtReconSummary')), 'reconciliation confirms state correction without double-counting');

    await fillIn('inpReconProductNumber', 'LOT-REH-REC2');
    await press('btnReconAddProduct');
    await until(async () => await visible('txtStateCorrectionPrompt') && /LOT-REH-REC2/i.test(await text('txtStateCorrectionPrompt')), 'reconciliation prompts for second Colonizing lot');
    await press('btnStateCorrectionDecline');
    await until(async () => !await visible('txtStateCorrectionPrompt') && /Unresolved state discrepancies: 1/.test(await text('txtReconSummary')), 'reconciliation decline retains unresolved discrepancy');
    await snap('recon-after-confirm-and-decline');

    // 3. Harvest lifecycle correction (manual + QR) & multi-lot harvest (#102, #204, #208)
    watch(page, 'Harvest');
    await page.goto(url('Harvest')); await W('tblLots').waitFor({timeout: 90000}); await page.waitForTimeout(3000);
    await until(async () => await W('tblLots').getByText('LOT-REH-HARV1', {exact: true}).count() > 0, 'harvest lists synthetic lots');
    await fillIn('inpHarvestWeightG', '320');
    await fillIn('inpHarvestNotes', 'Combined rehearsal batch');
    await clickTableCell('tblLots', 'LOT-REH-HARV1');
    await until(async () => await visible('txtStateCorrectionPrompt') && /LOT-REH-HARV1.*Colonizing.*Fruiting/i.test(await text('txtStateCorrectionPrompt')), 'harvest manual selection prompts for Colonizing lot');
    await snap('harvest-state-modal');
    await press('btnStateCorrectionConfirm');
    await until(async () => !await visible('txtStateCorrectionPrompt') && await W('inpHarvestWeightG').locator('input').first().inputValue() === '320', 'harvest correction closed modal and preserved entered weight');
    need(await W('inpHarvestNotes').locator('input,textarea').first().inputValue() === 'Combined rehearsal batch', 'harvest correction preserved entered notes');

    // Add second fruiting lot of same strain for multi-lot harvest submission
    await clickTableCell('tblLots', 'LOT-REH-HARV2');
    await until(async () => /Harvest 2 Lots/.test(await text('btnSubmitHarvestLot')) && !await B('btnSubmitHarvestLot').isDisabled(), 'multi-lot harvest ready for 2 lots');
    await snap('harvest-multi-lot-ready');
    await press('btnSubmitHarvestLot');
    await until(async () => await W('inpHarvestWeightG').locator('input').first().inputValue() === '', 'multi-lot harvest submitted and reset form');

    // Harvest QR lookup of Colonizing lot -> prompts correction -> confirms -> activates QR context
    await fillIn('inpQrCode', 'https://qr.danks.store/r?i=LOT-REH-HARVQR');
    await press('btnQrLookup');
    await until(async () => await visible('txtStateCorrectionPrompt') && /LOT-REH-HARVQR.*Colonizing.*Fruiting/i.test(await text('txtStateCorrectionPrompt')), 'harvest QR scan prompts for Colonizing lot');
    await press('btnStateCorrectionConfirm');
    await until(async () => !await visible('txtStateCorrectionPrompt') && /LOT-REH-HARVQR/.test(await text('txtQrContext')), 'harvest QR context activated after correction');
    await snap('harvest-qr-after-correction');

    // 4. Administration -> Settings read, authorized write, audit history (#91 / 108)
    watch(page, 'Settings');
    await page.goto(url('Settings')); await W('tblSettings').waitFor({timeout: 90000}); await page.waitForTimeout(3000);
    await fillIn('inpSettingsSearch', 'reconciliation.location_state_check_enabled');
    await until(async () => await W('tblSettings').getByText('reconciliation.location_state_check_enabled', {exact: true}).count() > 0, 'settings lists migration 110 reconciliation setting');
    await fillIn('inpSettingsSearch', 'forecasting.history_window_days');
    await until(async () => await W('tblSettings').getByText('forecasting.history_window_days', {exact: true}).count() > 0, 'settings lists forecasting.history_window_days');
    await clickTableCell('tblSettings', 'forecasting.history_window_days');
    await until(async () => /forecasting\.history_window_days/.test(await text('txtSelectedHeading')), 'settings selected forecasting.history_window_days');
    await fillIn('inpEditNumber', '120');
    await fillIn('inpChangeReason', 'Rehearsal settings edit');
    await until(async () => !await B('btnSaveSetting').isDisabled(), 'save setting enabled for authorized admin');
    await press('btnSaveSetting');
    await until(async () => await W('tblSettingHistory').getByText('Rehearsal settings edit', {exact: true}).count() > 0, 'settings save persisted and appeared in audit history');
    await snap('settings-saved');

    // 5. Open all remaining pages & verify 6 QR-enabled pages render QR controls without console errors
    const visited = new Set(['Fulfillment', 'Inventory - Reconcile', 'Harvest', 'Settings']);
    const qrPages = new Set(['Harvest', 'Lab - Spawn to Bulk', 'Lab - Inoculate', 'Lab - Draw Syringes', 'Lots', 'Products']);
    const others = app.pages.filter(p => !visited.has(p.name)), broken = [];
    await Promise.all([0, 1, 2].map(async lane => { for (const p of others.filter((_, i) => i % 3 === lane)) {
      const tab = await ctx.newPage(); watch(tab, p.name);
      const seen = []; tab.on('response', r => { if (r.status() >= 400) seen.push(`${r.status()} ${new URL(r.url()).pathname}`); });
      const look = async () => {
        const ok = await tab.locator('[data-widgetname-cy]').first().waitFor({timeout: 60000}).then(() => true, () => false);
        await tab.waitForTimeout(3500);
        const m = (await tab.locator('body').innerText()).match(/.{0,80}(page (you|not found)|something went wrong).{0,120}/i);
        return !ok ? 'no widget appeared' : m ? 'message: ' + m[0] : '';
      };
      await tab.goto(url(p.name)); const first = await look();
      if (first) {
        await tab.screenshot({path: `${out}/not-open-${p.slug}.png`}); console.log(`     ${p.name}: ${first} ${[...new Set(seen)].slice(0, 5).join(', ')}`);
        await tab.reload(); const second = await look(); console.log(`     ${p.name} after one reload: ${second || 'open'}`); if (second) broken.push(p.name);
      }
      if (qrPages.has(p.name)) {
        const hasQr = await tab.locator('[data-widgetname-cy="btnQrLookup"]').count() > 0;
        if (!hasQr) broken.push(`${p.name} (missing QR controls)`);
      }
      if (['Products', 'Delivery and Completion', 'Inventory & Commerce Mapping'].includes(p.name)) await tab.screenshot({path: `${out}/page-${p.slug}.png`});
      await tab.close();
    }}));
    need(!broken.length, `all ${others.length} remaining pages open and QR pages carry QR controls` + (broken.length ? ': ' + broken.join(', ') : ''));
    need(!Object.keys(bad).length, 'no reactive or cyclic dependency errors ' + (Object.keys(bad).length ? JSON.stringify(bad) : ''));
  } catch (e) { console.log('FAIL ' + e.message.slice(0, 600)); await snap('failure').catch(() => {}); process.exitCode = 1; }
  await browser.close();
})();
