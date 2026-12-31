#!/usr/bin/env python3
"""Real-browser journeys through the imported MushroomProcess application (synthetic CI only).

Every check reads the authoritative database (or the store) after the operator action; a toast alone never
passes a journey. Each journey has its own browser context, screenshots and trace, so one failure does not
hide the others. Exit status is 0 only when every selected journey passed.
"""
import argparse
import json
import os
from pathlib import Path
import re
import sys
import time
import traceback

import psycopg
from playwright.sync_api import expect, sync_playwright

PAGE_MAPPING = 'Inventory - Commerce Mapping'
PAGE_LC = 'Fulfillment - LC Preparation'
TIMEOUT = 45_000


class DB:
    def __init__(self, name):
        self.name = name

    def all(self, statement, *params):
        with psycopg.connect(dbname=self.name, autocommit=True) as db:
            cursor = db.execute(statement, params)
            return cursor.fetchall() if cursor.description else []

    def one(self, statement, *params):
        rows = self.all(statement, *params)
        return rows[0][0] if rows else None

    def wait(self, statement, *params, want, seconds=60):
        deadline = time.monotonic() + seconds
        while True:
            got = self.one(statement, *params)
            if got == want:
                return got
            if time.monotonic() > deadline:
                raise AssertionError(f'database: expected {want!r}, got {got!r} from {statement}')
            time.sleep(1)


class App:
    """One signed-in browser page on the published application."""

    def __init__(self, page, state, origin, out, journey):
        self.page, self.state, self.origin, self.out, self.journey = page, state, origin, out, journey
        self.step = 0
        self.running = set()
        page.on('request', lambda r: self.running.add(r) if '/api/v1/actions/execute' in r.url else None)
        page.on('requestfinished', lambda r: self.running.discard(r))
        page.on('requestfailed', lambda r: self.running.discard(r))

    def settle(self):
        """Wait until the page's queries have finished and stayed quiet.

        Appsmith resets an input when the data behind it is read again, and drops some clicks while loading, so
        an operator's next action comes after the page has finished.
        """
        quiet, deadline = 0, time.monotonic() + TIMEOUT / 1000
        while quiet < 4:
            self.page.wait_for_timeout(500)
            quiet = 0 if self.running else quiet + 1
            if time.monotonic() > deadline:
                raise AssertionError('the page kept running queries')

    def open(self, name):
        self.page.goto(f'{self.origin}/applications/{self.state["application"]}/pages/{self.state["pages"][name]}')
        title = 'txtCatalogTitle' if name == PAGE_MAPPING else 'txtLcTitle'
        expect(self.w(title)).to_be_visible(timeout=120_000)
        if name == PAGE_MAPPING:
            # Appsmith drops clicks made while the page is still loading; wait for the list and banner.
            expect(self.w('tblCatalogMappings').locator('.tbody .tr').filter(has_text='E2E').first)\
                .to_be_visible(timeout=120_000)
            expect(self.w('txtCatalogSummary')).not_to_contain_text('Loading', timeout=120_000)

    def w(self, name):
        return self.page.locator(f'[data-widgetname-cy="{name}"]')

    def shot(self, label):
        self.step += 1
        self.page.screenshot(path=str(self.out / f'{self.journey}-{self.step:02d}-{label}.png'), full_page=True,
                             animations='disabled', timeout=60_000)

    def text(self, name, pattern, timeout=TIMEOUT):
        expect(self.w(name)).to_contain_text(pattern, timeout=timeout)

    def click(self, name):
        button = self.w(name).locator('button').first
        expect(button).to_be_enabled(timeout=TIMEOUT)
        # Appsmith attaches the action to the element around the button, and hit-testing lands there on
        # some rows. Click that element: it is what an operator's pointer reaches, and Playwright still
        # refuses the click if anything else covers it.
        button.locator('xpath=..').click()

    def fill(self, name, value):
        field = self.w(name).locator('input, textarea').first
        expect(field).to_be_visible(timeout=TIMEOUT)
        self.settle()
        field.fill(value)
        field.press('Tab')
        expect(field).to_have_value(value)

    def check(self, name, on=True):
        box = self.w(name).locator('input[type="checkbox"]')
        if box.is_checked() != on:
            self.w(name).locator('label').first.click()
        expect(box).to_be_checked(checked=on, timeout=TIMEOUT)

    def open_families(self):
        """Show the families section and wait until its saved records have arrived."""
        self.settle()
        self.check('chkShowFamilies')
        expect(self.w('txtFamilyStatus')).not_to_contain_text('Loading', timeout=TIMEOUT)
        expect(self.w('btnFamilySave').locator('button')).to_be_enabled(timeout=TIMEOUT)

    def choose(self, name, label):
        self.w(name).locator('.bp3-button, .rc-select-selector, [role="combobox"]').first.click()
        menu = self.page.locator('.select-popover-wrapper, .rc-select-dropdown, .bp3-popover-content').last
        option = menu.get_by_text(label, exact=False).first
        expect(option).to_be_visible(timeout=TIMEOUT)
        option.click()

    def row(self, table, *contains):
        rows = self.w(table).locator('.tbody .tr')
        for part in contains:
            rows = rows.filter(has_text=part)
        expect(rows.first).to_be_visible(timeout=TIMEOUT)
        self.settle()
        # A second click on the selected row clears it, so click only until the table marks the row.
        selected = re.compile(r'(^| )selected-row( |$)')
        if not selected.search(rows.first.get_attribute('class') or ''):
            rows.first.click()
        expect(rows.first).to_have_class(selected, timeout=TIMEOUT)
        self.settle()

    def message(self, pattern, timeout=TIMEOUT):
        expect(self.page.get_by_text(pattern).first).to_be_visible(timeout=timeout)

    def confirm_dialog(self):
        self.page.get_by_role('button', name=re.compile('^(yes|confirm)$', re.I)).click()

    def visible_text(self):
        return {name: (self.w(name).inner_text()[:600] if self.w(name).count() else None) for name in (
            'txtCatalogSummary', 'txtFamilyStatus', 'txtFamilyMember', 'txtLcStatus', 'txtPubIssue', 'txtPubProgress',
            'txtPubReadiness', 'txtPubReview', 'txtPublishHeading', 'txtPubClassification', 'txtCatalogSelected',
            'txtLcDetail', 'tblCatalogMappings', 'tblLcLines')}


