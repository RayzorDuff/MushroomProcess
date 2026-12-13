"""Apply the #127 operations controls to the accepted native Appsmith export."""
import argparse
import copy
import hashlib
import json
from pathlib import Path
import re
import subprocess

from render_shipping_appsmith import PAGES, ROOT, configure_query, git_sync_id, walk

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
    'handover_at': 'Handed over', 'delivered_at': 'Delivered', 'last_error': 'Needs attention',
}
UNIT_COLUMNS = {
    'item_name': 'Product title', 'product_code': 'Product / Lot ID',
    'strain': 'Species / strain', 'size': 'Package size', 'box_reference': 'Box',
}
DATE_COLUMNS = {'created_at', 'assigned_at', 'handover_at', 'delivered_at', 'acknowledged_at', 'at', 'order_date'}


def named(sequence, name):
    return next(item for item in sequence if item['widgetName'] == name)


def bind(widget, key, expression, paths='dynamicBindingPathList'):
    widget[key] = '{{ ' + expression + ' }}'
    entries = widget.setdefault(paths, [])
    if {'key': key} not in entries:
        entries.append({'key': key})


def place(widget, row, height, left, right):
    widget.update(topRow=row, bottomRow=row + height, leftColumn=left, rightColumn=right,
                  originalTopRow=row, originalBottomRow=row + height, mobileTopRow=row,
                  mobileBottomRow=row + height, mobileLeftColumn=left, mobileRightColumn=right)


def clone(template, page, name, **props):
    widget = copy.deepcopy(template)
    identity = hashlib.sha256(f'{page}/{name}'.encode()).hexdigest()[:10]
    widget.update(widgetId=identity, key=identity, widgetName=name, parentId='0', **props)
    return widget


def tables(widget, columns, hidden=()):
    template = next(iter(widget['primaryColumns'].values()))
    native = widget['primaryColumns']
    widget['primaryColumns'] = {}
    bindings = [entry for entry in widget['dynamicBindingPathList']
                if not entry['key'].startswith('primaryColumns.')]
    for index, (key, label) in enumerate(columns.items()):
        field = copy.deepcopy(native.get(key, template))
        field.update(alias=key, originalId=key, id=key, index=index, label=label,
                     isVisible=key not in hidden, isCellVisible=key not in hidden, columnType='text',
                     computedValue='{{ typeof currentRow === "undefined" ? "" : (currentRow['
                     + json.dumps(key) + '] ?? "") }}')
        if key in DATE_COLUMNS:
            field.update(columnType='date', outputFormat='MMM D, YYYY h:mm A', width=175)
        widget['primaryColumns'][key] = field
        bindings.append({'key': f'primaryColumns.{key}.computedValue'})
    widget.update(columnOrder=list(columns), columnWidthMap={}, dynamicBindingPathList=bindings)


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
        for state in ('unpublishedAction', 'publishedAction'):
            definition = action[state]
            definition.update(name=name, fullyQualifiedName=f'{collection_name}.{name}', pageId=page,
                              collectionId=prefix)
            definition['actionConfiguration']['body'] = body
            if created:
                args = re.match(r'(?:async )?function\s*\(([^)]*)\)', body).group(1)
                definition['actionConfiguration']['jsArguments'] = [
                    {'name': arg.split('=', 1)[0].strip()} for arg in args.split(',') if arg.strip()
                ]
                definition.update(runBehaviour='MANUAL', userSetOnLoad=False)
                definition.pop('createdAt', None)
            # The native export stores a function body as the first JS binding.
            definition['jsonPathKeys'] = [body] + definition.get('jsonPathKeys', [])[1:]


