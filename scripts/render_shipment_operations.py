"""Apply the #127 operations controls to the accepted native Appsmith export."""
import argparse
import copy
import hashlib
import json
from pathlib import Path
import re
import subprocess

from render_shipping_appsmith import PAGES, ROOT, configure_query, git_sync_id, walk
from render_woo_fulfillment_page import QUERIES as WOO_QUERIES

PAGE_STATES = ('unpublishedPage', 'publishedPage')
COMMON_ACTIONS = {'btnShippingRefresh': 'refresh', 'btnShipFacility': 'facility'}
PREP_ACTIONS = {
    'btnShipCreate': 'create', 'btnShipUnits': 'add_units', 'btnShipReopen': 'reopen',
    'btnShipPrepare': 'prepare', 'btnShipQuote': 'quote', 'btnShipApprove': 'approve',
    'btnShipManual': 'manual', 'btnShipPrint': 'print', 'btnShipCancel': 'cancel',
    'btnShipVariance': 'accept_variance', 'btnShipRelease': 'release_box',
    'btnShipMethod': 'change_method', 'btnShipLocalLabel': 'local_label', 'btnShipTestLabel': 'test_label',
}
BOX_COLUMNS = {
    'reference': 'Box', 'external_order_id': 'Order', 'method': 'Fulfillment method',
    'preparation': 'Preparation', 'postage': 'Postage', 'print_state': 'Carrier label',
    'internal_print_status': 'Internal label', 'tracking': 'Tracking',
    'tracking_status': 'Carrier tracking',
    'handover_at': 'Handed over', 'delivered_at': 'Delivered', 'last_error': 'Needs attention',
}
UNIT_COLUMNS = {
    'external_order_id': 'Order',
    'item_name': 'Product title', 'product_code': 'Product / Lot ID',
    'strain': 'Species / strain', 'size': 'Package size', 'box_reference': 'Box',
}
PICKUP_WIDGETS = ('tblPickup', 'btnPickup', 'inpPickup', 'txtPickupGroup', 'chkPickup', 'selPickup')
DATE_COLUMNS = {'created_at', 'assigned_at', 'handover_at', 'delivered_at', 'acknowledged_at', 'at', 'order_date'}


def named(sequence, name):
    return next(item for item in sequence if item['widgetName'] == name)


def bind(widget, key, expression, paths='dynamicBindingPathList'):
    widget[key] = '{{ ' + expression + ' }}'
    entries = widget.setdefault(paths, [])
    if {'key': key} not in entries:
        entries.append({'key': key})



def fixed_default(widget, key):
    widget[key] = ''
    widget['dynamicBindingPathList'] = [entry for entry in widget['dynamicBindingPathList'] if entry != {'key': key}]


def place(widget, row, height, left, right):
    widget.update(topRow=row, bottomRow=row + height, leftColumn=left, rightColumn=right,
                  originalTopRow=row, originalBottomRow=row + height, mobileTopRow=row,
                  mobileBottomRow=row + height, mobileLeftColumn=left, mobileRightColumn=right)


def clone(template, page, name, **props):
    widget = copy.deepcopy(template)
    identity = hashlib.sha256(f'{page}/{name}'.encode()).hexdigest()[:10]
    widget.update(widgetId=identity, key=identity, widgetName=name, parentId='0', **props)
    return widget


def anchor_hidden_bands(widgets, make_spacer, prefix='spcCatBand'):
    """Keep layout aligned when Appsmith collapses hidden widgets in view mode.

    In view mode Appsmith removes the space of an invisible widget, and widgets
    below it in the same columns move up; widgets under visible neighbours stay.
    A band with one conditionally hidden widget would therefore shift only part
    of the content below it (for example half of a filter row). After every
    vertical band (widgets whose rows overlap) that contains a widget with a
    bound ``isVisible``, a full-width, always-visible, empty one-row spacer is
    inserted and the content below is moved down one row, so content below a
    band can only move as a whole. Returns the number of spacers added.
    """
    def hideable(widget):
        return isinstance(widget.get('isVisible'), str) and '{{' in widget['isVisible']

    added = 0
    position = 0
    while True:
        ordered = sorted(widgets, key=lambda w: (w['topRow'], w['leftColumn']))
        bands, current = [], None
        for widget in ordered:
            if current and widget['topRow'] < current['bottom']:
                current['members'].append(widget)
                current['bottom'] = max(current['bottom'], widget['bottomRow'])
            else:
                current = {'top': widget['topRow'], 'bottom': widget['bottomRow'], 'members': [widget]}
                bands.append(current)
        target = None
        for index, band in enumerate(bands[:-1]):
            if band['bottom'] <= position:
                continue
            following = bands[index + 1]
            # A following band that starts with an always-visible full-width widget anchors itself.
            anchored = any(w.get('rootedopsSpacer') or (not hideable(w) and w['leftColumn'] == 0 and
                                                        w['rightColumn'] == 64 and w['topRow'] == following['top'])
                           for w in following['members'])
            if any(hideable(w) for w in band['members']) and not anchored:
                target = band
                break
        if target is None:
            return added
        at = target['bottom']
        for widget in widgets:
            if widget['topRow'] >= at:
                height = widget['bottomRow'] - widget['topRow']
                place(widget, widget['topRow'] + 1, height, widget['leftColumn'], widget['rightColumn'])
        added += 1
        widgets.append(make_spacer(f'{prefix}{added:02d}', at))
        position = at + 1


def anchor_bands(children, page, text_template, prefix):
    """Replace the spacers of an earlier run, so rendering again gives the same page. Returns the last row."""
    children[:] = [w for w in children if not w['widgetName'].startswith(prefix)]

    def spacer(name, top):
        widget = clone(text_template, page, name, text='', dynamicHeight='FIXED', isVisible=True)
        widget['dynamicBindingPathList'] = [e for e in widget['dynamicBindingPathList'] if e['key'] not in ('text', 'isVisible')]
        place(widget, top, 1, 0, 64)
        widget['rootedopsSpacer'] = True
        return widget
    anchor_hidden_bands(children, spacer, prefix)
    for widget in children:
        widget.pop('rootedopsSpacer', None)
    return max(w['bottomRow'] for w in children)


def bind_column(widget, column, prop, expression):
    # Native TableComputeValue bindings evaluate an array against the original row order.
    path = f'primaryColumns.{column}.{prop}'
    widget.pop(path, None)
    widget['primaryColumns'][column][prop] = (
        '{{ ' + f'{widget["widgetName"]}.processedTableData.map((currentRow, currentIndex) => ({expression}))' + ' }}'
    )
    paths = widget['dynamicBindingPathList']
    if {'key': path} not in paths:
        paths.append({'key': path})


def tables(widget, columns, hidden=(), *, native_columns=False):
    template = next(iter(widget['primaryColumns'].values()))
    native = widget['primaryColumns']
    widget['primaryColumns'] = {}
    if native_columns:
        for key in list(widget):
            if key.startswith('primaryColumns.'):
                del widget[key]
    bindings = [entry for entry in widget['dynamicBindingPathList']
                if not entry['key'].startswith('primaryColumns.')]
    for index, (key, label) in enumerate(columns.items()):
        field = copy.deepcopy(native.get(key, template))
        field.update(alias=key, originalId=key, id=key, index=index, label=label,
                     isVisible=key not in hidden, isCellVisible=key not in hidden, columnType='text')
        if key in DATE_COLUMNS:
            field.update(columnType='date', outputFormat='MMM D, YYYY h:mm A', width=175)
        if not native_columns:
            field['computedValue'] = (
                '{{ typeof currentRow === "undefined" ? "" : (currentRow[' + json.dumps(key) + '] ?? "") }}'
            )
            bindings.append({'key': f'primaryColumns.{key}.computedValue'})
        widget['primaryColumns'][key] = field
    widget.update(columnOrder=list(columns), columnWidthMap={}, dynamicBindingPathList=bindings)
    if native_columns:
        for key in columns:
            bind_column(widget, key, 'computedValue', f'currentRow[{json.dumps(key)}] ?? ""')


def table_rows(widget, expression, columns):
    # Limit the Table's automatic column creation to the reviewed display schema.
    bind(widget, 'tableData', f'({expression}).map(row => ({{' +
         ', '.join(f'{key}: row.{key}' for key in columns) + '}))')


def update_collection(app, page, collection_name, source_file):
    source = (ROOT / 'appsmith' / source_file).read_text()
    methods = json.loads(subprocess.check_output(['node', '-e', r"""
const fs = require('fs');
const input = fs.readFileSync(process.argv[1], 'utf8').replace('export default', '').replace(/;\s*$/, '');
const entries = Object.entries(Function('return (' + input + ')')());
console.log(JSON.stringify(Object.fromEntries(entries.filter(([, v]) => typeof v === 'function').map(([name, v]) =>
  [name, v.toString().replace(/^(async )?[A-Za-z]+\(/, (_, prefix) => (prefix || '') + 'function (')]))));
""", str(ROOT / 'appsmith' / source_file)], text=True))
    prefix = f'{page}_{collection_name}'
    collections = {entry['id']: entry for entry in app['actionCollectionList']}
    collection = collections.get(prefix)
    if collection is None:
        collection = copy.deepcopy(collections['Shipment Preparation_ShippingOps'])
        collection.update(id=prefix, gitSyncId=git_sync_id('collection', prefix))
        app['actionCollectionList'].append(collection)
    for state in ('unpublishedCollection', 'publishedCollection'):
        collection[state].update(name=collection_name, pageId=page, body=source)
    actions = {entry['id']: entry for entry in app['actionList']}
    if collection_name != 'WooFulfillment':
        app['actionList'] = [action for action in app['actionList'] if
                             not action['id'].startswith(prefix + '.') or action['id'].split('.')[-1] in methods]
    for name, body in methods.items():
        identity = f'{prefix}.{name}'
        action = actions.get(identity)
        created = action is None
        if created:
            action = copy.deepcopy(actions['Shipment Preparation_ShippingOps.refresh'])
            action.update(id=identity, gitSyncId=git_sync_id('action', identity))
            app['actionList'].append(action)
        args = re.match(r'(?:async )?function\s*\(([^)]*)\)', body).group(1)
        js_args = [{'name': arg.split('=', 1)[0].strip()} for arg in args.split(',') if arg.strip()]
        for state in ('unpublishedAction', 'publishedAction'):
            definition = action[state]
            definition.update(name=name, fullyQualifiedName=f'{collection_name}.{name}', pageId=page,
                              collectionId=prefix)
            definition['actionConfiguration']['body'] = body
            definition['actionConfiguration']['jsArguments'] = copy.deepcopy(js_args)
            if created:
                definition.update(runBehaviour='MANUAL', userSetOnLoad=False)
                definition.pop('createdAt', None)
            definition['jsonPathKeys'] = [body]