# Journeys ---------------------------------------------------------------------------------------------

def authorization(ctx):
    """Anonymous and uninvited users cannot open the application; the operator cannot edit it."""
    for role in ('anonymous', 'outsider'):
        app = ctx.app(None if role == 'anonymous' else role)
        app.page.goto(f'{app.origin}/applications/{app.state["application"]}/pages/{app.state["pages"][PAGE_MAPPING]}')
        if role is None:
            expect(app.page).to_have_url(re.compile('/user/login'), timeout=TIMEOUT)
        else:
            # Appsmith keeps polling, so the network never goes idle; give a permitted page time to render.
            app.page.wait_for_timeout(15_000)
        app.shot(role)
        assert app.w('txtCatalogTitle').count() == 0 and app.w('tblCatalogMappings').count() == 0, f'{role} saw the page'
        status = app.page.request.get(f'{app.origin}/api/v1/pages?applicationId={app.state["application"]}&mode=PUBLISHED')
        assert status.status in (401, 403, 404), f'{role} read the application pages: {status.status}'
    app = ctx.app('operator')
    app.open(PAGE_MAPPING)
    response = app.page.request.get(f'{app.origin}/api/v1/pages?applicationId={app.state["application"]}&mode=EDIT')
    body = response.text()
    assert response.status in (401, 403, 404) or '"pages":[]' in body, f'operator read edit mode: {response.status}'


def navigation(ctx):
    """Navigation from the menu, the standard view and Advanced Administration."""
    app = ctx.app('operator')
    app.open(PAGE_MAPPING)
    app.shot('basic')
    expect(app.w('txtAdvancedTitle')).to_have_count(0)
    expect(app.w('chkShowFamilies')).to_be_visible(timeout=TIMEOUT)  # ordinary work, not administration
    expect(app.w('selCatProviderFilter')).to_contain_text('Active channels')
    app.click('btnPubNewProduct')
    app.text('txtPublishHeading', 'New product')
    app.settle()
    app.shot('new-product')
    app.click('btnViewUnmapped')
    expect(app.w('tblUnmappedSpecs')).to_be_visible(timeout=TIMEOUT)
    app.settle()
    app.shot('unmapped')
    app.click('btnViewMappings')
    # The view switch moves the controls: tick only once the table is back and the page is idle.
    expect(app.w('tblCatalogMappings')).to_be_visible(timeout=TIMEOUT)
    expect(app.w('tblUnmappedSpecs')).to_be_hidden(timeout=TIMEOUT)
    app.settle()
    app.check('chkCatAdminView')
    expect(app.w('txtAdvancedTitle')).to_be_visible(timeout=TIMEOUT)
    app.shot('advanced')
    app.check('chkCatAdminView', False)
    expect(app.w('txtAdvancedTitle')).to_have_count(0, timeout=TIMEOUT)
    nav = app.w('navMainNavigation')
    expect(nav).to_be_visible()
    nav.get_by_text('Inventory', exact=True).first.click()
    app.page.get_by_text('Culture Preparation', exact=True).first.click()
    expect(app.w('txtLcTitle')).to_be_visible(timeout=TIMEOUT)
    app.shot('lc-page')