def update_stage(root, page, nav, date_template, detail_checkbox):
    children = root['children']
    stage = ['preparation', 'carrier', 'delivery'][PAGES.index(page)]
    checkout = named(children, 'txtShipQuote')
    bind(checkout, 'text', 'ShippingOps.summary()')
    boxes = named(children, 'tblShippingBoxes')
    box_columns = {**BOX_COLUMNS, 'id': 'Box identifier'}
    table_rows(boxes, f'ShippingOps.boxes("{stage}").map(box => ({{...box, internal_print_status: box.internal_print?.status || ""}}))',
               box_columns)
    bind(boxes, 'defaultSelectedRowIndex',
         f'ShippingOps.boxes("{stage}").findIndex(box => box.id === ShippingOps.selectedBoxId())')
    tables(boxes, box_columns, hidden=('id',))
    for key in ('method', 'preparation', 'postage', 'print_state'):
        bind(boxes, f'primaryColumns.{key}.computedValue',
             f'typeof currentRow === "undefined" ? "" : ShippingOps.words(currentRow.{key})')
    boxes.update(primaryColumnId='id', isVisibleDownload=False,
                 columnWidthMap={'reference': 165, 'external_order_id': 105, 'method': 140, 'last_error': 220})
    bind(boxes, 'onRowSelected', f'ShippingOps.selectBox(tblShippingBoxes.selectedRow, "{stage}")',
         'dynamicTriggerPathList')
    button = named(children, 'btnShippingRefresh')
    hint = clone(checkout, page, 'txtActionEligibility')
    queue = clone(button, page, 'btnShipQueue', text='Open box in Print Queue')
    children[:] = [w for w in children if w['widgetName'] not in {
        'navMainNavigation', 'txtActionEligibility', 'btnShipQueue', 'btnShipMethod',
        'btnShipLocalLabel', 'btnShipTestLabel',
        'inpManualPickupDate', 'inpManualPickupConfirmation', 'btnManualPickupLink',
        'btnShipSelectAll', 'btnShipClearUnits', 'txtShipUnitCount', 'btnShipDiscardPackage',
        'chkShipIdle', 'btnShipConfirm', 'btnShipReprint', 'btnShipRecover', 'txtPickupManual',
    }]
    if not any(w['widgetName']=='chkShipDetails' for w in children):
        detail_toggle = clone(detail_checkbox, page, 'chkShipDetails', label='Show costs, activity and sync', defaultCheckedState=False)
        children.append(detail_toggle)
    children.extend([clone(nav, page, 'navMainNavigation'), hint, queue])
    actions = {**COMMON_ACTIONS, 'btnShipQueue': 'queue'}
    if stage == 'preparation':
        actions.update(PREP_ACTIONS)
        units = named(children, 'tblShippingUnits')
        unit_columns = {**UNIT_COLUMNS, 'reference': 'Assignment identifier', 'box_id': 'Box identifier'}
        tables(units, unit_columns, hidden=('reference', 'box_id'))
        table_rows(units, 'ShippingOps.assignments()', unit_columns)
        units.update(multiRowSelection=False, primaryColumnId='reference', isVisibleDownload=False,
                     columnWidthMap={'item_name': 230, 'product_code': 145, 'strain': 170,
                                     'size': 120, 'box_reference': 155, 'selection': 110})
        for key in ('item_name', 'strain'):
            units['primaryColumns'][key]['allowCellWrapping'] = True
        selection = copy.deepcopy(units['primaryColumns']['item_name'])
        selection.update(alias='selection', id='selection', originalId='selection', label='Selection',
                         index=0, isDerived=True, columnType='button', computedValue='',
                         enableFilter=False, enableSort=False, allowCellWrapping=False, width=110,
                         buttonVariant='SECONDARY',
                         onClick='{{ ShippingOps.selectUnits("toggle", tblShippingUnits.triggeredRow.reference) }}',
                         buttonLabel='{{ currentRow.box_id ? "Boxed" : ShippingOps.selectedUnits().includes(currentRow.reference) ? "Remove" : "Select" }}',
                         isDisabled='{{ !!currentRow.box_id || !!appsmith.store.shipping_busy || qShippingList.isLoading }}')
        for field in units['primaryColumns'].values():
            field['index'] += 1
        units['primaryColumns']['selection'] = selection
        units['columnOrder'].insert(0, 'selection')
        units['dynamicBindingPathList'].extend({'key': 'primaryColumns.selection.' + key}
                                               for key in ('buttonLabel', 'isDisabled'))
        units['dynamicTriggerPathList'] = [{'key': 'primaryColumns.selection.onClick'}]
        count = clone(checkout, page, 'txtShipUnitCount')
        bind(count, 'text', 'ShippingOps.unitSelectionSummary()')
        children.append(count)
        for name, label, action, count_expr in [
            ('btnShipSelectAll', 'Select all unboxed', 'all', 'ShippingOps.unboxedUnits().length'),
            ('btnShipClearUnits', 'Clear selection', 'clear', 'ShippingOps.selectedUnits().length'),
        ]:
            widget = clone(button, page, name, text=label)
            bind(widget, 'onClick', f'ShippingOps.selectUnits("{action}")', 'dynamicTriggerPathList')
            bind(widget, 'isDisabled',
                 f'!({count_expr}) || !!appsmith.store.shipping_busy || qShippingList.isLoading')
            bind(widget, 'tooltip', '""')
            children.append(widget)
        children.append(clone(button, page, 'btnShipDiscardPackage', text='Discard package edits and reload',
                              buttonVariant='SECONDARY'))
        actions['btnShipDiscardPackage'] = 'discard'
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
        picker['dateFormat'] = 'MMM D, YYYY'
        bind(picker, 'defaultDate', 'ShippingOps.savedField("mailing_date")')
        children[children.index(input_date)] = picker
        select = named(children, 'selShipService')
        select['sourceData'] = '{{ ' + json.dumps([
            {'label': 'USPS Ground Advantage', 'value': 'USPS_GROUND_ADVANTAGE'},
            {'label': 'USPS Priority Mail', 'value': 'PRIORITY_MAIL'},
            {'label': 'USPS Priority Mail Express', 'value': 'PRIORITY_MAIL_EXPRESS'},
            {'label': 'Manual carrier', 'value': 'MANUAL'},
        ]) + ' }}'
        bind(select, 'defaultOptionValue', 'ShippingOps.savedField("service")')
        method = clone(select, page, 'selOperationalMethod', label='Operational fulfillment method',
                       labelText='Operational fulfillment method', isVisible=True)
        method['dynamicBindingPathList'] = [
            entry for entry in method['dynamicBindingPathList'] if entry['key'] != 'isVisible'
        ]
        bind(method, 'isDisabled', '!!appsmith.store.shipping_busy || qShippingList.isLoading')
        method['sourceData'] = '{{' + json.dumps([
            {'label': 'Shipping', 'value': 'shipping'}, {'label': 'Pickup', 'value': 'pickup'},
            {'label': 'Local delivery', 'value': 'local_delivery'},
        ]) + '}}'
        bind(method, 'defaultOptionValue', 'ShippingOps.box().method || ShippingOps.context().method || "shipping"')
        children[:] = [w for w in children if w['widgetName'] != 'selOperationalMethod']
        children.append(method)
        for field in ('Pounds', 'Ounces', 'Length', 'Width', 'Height'):
            widget = named(children, 'inpShip' + field)
            widget['inputType'] = 'NUMBER'
            bind(widget, 'defaultText', f'ShippingOps.savedField("{field.lower()}")')
            bind(widget, 'isVisible', 'ShippingOps.box().method === "shipping"')
        named(children, 'inpManualAmount')['inputType'] = 'NUMBER'
        for field, saved in [('First','firstName'),('Last','lastName'),('Street','streetAddress'),
                             ('Apt','secondaryAddress'),('City','city'),('State','state'),('Zip','ZIPCode')]:
            widget = named(children, 'inpShip' + field)
            bind(widget, 'defaultText', f'ShippingOps.savedAddress().{saved}')
            bind(widget, 'isVisible', '!!ShippingOps.box().id && ShippingOps.box().method !== "pickup"')
        shipping = 'ShippingOps.box().method === "shipping"'
        unpurchased = shipping + ' && ShippingOps.box().postage === "none"'
        purchased = shipping + ' && ShippingOps.box().postage === "purchased"'
        for name, expr in {
            'btnShipLocalLabel': 'ShippingOps.box().method === "local_delivery"',
            'btnShipTestLabel': 'chkShipDetails.isChecked && !!ShippingOps.box().id',
            'btnShipPrint': purchased,
            'btnShipQuote': unpurchased,
            'btnShipApprove': unpurchased + ' && ShippingOps.currentQuote(ShippingOps.box())',
            'chkShipApproval': unpurchased + ' && ShippingOps.currentQuote(ShippingOps.box())',
            'btnShipCancel': purchased,
            'btnShipVariance': purchased + ' && !!ShippingOps.box().last_error',
            'txtManual': unpurchased,
            'inpManualCarrier': unpurchased, 'inpManualService': unpurchased, 'inpManualTracking': unpurchased,
            'inpManualAmount': unpurchased, 'inpManualReceipt': unpurchased, 'btnShipManual': unpurchased,
            'inpShipDate': shipping, 'selShipService': shipping,
            'btnShipPrepare': '!!ShippingOps.box().id && ShippingOps.box().postage === "none"',
            'btnShipDiscardPackage': 'ShippingOps.formDirty()',
        }.items():
            bind(named(children, name), 'isVisible', expr)
        for name in ['inpShip' + field for field in ('Pounds', 'Ounces', 'Length', 'Width', 'Height',
                     'First', 'Last', 'Street', 'Apt', 'City', 'State', 'Zip', 'Date')] + ['selShipService']:
            bind(named(children, name), 'isDisabled', '!!appsmith.store.shipping_busy || qShippingList.isLoading || ShippingOps.box().postage !== "none"')
        bind(named(children, 'btnShipPrint'), 'text',
             'ShippingOps.box().carrier_environment === "tem" ? "Queue TEM label (test)" : "Queue saved carrier label"')
    elif stage == 'carrier':
        actions.update(btnShipNote='manual_pickup', btnShipHandover='handover')
        for name, label, example in (
            ('inpManualPickupDate', 'Pickup / drop-off date', 'YYYY-MM-DD'),
            ('inpManualPickupConfirmation', 'Pickup confirmation / drop-off details', ''),
        ):
            field = clone(named(children, 'inpShipNote'), page, name, label=label, labelText=label,
                          defaultText='', placeholderText=example)
            children.append(field)
        link = clone(button, page, 'btnManualPickupLink', text='Open USPS manual pickup')
        bind(link, 'onClick', 'navigateTo("https://tools.usps.com/schedule-pickup-steps.htm", {}, "NEW_WINDOW")',
             'dynamicTriggerPathList')
        children.append(link)
        named(children, 'btnShipNote')['text'] = 'Save pickup / drop-off record'
        named(children, 'inpShipNote').update(label='Actual carrier handover evidence',
                                             labelText='Actual carrier handover evidence')
    else:
        actions.update(btnShipLocal='handover', btnShipDelivered='delivered', btnShipException='note')
    for name, action in actions.items():
        widget = named(children, name)
        bind(widget, 'onClick', f'ShippingOps.run("{action}", "{stage}")', 'dynamicTriggerPathList')
        bind(widget, 'isDisabled', f'!!ShippingOps.issue("{action}", "{stage}")')
        bind(widget, 'tooltip', f'ShippingOps.issue("{action}", "{stage}")')
    bind(hint, 'text', {
        'preparation': 'ShippingOps.guidance()',
        'carrier': 'ShippingOps.carrierGuidance()',
        'delivery': 'ShippingOps.issue("handover", "delivery") || "Record actual handover when it occurs."',
    }[stage])
    rows = [
        (4, ['txtShippingTitle']), (5, ['navMainNavigation']),
        (5, [f'btnStage{i}' for i in range(4)]), (5, list(COMMON_ACTIONS) + ['btnShipQueue']),
        (26, ['tblShippingBoxes']), (9, ['txtActionEligibility']), (23, ['txtShipQuote']),
    ]
    if stage == 'preparation':
        rows += [
            (6, ['txtShipUnitCount', 'btnShipSelectAll', 'btnShipClearUnits']),
            (42, ['tblShippingUnits']), (7, ['selOperationalMethod', 'inpShipNote']),
            (5, ['btnShipCreate', 'btnShipUnits', 'btnShipMethod', 'btnShipReopen']),
            (7, ['inpShipFirst', 'inpShipLast', 'inpShipStreet', 'inpShipApt']),
            (7, ['inpShipCity', 'inpShipState', 'inpShipZip']),
            (7, ['inpShipPounds', 'inpShipOunces', 'inpShipLength', 'inpShipWidth', 'inpShipHeight']),
            (7, ['inpShipDate', 'selShipService', 'btnShipPrepare', 'btnShipDiscardPackage']),
            (5, ['btnShipLocalLabel', 'btnShipPrint']),
            (6, ['chkShipApproval', 'btnShipQuote', 'btnShipApprove']),
            (5, ['txtManual']),
            (7, ['inpManualCarrier', 'inpManualService', 'inpManualTracking', 'inpManualAmount', 'inpManualReceipt']),
            (5, ['btnShipManual', 'btnShipCancel', 'btnShipVariance', 'btnShipRelease']),
        ]
    elif stage == 'carrier':
        rows += [(5, ['btnManualPickupLink']), (7, ['inpManualPickupDate', 'inpManualPickupConfirmation']),
                 (5, ['btnShipNote']), (7, ['inpShipNote']), (5, ['btnShipHandover'])]
    else:
        rows += [(7, ['inpShipNote']), (5, ['btnShipLocal', 'btnShipDelivered', 'btnShipException'])]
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
        tables(widget, columns)
        table_rows(widget, f'ShippingOps.box().{field} || []', columns)
        for key in ('action', 'kind'):
            if key in columns:
                bind(widget, f'primaryColumns.{key}.computedValue',
                     f'typeof currentRow === "undefined" ? "" : ShippingOps.words(currentRow.{key})')
        rows.append((30 if name == 'tblShippingAudit' else 20, [name]))
    top = 0
    for height, names in rows:
        for index, name in enumerate(names):
            width = 64 // len(names)
            place(named(children, name), top, height, index * width, (index + 1) * width)
        top += height + 1
    if page == PAGES[0]:
        named(children, 'inpShipZip')['placeholderText'] = '01234 or 01234-0056'
    root['bottomRow'] = max(root['bottomRow'], top * 10)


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
    row = max(w['bottomRow'] for w in children if not w['widgetName'].startswith(
        ('tblPickup', 'btnPickup', 'inpPickup', 'txtPickupGroup', 'chkPickup', 'selPickup'))) + 2

    def add(kind, name, height, left=0, right=64, **props):
        widget = clone(templates[kind], page, name, **props)
        for path in ('dynamicBindingPathList', 'dynamicTriggerPathList', 'dynamicPropertyPathList'):
            widget[path] = []
        bind(widget, 'isVisible', 'ShippingOps.readiness().environment !== "production"')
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
    tables(boxes, columns, hidden=('id',))
    table_rows(boxes, 'CarrierPickup.response().boxes || []', columns)
    bind(boxes, 'primaryColumns.service.computedValue',
         'typeof currentRow === "undefined" ? "" : ShippingOps.serviceName(currentRow.service)')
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
    tables(requests, columns, hidden=('id',))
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
    tables(audit, columns)
    table_rows(audit, 'CarrierPickup.pickup().audit || []', columns)
    widgets.append(audit)
    children[:] = [w for w in children if w['widgetName'] not in names and
                   w['widgetName'] != 'txtPickupGroupDates'] + widgets
    root['bottomRow'] = max(root['bottomRow'], (row + 27) * 10)


