"""Render the Fulfillment - LC Preparation page into the canonical Appsmith export (#153).

Operator packaging of held liquid culture into syringes. Queries use the same trusted datasource as the
Fulfillment page; every rule is enforced by mp_lc_fulfillment (migration 116). Idempotent; other pages
are not changed.
"""
import argparse
import copy
import json
from pathlib import Path

from render_shipping_appsmith import ROOT, configure_query, git_sync_id
from render_shipment_operations import (bind, clone, configure_page_load, named, place, tables, update_collection)

PAGE = 'Fulfillment - LC Preparation'
SLUG = 'fulfillment-lc-preparation'
DATASOURCE = 'mushroomprocess-postgres'
COLLECTION = 'LcPreparation'
STATES = ('unpublishedPage', 'publishedPage')
OPERATOR = "CAST({{ String(appsmith.user.email || appsmith.user.name || '') }} AS text)"
QUERIES = {
    'qLcFulfillment': ("SELECT public.mp_lc_fulfillment(CAST({{ this.params.payload }} AS jsonb) || "
                       f"jsonb_build_object('operator', {OPERATOR})) AS result;"),
    # The same guarded function as its own action, so that only packaging asks the operator to confirm.
    'qLcPrepare': ("SELECT public.mp_lc_fulfillment(CAST({{ this.params.payload }} AS jsonb) || "
                   f"jsonb_build_object('operator', {OPERATOR})) AS result;"),
    'qLcLocations': 'SELECT nocopk::text AS value, name AS label FROM public.locations WHERE active ORDER BY name;',
}
COLUMNS = {'order': 'Order', 'product': 'Product', 'species': 'Strain', 'status': 'Order Status',
           'confirmed': 'Reserved', 'ordered': 'Ordered', 'to_prepare': 'To Prepare',
           'in_stock': 'Packaged Available', 'shortage': 'Shortage', 'key': 'Line'}


def ensure_queries(app):
    template = next(a for a in app['actionList'] if a['id'] == 'Shipment Preparation_qShippingAction')
    for name, body in QUERIES.items():
        action = next((a for a in app['actionList'] if a['id'] == f'{PAGE}_{name}'), None)
        if action is None:
            action = copy.deepcopy(template)
            app['actionList'].append(action)
        configure_query(action, name, PAGE, body)
        for state in ('unpublishedAction', 'publishedAction'):
            action[state]['datasource'].update(id=DATASOURCE, name=DATASOURCE)
            action[state]['confirmBeforeExecute'] = name == 'qLcPrepare'
            if name == 'qLcLocations':
                action[state].update(dynamicBindingPathList=[], jsonPathKeys=[])


def ensure_page(app):
    for key in ('pages', 'publishedPages'):
        entries = app['exportedApplication'][key]
        if not any(item['id'] == PAGE for item in entries):
            entries.append({'id': PAGE, 'isDefault': False})
    existing = next((p for p in app['pageList'] if p['unpublishedPage']['name'] == PAGE), None)
    if existing is not None:
        return existing
    template = next(p for p in app['pageList'] if p['unpublishedPage']['name'] == 'Shipment Preparation')
    page = copy.deepcopy(template)
    page['gitSyncId'] = git_sync_id('page', PAGE)
    for state in STATES:
        page[state].update(name=PAGE, slug=SLUG, uniqueSlug=SLUG)
        layout = page[state]['layouts'][0]
        layout.update(id=PAGE, layoutOnLoadActions=[], validOnPageLoadActions=True)
        layout['dsl']['children'] = []
    app['pageList'].append(page)
    return page