def families(ctx):
    """Create and approve a multiple-attribute and a single-attribute family; enrol variations."""
    db = ctx.db
    app = ctx.app('manager')
    app.open(PAGE_MAPPING)
    app.open_families()
    for title, attributes, count in (('E2E Grow Bags', 'Strain; Weight:lb', 2), ('E2E Gourmet LC', 'Strain', 1)):
        app.choose('selFamily', 'New product family')
        # The fields switch to the chosen family a moment after the choice; typing earlier would be replaced.
        expect(app.w('inpFamilyTitle').locator('input, textarea').first).to_have_value('')
        app.fill('inpFamilyTitle', title)
        app.fill('inpFamilyAttributes', attributes)
        app.fill('inpFamilyShort', f'{title} for the browser check')
        app.fill('inpFamilyFull', f'{title} full description')
        app.click('btnFamilySave')
        db.wait('SELECT count(*) FROM public.mp_product_families WHERE title=%s', title, want=1)
        app.text('txtFamilyStatus', title)
        app.click('btnFamilyApprove')
        db.wait('SELECT state FROM public.mp_product_families WHERE title=%s', title, want='approved')
        app.text('txtFamilyStatus', f'{title}: approved')
    app.shot('approved')

    enrolled = 'SELECT count(*) FROM public.mp_product_family_variations v JOIN public.ecommerce e ' \
               'ON e.nocopk=v.ecommerce_id WHERE e.external_sku=%s AND v.retired_at IS NULL'
    app.choose('selFamily', 'E2E Grow Bags')
    app.row('tblCatalogMappings', 'Reishi', '2.5')
    app.fill('inpVariationValues', 'Colour=red')
    app.click('btnFamilyAddVariation')
    app.message('This family has no attribute "Colour"')
    assert db.one(enrolled, 'E2E-RE-25') == 0, 'a refused value was enrolled'
    app.shot('refused-value')
    for row, value, sku in ((('Reishi', '2.5'), 'Weight=2.5', 'E2E-RE-25'), (('Turkey',), 'Weight=5', 'E2E-TT-50')):
        app.row('tblCatalogMappings', *row)
        app.text('txtFamilyMember', 'is not in a family')
        app.fill('inpVariationValues', value)
        app.click('btnFamilyAddVariation')
        db.wait(enrolled, sku, want=1)
    # The zero-stock combination is an approved variation; no unlisted combination is invented.
    app.text('txtFamilyStatus', re.compile(r'available 0'))
    app.text('txtFamilyStatus', re.compile(r'available 1'))
    app.shot('variations')
    assert db.one('SELECT count(*) FROM public.mp_product_family_variations') - ctx.baseline_variations == 2
    app.choose('selFamily', 'E2E Gourmet LC')
    app.row('tblCatalogMappings', 'Oyster')
    app.fill('inpVariationValues', '')
    app.click('btnFamilyAddVariation')
    db.wait(enrolled, 'E2E-LC-OY', want=1)
    app.shot('single-attribute')
    # "Add Variation" continues in the one product form, with the family chosen.
    app.click('btnFamilyNewVariation')
    app.text('txtPublishHeading', 'New product')
    app.text('txtPubFamily', 'Adds a variation to E2E Gourmet LC')
    app.shot('add-variation')