def manual_correction(children, page, select, button):
    """Supported-carrier choice, tracking number and the audited correction (migration 102)."""
    carrier = clone(select, page, 'selManualCarrier', label='Carrier', labelText='Carrier')
    carrier['sourceData'] = '{{ ' + json.dumps([
        {'label': 'USPS', 'value': 'USPS'}, {'label': 'UPS', 'value': 'UPS'}, {'label': 'FedEx', 'value': 'FEDEX'},
    ]) + ' }}'
    # Constant defaults: Appsmith resets a field when a bound default is evaluated again, which the
    # confirmation click causes. The operator would lose the entry before confirming it.
    fixed_default(carrier, 'defaultOptionValue')
    bind(carrier, 'isDisabled', 'ShippingOps.busy()')
    children.append(carrier)
    fixed_default(named(children, 'inpManualTracking'), 'defaultText')
    children.append(clone(button, page, 'btnShipCorrect', text='Correct carrier or tracking', buttonVariant='SECONDARY'))


# Shared by Product Fulfillment and Delivery and Completion. appsmith/cash_desk.js holds the behavior.
CASH_ROWS = [
    (7, ['inpWooCashAmount', 'txtWooCashPreview']),
    (6, ['chkWooCashReceived', 'chkWooCashChange', 'btnWooCashRecord', 'btnWooCashResume']),
    (7, ['chkWooCashEarlier', 'inpWooCashDay', 'inpWooCashEvidence']),
]
CASH_QUERIES = {
    'qWooCashCollect': 'mp_commerce_collect_cash',
    'qWooCashResume': 'mp_commerce_cash_resume',
}


def cash_query(function):
    return f"""SELECT public.{function}({{{{ this.params.payload }}}}::jsonb || jsonb_build_object(
        'operator',{{{{ String(appsmith.user.email || appsmith.user.name || '') }}}}::text)) AS result;"""


def cash_widgets(page, text, field, checkbox, button, *, cash, due, busy, earlier):
    """The cash dialog. Every expression is about the order that is open on the page."""
    def plain(template, name, **props):
        widget = clone(template, page, name, **props)
        widget['dynamicBindingPathList'] = [e for e in widget['dynamicBindingPathList'] if e['key'] not in {*props, 'isDisabled', 'isVisible', 'tooltip'}]
        widget['dynamicTriggerPathList'] = []
        for key in ('onTextChanged', 'onSubmit', 'onCheckChange'):
            if key in widget:
                widget[key] = ''
        widget['isDisabled'] = False
        return widget

    def show(widget, expression):
        bind(widget, 'isVisible', expression)
        return widget

    def entry(name, label, placeholder):
        widget = plain(field, name, label=label, labelText=label, placeholderText=placeholder, defaultText='', inputType='TEXT', isRequired=False)
        bind(widget, 'isDisabled', busy)
        return widget

    summary = show(plain(text, 'txtWooCash', text='', dynamicHeight='FIXED'), f'!!CashDesk.summary({cash})')
    bind(summary, 'text', f'CashDesk.summary({cash})')
    preview = show(plain(text, 'txtWooCashPreview', text='', dynamicHeight='FIXED'), due)
    bind(preview, 'text', f'CashDesk.preview({cash})')
    change = show(plain(checkbox, 'chkWooCashChange', label='', defaultCheckedState=False), f'{due} && CashDesk.change({cash}) > 0')
    bind(change, 'label', f'"I gave $" + CashDesk.money(Math.max(CashDesk.change({cash}) || 0, 0)) + " change"')
    return [
        summary, preview, change,
        show(entry('inpWooCashAmount', 'Cash given by the customer (USD)', 'For example 20.00'), due),
        show(plain(checkbox, 'chkWooCashReceived', label='I have the cash in hand', defaultCheckedState=False), due),
        show(plain(button, 'btnWooCashRecord', text='Record cash'), due),
        show(plain(button, 'btnWooCashResume', text='Try accounting again', buttonVariant='SECONDARY'), f'CashDesk.canResume({cash})'),
        show(plain(checkbox, 'chkWooCashEarlier', label='This happened on an earlier day', defaultCheckedState=False), earlier),
        show(entry('inpWooCashDay', 'Day it happened', 'YYYY-MM-DD'), f'({earlier}) && chkWooCashEarlier.isChecked'),
        show(entry('inpWooCashEvidence', 'How do you know the cash was received that day?', 'For example the signed delivery sheet'),
             f'{due} && chkWooCashEarlier.isChecked'),
    ]


def cash_controls(children, page, text, field, checkbox, button):
    added = cash_widgets(page, text, field, checkbox, button, cash='ShippingOps.box().cash', due='ShippingOps.cashOpen()',
                         busy='ShippingOps.busy()', earlier='ShippingOps.earlierAllowed()')
    names = {w['widgetName'] for w in added}
    children[:] = [w for w in children if w['widgetName'] not in names] + added


CARTON_TEXT_FIELDS = {'Code': ('stock_code', 'Stock code'), 'Description': ('description', 'Description')}
CARTON_NUMBER_FIELDS = {
    'InnerLength': ('inner_length', 'Inside length (in)'), 'InnerWidth': ('inner_width', 'Inside width (in)'),
    'InnerHeight': ('inner_height', 'Inside height (in)'), 'OuterLength': ('outer_length', 'Outside length (in)'),
    'OuterWidth': ('outer_width', 'Outside width (in)'), 'OuterHeight': ('outer_height', 'Outside height (in)'),
    'Weight': ('empty_weight_oz', 'Empty weight (oz)'),
}
CARTON_COLUMNS = {'stock_code': 'Stock code', 'description': 'Description', 'inside': 'Inside', 'outside': 'Outside',
                  'empty_weight_oz': 'Empty weight (oz)', 'on_hand': 'In stock', 'active': 'Active', 'id': 'Carton identifier'}
CARTON_WIDGETS = re.compile(r'(txt|sel|btn|inp|chk|tbl)(Carton|Packed)')
CARTON_ROWS = [(7, ['selCarton', 'btnCartonSuggest', 'btnCartonUse', 'btnCartonReturn']), (9, ['txtCarton'])]
CARTON_ADMIN_ROWS = [
    (5, ['chkCartonManage']),
    (7, ['selPackedProduct', 'inpPackedLength', 'inpPackedWidth', 'inpPackedHeight', 'inpPackedPadding']),
    (5, ['chkPackedUpright', 'btnPackedSave']),
    (24, ['tblCartons']),
    (7, ['inpCartonCode', 'inpCartonDescription', 'inpCartonWeight']),
    (7, [f'inpCarton{side}{axis}' for side in ('Inner', 'Outer') for axis in ('Length', 'Width', 'Height')]),
    (5, ['chkCartonActive', 'btnCartonSave', 'btnCartonNew']),
    (7, ['inpCartonQuantity', 'inpCartonReason', 'btnCartonReceive', 'btnCartonCount']),
]


def carton_controls(children, page, text, select, note, checkbox, button, table):
    """Optional carton suggestion and carton stock (migration 120). appsmith/shipping_cartons.js holds the behavior."""
    children[:] = [w for w in children if not CARTON_WIDGETS.match(w['widgetName'])]
    managing = 'chkCartonManage.isChecked'

    def add(template, name, visible, **props):
        widget = clone(template, page, name, dynamicHeight='FIXED', **props)
        for key in ('dynamicBindingPathList', 'dynamicTriggerPathList'):
            widget[key] = [e for e in widget.get(key, []) if e['key'] not in
                           {'text', 'label', 'placeholderText', 'defaultText', 'defaultOptionValue', 'isDisabled', 'onRowSelected'}]
        bind(widget, 'isVisible', visible)
        children.append(widget)
        return widget

    def field(name, label, default=None, kind='NUMBER'):
        widget = add(note, name, managing, label=label, labelText=label, placeholderText='', defaultText='', inputType=kind)
        if default:
            bind(widget, 'defaultText', default)
        bind(widget, 'isDisabled', 'Cartons.busy()')

    def choice(name, visible, label, options, default):
        widget = add(select, name, visible, label=label, labelText=label)
        bind(widget, 'sourceData', options)
        bind(widget, 'defaultOptionValue', default)
        bind(widget, 'isDisabled', 'Cartons.busy()')

    def check(name, visible, label, default=None):
        widget = add(checkbox, name, visible, label=label, defaultCheckedState=False)
        if default:
            bind(widget, 'defaultCheckedState', default)

    def act(name, label, action, visible):
        widget = add(button, name, visible, text=label)
        bind(widget, 'onClick', f'Cartons.run("{action}")', 'dynamicTriggerPathList')
        bind(widget, 'isDisabled', f'!!Cartons.issue("{action}")')
        bind(widget, 'tooltip', f'Cartons.issue("{action}")')

    boxed, loaded = '!!ShippingOps.box().id', '!!Cartons.data().cartons'
    summary = add(text, 'txtCarton', boxed)
    bind(summary, 'text', 'Cartons.summary()')
    choice('selCarton', loaded, 'Carton', 'Cartons.options()', 'Cartons.proposed()')
    act('btnCartonSuggest', 'Suggest carton', 'load', boxed)
    act('btnCartonUse', 'Use this carton', 'use', loaded)
    act('btnCartonReturn', 'Return carton to stock', 'return', '!!Cartons.data().confirmed')
    check('chkCartonManage', loaded, 'Manage cartons and packed sizes')

    choice('selPackedProduct', managing, 'Product in this box', 'Cartons.products()', 'Cartons.firstProduct()')
    for name, key, label in (('Length', 'length', 'Packed length (in)'), ('Width', 'width', 'Packed width (in)'),
                             ('Height', 'height', 'Packed height (in)'), ('Padding', 'padding', 'Padding per side (in)')):
        field('inpPacked' + name, label, f'Cartons.packed("{key}")')
    check('chkPackedUpright', managing, 'Keep upright', 'Cartons.packed("keep_upright")')
    act('btnPackedSave', 'Save packed size', 'packed_size', managing)

    stock = add(table, 'tblCartons', managing, multiRowSelection=False, primaryColumnId='id', isVisibleDownload=False,
                defaultSelectedRowIndices=[])
    tables(stock, CARTON_COLUMNS, hidden=('id',), native_columns=True)
    stock['columnWidthMap'] = {'stock_code': 140, 'description': 200, 'inside': 170, 'outside': 170}
    table_rows(stock, 'Cartons.cartons().map(carton => ({...carton, active: carton.active ? "Yes" : "No", '
               'inside: Cartons.size(carton, "inner"), outside: Cartons.size(carton, "outer")}))', CARTON_COLUMNS)
    bind(stock, 'defaultSelectedRowIndex', 'Cartons.cartons().findIndex(carton => carton.id === Cartons.editing().id)')
    bind(stock, 'onRowSelected', 'Cartons.edit(tblCartons.selectedRow.id)', 'dynamicTriggerPathList')
    for name, (key, label) in CARTON_TEXT_FIELDS.items():
        field('inpCarton' + name, label, f'Cartons.field("{key}")', 'TEXT')
    for name, (key, label) in CARTON_NUMBER_FIELDS.items():
        field('inpCarton' + name, label, f'Cartons.field("{key}")')
    check('chkCartonActive', managing, 'Active', 'Cartons.editing().active !== false')
    act('btnCartonSave', 'Save carton', 'save', managing)
    act('btnCartonNew', 'Clear form for a new carton', 'new', managing)
    field('inpCartonQuantity', 'Cartons received or counted')
    field('inpCartonReason', 'Reason for the count', kind='TEXT')
    act('btnCartonReceive', 'Add received cartons', 'receive', managing)
    act('btnCartonCount', 'Set counted stock', 'count', managing)


