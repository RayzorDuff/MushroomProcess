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
    'product_code': 'Product or Lot', 'item_name': 'Purchased item',
    'strain': 'Strain', 'size': 'Size', 'box_reference': 'Current box',
}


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
        widget['primaryColumns'][key] = field
        bindings.append({'key': f'primaryColumns.{key}.computedValue'})
    widget.update(columnOrder=list(columns), columnWidthMap={}, dynamicBindingPathList=bindings)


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
    bind(boxes, 'tableData', f'ShippingOps.boxes("{stage}").map(box => ({{...box, internal_print_status: box.internal_print?.status || ""}}))')
    tables(boxes, {**BOX_COLUMNS, 'id':'Box identifier'}, hidden=('id',))
    button = named(children, 'btnShippingRefresh')
    hint = clone(checkout, page, 'txtActionEligibility')
    queue = clone(button, page, 'btnShipQueue', text='Open box in Print Queue')
    children[:] = [w for w in children if w['widgetName'] not in {
        'navMainNavigation', 'txtActionEligibility', 'btnShipQueue', 'btnShipMethod',
        'btnShipLocalLabel', 'btnShipTestLabel',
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
        tables(units, {**UNIT_COLUMNS, 'reference':'Assignment identifier', 'box_id':'Box identifier'},
               hidden=('reference','box_id'))
        named(children, 'btnShipCreate')['text'] = 'Create box with selected units'
        named(children, 'btnShipUnits')['text'] = 'Add selected units'
        for name, label in [('btnShipMethod', 'Change box method'),
                            ('btnShipLocalLabel', 'Queue local delivery label'),
                            ('btnShipTestLabel', 'Queue test label')]:
            children.append(clone(button, page, name, text=label))
        input_date = named(children, 'inpShipDate')
        picker = copy.deepcopy(date_template)
        picker.update(widgetId=input_date['widgetId'], key=input_date['key'], widgetName='inpShipDate',
                      parentId='0', label='Mailing date', onDateSelected='', dynamicTriggerPathList=[])
        picker['dynamicPropertyPathList'] = []
        bind(picker, 'defaultDate', 'ShippingOps.box().details?.mailing_date || ""')
        children[children.index(input_date)] = picker
        select = named(children, 'selShipService')
        bind(select, 'defaultOptionValue', 'ShippingOps.box().service || "MANUAL"')
        method = clone(select, page, 'selOperationalMethod', label='Operational fulfillment method',
                       labelText='Operational fulfillment method')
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
            fallback = {
                'Pounds': 'Math.floor(Number(ShippingOps.box().details?.weight_oz || 0) / 16)',
                'Ounces': 'Number(ShippingOps.box().details?.weight_oz || 0) % 16',
            }.get(field, '""')
            bind(widget, 'defaultText', f'String(ShippingOps.box().details?.{field.lower()} ?? ({fallback}))')
        named(children, 'inpManualAmount')['inputType'] = 'NUMBER'
        for field, saved in [('First','firstName'),('Last','lastName'),('Street','streetAddress'),
                             ('Apt','secondaryAddress'),('City','city'),('State','state'),('Zip','ZIPCode')]:
            widget = named(children, 'inpShip' + field)
            original = widget['defaultText'].removeprefix('{{ ').removesuffix(' }}')
            if 'details?.to_address' not in original:
                bind(widget,'defaultText',f'ShippingOps.box().details?.to_address?.{saved} || ({original})')
    elif stage == 'carrier':
        actions.update(btnShipNote='note', btnShipHandover='handover')
    else:
        actions.update(btnShipLocal='handover', btnShipDelivered='delivered', btnShipException='note')
    for name, action in actions.items():
        widget = named(children, name)
        bind(widget, 'onClick', f'ShippingOps.run("{action}", "{stage}")', 'dynamicTriggerPathList')
        bind(widget, 'isDisabled', f'!!ShippingOps.issue("{action}", "{stage}")')
        bind(widget, 'tooltip', f'ShippingOps.issue("{action}", "{stage}")')
    bind(hint, 'text', 'ShippingOps.issue("queue") || ' + (
        '(ShippingOps.issue("prepare", "preparation") || "Box is ready to save.") + " · " + '
        '(ShippingOps.issue("quote", "preparation") || "USPS quoting available.")' if stage == 'preparation'
        else f'ShippingOps.issue("handover", "{stage}") || "Record actual handover when it occurs."'))
    rows = [
        (4, ['txtShippingTitle']), (5, ['navMainNavigation']),
        (5, [f'btnStage{i}' for i in range(4)]), (5, list(COMMON_ACTIONS) + ['btnShipQueue']),
        (15, ['tblShippingBoxes']), (13, ['txtShipQuote']), (6, ['txtActionEligibility']),
    ]
    if stage == 'preparation':
        rows += [
            (14, ['tblShippingUnits']), (7, ['selOperationalMethod', 'inpShipNote']),
            (5, ['btnShipCreate', 'btnShipUnits', 'btnShipMethod', 'btnShipReopen']),
            (7, ['inpShipFirst', 'inpShipLast', 'inpShipStreet', 'inpShipApt']),
            (7, ['inpShipCity', 'inpShipState', 'inpShipZip']),
            (7, ['inpShipPounds', 'inpShipOunces', 'inpShipLength', 'inpShipWidth', 'inpShipHeight']),
            (7, ['inpShipDate', 'selShipService', 'btnShipPrepare']),
            (5, ['btnShipLocalLabel', 'btnShipTestLabel', 'btnShipPrint']),
            (6, ['chkShipApproval', 'btnShipQuote', 'btnShipApprove']),
            (5, ['txtManual']),
            (7, ['inpManualCarrier', 'inpManualService', 'inpManualTracking', 'inpManualAmount', 'inpManualReceipt']),
            (5, ['btnShipManual', 'btnShipCancel', 'btnShipVariance', 'btnShipRelease']),
        ]
    else:
        rows += [(7, ['inpShipNote']), (5, [name for name in actions if name not in COMMON_ACTIONS and name != 'btnShipQueue'])]
    rows.append((5, ['chkShipDetails']))
    detail_columns = {
        'tblShippingCosts': {'kind':'Event','amount':'Amount','acknowledged_at':'Acknowledged','last_error':'Last error'},
        'tblShippingAudit': {'created_at':'When','action':'Action','operator':'Operator'},
        'tblShippingSync': {'target':'Destination','delivered_at':'Delivered at','attempts':'Attempts','last_error':'Last error'},
    }
    for name, columns in detail_columns.items():
        widget = named(children, name)
        bind(widget, 'isVisible', 'chkShipDetails.isChecked')
        tables(widget, columns)
        rows.append((13, [name]))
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
        widget['isVisible'] = True
        place(widget, row, height, left, right)
        names.add(name)
        return widget

    group = add('text', 'txtPickupGroup', 5)
    bind(group, 'text', 'CarrierPickup.ready()')
    widgets = [group]
    row += 6
    boxes = add('table', 'tblPickupBoxes', 13, multiRowSelection=True, defaultSelectedRowIndices=[],
                defaultSelectedRowIndex=-1, onRowSelected='', isLoading=False, primaryKeyColumn='id')
    tables(boxes, {'reference': 'Box', 'order_number': 'Order', 'service': 'USPS service', 'weight_oz': 'Weight (oz)'})
    bind(boxes, 'tableData', 'CarrierPickup.response().boxes || []')
    widgets.append(boxes)
    row += 14
    date_widget = add('select', 'selPickupDate', 6, 0, 32, label='Candidate pickup date',
                      labelText='Candidate pickup date', defaultOptionValue='', onOptionChange='')
    bind(date_widget, 'sourceData', 'CarrierPickup.dates().map(date => ({label: date, value: date}))')
    bind(date_widget, 'isDisabled', '!CarrierPickup.response().ready')
    checkbox = add('checkbox', 'chkPickupNext', 6, 32, 64, label='Allow USPS to choose the next available date',
                   defaultCheckedState=False, onCheckChange='')
    widgets.extend([date_widget, checkbox])
    row += 7
    requests = add('table', 'tblPickupRequests', 14, multiRowSelection=False, defaultSelectedRowIndex=-1,
                   onRowSelected='', isLoading=False, primaryKeyColumn='id')
    tables(requests, {'boxes': 'Boxes', 'requested_date': 'Requested', 'confirmed_date': 'USPS date',
                      'confirmation': 'Confirmation', 'status': 'Status', 'operation': 'Operation', 'error': 'Error'})
    bind(requests, 'tableData', 'CarrierPickup.response().requests || []')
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
    audit = add('table', 'tblPickupAudit', 12, multiRowSelection=False, defaultSelectedRowIndex=-1, onRowSelected='')
    tables(audit, {'at': 'When', 'actor': 'Operator or worker', 'action': 'Action', 'detail': 'Evidence'})
    bind(audit, 'tableData', 'CarrierPickup.pickup().audit || []')
    widgets.append(audit)
    children[:] = [w for w in children if w['widgetName'] not in names and
                   w['widgetName'] != 'txtPickupGroupDates'] + widgets
    root['bottomRow'] = max(root['bottomRow'], (row + 13) * 10)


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
    for name in ('btnPQRequeue', 'btnPQApplyStatus'):
        if name in widgets:
            widget = widgets[name]
            old = widget['isDisabled']
            if 'source_kind' not in str(old):
                bind(widget, 'isDisabled', '(' + old.removeprefix('{{').removesuffix('}}') +
                     ') || (tblPrintQueue.selectedRows || []).some(row => row.source_kind === "shipping")')
    children[:] = [w for w in children if w['widgetName'] not in {
        'txtShippingAttempts', 'tblShippingAttempts', 'chkShippingInspected',
        'btnShippingOpen', 'btnShippingReload', 'btnShippingReprint', 'btnShippingRecover', 'btnShippingConfirm'
    }]
    top = max(w['bottomRow'] for w in children) + 2
    title = clone(named(prep_root['children'], 'txtShippingTitle'), 'Print Queue', 'txtShippingAttempts')
    bind(title, 'text', '"Shipping attempts · " + (ShippingPrintQueue.context().box || "Select one shipping job above")')
    place(title, top, 5, 0, 64)
    children.append(title)
    table = clone(base_table, 'Print Queue', 'tblShippingAttempts', multiRowSelection=False,
                  defaultSelectedRowIndex=-1, defaultSelectedRowIndices=[], onRowSelected='')
    table['dynamicTriggerPathList'] = []
    bind(table, 'tableData', 'ShippingPrintQueue.attempts()')
    tables(table, {'box':'Box','label':'Label','status':'Queue status','created_at':'Queued',
                   'claimed_by':'Daemon','result':'Submission','confirmed':'Confirmed','error':'Last error',
                   'queue_id':'Attempt identifier'}, hidden=('queue_id',))
    place(table, top + 6, 16, 0, 64)
    children.append(table)
    inspected = clone(widgets['chkPQClearError'], 'Print Queue', 'chkShippingInspected',
                      defaultCheckedState=False, label='I inspected the output and the printer is idle')
    place(inspected, top + 23, 5, 0, 64)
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
        place(widget, top + 29, 6, i * 12, i * 12 + 12)
        children.append(widget)
    root['bottomRow'] = max(root['bottomRow'], (top + 36) * 10)
    query = next(action[state.replace('Page','Action')] for action in app['actionList']
                 if action['id']=='Print Queue_qShippingAttempts')
    if not any(entry['id']=='Print Queue_qShippingAttempts' for group in layout['layoutOnLoadActions'] for entry in group):
        layout['layoutOnLoadActions'].append([dict(id='Print Queue_qShippingAttempts', name='qShippingAttempts',
            pluginType='DB', timeoutInMillisecond=20000, confirmBeforeExecute=False, jsonPathKeys=query['jsonPathKeys'])])


def render_operations(original):
    app = copy.deepcopy(original)
    pages = {page['unpublishedPage']['name']: page for page in app['pageList']}
    for page in PAGES:
        update_collection(app, page, 'ShippingOps', 'shipping_ops.js')
    update_collection(app, 'Carrier Pickup', 'CarrierPickup', 'carrier_pickup.js')
    update_collection(app, 'Fulfillment', 'WooFulfillment', 'woo_fulfillment_ui.js')
    update_collection(app, 'Print Queue', 'ShippingPrintQueue', 'shipping_print_queue.js')
    action_template = next(action for action in app['actionList'] if action['id']=='Shipment Preparation_qShippingAction')
    for query, body in {
        'qShippingManage': action_template['unpublishedAction']['actionConfiguration']['body'],
        'qShippingAttempts': """WITH scope AS (SELECT {{ JSON.stringify(this.params?.queue_id ? {queue_id: this.params.queue_id} : (appsmith.store.shipping_print_context || {})) }}::jsonb AS packet)
SELECT CASE WHEN packet ? 'id' OR packet ? 'queue_id'
  THEN public.mp_shipping_action(packet || jsonb_build_object('action','attempts',
       'operator',{{ String(appsmith.user.email || appsmith.user.name || '') }}::text))
  ELSE '{}'::jsonb END AS result FROM scope;""",
    }.items():
        identity = 'Print Queue_' + query
        action = next((item for item in app['actionList'] if item['id']==identity), None)
        if action is None:
            action = copy.deepcopy(action_template)
            configure_query(action, query, 'Print Queue', body)
            if query == 'qShippingAttempts':
                for state in ('unpublishedAction', 'publishedAction'):
                    action[state]['runBehaviour'] = 'AUTOMATIC'
                    action[state]['userSetOnLoad'] = True
            app['actionList'].append(action)
    if not any(action['id'] == 'Carrier Pickup_qCarrierPickup' for action in app['actionList']):
        pickup_query = copy.deepcopy(action_template)
        configure_query(pickup_query, 'qCarrierPickup', 'Carrier Pickup', """SELECT public.mp_pickup_operator(
            {{ this.params.payload }}::jsonb || jsonb_build_object(
            'operator',{{ String(appsmith.user.email || appsmith.user.name || '') }}::text)) AS result;""")
        app['actionList'].append(pickup_query)
    for state in PAGE_STATES:
        fulfillment = pages['Fulfillment'][state]['layouts'][0]['dsl']
        assigned = named(fulfillment['children'], 'tblWooAssigned')
        tables(assigned, {'code':'Product or Lot','name':'Purchased item','strain':'Strain','size':'Size',
                          'delivery_state':'Delivery','assigned_at':'Assigned at'})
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