def specification(ctx):
    """A culture specification needs the eligibility confirmation, then shows capacity from the flask."""
    db = ctx.db
    app = ctx.app('manager')
    app.open(PAGE_MAPPING)
    app.open_families()
    app.row('tblCatalogMappings', 'Oyster')
    app.text('txtFamilyMember', 'E2E LC syringe')
    app.text('txtLcStatus', 'Package-to-order is off')
    ec = db.one("SELECT nocopk FROM public.ecommerce WHERE external_sku='E2E-LC-OY'")
    specs = 'SELECT count(*) FROM public.mp_lc_specs WHERE ecommerce_id=%s'
    for name, value in (('inpLcSyringe', '10'), ('inpLcLoss', '0.5'), ('inpLcResidual', '2'), ('inpLcReserve', '10'),
                        ('inpLcShelf', '90'), ('inpLcStages', 'Fridge'), ('inpLcNote', 'Synthetic culinary oyster')):
        app.fill(name, value)
    app.choose('selLcCategory', 'Gourmet')
    app.click('btnLcSave')
    app.message(re.compile('Confirm that this is a lawful'))
    assert db.one(specs, ec) == 0, 'saved without the eligibility confirmation'
    expect(app.w('btnLcSave').locator('button')).to_be_enabled(timeout=TIMEOUT)
    expect(app.w('inpLcSyringe').locator('input, textarea').first).to_have_value('10')  # a refusal keeps the input
    app.shot('confirmation-required')
    app.check('chkLcEligibility')
    app.click('btnLcSave')
    db.wait(specs, ec, want=1)
    assert db.one('SELECT public.mp_lc_capacity(%s)', ec) == 4
    app.text('txtLcStatus', 'Can package 4')
    assert db.one('SELECT reviewed_by FROM public.mp_lc_specs WHERE ecommerce_id=%s', ec) == ctx.state['manager']['email']
    app.shot('saved')


def restricted(ctx):
    """An ordinary operator sees families and specifications but the database refuses their changes."""
    db = ctx.db
    changes = 'SELECT (SELECT sum(revision) FROM public.mp_product_families)::text || \'/\' || ' \
              '(SELECT sum(revision) FROM public.mp_lc_specs)::text'
    before = db.one(changes)
    app = ctx.app('operator')
    app.open(PAGE_MAPPING)
    app.open_families()
    app.choose('selFamily', 'E2E Grow Bags')
    app.text('txtFamilyStatus', 'approved')
    app.fill('inpFamilyShort', 'Changed by an ordinary operator')
    app.click('btnFamilySave')
    app.message(re.compile('Only an administrator can change product families'))
    app.shot('family-refused')
    app.row('tblCatalogMappings', 'Oyster')
    app.text('txtLcStatus', 'Package-to-order is on')
    app.click('btnLcDisable')
    if app.page.get_by_role('button', name=re.compile('^(yes|confirm)$', re.I)).count():
        app.confirm_dialog()
    app.message(re.compile('Only an administrator can change culture specifications'))
    app.shot('specification-refused')
    assert db.one(changes) == before, 'an ordinary operator changed administration records'
    assert db.one('SELECT count(*) FROM public.mp_lc_specs WHERE enabled') == 1


def publish_errors(ctx):
    """Publish & Activate says what is missing and submits nothing."""
    db = ctx.db
    app = ctx.app('operator')
    app.open(PAGE_MAPPING)
    app.row('tblCatalogMappings', 'Reishi', '2.5')
    before = db.one('SELECT count(*) FROM public.mp_catalog_publish_authorizations')
    app.text('txtPubIssue', 'Still needed')
    expect(app.w('btnPublishActivate').locator('button')).to_be_disabled()
    assert db.one('SELECT count(*) FROM public.mp_catalog_publish_authorizations') == before
    app.shot('actionable')