def update_stage(root, page, nav, date_template, detail_checkbox, service_select=None):
    children = root['children']
    stage = ['preparation', 'carrier', 'delivery'][PAGES.index(page)]
    checkout = named(children, 'txtShipQuote')
    bind(checkout, 'text', 'ShippingOps.summary()')
    checkout['overflow'] = 'SCROLL'
    boxes = named(children, 'tblShippingBoxes')
    box_columns = {**BOX_COLUMNS, 'id': 'Box identifier'}
    table_rows(boxes, f'ShippingOps.boxes("{stage}").map(box => ({{...box, internal_print_status: box.internal_print?.status || ""}}))',
               box_columns)
    bind(boxes, 'defaultSelectedRowIndex',
         f'ShippingOps.boxes("{stage}").findIndex(box => box.id === ShippingOps.selectedBoxId())')
    tables(boxes, box_columns, hidden=('id',), native_columns=True)
    for key in ('method', 'preparation', 'postage', 'print_state', 'tracking_status'):
        bind_column(boxes, key, 'computedValue', f'ShippingOps.words(currentRow.{key})')
    boxes.update(primaryColumnId='id', isVisibleDownload=False,
                 columnWidthMap={'reference': 165, 'external_order_id': 105, 'method': 140,
                                 'tracking_status': 150, 'last_error': 220})
    bind(boxes, 'onRowSelected', f'ShippingOps.selectBox(tblShippingBoxes.selectedRow, "{stage}")',
         'dynamicTriggerPathList')
    if stage == 'carrier':
        bulk_col = copy.deepcopy(boxes['primaryColumns']['reference'])
        bulk_col.update(alias='bulk_select', id='bulk_select', originalId='bulk_select', label='Bulk custody',
                        index=0, isDerived=True, columnType='button', computedValue='',
                        enableFilter=False, enableSort=False, allowCellWrapping=False, width=150,
                        buttonVariant='SECONDARY',
                        onClick='{{ ShippingOps.selectBulk("toggle", tblShippingBoxes.triggeredRow.id) }}')
        for field in boxes['primaryColumns'].values():
            field['index'] += 1
        boxes['primaryColumns']['bulk_select'] = bulk_col
        boxes['columnOrder'].insert(0, 'bulk_select')
        boxes['columnWidthMap']['bulk_select'] = 150
        bind_column(boxes, 'bulk_select', 'buttonLabel',
                    'ShippingOps.pickupIssue(ShippingOps.boxes("carrier").find(b => b.id === currentRow.id) || {}) ? "Ineligible" : ShippingOps.bulkSelectedIds().includes(currentRow.id) ? "Selected" : "Select box"')
        bind_column(boxes, 'bulk_select', 'isDisabled',
                    'ShippingOps.busy() || !!ShippingOps.pickupIssue(ShippingOps.boxes("carrier").find(b => b.id === currentRow.id) || {})')
        if {'key': 'primaryColumns.bulk_select.onClick'} not in boxes['dynamicTriggerPathList']:
            boxes['dynamicTriggerPathList'].append({'key': 'primaryColumns.bulk_select.onClick'})
    button = named(children, 'btnShippingRefresh')
    named(children, 'txtShippingTitle')['dynamicHeight'] = 'FIXED'
    hint = clone(checkout, page, 'txtActionEligibility', dynamicHeight='FIXED')
    scope_banner = clone(checkout, page, 'txtShipScope', dynamicHeight='FIXED')
    bind(scope_banner, 'text', 'ShippingOps.scopeSummary()')
    queue = clone(button, page, 'btnShipQueue', text='Open this box in Print Queue')
    track_btn = clone(button, page, 'btnOpenTracking', text='Track package on carrier site')
    # Pickup and local delivery have no carrier tracking. A pickup package needs the queue only for an open test print.
    bind(track_btn, 'isVisible', '!!ShippingOps.trackingUrl()')
    bind(queue, 'isVisible', '!!ShippingOps.box().id && (ShippingOps.box().method !== "pickup" || !!ShippingOps.box().print_pending)')
    children[:] = [w for w in children if w['widgetName'] not in {
        'navMainNavigation', 'txtActionEligibility', 'txtShipScope', 'btnShipQueue', 'btnOpenTracking', 'btnShipMethod',
        'btnShipLocalLabel', 'btnShipTestLabel',
        'inpManualPickupDate', 'inpManualPickupConfirmation', 'btnManualPickupLink', 'txtCarrierHandoverHelp',
        'txtBulkSummary', 'btnBulkSelectAll', 'btnBulkClear', 'selBulkPrecision', 'inpBulkDate',
        'inpBulkTime', 'selBulkTimezone', 'selBulkSource', 'inpBulkRef', 'btnBulkHandover',
        'txtShipApprovalQuote', 'txtCarrierProgress', 'btnShipRefreshCarrier',
        'btnShipSelectAll', 'btnShipClearUnits', 'txtShipUnitCount', 'btnShipDiscardPackage', 'btnShipNext',
        'chkShipIdle', 'btnShipConfirm', 'btnShipReprint', 'btnShipRecover', 'txtPickupManual',
        'inpManualCarrier', 'selManualCarrier', 'btnShipCorrect',
    } and not (stage == 'delivery' and w['widgetName'] == 'inpManualTracking')]
    if not any(w['widgetName']=='chkShipDetails' for w in children):
        detail_toggle = clone(detail_checkbox, page, 'chkShipDetails', label='Show costs, activity and sync', defaultCheckedState=False)
        children.append(detail_toggle)
    children.extend([clone(nav, page, 'navMainNavigation'), scope_banner, hint, queue, track_btn])
    actions = {**COMMON_ACTIONS, 'btnShipQueue': 'queue', 'btnOpenTracking': 'open_tracking'}
    if stage == 'preparation':
        actions.update(PREP_ACTIONS, btnShipRefreshCarrier='refresh')
        refresh_carrier = clone(button, page, 'btnShipRefreshCarrier', text='Refresh carrier status')
        bind(refresh_carrier, 'isVisible', 'ShippingOps.box().method === "shipping"')
        children.append(refresh_carrier)
        bind(hint, 'isVisible', 'ShippingOps.box().method !== "shipping"')
        units = named(children, 'tblShippingUnits')
        unit_columns = {**UNIT_COLUMNS, 'reference': 'Assignment identifier', 'box_id': 'Box identifier'}
        tables(units, unit_columns, hidden=('reference', 'box_id'), native_columns=True)
        table_rows(units, 'ShippingOps.assignments()', unit_columns)
        units.update(multiRowSelection=False, primaryColumnId='reference', isVisibleDownload=False,
                     columnWidthMap={'external_order_id': 90, 'item_name': 230, 'product_code': 145, 'strain': 170,
                                     'size': 120, 'box_reference': 155, 'selection': 145})
        for key in ('item_name', 'strain'):
            units['primaryColumns'][key]['allowCellWrapping'] = True
        selection = copy.deepcopy(units['primaryColumns']['item_name'])
        selection.update(alias='selection', id='selection', originalId='selection', label='Selection',
                         index=0, isDerived=True, columnType='button', computedValue='',
                         enableFilter=False, enableSort=False, allowCellWrapping=False, width=145,
                         buttonVariant='SECONDARY',
                         onClick='{{ ShippingOps.selectUnits("toggle", tblShippingUnits.triggeredRow.reference) }}')
        for field in units['primaryColumns'].values():
            field['index'] += 1
        units['primaryColumns']['selection'] = selection
        units['columnOrder'].insert(0, 'selection')
        bind_column(units, 'selection', 'buttonLabel',
                    'currentRow.box_id ? "Boxed" : ShippingOps.selectedUnits().includes(currentRow.reference) ? "Deselect unit" : "Select unit"')
        bind_column(units, 'selection', 'isDisabled',
                    '!!currentRow.box_id || ShippingOps.busy()')
        units['dynamicTriggerPathList'] = [{'key': 'primaryColumns.selection.onClick'}]
        count = clone(checkout, page, 'txtShipUnitCount', dynamicHeight='FIXED')
        bind(count, 'text', 'ShippingOps.unitSelectionSummary()')
        children.append(count)
        for name, label, action, count_expr in [
            ('btnShipSelectAll', 'Select all unboxed', 'all', 'ShippingOps.unboxedUnits().length'),
            ('btnShipClearUnits', 'Clear selection', 'clear', 'ShippingOps.selectedUnits().length'),
        ]:
            widget = clone(button, page, name, text=label)
            bind(widget, 'onClick', f'ShippingOps.selectUnits("{action}")', 'dynamicTriggerPathList')
            bind(widget, 'isDisabled',
                 f'!({count_expr}) || ShippingOps.busy()')
            bind(widget, 'tooltip', '""')
            children.append(widget)
        children.append(clone(button, page, 'btnShipDiscardPackage', text='Discard package edits and reload',
                              buttonVariant='SECONDARY'))
        actions['btnShipDiscardPackage'] = 'discard'
        # The next step of a finished package, prominent and only when there is one.
        following = clone(button, page, 'btnShipNext', buttonVariant='PRIMARY')
        bind(following, 'text', 'ShippingOps.nextStep()?.label || ""')
        bind(following, 'isVisible', '!!ShippingOps.nextStep()')
        children.append(following)
        actions['btnShipNext'] = 'next'
        bind(named(children, 'btnShipReopen'), 'isVisible',
             'ShippingOps.box().preparation === "ready" && ShippingOps.box().postage === "none"')
        named(children, 'btnShipCreate')['text'] = 'Create box with selected units'
        named(children, 'btnShipUnits')['text'] = 'Add selected units'
        for name, label in [('btnShipMethod', 'Change box method'),
                            ('btnShipLocalLabel', 'Queue local delivery label'),
                            ('btnShipTestLabel', 'Queue internal test label (no postage)')]:
            children.append(clone(button, page, name, text=label))
        input_date = named(children, 'inpShipDate')
        picker = copy.deepcopy(date_template)
        picker.update(widgetId=input_date['widgetId'], key=input_date['key'], widgetName='inpShipDate',
                      parentId='0', label='Mailing date', onDateSelected='', dynamicTriggerPathList=[])
        picker['dynamicPropertyPathList'] = []
        picker.update(dateFormat='YYYY-MM-DD', timePrecision='none')
        bind(picker, 'defaultDate', 'ShippingOps.savedField("mailing_date") ? ShippingOps.savedField("mailing_date") + "T00:00:00" : ""')
        children[children.index(input_date)] = picker
        select = named(children, 'selShipService')
        select['sourceData'] = '{{ ' + json.dumps([
            {'label': 'USPS Ground Advantage', 'value': 'USPS_GROUND_ADVANTAGE'},
            {'label': 'USPS Priority Mail', 'value': 'PRIORITY_MAIL'},
            {'label': 'USPS Priority Mail Express', 'value': 'PRIORITY_MAIL_EXPRESS'},
            {'label': 'Manual carrier', 'value': 'MANUAL'},
        ]) + ' }}'
        bind(select, 'defaultOptionValue', 'ShippingOps.savedField("service")')
        method = clone(select, page, 'selOperationalMethod', label='Proposed fulfillment method',
                       labelText='Proposed fulfillment method', isVisible=True)
        method['dynamicBindingPathList'] = [
            entry for entry in method['dynamicBindingPathList'] if entry['key'] != 'isVisible'
        ]
        bind(method, 'isDisabled', 'ShippingOps.busy()')
        method['sourceData'] = '{{' + json.dumps([
            {'label': 'Shipping', 'value': 'shipping'}, {'label': 'Pickup', 'value': 'pickup'},
            {'label': 'Local delivery', 'value': 'local_delivery'},
        ]) + '}}'
        bind(method, 'defaultOptionValue', 'ShippingOps.proposedMethod()')
        children[:] = [w for w in children if w['widgetName'] != 'selOperationalMethod']
        children.append(method)
        for field in ('Pounds', 'Ounces', 'Length', 'Width', 'Height'):
            widget = named(children, 'inpShip' + field)
            widget['inputType'] = 'NUMBER'
            bind(widget, 'defaultText', f'ShippingOps.savedField("{field.lower()}")')
            bind(widget, 'isVisible', 'ShippingOps.box().method === "shipping"')
        named(children, 'inpManualAmount')['inputType'] = 'NUMBER'
        named(children, 'inpManualAmount')['placeholderText'] = '0 if no postage was charged'
        manual_correction(children, page, select, button)
        actions['btnShipCorrect'] = 'correct_manual'
        for field, saved in [('First','firstName'),('Last','lastName'),('Street','streetAddress'),
                             ('Apt','secondaryAddress'),('City','city'),('State','state'),('Zip','ZIPCode')]:
            widget = named(children, 'inpShip' + field)
            bind(widget, 'defaultText', f'ShippingOps.savedAddress().{saved}')
            bind(widget, 'isVisible', '!!ShippingOps.box().id && ShippingOps.box().method !== "pickup"')
        shipping = 'ShippingOps.box().method === "shipping"'
        unpurchased = shipping + ' && ShippingOps.box().postage === "none"'
        purchased = shipping + ' && ShippingOps.box().postage === "purchased"'
        manual = shipping + ' && ShippingOps.box().postage === "manual"'
        for name, expr in {
            'btnShipCorrect': manual,
            'btnShipLocalLabel': 'ShippingOps.box().method === "local_delivery"',
            'btnShipTestLabel': 'chkShipDetails.isChecked && !!ShippingOps.box().id',
            'btnShipPrint': purchased,
            'btnShipQuote': unpurchased,
            'btnShipApprove': unpurchased + ' && ShippingOps.currentQuote(ShippingOps.box())',
            'chkShipApproval': unpurchased + ' && ShippingOps.currentQuote(ShippingOps.box())',
            'btnShipCancel': purchased,
            'btnShipVariance': purchased + ' && !!ShippingOps.box().last_error',
            'txtManual': unpurchased,
            'selManualCarrier': f'{unpurchased} || {manual}', 'inpManualTracking': f'{unpurchased} || {manual}',
            'inpManualService': unpurchased,
            'inpManualAmount': unpurchased, 'inpManualReceipt': unpurchased, 'btnShipManual': unpurchased,
            'inpShipDate': shipping, 'selShipService': shipping,
            'btnShipPrepare': '!!ShippingOps.box().id && ShippingOps.box().postage === "none"',
            'btnShipDiscardPackage': 'ShippingOps.formDirty()',
        }.items():
            bind(named(children, name), 'isVisible', expr)
        for name in ['inpShip' + field for field in ('Pounds', 'Ounces', 'Length', 'Width', 'Height',
                     'First', 'Last', 'Street', 'Apt', 'City', 'State', 'Zip', 'Date')] + ['selShipService']:
            bind(named(children, name), 'isDisabled', 'ShippingOps.busy() || ShippingOps.box().postage !== "none"')
        bind(named(children, 'btnShipPrint'), 'text',
             'ShippingOps.box().carrier_environment === "tem" ? "Queue TEM label (test)" : "Queue saved carrier label"')
        carton_controls(children, page, checkout, select, named(children, 'inpShipNote'), detail_checkbox, button, units)
        quote = clone(checkout, page, 'txtShipApprovalQuote', dynamicHeight='FIXED')
        quote_visible = unpurchased + ' && ShippingOps.currentQuote(ShippingOps.box())'
        bind(quote, 'isVisible', quote_visible)
        bind(quote, 'text', 'ShippingOps.quoteDetails()')
        children.append(quote)
        progress = clone(checkout, page, 'txtCarrierProgress', dynamicHeight='FIXED')
        bind(progress, 'text', 'ShippingOps.carrierProgress()')
        bind(progress, 'isVisible', shipping)
        children.append(progress)
        approval = named(children, 'chkShipApproval')
        approval['label'] = 'I reviewed the quoted postage and difference'
        approval['dynamicHeight'] = 'FIXED'
        bind(approval, 'onCheckChange', 'ShippingOps.acknowledgeQuote()', 'dynamicTriggerPathList')
        bind(approval, 'isDisabled', 'ShippingOps.busy()')
    elif stage == 'carrier':
        actions.update(btnShipNote='manual_pickup', btnShipHandover='handover', btnBulkHandover='bulk_handover')
        field = clone(date_template, page, 'inpManualPickupDate', label='Pickup / drop-off date',
                      dateFormat='YYYY-MM-DD', timePrecision='none', onDateSelected='',
                      dynamicPropertyPathList=[], dynamicTriggerPathList=[])
        bind(field, 'defaultDate', 'ShippingOps.savedPickupDate()')
        children.append(field)
        label = 'Pickup confirmation / drop-off details'
        field = clone(named(children, 'inpShipNote'), page, 'inpManualPickupConfirmation',
                      label=label, labelText=label, placeholderText='Confirmation number or drop-off location')
        bind(field, 'defaultText', 'ShippingOps.savedPickupConfirmation()')
        children.append(field)
        help_text = clone(checkout, page, 'txtCarrierHandoverHelp',
                          text='After the carrier takes packages, enter the actual date and time (or date-only when exact time is unknown), evidence source, and optional supporting reference. A scheduled pickup is only a plan and does not confirm carrier custody.')
        help_text['dynamicBindingPathList'] = [entry for entry in help_text['dynamicBindingPathList']
                                               if entry['key'] != 'text']
        children.append(help_text)
        link = clone(button, page, 'btnManualPickupLink', text='Open USPS manual pickup')
        bind(link, 'onClick', 'navigateTo("https://tools.usps.com/schedule-pickup-steps.htm", {}, "NEW_WINDOW")',
             'dynamicTriggerPathList')
        children.append(link)
        named(children, 'btnShipNote')['text'] = 'Save pickup / drop-off record'
        named(children, 'inpShipNote').update(label='Actual carrier handover evidence (text)',
                                             labelText='Actual carrier handover evidence (text)',
                                             placeholderText='Actual date and time, carrier or location, receipt or scan reference')
        named(children, 'btnShipHandover')['text'] = 'Record actual carrier handover (selected row)'

        # Bulk manual carrier custody controls across orders (MP #169)
        bulk_summary = clone(checkout, page, 'txtBulkSummary', dynamicHeight='FIXED')
        bind(bulk_summary, 'text', 'ShippingOps.bulkSummary()')
        children.append(bulk_summary)
        for name, label_txt, act_name, count_expr in [
            ('btnBulkSelectAll', 'Select all eligible boxes', 'all', 'ShippingOps.eligibleBulkBoxes().length'),
            ('btnBulkClear', 'Clear bulk selection', 'clear', 'ShippingOps.bulkSelectedIds().length'),
        ]:
            b_widget = clone(button, page, name, text=label_txt)
            bind(b_widget, 'onClick', f'ShippingOps.selectBulk("{act_name}")', 'dynamicTriggerPathList')
            bind(b_widget, 'isDisabled', f'!({count_expr}) || ShippingOps.busy()')
            bind(b_widget, 'tooltip', '""')
            children.append(b_widget)
        bulk_precision = clone(service_select, page, 'selBulkPrecision',
                               label='Pickup time precision', labelText='Pickup time precision',
                               isVisible=True, defaultOptionValue='exact')
        bulk_precision['dynamicBindingPathList'] = [
            e for e in bulk_precision['dynamicBindingPathList'] if e['key'] not in ('isVisible', 'defaultOptionValue')
        ]
        bulk_precision['sourceData'] = '{{ ' + json.dumps([
            {'label': 'Exact pickup date and time', 'value': 'exact'},
            {'label': 'Date only (exact time unknown)', 'value': 'date_only'},
        ]) + ' }}'
        bind(bulk_precision, 'isDisabled', 'ShippingOps.busy()')
        children.append(bulk_precision)
        bulk_date = clone(date_template, page, 'inpBulkDate', label='Actual pickup date',
                          dateFormat='YYYY-MM-DD', timePrecision='none', onDateSelected='',
                          defaultDate='', dynamicPropertyPathList=[], dynamicTriggerPathList=[])
        bulk_date['dynamicBindingPathList'] = [
            e for e in bulk_date['dynamicBindingPathList'] if e['key'] != 'defaultDate'
        ]
        children.append(bulk_date)
        bulk_time = clone(named(children, 'inpShipNote'), page, 'inpBulkTime',
                          label='Actual pickup time (24h HH:MM)', labelText='Actual pickup time (24h HH:MM)',
                          placeholderText='15:13', defaultText='')
        bulk_time['dynamicBindingPathList'] = []
        bind(bulk_time, 'isVisible', 'selBulkPrecision.selectedOptionValue === "exact"')
        children.append(bulk_time)
        bulk_tz = clone(service_select, page, 'selBulkTimezone',
                        label='Event timezone', labelText='Event timezone',
                        isVisible=True, defaultOptionValue='America/Denver')
        bulk_tz['dynamicBindingPathList'] = [
            e for e in bulk_tz['dynamicBindingPathList'] if e['key'] not in ('isVisible', 'defaultOptionValue')
        ]
        bulk_tz['sourceData'] = '{{ ' + json.dumps([
            {'label': 'Mountain Time (America/Denver)', 'value': 'America/Denver'},
            {'label': 'Central Time (America/Chicago)', 'value': 'America/Chicago'},
            {'label': 'Eastern Time (America/New_York)', 'value': 'America/New_York'},
            {'label': 'Pacific Time (America/Los_Angeles)', 'value': 'America/Los_Angeles'},
            {'label': 'UTC', 'value': 'UTC'},
        ]) + ' }}'
        bind(bulk_tz, 'isDisabled', 'ShippingOps.busy()')
        children.append(bulk_tz)
        bulk_source = clone(service_select, page, 'selBulkSource',
                            label='Custody evidence source', labelText='Custody evidence source',
                            isVisible=True, defaultOptionValue='carrier_tracking')
        bulk_source['dynamicBindingPathList'] = [
            e for e in bulk_source['dynamicBindingPathList'] if e['key'] not in ('isVisible', 'defaultOptionValue')
        ]
        bulk_source['sourceData'] = '{{ ' + json.dumps([
            {'label': 'Carrier tracking', 'value': 'carrier_tracking'},
            {'label': 'Direct carrier observation', 'value': 'direct_observation'},
            {'label': 'Carrier scan / pickup receipt', 'value': 'carrier_receipt'},
            {'label': 'Post office drop-off receipt', 'value': 'post_office_dropoff'},
        ]) + ' }}'
        bind(bulk_source, 'isDisabled', 'ShippingOps.busy()')
        children.append(bulk_source)
        bulk_ref = clone(named(children, 'inpShipNote'), page, 'inpBulkRef',
                         label='Optional supporting reference', labelText='Optional supporting reference',
                         placeholderText='Optional scan reference, receipt ID, or carrier note (not required for tracking or direct observation)',
                         defaultText='')
        bulk_ref['dynamicBindingPathList'] = []
        children.append(bulk_ref)
        bulk_btn = clone(button, page, 'btnBulkHandover', text='Confirm carrier custody for selected boxes')
        children.append(bulk_btn)
    else:
        actions.update(btnShipLocal='handover', btnShipDelivered='delivered', btnShipException='note')
        bind(named(children, 'btnShipLocal'), 'text', 'ShippingOps.primaryActionLabel()')
        bind(named(children, 'btnShipLocal'), 'isVisible', 'ShippingOps.box().method !== "shipping"')
        bind(named(children, 'btnShipDelivered'), 'text', 'ShippingOps.deliveryActionLabel()')
        bind(
            named(children, 'btnShipDelivered'),
            'isVisible',
            'ShippingOps.box().method !== "pickup" || (!!ShippingOps.box().handover_at && !ShippingOps.box().delivered_at)'
        )
        bind(named(children, 'inpShipNote'), 'label', 'ShippingOps.noteLabel()')
        bind(named(children, 'inpShipNote'), 'placeholderText', 'ShippingOps.notePlaceholder()')
        named(children, 'btnShipException')['text'] = 'Record exception / note'
        note = named(children, 'inpShipNote')
        tracking = clone(note, page, 'inpManualTracking', label='Tracking number', labelText='Tracking number',
                         placeholderText='', inputType='TEXT')
        tracking['dynamicBindingPathList'] = [entry for entry in tracking['dynamicBindingPathList']
                                              if entry['key'] not in ('label', 'placeholderText')]
        children.append(tracking)
        cash_controls(children, page, checkout, note, detail_checkbox, button)
        actions.update(btnWooCashRecord='cash', btnWooCashResume='cash_resume')
        manual_correction(children, page, service_select, button)
        actions['btnShipCorrect'] = 'correct_manual'
        for name in ('selManualCarrier', 'inpManualTracking', 'btnShipCorrect'):
            bind(named(children, name), 'isVisible',
                 'ShippingOps.box().method === "shipping" && ShippingOps.box().postage === "manual"')
    for name, action in actions.items():
        widget = named(children, name)
        bind(widget, 'onClick', f'ShippingOps.run("{action}", "{stage}")', 'dynamicTriggerPathList')
        bind(widget, 'isDisabled', f'!!ShippingOps.issue("{action}", "{stage}")')
        if name == 'btnShipReopen':
            widget['text'] = 'Reopen ready package for edits'
        if name == 'btnShipRelease':
            widget['text'] = 'Release unused box with reason'
        if name == 'btnShipPrepare':
            bind(widget, 'text', 'ShippingOps.prepareLabel()')
        if name == 'btnShipFacility':
            bind(widget, 'text', 'ShippingOps.context().last_order_id && !ShippingOps.context().order_id ? "Return to order #" + ShippingOps.context().last_order_id : "Show facility queue for all orders"')
            bind(widget, 'tooltip', f'ShippingOps.facilityTooltip("{stage}")')
        else:
            bind(widget, 'tooltip', f'ShippingOps.issue("{action}", "{stage}")')
    bind(hint, 'text', {
        'preparation': 'ShippingOps.guidance()',
        'carrier': 'ShippingOps.carrierGuidance()',
        'delivery': 'ShippingOps.deliveryGuidance()',
    }[stage])
    rows = [
        (4, ['txtShippingTitle']), (5, ['navMainNavigation']),
        (5, [f'btnStage{i}' for i in range(4)]), (5, list(COMMON_ACTIONS) + ['btnShipQueue', 'btnOpenTracking']),
        (5, ['txtShipScope']),
        (20, ['tblShippingBoxes']), (6, ['txtActionEligibility']),
    ] + ([(5, ['btnShipNext'])] if stage == 'preparation' else []) + [(14, ['txtShipQuote'])]
    if stage == 'preparation':
        rows += [
            (6, ['txtShipUnitCount', 'btnShipSelectAll', 'btnShipClearUnits']),
            (36, ['tblShippingUnits']), (7, ['selOperationalMethod', 'inpShipNote']),
            (5, ['btnShipCreate', 'btnShipUnits', 'btnShipMethod', 'btnShipReopen']),
        ] + CARTON_ROWS + [
            (7, ['inpShipFirst', 'inpShipLast', 'inpShipStreet', 'inpShipApt']),
            (7, ['inpShipCity', 'inpShipState', 'inpShipZip']),
            (7, ['inpShipPounds', 'inpShipOunces', 'inpShipLength', 'inpShipWidth', 'inpShipHeight']),
            (7, ['inpShipDate', 'selShipService', 'btnShipPrepare', 'btnShipDiscardPackage']),
            (5, ['btnShipLocalLabel', 'btnShipPrint']),
            (8, ['txtCarrierProgress']), (5, ['btnShipQuote', 'btnShipRefreshCarrier']),
            (7, ['txtShipApprovalQuote']), (6, ['chkShipApproval', 'btnShipApprove']),
            (5, ['txtManual']),
            (7, ['selManualCarrier', 'inpManualService', 'inpManualTracking', 'inpManualAmount', 'inpManualReceipt']),
            (5, ['btnShipManual', 'btnShipCorrect', 'btnShipCancel', 'btnShipVariance', 'btnShipRelease']),
        ]
    elif stage == 'carrier':
        rows += [
            (7, ['txtBulkSummary', 'btnBulkSelectAll', 'btnBulkClear']),
            (7, ['selBulkPrecision', 'inpBulkDate', 'inpBulkTime', 'selBulkTimezone']),
            (7, ['selBulkSource', 'inpBulkRef']),
            (5, ['btnBulkHandover']),
            (5, ['btnManualPickupLink']), (7, ['inpManualPickupDate', 'inpManualPickupConfirmation']),
            (5, ['btnShipNote']), (8, ['txtCarrierHandoverHelp']),
            (7, ['inpShipNote']), (5, ['btnShipHandover']),
        ]
    else:
        rows += [(6, ['txtWooCash'])] + CASH_ROWS + [(7, ['inpShipNote']), (5, ['btnShipLocal', 'btnShipDelivered', 'btnShipException']),
                 (7, ['selManualCarrier', 'inpManualTracking', 'btnShipCorrect'])]
    if stage == 'preparation':
        rows += CARTON_ADMIN_ROWS
    rows.append((5, ['chkShipDetails']))
    if stage == 'preparation':
        rows.append((6, ['btnShipTestLabel']))
    detail_tables = {
        'tblShippingCosts': ('costs', {'kind':'Event','amount':'Amount','acknowledged_at':'Acknowledged','last_error':'Last error'}),
        'tblShippingAudit': ('audit', {'created_at':'When','action':'Action','operator':'Operator'}),
        'tblShippingSync': ('sync', {'target':'Destination','delivered_at':'Delivered at','attempts':'Attempts','last_error':'Last error'}),
    }
    for name, (field, columns) in detail_tables.items():
        widget = named(children, name)
        bind(widget, 'isVisible', 'chkShipDetails.isChecked')
        tables(widget, columns, native_columns=True)
        table_rows(widget, f'ShippingOps.box().{field} || []', columns)
        for key in ('action', 'kind'):
            if key in columns:
                bind_column(widget, key, 'computedValue', f'ShippingOps.words(currentRow.{key})')
        rows.append((30 if name == 'tblShippingAudit' else 20, [name]))
    if stage == 'delivery':
        completion_status(children, page)
        rows += [(5, ['txtOrderCompletion']), (20, ['tblOrderCompletion'])]
    top = 0
    for height, names in rows:
        count = len(names)
        for index, name in enumerate(names):
            left = (index * 64) // count
            right = ((index + 1) * 64) // count
            place(named(children, name), top, height, left, right)
        top += height + 1
    if page == PAGES[0]:
        named(children, 'inpShipZip')['placeholderText'] = '01234 or 01234-0056'
    # The USPS pickup section is placed below the page afterwards (update_pickup).
    pickup = [w for w in children if w['widgetName'].startswith(PICKUP_WIDGETS)]
    children[:] = [w for w in children if w not in pickup]
    root['bottomRow'] = (anchor_bands(children, page, checkout, 'spcShipBand') + 2) * 10
    children.extend(pickup)