def build(app, page_obj):
    pages = {p['unpublishedPage']['name']: p for p in app['pageList']}
    source = pages['Shipment Preparation']['unpublishedPage']['layouts'][0]['dsl']['children']
    nav = named(pages['Fulfillment']['unpublishedPage']['layouts'][0]['dsl']['children'], 'navMainNavigation')
    templates = {kind: named(source, name) for kind, name in (
        ('title', 'txtShippingTitle'), ('text', 'txtShipQuote'), ('button', 'btnShippingRefresh'),
        ('table', 'tblShippingBoxes'), ('input', 'inpShipNote'), ('select', 'selShipService'))}

    def mk(kind, name, row, height, left, right, **props):
        defaults = {'isDisabled': False}
        if kind == 'button':
            defaults.update(tooltip='', onClick='')
        elif kind == 'table':
            defaults = {'onRowSelected': ''}
        elif kind in ('title', 'text'):
            defaults = {'dynamicHeight': 'FIXED', 'overflow': 'SCROLL'}
        defaults.update(props)
        widget = clone(templates[kind], PAGE, name, **defaults)
        if kind == 'table':
            for key in tuple(widget):
                if key.startswith('primaryColumns.'):
                    del widget[key]
        for key in ('dynamicBindingPathList', 'dynamicTriggerPathList', 'dynamicPropertyPathList'):
            widget[key] = []
        widget['dynamicBindingPathList'] = [{'key': k} for k, v in widget.items()
                                            if isinstance(v, str) and '{{' in v and not k.startswith('on')]
        widget['isVisible'] = True
        place(widget, row, height, left, right)
        return widget

    def bound(widget, key, expression, paths='dynamicBindingPathList'):
        bind(widget, key, expression, paths)
        if key in ('isDisabled', 'sourceData', 'onClick', 'onRowSelected'):
            widget['dynamicPropertyPathList'].append({'key': key})

    def button(name, label, call, row, left, right):
        widget = mk('button', name, row, 5, left, right, text=label)
        bound(widget, 'onClick', f'LcPreparation.{call}()', 'dynamicTriggerPathList')
        bound(widget, 'isDisabled', 'appsmith.store.lc_busy === true')
        return widget

    def entry(name, label, row, left, right, **props):
        return mk('input', name, row, 7, left, right, label=label, labelText=label, defaultText='',
                  onTextChanged='', onSubmit='', **props)

    for state in STATES:
        layout = page_obj[state]['layouts'][0]
        root = layout['dsl']
        title = mk('title', 'txtLcTitle', 0, 4, 0, 64, text='Liquid Culture Preparation')
        menu = clone(nav, PAGE, 'navMainNavigation')
        place(menu, 5, 5, 0, 64)
        table = mk('table', 'tblLcLines', 11, 26, 0, 64, multiRowSelection=False, primaryKeyColumn='key',
                   isLoading=False, defaultSelectedRowIndex=-1)
        tables(table, COLUMNS, hidden=('key',))
        bound(table, 'tableData', 'LcPreparation.rows()')
        bound(table, 'onRowSelected', 'LcPreparation.select(tblLcLines.selectedRow.key)', 'dynamicTriggerPathList')
        detail = mk('text', 'txtLcDetail', 38, 14, 0, 64)
        bound(detail, 'text', 'LcPreparation.detail()')
        flask = mk('select', 'selLcFlask', 53, 7, 0, 28, label='Flask', labelText='Flask', onOptionChange='')
        bound(flask, 'sourceData', 'LcPreparation.flaskOptions()')
        bound(flask, 'defaultOptionValue', 'LcPreparation.defaultFlask()')
        count = entry('inpLcCount', 'Syringes to prepare', 53, 28, 40, inputType='NUMBER')
        location = mk('select', 'selLcLocation', 53, 7, 40, 64, label='Store prepared syringes at',
                      labelText='Store prepared syringes at', onOptionChange='', defaultOptionValue='')
        bound(location, 'sourceData', 'appsmith.store.lc_locations || []')
        prepare = button('btnLcPrepare', 'Prepare Syringes', 'prepare', 61, 0, 20)
        refresh = button('btnLcRefresh', 'Refresh', 'load', 61, 20, 32)
        reconcile = button('btnLcReconcile', 'Recalculate Flask Holds', 'reconcile', 61, 32, 50)
        loss_title = mk('text', 'txtLcLossTitle', 68, 4, 0, 64,
                        text='Record a measured loss or contamination (reduces availability immediately)')
        loss_flask = entry('inpLossFlask', 'Flask lot code', 73, 0, 20)
        loss_left = entry('inpLossRemaining', 'Usable volume left (ml)', 73, 20, 36, inputType='NUMBER')
        loss_note = entry('inpLossNote', 'What happened', 73, 36, 64)
        loss = button('btnLcLoss', 'Record Loss', 'recordLoss', 81, 0, 20)
        root['children'] = [title, menu, table, detail, flask, count, location, prepare, refresh, reconcile,
                            loss_title, loss_flask, loss_left, loss_note, loss]
        root['bottomRow'] = 1200
        configure_page_load(app, layout, state, PAGE, 'LcPreparation.load', 'qLcFulfillment')


def render_lc_preparation(original):
    app = copy.deepcopy(original)
    page_obj = ensure_page(app)
    ensure_queries(app)
    update_collection(app, PAGE, COLLECTION, 'lc_preparation.js')
    build(app, page_obj)
    return app


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', type=Path, default=ROOT / 'appsmith/MushroomProcess.json')
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    rendered = render_lc_preparation(json.loads(args.source.read_text()))
    args.output.write_text(json.dumps(rendered, indent=2, ensure_ascii=False) + '\n')
