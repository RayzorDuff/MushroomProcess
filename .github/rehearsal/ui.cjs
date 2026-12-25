// Use the published pages as an operator does, in a real browser.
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
    const until = async (f, what, ms = 40000) => { const end = Date.now() + ms; while (Date.now() < end) { if (await f().catch(() => false)) return need(true, what); await page.waitForTimeout(400); } await snap('timeout'); need(false, what + ' | cash: ' + await text('txtWooCash') + ' | admission: ' + await text('txtWooAdmission')); };
    // A real pointer click: Appsmith lays a transparent layer over its own buttons.
    const press = async (n, count = 1) => { await B(n).scrollIntoViewIfNeeded(); const b = await B(n).boundingBox(); await page.mouse.click(b.x + b.width / 2, b.y + b.height / 2, {clickCount: count, delay: 30}); };
    const visible = async n => (await W(n).count()) > 0 && await W(n).first().isVisible();
    const row = async t => { const c = W('tblWooOrders').getByText(t, {exact: true}).first(); await c.scrollIntoViewIfNeeded(); const b = await c.boundingBox(); await page.mouse.click(b.x + 4, b.y + b.height / 2); };
    const fill = async v => { const i = W('inpWooCashAmount').locator('input').first(); await i.scrollIntoViewIfNeeded(); await i.fill(v); await page.keyboard.press('Tab'); await page.waitForTimeout(700); };
    const tick = async () => { const i = W('chkWooCashReceived').locator('input[type=checkbox]').first(); await i.click({force: true}); await page.waitForTimeout(700); need(await i.isChecked(), 'confirmation ticked'); };
    await page.goto(url('Fulfillment')); await W('btnWooRefresh').waitFor({timeout: 90000}); await page.waitForTimeout(3000);
    await press('btnWooRefresh'); await until(async () => await W('tblWooOrders').getByText('Synthetic Pickup', {exact: true}).count() > 0, 'orders listed');
    need(!await visible('btnWooCashRecord'), 'no cash control before an order is selected');

    await row('Synthetic Pickup'); await until(async () => /CASH DUE: \$20\.00/.test(await text('txtWooCash')), 'unpaid pickup order shows CASH DUE: $20.00');
    console.log('     ' + await text('txtWooCash')); await W('btnWooCashRecord').scrollIntoViewIfNeeded(); await snap('pickup-cash-due');
    need(await B('btnWooCashRecord').isDisabled(), 'record button is off without amount and confirmation');
    await fill('20.00'); need(await B('btnWooCashRecord').isDisabled(), 'still off without the confirmation');
    await tick(); await fill('19.99'); need(await B('btnWooCashRecord').isDisabled(), 'still off for a partial amount');
    await fill('20.00'); await until(async () => !await B('btnWooCashRecord').isDisabled(), 'on for the full amount with confirmation'); await snap('pickup-ready-to-record');
    await press('btnWooCashRecord', 2); await until(async () => /Cash received: \$20\.00/.test(await text('txtWooCash')), 'receipt shown after a double click');
    console.log('     ' + await text('txtWooCash')); await until(async () => !await visible('btnWooCashRecord'), 'record controls are gone'); await snap('pickup-cash-recorded');

    await row('Synthetic Prepaid Cash'); await until(async () => /Record the cash to release this order/.test(await text('txtWooCash')), 'order without an approved method waits for the cash');
    need(await W('inpWooCashAmount').locator('input').first().inputValue() !== '20.00' && !await W('chkWooCashReceived').locator('input').first().isChecked(), 'amount and confirmation did not carry over');
    await fill('20.00'); await tick(); await until(async () => !await B('btnWooCashRecord').isDisabled(), 'record button on'); await press('btnWooCashRecord');
    await until(async () => /Cash received: \$20\.00/.test(await text('txtWooCash')), 'second order recorded'); await snap('released-by-receipt');

    await row('Synthetic Card'); await page.waitForTimeout(5000);
    need(!await visible('btnWooCashRecord') && !/cash/i.test(await text('txtWooCash')), 'card order shows no cash controls'); await snap('card-order');
    await page.reload(); await W('btnWooRefresh').waitFor({timeout: 90000}); await page.waitForTimeout(3000); await press('btnWooRefresh'); await page.waitForTimeout(3000);
    await row('Synthetic Pickup'); await until(async () => /Cash received: \$20\.00/.test(await text('txtWooCash')) && !await visible('btnWooCashRecord'), 'after a reload the receipt is still shown and cannot be repeated');

    const others = app.pages.filter(p => p.name !== 'Fulfillment'), broken = [];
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
      if (['Settings', 'Harvest', 'Products', 'Delivery and Completion'].includes(p.name)) await tab.screenshot({path: `${out}/page-${p.slug}.png`});
      await tab.close();
    }}));
    need(!broken.length, `all ${others.length} other pages open` + (broken.length ? ': not ' + broken : ''));
    need(!Object.keys(bad).length, 'no reactive or cyclic dependency errors ' + (Object.keys(bad).length ? JSON.stringify(bad) : ''));
  } catch (e) { console.log('FAIL ' + e.message.slice(0, 600)); await snap('failure').catch(() => {}); process.exitCode = 1; }
  await browser.close();
})();