COMPLETION_COLUMNS = {'order_id': 'Order', 'state': 'Completion', 'reason': 'Reason', 'updated_at': 'Updated'}


def completion_status(children, page):
    """Read-only completion status (migration 103) with the other administrator details."""
    children[:] = [w for w in children if w['widgetName'] not in ('txtOrderCompletion', 'tblOrderCompletion')]
    text = clone(named(children, 'txtShipScope'), page, 'txtOrderCompletion')
    bind(text, 'text', 'ShippingOps.completionSummary()')
    table = clone(named(children, 'tblShippingSync'), page, 'tblOrderCompletion')
    for widget in (text, table):
        bind(widget, 'isVisible', 'chkShipDetails.isChecked')
        children.append(widget)
    tables(table, COMPLETION_COLUMNS, native_columns=True)
    table_rows(table, 'ShippingOps.completionRows()', COMPLETION_COLUMNS)


def update_pickup(root, service_select):
    page = 'Carrier Pickup'
    children = root['children']
    templates = {kind: named(children, name) for kind, name in {
        'text': 'txtShipQuote', 'button': 'btnShipNote', 'table': 'tblShippingBoxes',
        'input': 'inpShipNote', 'checkbox': 'chkShipDetails',
    }.items()}
    templates['select'] = service_select
    # Preserve native shipping controls and regenerate only the pickup section.
    names = set()
    row = max(w['bottomRow'] for w in children if not w['widgetName'].startswith(PICKUP_WIDGETS)) + 2

    def add(kind, name, height, left=0, right=64, **props):
        widget = clone(templates[kind], page, name, **props)
        for path in ('dynamicBindingPathList', 'dynamicTriggerPathList', 'dynamicPropertyPathList'):
            widget[path] = []
        if kind in ('text', 'checkbox'):
            widget['dynamicHeight'] = 'FIXED'
        bind(widget, 'isVisible', 'ShippingOps.readiness().configured && ["tem", "production"].includes(ShippingOps.readiness().environment)')
        place(widget, row, height, left, right)
        names.add(name)
        return widget

    group = add('text', 'txtPickupGroup', 5)
    bind(group, 'text', 'CarrierPickup.ready()')
    widgets = [group]
    row += 6
    boxes = add('table', 'tblPickupBoxes', 20, multiRowSelection=True, defaultSelectedRowIndices=[],
                defaultSelectedRowIndex=-1, onRowSelected='', isLoading=False, primaryColumnId='id')
    columns = {'reference': 'Box', 'order_number': 'Order', 'service': 'USPS service', 'weight_oz': 'Weight (oz)', 'id': 'Box identifier'}
    tables(boxes, columns, hidden=('id',), native_columns=True)
    table_rows(boxes, 'CarrierPickup.response().boxes || []', columns)
    bind_column(boxes, 'service', 'computedValue', 'ShippingOps.serviceName(currentRow.service)')
    widgets.append(boxes)
    row += 21
    date_widget = add('select', 'selPickupDate', 6, 0, 32, label='Candidate pickup date',
                      labelText='Candidate pickup date', defaultOptionValue='', onOptionChange='')
    bind(date_widget, 'sourceData', 'CarrierPickup.dates().map(date => ({label: date, value: date}))')
    bind(date_widget, 'isDisabled', '!CarrierPickup.response().ready')
    checkbox = add('checkbox', 'chkPickupNext', 6, 32, 64, label='Allow USPS to choose the next available date',
                   defaultCheckedState=False, onCheckChange='')
    widgets.extend([date_widget, checkbox])
    row += 7
    requests = add('table', 'tblPickupRequests', 14, multiRowSelection=False, defaultSelectedRowIndex=-1,
                   onRowSelected='', isLoading=False, primaryColumnId='id')
    columns = {'boxes': 'Boxes', 'requested_date': 'Requested', 'confirmed_date': 'USPS date',
               'confirmation': 'Confirmation', 'status': 'Status', 'operation': 'Operation', 'error': 'Error', 'id': 'Pickup identifier'}
    tables(requests, columns, hidden=('id',), native_columns=True)
    table_rows(requests, 'CarrierPickup.response().requests || []', columns)
    widgets.append(requests)
    row += 15
    for index, (action, label) in enumerate((('list','Refresh USPS pickups'),('schedule','Schedule selected boxes'),
            ('reschedule','Reschedule pickup'),('cancel','Cancel with USPS'),('withdraw','Withdraw unsubmitted pickup'))):
        widget = add('button', 'btnPickup' + action.title(), 6, index*12, (index+1)*12, text=label)
        bind(widget, 'onClick', f'CarrierPickup.run("{action}")', 'dynamicTriggerPathList')
        bind(widget, 'isDisabled', f'!!CarrierPickup.issue("{action}")')
        bind(widget, 'tooltip', f'CarrierPickup.issue("{action}")')
        widgets.append(widget)
    row += 7
    for index, (name,label) in enumerate((('inpPickupConfirmation','Recovered USPS confirmation'),
                                          ('inpPickupEvidence','USPS reconciliation evidence'))):
        widgets.append(add('input', name, 7, index*32, (index+1)*32, label=label,
                           labelText=label, defaultText='', onTextChanged='', onSubmit=''))
    row += 8
    for index, (action,label) in enumerate((('inquire','Check confirmation with USPS'),
                                             ('release_uncertain','Record verified absence and release boxes'))):
        widget = add('button', 'btnPickup' + action.title().replace('_',''), 6, index*32, (index+1)*32, text=label)
        bind(widget, 'onClick', f'CarrierPickup.run("{action}")', 'dynamicTriggerPathList')
        bind(widget, 'isDisabled', f'!!CarrierPickup.issue("{action}")')
        bind(widget, 'tooltip', f'CarrierPickup.issue("{action}")')
        widgets.append(widget)
    row += 7
    audit = add('table', 'tblPickupAudit', 26, multiRowSelection=False, defaultSelectedRowIndex=-1, onRowSelected='')
    columns = {'at': 'When', 'actor': 'Operator or worker', 'action': 'Action', 'detail': 'Evidence'}
    tables(audit, columns, native_columns=True)
    table_rows(audit, 'CarrierPickup.pickup().audit || []', columns)
    widgets.append(audit)
    children[:] = [w for w in children if w['widgetName'] not in names and
                   w['widgetName'] != 'txtPickupGroupDates'] + widgets
    root['bottomRow'] = max(root['bottomRow'], (row + 27) * 10)