def preparation(ctx):
    """Order queue, verified identity, refusal before confirmation, one preparation, safe repetition."""
    db = ctx.db
    ec, erp = db.all("SELECT nocopk, erp_item_code FROM public.ecommerce WHERE external_sku='E2E-LC-OY'")[0]
    assert db.one('SELECT count(*) FROM public.mp_lc_specs WHERE ecommerce_id=%s', ec) == 1, 'needs the specification'
    event = {'schema_version': '1', 'provider': 'woocommerce', 'site_key': 'danks.store', 'external_order_id': '880001',
             'event_id': 'e2e-880001-1', 'revision': 1, 'status': 'processing', 'currency': 'USD', 'total': '30.00',
             'refunds': [], 'lines': [{'line_id': '1', 'quantity': 2, 'ecommerce_id': ec, 'erp_item_code': erp}]}
    assert db.one('SELECT public.mp_commerce_ingest(%s::jsonb)', json.dumps(event)) == 'applied'
    products = 'SELECT count(*) FROM public.products'
    prepared = "SELECT count(*) FROM public.mp_lc_preparations WHERE external_order_id='880001'"
    start = db.one(products)
    app = ctx.app('operator')
    app.open(PAGE_LC)
    app.row('tblLcLines', '880001')
    app.text('txtLcDetail', 'Order 880001')
    app.text('txtLcDetail', '2 ordered, 2 to prepare')
    app.text('txtLcDetail', 'not confirmed')
    app.shot('unconfirmed')

    def prepare(count):
        app.fill('inpLcCount', count)
        app.choose('selLcLocation', 'E2E-STORE')
        app.click('btnLcPrepare')
        app.confirm_dialog()

    prepare('1')
    app.message(re.compile('Only a confirmed, unrefunded'))
    expect(app.w('btnLcPrepare').locator('button')).to_be_enabled(timeout=TIMEOUT)
    assert db.one(products) == start and db.one(prepared) == 0, 'prepared before confirmation'
    app.shot('refused')

    db.all("UPDATE public.mp_commerce_orders SET reservation_confirmed=true WHERE external_order_id='880001'")
    app.click('btnLcRefresh')
    app.row('tblLcLines', '880001')
    expect(app.w('txtLcDetail')).not_to_contain_text('not confirmed', timeout=TIMEOUT)
    prepare('5')  # more than the line holds
    expect(app.w('btnLcPrepare').locator('button')).to_be_enabled(timeout=TIMEOUT)
    assert db.one(products) == start and db.one(prepared) == 0, 'prepared more than ordered'
    app.shot('too-many')
    app.row('tblLcLines', '880001')
    prepare('2')
    app.message('Syringes prepared')
    db.wait(prepared, want=2)
    assert db.one(products) == start + 2
    assert db.one("SELECT remaining_volume_ml FROM public.lots WHERE lot_id='E2E-FLASK-1'") == 34
    app.text('txtLcDetail', 'Prepared for this line')
    app.shot('prepared')
    app.row('tblLcLines', '880001')
    prepare('1')  # nothing left to prepare
    expect(app.w('btnLcPrepare').locator('button')).to_be_enabled(timeout=TIMEOUT)
    assert db.one(products) == start + 2 and db.one(prepared) == 2, 'a repeat created stock'
    app.shot('repeat-refused')
    # Existing packaged inventory is not an order to prepare, and nothing was marked fulfilled.
    assert db.one("SELECT count(*) FROM public.mp_commerce_shipped_products") == ctx.baseline_shipped


def restored(ctx):
    """After a dump and restore, a freshly imported and rebound application shows the same records."""
    db = ctx.db
    app = ctx.app('manager')
    app.open(PAGE_MAPPING)
    app.open_families()
    app.choose('selFamily', 'E2E Grow Bags')
    app.text('txtFamilyStatus', 'approved')
    app.text('txtFamilyStatus', 'E2E-RE-25')
    app.row('tblCatalogMappings', 'Oyster')
    app.text('txtLcStatus', 'Package-to-order is on')
    app.shot('families')
    app.open(PAGE_LC)
    app.row('tblLcLines', '880001')
    app.text('txtLcDetail', 'Prepared for this line')
    app.shot('order')
    assert db.one("SELECT count(*) FROM public.mp_lc_preparations WHERE external_order_id='880001'") == 2


JOURNEYS = {f.__name__: f for f in (authorization, navigation, families, specification, restricted, publish_errors,
                                    preparation, restored)}
# Run only when named: it needs the records an earlier run left in a restored database.
ON_REQUEST = {'restored'}


# Runner ----------------------------------------------------------------------------------------------