def update_print_queue(app, root, layout, state, prep_root):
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
    bind(base_table, 'primaryColumns.pdf_path.computedValue',
         'typeof currentRow === "undefined" ? "" : ShippingPrintQueue.shortPath(currentRow.pdf_path)')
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
        'txtShippingAttemptsStatus', 'btnShippingPreparation', 'btnShippingCarrierPickup'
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
    top += 14
    title = clone(named(prep_root['children'], 'txtShippingTitle'), 'Print Queue', 'txtShippingAttempts')
    bind(title, 'text', '"Shipping attempts · " + (ShippingPrintQueue.context().box || "Select one shipping job above")')
    place(title, top, 5, 0, 64)
    children.append(title)
    status = clone(title, 'Print Queue', 'txtShippingAttemptsStatus')
    bind(status, 'text', 'ShippingPrintQueue.status()')
    place(status, top + 6, 6, 0, 64)
    children.append(status)
    top += 7
    table = clone(base_table, 'Print Queue', 'tblShippingAttempts', multiRowSelection=False,
                  defaultSelectedRowIndex=-1, defaultSelectedRowIndices=[], onRowSelected='', primaryColumnId='queue_id')
    table['dynamicTriggerPathList'] = []
    columns = {'box':'Box','label':'Label','status':'Queue status','created_at':'Queued',
               'claimed_by':'Daemon','result':'Submission','confirmed':'Confirmed','error':'Last error',
               'queue_id':'Attempt identifier'}
    tables(table, columns, hidden=('queue_id',))
    table_rows(table, 'ShippingPrintQueue.attempts()', columns)
    bind(table, 'primaryColumns.label.computedValue',
         'typeof currentRow === "undefined" ? "" : ShippingPrintQueue.labelName(currentRow.label)')
    place(table, top + 6, 24, 0, 64)
    children.append(table)
    inspected = clone(widgets['chkPQClearError'], 'Print Queue', 'chkShippingInspected',
                      defaultCheckedState=False, label='I inspected the output and the printer is idle')
    place(inspected, top + 31, 5, 0, 64)
    children.append(inspected)
    for i, (suffix, label, call, eligibility) in enumerate([
        ('Open', 'Open selected shipping job', 'open()', 'open'),
        ('Reload', 'Refresh attempts', 'refresh()', ''),
        ('Reprint', 'Reprint saved label', 'manage("reprint")', 'reprint'),
        ('Recover', 'Recover interrupted print', 'manage("recover")', 'recover'),
        ('Confirm', 'Confirm physical output', 'manage("confirm")', 'confirm'),
    ]):
        widget = clone(template, 'Print Queue', 'btnShipping' + suffix, text=label)
        bind(widget,'onClick','ShippingPrintQueue.' + call, 'dynamicTriggerPathList')
        if eligibility:
            bind(widget,'isDisabled',f'!!ShippingPrintQueue.issue("{eligibility}")')
            bind(widget,'tooltip',f'ShippingPrintQueue.issue("{eligibility}")')
        else:
            bind(widget,'isDisabled','qShippingAttempts.isLoading || qShippingManage.isLoading')
        place(widget, top + 37, 6, i * 12, i * 12 + 12)
        children.append(widget)
    for index, (suffix, page) in enumerate((('Preparation', 'Shipment Preparation'), ('CarrierPickup', 'Carrier Pickup'))):
        button = clone(template, 'Print Queue', 'btnShipping' + suffix, text=page)
        bind(button, 'onClick', f'ShippingPrintQueue.stage("{page}")', 'dynamicTriggerPathList')
        bind(button, 'isVisible', '!!ShippingPrintQueue.context().id')
        place(button, top + 44, 5, index * 20, (index + 1) * 20)
        children.append(button)
    root['bottomRow'] = max(root['bottomRow'], (top + 50) * 10)
    query = next(action[state.replace('Page','Action')] for action in app['actionList']
                 if action['id']=='Print Queue_qShippingAttempts')
    for group in layout['layoutOnLoadActions']:
        for entry in group:
            if entry['id'] == 'Print Queue_qShippingAttempts':
                entry['jsonPathKeys'] = query['jsonPathKeys']
                return
    layout['layoutOnLoadActions'].append([dict(id='Print Queue_qShippingAttempts', name='qShippingAttempts',
        pluginType='DB', timeoutInMillisecond=20000, confirmBeforeExecute=False, jsonPathKeys=query['jsonPathKeys'])])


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
    for page in PAGES:
        update_collection(app, page, 'ShippingOps', 'shipping_ops.js')
    update_collection(app, 'Carrier Pickup', 'CarrierPickup', 'carrier_pickup.js')
    update_collection(app, 'Fulfillment', 'WooFulfillment', 'woo_fulfillment_ui.js')
    update_admission_actions(app)
    update_collection(app, 'Print Queue', 'ShippingPrintQueue', 'shipping_print_queue.js')
    action_template = next(action for action in app['actionList'] if action['id']=='Shipment Preparation_qShippingAction')
    for query, body in {
        'qShippingManage': action_template['unpublishedAction']['actionConfiguration']['body'],
        'qShippingAttempts': """WITH scope AS (SELECT {{ JSON.stringify(this.params?.queue_id ? {queue_id: this.params.queue_id} : (appsmith.store.shipping_print_context || {})) }}::jsonb AS packet)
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
            for state in ('unpublishedAction', 'publishedAction'):
                action[state]['runBehaviour'] = 'AUTOMATIC'
                action[state]['userSetOnLoad'] = True
        elif action['id'] != identity:
            configure_query(action, query, 'Print Queue', body)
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
        orders['primaryColumns']['order_date'].update(columnType='date', outputFormat='MMM D, YYYY h:mm A')
        orders['columnWidthMap']['order_date'] = 175
        orders['primaryColumnId'] = 'order_id'
        orders['columnOrder'] = [key for key in orders['columnOrder'] if key != 'order_id'] + ['order_id']
        orders['primaryColumns']['order_id'] = dict(orders['primaryColumns']['order_number'], alias='order_id',
            id='order_id', originalId='order_id', label='Order identifier', index=len(orders['columnOrder']) - 1,
            isVisible=False, isCellVisible=False)
        bind(orders, 'primaryColumns.order_id.computedValue',
             'typeof currentRow === "undefined" ? "" : currentRow.order_id')
        table_rows(orders, 'WooFulfillment.orders()', orders['columnOrder'])
        lines = named(fulfillment['children'], 'tblWooLines')
        lines['primaryColumnId'] = 'line_id'
        lines['primaryColumns']['erp_item_code'].update(isVisible=False, isCellVisible=False)
        lines['columnOrder'] = [key for key in lines['columnOrder'] if key != 'line_id'] + ['line_id']
        lines['primaryColumns']['line_id'] = dict(lines['primaryColumns']['name'], alias='line_id',
            id='line_id', originalId='line_id', label='Line identifier', index=len(lines['columnOrder']) - 1,
            isVisible=False, isCellVisible=False)
        bind(lines, 'primaryColumns.line_id.computedValue',
             'typeof currentRow === "undefined" ? "" : currentRow.line_id')
        table_rows(lines, 'WooFulfillment.lines()', lines['columnOrder'])
        assigned = named(fulfillment['children'], 'tblWooAssigned')
        columns = {'code':'Product / Lot ID','name':'Product title','strain':'Species / strain','size':'Package size',
                   'delivery_state':'Delivery','assigned_at':'Assigned at'}
        tables(assigned, columns)
        table_rows(assigned, 'WooFulfillment.assigned()', columns)
        queue_layout = pages['Print Queue'][state]['layouts'][0]
        queue_root = queue_layout['dsl']
        date_template = named(list(walk(queue_root)), 'dpPQCreatedFrom')
        nav = named(fulfillment['children'], 'navMainNavigation')
        for page in PAGES:
            update_stage(pages[page][state]['layouts'][0]['dsl'], page, nav, date_template,
                         named(list(walk(queue_root)), 'chkPQClearError'))
        prep = pages[PAGES[0]][state]['layouts'][0]['dsl']
        update_pickup(pages['Carrier Pickup'][state]['layouts'][0]['dsl'], named(prep['children'], 'selShipService'))
        update_print_queue(app, queue_root, queue_layout, state, pages[PAGES[0]][state]['layouts'][0]['dsl'])
    return app


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', type=Path, default=ROOT / 'appsmith/MushroomProcess.json')
    parser.add_argument('--output', type=Path, required=True)
    options = parser.parse_args()
    app = render_operations(json.loads(options.source.read_text()))
    options.output.write_text(json.dumps(app, indent=2, ensure_ascii=False) + '\n')