def update_print_queue(app, root, state, prep_root, modal_template):
    children = root['children']
    buttons = [w for w in children if w['widgetName'] == 'btnPQRefresh']
    template = buttons[0]
    base_table = named(children, 'tblPrintQueue')
    widgets = {w['widgetName']: w for w in walk(root)}
    widgets['selPQTarget']['sourceData'] = json.dumps([
        {'name': 'All', 'code': 'ALL'},
        {'name': 'Zebra / standard labels', 'code': 'ZEBRA'},
        {'name': 'Shipping (JADENS)', 'code': 'SHIPPING'},
    ], indent=2)
    queue_action = next(action[state.replace('Page', 'Action')] for action in app['actionList']
                        if action['id'] == 'Print Queue_qPrintQueue')
    config = queue_action['actionConfiguration']
    config['body'] = config['body'].replace(
        '  v.label_type,\n  v.print_target,',
        "  v.label_type,\n  CASE v.print_target WHEN 'SHIPPING' THEN 'Shipping (JADENS)' ELSE v.print_target END AS print_target,")
    for key in ('created_at', 'claimed_at', 'printed_at'):
        base_table['primaryColumns'][key]['outputFormat'] = 'MMM D, YYYY h:mm A'
    pdf = base_table['primaryColumns']['pdf_path']
    pdf.update(label='PDF file', allowCellWrapping=False, width=180)
    bind_column(base_table, 'pdf_path', 'computedValue', 'ShippingPrintQueue.shortPath(currentRow.pdf_path)')
    for name in ('btnPQRequeue', 'btnPQApplyStatus'):
        if name in widgets:
            widget = widgets[name]
            old = widget['isDisabled']
            if 'source_kind' not in str(old):
                bind(widget, 'isDisabled', '(' + old.removeprefix('{{').removesuffix('}}') +
                     ') || (tblPrintQueue.selectedRows || []).some(row => row.source_kind === "shipping")')
    children[:] = [w for w in children if w['widgetName'] not in {
        'txtShippingAttempts', 'tblShippingAttempts', 'chkShippingInspected', 'chkPQShowPath', 'txtPQSelectedPath',
        'btnShippingOpen', 'btnShippingReload', 'btnShippingReprint', 'btnShippingRecover', 'btnShippingConfirm',
        'txtShippingAttemptsStatus', 'btnShippingPreparation', 'btnShippingCarrierPickup',
        'modalShippingAttempts', 'btnShippingCurrentBox'
    }]
    top = max(w['bottomRow'] for w in children) + 2
    path_toggle = clone(widgets['chkPQClearError'], 'Print Queue', 'chkPQShowPath',
                        defaultCheckedState=False, label='Show PDF path for selected job')
    bind(path_toggle, 'isVisible', '!!ShippingPrintQueue.selectedPath()')
    place(path_toggle, top, 5, 0, 64)
    path_detail = clone(named(prep_root['children'], 'txtShippingTitle'), 'Print Queue', 'txtPQSelectedPath',
                        fontSize='0.875rem')
    bind(path_detail, 'text', 'ShippingPrintQueue.selectedPath()')
    bind(path_detail, 'isVisible', 'chkPQShowPath.isChecked && !!ShippingPrintQueue.selectedPath()')
    place(path_detail, top + 6, 7, 0, 64)
    children.extend([path_toggle, path_detail])
    open_button = clone(template, 'Print Queue', 'btnShippingOpen', text='Open selected shipping job')
    bind(open_button, 'onClick', 'ShippingPrintQueue.open()', 'dynamicTriggerPathList')
    bind(open_button, 'isDisabled', '!!ShippingPrintQueue.issue("open")')
    bind(open_button, 'tooltip', 'ShippingPrintQueue.issue("open")')
    bind(open_button, 'isVisible', '!ShippingPrintQueue.boxId()')
    place(open_button, 6, 4, 40, 55)
    current = clone(open_button, 'Print Queue', 'btnShippingCurrentBox', text='Open current-box attempts')
    bind(current, 'onClick', 'ShippingPrintQueue.openCurrentBox()', 'dynamicTriggerPathList')
    bind(current, 'isDisabled', 'ShippingPrintQueue.loading()')
    bind(current, 'tooltip', '""')
    bind(current, 'isVisible', '!!ShippingPrintQueue.boxId()')
    place(current, 6, 4, 40, 55)
    children.extend([open_button, current])

    modal = clone(modal_template, 'Print Queue', 'modalShippingAttempts',
                  width=1100, height=620, minHeight=620, dynamicHeight='FIXED',
                  topRow=0, bottomRow=620, canOutsideClickClose=False)
    canvas = clone(modal_template['children'][0], 'Print Queue', 'cnvShippingAttempts',
                   minHeight=620, bottomRow=620, dynamicHeight='FIXED', children=[])
    canvas['parentId'] = modal['widgetId']
    modal['children'] = [canvas]
    children.append(modal)
    controls = canvas['children']

    title = clone(named(prep_root['children'], 'txtShippingTitle'), 'Print Queue', 'txtShippingAttempts',
                  dynamicHeight='FIXED')
    bind(title, 'text', '"Shipping print attempts · " + (ShippingPrintQueue.context().box || "Current box")')
    place(title, 0, 5, 0, 54)
    controls.append(title)
    close = clone(template, 'Print Queue', 'btnCloseShippingAttempts', text='Close')
    bind(close, 'onClick', 'closeModal("modalShippingAttempts")', 'dynamicTriggerPathList')
    place(close, 0, 5, 54, 64)
    controls.append(close)
    status = clone(title, 'Print Queue', 'txtShippingAttemptsStatus', dynamicHeight='FIXED')
    bind(status, 'text', 'ShippingPrintQueue.status()')
    place(status, 6, 6, 0, 64)
    controls.append(status)
    table = clone(base_table, 'Print Queue', 'tblShippingAttempts', multiRowSelection=False,
                  defaultSelectedRowIndex=-1, defaultSelectedRowIndices=[], onRowSelected='', primaryColumnId='queue_id',
                  isVisibleSearch=False, isVisibleFilters=False, isVisibleDownload=False)
    table['dynamicTriggerPathList'] = []
    columns = {'box': 'Box', 'label': 'Label', 'status': 'Queue status', 'confirmed': 'Confirmed',
               'result': 'Submission', 'error': 'Last error', 'created_at': 'Queued',
               'claimed_by': 'Daemon', 'queue_id': 'Attempt identifier'}
    tables(table, columns, hidden=('queue_id',), native_columns=True)
    table['columnWidthMap'] = {
        'box': 125, 'label': 155, 'status': 105, 'confirmed': 95,
        'result': 115, 'error': 185, 'created_at': 150, 'claimed_by': 115,
    }
    table_rows(table, 'ShippingPrintQueue.attempts()', columns)
    bind_column(table, 'label', 'computedValue', 'ShippingPrintQueue.labelName(currentRow.label)')
    bind_column(table, 'status', 'computedValue', 'ShippingPrintQueue.displayStatus(currentRow.status)')
    bind_column(table, 'confirmed', 'computedValue', 'currentRow.confirmed ? "Yes" : "Pending"')
    bind(table, 'defaultSelectedRowIndex', 'ShippingPrintQueue.defaultAttemptIndex()')
    place(table, 13, 22, 0, 64)
    controls.append(table)
    inspected = clone(widgets['chkPQClearError'], 'Print Queue', 'chkShippingInspected',
                      defaultCheckedState=False, dynamicHeight='FIXED',
                      label='I checked the physical label and the printer is idle')
    place(inspected, 36, 6, 0, 36)
    controls.append(inspected)
    reason = clone(named(prep_root['children'], 'inpShipNote'), 'Print Queue', 'inpShippingReason',
                   dynamicHeight='FIXED', label='Recovery / reprint reason', labelText='Recovery / reprint reason')
    place(reason, 36, 6, 38, 64)
    controls.append(reason)
    for i, (suffix, label, call, eligibility) in enumerate([
        ('Reload', 'Refresh attempts', 'refreshCurrent()', ''),
        ('Reprint', 'Reprint saved label', 'manage("reprint")', 'reprint'),
        ('Recover', 'Recover interrupted print', 'manage("recover")', 'recover'),
        ('Confirm', 'Confirm physical output', 'manage("confirm")', 'confirm'),
    ]):
        widget = clone(template, 'Print Queue', 'btnShipping' + suffix, text=label)
        bind(widget, 'onClick', 'ShippingPrintQueue.' + call, 'dynamicTriggerPathList')
        if eligibility:
            bind(widget, 'isDisabled', f'!!ShippingPrintQueue.issue("{eligibility}")')
            bind(widget, 'tooltip', f'ShippingPrintQueue.issue("{eligibility}")')
        else:
            bind(widget, 'isDisabled', 'ShippingPrintQueue.loading()')
        place(widget, 44, 5, i * 16, (i + 1) * 16)
        controls.append(widget)
    for index, (suffix, page) in enumerate((('Preparation', 'Shipment Preparation'), ('CarrierPickup', 'Carrier Pickup'))):
        button = clone(template, 'Print Queue', 'btnShipping' + suffix, text=page)
        bind(button, 'onClick', f'ShippingPrintQueue.stage("{page}")', 'dynamicTriggerPathList')
        bind(button, 'isVisible', '!!ShippingPrintQueue.context().id')
        place(button, 51, 5, index * 32, (index + 1) * 32)
        controls.append(button)
    for widget in controls:
        widget['parentId'] = canvas['widgetId']

    root['bottomRow'] = max(root['bottomRow'], (top + 14) * 10)