class Context:
    def __init__(self, browser, state, origin, out):
        self.browser, self.state, self.origin, self.out = browser, state, origin, out
        self.db = DB(state['database'])
        self.open = []
        self.journey = ''
        self.baseline_variations = self.baseline_shipped = 0
        self.prepare_context = None  # an application may register request handling per browser context

    def app(self, role):
        context = self.browser.new_context(viewport={'width': 1440, 'height': 1000})
        page = context.new_page()
        page.set_default_timeout(TIMEOUT)
        errors = []
        if self.prepare_context:
            self.prepare_context(context)
        if role:
            page.goto(self.origin + '/user/login')
            page.locator('input[name="username"]').fill(self.state[role]['email'])
            page.locator('input[name="password"]').fill(self.state[role]['password'])
            page.locator('button[type="submit"]').click()
            page.wait_for_url(lambda url: '/user/login' not in url, timeout=TIMEOUT)
        # Tracing starts after sign-in, so no trace holds a password.
        context.tracing.start(screenshots=True, snapshots=True)
        page.on('pageerror', lambda error: errors.append(str(error)[:300]))
        app = App(page, self.state, self.origin, self.out, self.journey if role else f'{self.journey}-anonymous')
        app.errors = errors
        self.open.append((context, app))
        return app

    def finish(self, failed):
        details = []
        for index, (context, app) in enumerate(self.open):
            if failed:
                try:
                    app.shot('failure')
                    details.append({'url': app.page.url.replace(self.origin, ''), 'widgets': app.visible_text(),
                                    'toasts': app.page.locator('.Toastify').all_inner_texts(), 'errors': app.errors[-5:]})
                except Exception as error:  # evidence must not replace the original failure
                    details.append({'evidence_error': str(error)[:300]})
            context.tracing.stop(path=str(self.out / f'trace-{self.journey}-{index}.zip'))
            context.close()
        self.open = []
        return details


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--origin', required=True)
    parser.add_argument('--state', type=Path, required=True)
    parser.add_argument('--out', type=Path, required=True)
    parser.add_argument('--only', nargs='*', help='journey names, including those of --extra')
    parser.add_argument('--extra', type=Path, help='additional journeys module defining JOURNEYS')
    args = parser.parse_args()
    if not args.origin.startswith('http://127.0.0.1:'):
        raise SystemExit('Disposable CI only')
    journeys = dict(JOURNEYS)
    namespace = {'__name__': 'extra_journeys', '__file__': str(args.extra), 'App': App, 'DB': DB, 'TIMEOUT': TIMEOUT}
    if args.extra:
        exec(compile(args.extra.read_text(), str(args.extra), 'exec'), namespace)
        # Another application replaces the journeys above; this application's own additions extend them.
        if namespace.get('REPLACE_JOURNEYS'):
            journeys = dict(namespace['JOURNEYS'])
        journeys.update(namespace['JOURNEYS'])
    selected = args.only or [name for name in journeys if name not in ON_REQUEST]
    unknown = sorted(set(selected) - set(journeys))
    if unknown:
        parser.error(f'unknown journeys: {unknown}; known: {sorted(journeys)}')
    args.out.mkdir(parents=True, exist_ok=True)
    state = json.loads(args.state.read_text())
    report = {'database': state['database'], 'datasources_rebound': state['rebound'], 'journeys': {}}
    with sync_playwright() as playwright:
        # Only the disposable application is reachable. The browser itself refuses other host names: request
        # interception would hold each request until this thread next called Playwright, so an operator's
        # save would wait while the journey polled the database.
        browser = playwright.chromium.launch(args=['--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1'])
        report['browser'] = browser.version
        ctx = Context(browser, state, args.origin, args.out)
        if 'setup' in namespace:
            namespace['setup'](ctx)
        else:
            ctx.baseline_variations = ctx.db.one('SELECT count(*) FROM public.mp_product_family_variations')
            ctx.baseline_shipped = ctx.db.one('SELECT count(*) FROM public.mp_commerce_shipped_products')
        for name in selected:
            ctx.journey, started, problem = name, time.monotonic(), None
            try:
                journeys[name](ctx)
            except Exception:
                problem = traceback.format_exc(limit=6)[-3000:]
            details = ctx.finish(problem is not None)
            report['journeys'][name] = {'passed': problem is None, 'seconds': round(time.monotonic() - started),
                                        **({'error': problem, 'details': details} if problem else {})}
            print(f'JOURNEY {name}: {"passed" if problem is None else "FAILED"}', flush=True)
            if problem:
                print(problem)
                print(json.dumps(details, indent=1)[:5000], flush=True)
        browser.close()
    (args.out / 'report.json').write_text(json.dumps(report, indent=2))
    failed = [name for name, row in report['journeys'].items() if not row['passed']]
    print(f'APPSMITH_ACCEPTANCE={"failed: " + ", ".join(failed) if failed else "ok"}')
    return 1 if failed else 0


if __name__ == '__main__':
    sys.exit(main())