def configure_page_load(app, layout, state, page, function, replaced_query):
    identity = f'{page}_{function}'
    action_type = state.replace('Page', 'Action')
    actions = {action['id']: action[action_type] for action in app['actionList']}
    action = actions[identity]
    action.update(runBehaviour='AUTOMATIC', userSetOnLoad=True)
    actions[f'{page}_{replaced_query}'].update(runBehaviour='MANUAL', userSetOnLoad=False)
    groups = layout['layoutOnLoadActions']
    for group in groups:
        group[:] = [entry for entry in group if entry['id'] not in (identity, f'{page}_{replaced_query}')]
    groups[:] = [group for group in groups if group]
    groups.insert(0, [dict(id=identity, name=function, collectionId=action['collectionId'],
                           pluginType='JS', timeoutInMillisecond=20000,
                           confirmBeforeExecute=False, jsonPathKeys=action['jsonPathKeys'])])


def update_admission_actions(app):
    datasource_name = 'mushroomprocess-commerce-admission'
    datasource = next((d for d in app['datasourceList'] if d['name'] == datasource_name), None)
    template = next(a for a in app['actionList'] if a['id'] == 'Fulfillment_apiWooOrders')
    if datasource is None:
        original = next(d for d in app['datasourceList'] if d['name'] == 'mushroomprocess-commerce-n8n')
        datasource = copy.deepcopy(original)
        datasource.update(id=datasource_name, name=datasource_name,
                          datasourceConfiguration={'url': 'https://commerce-admission.invalid', 'headers': []})
        app['datasourceList'].append(datasource)
    for name, method, expression in (
        ('apiWooAdmission', 'GET', '"/operator/admission/" + encodeURIComponent(this.params.orderId)'),
        ('apiWooAdmissionRetry', 'POST', '"/operator/admission/" + encodeURIComponent(this.params.orderId) + "/retry/" + encodeURIComponent(this.params.eventId)'),
    ):
        identity = 'Fulfillment_' + name
        existing = next((a for a in app['actionList'] if a['id'] == identity), None)
        if existing is not None:
            for state in ('unpublishedAction', 'publishedAction'):
                existing[state]['confirmBeforeExecute'] = method == 'POST'
            continue
        action = copy.deepcopy(template)
        action.update(id=identity, gitSyncId=git_sync_id('action', identity))
        for state in ('unpublishedAction', 'publishedAction'):
            definition = action[state]
            definition.update(name=name, fullyQualifiedName=name, runBehaviour='MANUAL',
                              confirmBeforeExecute=method == 'POST', userSetOnLoad=False, jsonPathKeys=[f' {expression} '],
                              dynamicBindingPathList=[{'key': 'path'}])
            definition['datasource'].update(id=datasource_name, name=datasource_name)
            definition['datasource'].pop('datasourceConfiguration', None)
            definition['actionConfiguration'].update(httpMethod=method, body='', headers=[],
                autoGeneratedHeaders=[], path='{{ ' + expression + ' }}', encodeParamsToggle=False)
        app['actionList'].append(action)


def update_admission_widgets(root):
    children = root['children']
    panel = 'txtWooAdmission'
    if any(w['widgetName'] == panel for w in children):
        return
    for widget in children:
        if widget['topRow'] >= 61:
            place(widget, widget['topRow'] + 13, widget['bottomRow'] - widget['topRow'],
                  widget['leftColumn'], widget['rightColumn'])
    progress = named(children, 'txtWooProgress')
    summary = clone(progress, 'Fulfillment', panel)
    place(summary, 61, 8, 0, 64)
    bind(summary, 'text', 'WooFulfillment.admissionSummary()')
    children.append(summary)
    template = named(children, 'btnWooRefresh')
    controls = [
        ('btnWooAdmissionRefresh', 'Refresh admission', 'refreshAdmission()', '!WooFulfillment.order().order_id'),
        ('btnWooAdmissionRetry', 'Retry admission', 'retryAdmission()', '!WooFulfillment.admission().status?.safe_retry_event_id'),
    ]
    for key, title in (('sales_order', 'Sales Order'), ('sales_invoice', 'Sales Invoice'), ('payment_entry', 'Payment Entry')):
        controls.append(('btnWooAdmission' + title.replace(' ', ''), title,
                         f'openAdmissionDocument("{key}")', f'!WooFulfillment.admission().status?.erp_documents?.{key}'))
    for index, (name, text, action, disabled) in enumerate(controls):
        button = clone(template, 'Fulfillment', name, text=text)
        place(button, 69, 5, index * 12, (index + 1) * 12)
        bind(button, 'onClick', f'WooFulfillment.{action}', 'dynamicTriggerPathList')
        bind(button, 'isDisabled', disabled)
        children.append(button)
    root['bottomRow'] = max(root['bottomRow'], 1970)


def render_operations(original):
    app = copy.deepcopy(original)
    pages = {page['unpublishedPage']['name']: page for page in app['pageList']}
    stage_sources = {
        'Shipment Preparation': 'shipping_ops.js',
        'Carrier Pickup': 'shipping_carrier_ops.js',
        'Delivery and Completion': 'shipping_delivery_ops.js',
    }
    for page in PAGES:
        update_collection(app, page, 'ShippingOps', stage_sources[page])
    update_collection(app, PAGES[0], 'Cartons', 'shipping_cartons.js')
    update_collection(app, 'Carrier Pickup', 'CarrierPickup', 'carrier_pickup.js')
    update_collection(app, 'Fulfillment', 'WooFulfillment', 'woo_fulfillment_ui.js')
    for page in ('Fulfillment', PAGES[2]):
        update_collection(app, page, 'CashDesk', 'cash_desk.js')
    search = next(action for action in app['actionList'] if action['id'] == 'Fulfillment_qWooInventorySearch')
    search_sql = WOO_QUERIES['qWooInventorySearch']
    for state in ('unpublishedAction', 'publishedAction'):
        search[state]['actionConfiguration']['body'] = search_sql
        search[state]['jsonPathKeys'] = re.findall(r'\{\{(.*?)\}\}', search_sql)
    update_admission_actions(app)
    update_collection(app, 'Print Queue', 'ShippingPrintQueue', 'shipping_print_queue.js')
    action_template = next(action for action in app['actionList'] if action['id']=='Shipment Preparation_qShippingAction')
    for query, body in {
        'qShippingManage': action_template['unpublishedAction']['actionConfiguration']['body'],
        'qShippingAttempts': """WITH scope AS (SELECT {{ JSON.stringify(this.params?.queue_id ? {queue_id: this.params.queue_id} : {id: this.params?.id || appsmith.URL.queryParams?.box_id, site_key: this.params?.site_key || appsmith.store.shipping_context?.site_key || ''}) }}::jsonb AS packet)
SELECT CASE WHEN NULLIF(packet->>'id', '') IS NOT NULL
                  OR NULLIF(packet->>'queue_id', '') IS NOT NULL
  THEN public.mp_shipping_action(packet || jsonb_build_object('action','attempts',
       'operator',{{ String(appsmith.user.email || appsmith.user.name || '') }}::text))
  ELSE '{}'::jsonb END AS result FROM scope;""",
    }.items():
        identity = 'Print Queue_' + query
        action = next((item for item in app['actionList'] if item['id']==identity), None)
        if action is None:
            action = copy.deepcopy(action_template)
            app['actionList'].append(action)
        if query == 'qShippingAttempts':
            # Bare PostgreSQL question-mark operators are JDBC parameter markers.
            configure_query(action, query, 'Print Queue', body)
        elif action['id'] != identity:
            configure_query(action, query, 'Print Queue', body)
    for page in (PAGES[0], PAGES[2]):
        if not any(action['id'] == f'{page}_qShippingCorrect' for action in app['actionList']):
            correction = copy.deepcopy(action_template)
            configure_query(correction, 'qShippingCorrect', page, """SELECT public.mp_shipping_correct_manual({{ this.params.payload }}::jsonb || jsonb_build_object(
        'operator',{{ String(appsmith.user.email || appsmith.user.name || '') }}::text)) AS result;""")
            app['actionList'].append(correction)
    if not any(action['id'] == f'{PAGES[0]}_qShippingCarton' for action in app['actionList']):
        carton = copy.deepcopy(action_template)
        configure_query(carton, 'qShippingCarton', PAGES[0], """SELECT public.mp_shipping_carton({{ this.params.payload }}::jsonb || jsonb_build_object(
        'operator',{{ String(appsmith.user.email || appsmith.user.name || '') }}::text)) AS result;""")
        app['actionList'].append(carton)
    if not any(action['id'] == f'{PAGES[2]}_qOrderCompletion' for action in app['actionList']):
        completion = copy.deepcopy(action_template)
        configure_query(completion, 'qOrderCompletion', PAGES[2], """SELECT public.mp_commerce_completion_status(
        {{ String(appsmith.store.shipping_context?.site_key || '') }}::text,
        {{ String(appsmith.store.shipping_context?.order_id || '') }}::text) AS result;""")
        app['actionList'].append(completion)
    for query, function in CASH_QUERIES.items():
        action = next((a for a in app['actionList'] if a['id'] == f'{PAGES[2]}_{query}'), None)
        if action is None:
            action = copy.deepcopy(action_template)
            app['actionList'].append(action)
        configure_query(action, query, PAGES[2], cash_query(function))
    if not any(action['id'] == 'Carrier Pickup_qCarrierPickup' for action in app['actionList']):
        pickup_query = copy.deepcopy(action_template)
        configure_query(pickup_query, 'qCarrierPickup', 'Carrier Pickup', """SELECT public.mp_pickup_operator(
            {{ this.params.payload }}::jsonb || jsonb_build_object(
            'operator',{{ String(appsmith.user.email || appsmith.user.name || '') }}::text)) AS result;""")
        app['actionList'].append(pickup_query)
    for state in PAGE_STATES:
        fulfillment = pages['Fulfillment'][state]['layouts'][0]['dsl']
        update_admission_widgets(fulfillment)
        orders = named(fulfillment['children'], 'tblWooOrders')
        orders['primaryColumns']['order_date'].update(columnType='text', label='Order time (local)')
        orders['primaryColumns']['order_date'].pop('outputFormat', None)
        bind_column(orders, 'order_date', 'computedValue', 'currentRow.order_date_display || currentRow.order_date || ""')
        orders['primaryColumns']['customer_name']['label'] = 'Billing customer'
        orders['primaryColumns']['assignment_status']['label'] = 'Assignment'
        orders['primaryColumns']['status']['label'] = 'Order status'
        orders['primaryColumns']['currency'].update(isVisible=False, isCellVisible=False)
        orders['columnOrder'] = [key for key in orders['columnOrder'] if key != 'recipient_name']
        orders['columnOrder'].insert(2, 'recipient_name')
        orders['primaryColumns']['recipient_name'] = dict(orders['primaryColumns']['customer_name'],
            alias='recipient_name', id='recipient_name', originalId='recipient_name', label='Shipping recipient', index=2)
        bind_column(orders, 'recipient_name', 'computedValue', 'currentRow.recipient_name')
        orders['columnWidthMap']['order_date'] = 210
        orders['primaryColumnId'] = 'order_id'
        orders['columnOrder'] = [key for key in orders['columnOrder'] if key not in ('order_id', 'order_date_display')] + ['order_id', 'order_date_display']
        orders['primaryColumns']['order_id'] = dict(orders['primaryColumns']['order_number'], alias='order_id',
            id='order_id', originalId='order_id', label='Order identifier', index=len(orders['columnOrder']) - 2,
            isVisible=False, isCellVisible=False)
        bind_column(orders, 'order_id', 'computedValue', 'currentRow.order_id')
        orders['primaryColumns']['order_date_display'] = dict(orders['primaryColumns']['order_number'], alias='order_date_display',
            id='order_date_display', originalId='order_date_display', label='Formatted local time', index=len(orders['columnOrder']) - 1,
            isVisible=False, isCellVisible=False)
        bind_column(orders, 'order_date_display', 'computedValue', 'currentRow.order_date_display')
        table_rows(orders, 'WooFulfillment.orders()', orders['columnOrder'])
        lines = named(fulfillment['children'], 'tblWooLines')
        lines['primaryColumnId'] = 'line_id'
        lines['primaryColumns']['erp_item_code'].update(isVisible=False, isCellVisible=False)
        lines['columnOrder'] = [key for key in lines['columnOrder'] if key != 'line_id'] + ['line_id']
        lines['primaryColumns']['line_id'] = dict(lines['primaryColumns']['name'], alias='line_id',
            id='line_id', originalId='line_id', label='Line identifier', index=len(lines['columnOrder']) - 1,
            isVisible=False, isCellVisible=False)
        bind_column(lines, 'line_id', 'computedValue', 'currentRow.line_id')
        table_rows(lines, 'WooFulfillment.lines()', lines['columnOrder'])
        assigned = named(fulfillment['children'], 'tblWooAssigned')
        columns = {'code':'Product / Lot ID','name':'Product title','strain':'Species / strain','size':'Package size',
                   'delivery_state':'Delivery','assigned_at':'Assigned at'}
        tables(assigned, columns, native_columns=True)
        table_rows(assigned, 'WooFulfillment.assigned()', columns)
        queue_layout = pages['Print Queue'][state]['layouts'][0]
        queue_root = queue_layout['dsl']
        date_template = named(list(walk(queue_root)), 'dpPQCreatedFrom')
        nav = named(fulfillment['children'], 'navMainNavigation')
        prep_dsl = pages[PAGES[0]][state]['layouts'][0]['dsl']
        for page in PAGES:
            update_stage(pages[page][state]['layouts'][0]['dsl'], page, nav, date_template,
                         named(list(walk(queue_root)), 'chkPQClearError'),
                         named(prep_dsl['children'], 'selShipService'))
        prep = pages[PAGES[0]][state]['layouts'][0]['dsl']
        update_pickup(pages['Carrier Pickup'][state]['layouts'][0]['dsl'], named(prep['children'], 'selShipService'))
        modal_template = named(pages['Products'][state]['layouts'][0]['dsl']['children'], 'modalPackageFreezeDried')
        update_print_queue(app, queue_root, state, prep, modal_template)
        configure_page_load(app, pages[PAGES[0]][state]['layouts'][0], state, PAGES[0],
                            'ShippingOps.loadPreparation', 'qShippingList')
        configure_page_load(app, pages[PAGES[1]][state]['layouts'][0], state, PAGES[1],
                            'ShippingOps.loadCarrier', 'qShippingList')
        configure_page_load(app, pages[PAGES[2]][state]['layouts'][0], state, PAGES[2],
                            'ShippingOps.loadDelivery', 'qShippingList')
        configure_page_load(app, queue_layout, state, 'Print Queue',
                            'ShippingPrintQueue.openCurrentBox', 'qShippingAttempts')
    return app


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', type=Path, default=ROOT / 'appsmith/MushroomProcess.json')
    parser.add_argument('--output', type=Path, required=True)
    options = parser.parse_args()
    app = render_operations(json.loads(options.source.read_text()))
    options.output.write_text(json.dumps(app, indent=2, ensure_ascii=False) + '\n')
