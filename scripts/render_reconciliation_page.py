"""Render the Inventory - Reconcile page into the canonical Appsmith export (#208).

Adds the shared Lifecycle State Discrepancy confirmation modal
(modalStateCorrection), prepared PostgreSQL queries against migration 110
(qReconLocationPolicy, qReconEvaluateLotState, qReconCorrectLotState), the
visible state_discrepancy column in tblReconFoundProducts, and updates
InventoryReconcile from appsmith/inventory_reconcile.js.

Preserves stable page identity ("Inventory - Reconcile"), scnReconInventory,
modalReconFinalize, qReconFinalize, navigation, and all unrelated pages
byte-identically. Idempotent.
"""
import argparse
import copy
import json
from pathlib import Path
import re

from render_shipping_appsmith import ROOT, git_sync_id
from render_shipment_operations import bind, clone, named, place, update_collection

RECONCILE_PAGE = 'Inventory - Reconcile'
DATASOURCE = 'mushroomprocess-postgres'
PAGE_STATES = ('unpublishedPage', 'publishedPage')
OPERATOR = "CAST({{ String(appsmith.user.email || appsmith.user.name || 'system').trim().toLowerCase() }} AS text)"
ADDED_WIDGETS = ('modalStateCorrection',)
TRIGGERS = ('onClick', 'onRowSelected', 'onCheckChange', 'onTextChanged', 'onOptionChange', 'onSubmit', 'onCodeDetected')

RECONCILE_QUERIES = {
    'qReconLocationPolicy': (
        "SELECT public.mp_reconciliation_location_state_get("
        "CAST({{ this.params.location_id }} AS bigint)"
        ") AS policy;"
    ),
    'qReconEvaluateLotState': (
        "SELECT public.mp_lot_evaluate_state_discrepancy("
        "CAST({{ this.params.lot_nocopk }} AS bigint), "
        "'inventory_reconciliation', "
        "CAST({{ this.params.location_id }} AS bigint)"
        ") AS evaluation;"
    ),
    'qReconCorrectLotState': (
        "SELECT public.mp_lot_correct_lifecycle_state("
        "CAST({{ this.params.payload }} AS jsonb) || "
        f"jsonb_build_object('operator', {OPERATOR})) AS result;"
    ),
}


def page(app, name):
    return next(p for p in app['pageList'] if p['unpublishedPage']['name'] == name)


def action(app, page_name, name):
    return next((a for a in app['actionList'] if a['id'] == f'{page_name}_{name}'), None)


def configure(app, page_name, name, body, template_name):
    current = action(app, page_name, name)
    created = current is None
    if created:
        current = copy.deepcopy(action(app, page_name, template_name))
        identity = f'{page_name}_{name}'
        current.update(id=identity, gitSyncId=git_sync_id('action', identity))
        app['actionList'].append(current)
    keys = re.findall(r'\{\{(.*?)\}\}', body)
    for state in ('unpublishedAction', 'publishedAction'):
        definition = current[state]
        definition.update(
            name=name,
            fullyQualifiedName=name,
            pageId=page_name,
            runBehaviour='MANUAL',
            userSetOnLoad=False,
            confirmBeforeExecute=False,
            dynamicBindingPathList=[{'key': 'body'}] if keys else [],
            jsonPathKeys=keys,
        )
        definition['datasource'].update(id=DATASOURCE, name=DATASOURCE)
        config = definition['actionConfiguration']
        config.update(body=body, pluginSpecifiedTemplates=[{'value': True}])
        definition.pop('collectionId', None)
        definition.pop('createdAt', None)


def set_trigger(widget, key, code):
    widget[key] = '{{ ' + code + ' }}'
    entries = widget.setdefault('dynamicTriggerPathList', [])
    if {'key': key} not in entries:
        entries.append({'key': key})
    widget['dynamicBindingPathList'] = [
        e for e in widget.get('dynamicBindingPathList', []) if e['key'] != key
    ]
    props = widget.setdefault('dynamicPropertyPathList', [])
    if {'key': key} not in props:
        props.append({'key': key})


def set_bind(widget, key, expression):
    bind(widget, key, expression)
    if key in ('isVisible', 'isDisabled', 'text', 'defaultText'):
        props = widget.setdefault('dynamicPropertyPathList', [])
        if {'key': key} not in props:
            props.append({'key': key})


def clean_cloned_widget(template, page_name, name, parent_id, row, height, left, right, **props):
    widget = clone(template, page_name, name, **props)
    widget['parentId'] = parent_id
    widget.pop('children', None)
    for key in ('dynamicBindingPathList', 'dynamicTriggerPathList', 'dynamicPropertyPathList'):
        widget[key] = [
            entry for entry in widget.get(key, [])
            if entry['key'] in ('borderRadius', 'boxShadow', 'accentColor', 'buttonColor', 'fontFamily')
        ]
    for key in TRIGGERS:
        widget.pop(key, None)
    widget.pop('jsonPathKeys', None)
    widget['isVisible'] = True
    widget['isDisabled'] = False
    place(widget, row, height, left, right)
    return widget


def build_state_correction_modal(template_modal, page_name, parent_id, controller_name, confirm_label, decline_label):
    """Build the shared Lifecycle State Discrepancy confirmation modal (#208).

    Cloned cleanly from modalReconFinalize so both Inventory - Reconcile and
    Harvest present the exact same confirmation dialog schema and UX.
    """
    modal = clone(template_modal, page_name, 'modalStateCorrection')
    modal['parentId'] = parent_id
    modal['canEscapeKeyClose'] = False
    modal['canOutsideClickClose'] = False
    modal['height'] = 340
    modal['minDynamicHeight'] = 24
    modal['width'] = 540

    template_canvas = template_modal['children'][0]
    template_children = template_canvas['children']
    tpl_icon = named(template_children, 'iconReconCancelFinalize')
    tpl_title = named(template_children, 'txtReconFinalizeTitle')
    tpl_body = named(template_children, 'txtReconFinalizeSummary')
    tpl_cancel = named(template_children, 'btnReconCancelFinalize')
    tpl_confirm = named(template_children, 'btnReconConfirmFinalize')

    canvas = clone(template_canvas, page_name, 'CanvasStateCorrection')
    canvas['parentId'] = modal['widgetId']
    canvas['bottomRow'] = 340
    canvas['minHeight'] = 340
    canvas_id = canvas['widgetId']

    icon_close = clean_cloned_widget(
        tpl_icon, page_name, 'iconStateCorrectionClose', canvas_id, 0, 4, 59, 64,
    )
    set_trigger(icon_close, 'onClick', f'{controller_name}.declineStateCorrection()')

    title = clean_cloned_widget(
        tpl_title, page_name, 'txtStateCorrectionTitle', canvas_id, 0, 4, 0, 58,
        text='Lifecycle State Discrepancy',
    )

    prompt = clean_cloned_widget(
        tpl_body, page_name, 'txtStateCorrectionPrompt', canvas_id, 5, 6, 0, 64,
        fontStyle='BOLD', fontSize='1rem', dynamicHeight='FIXED', overflow='SCROLL',
    )
    set_bind(prompt, 'text', f'{controller_name}.stateCorrectionPrompt()')

    details = clean_cloned_widget(
        tpl_body, page_name, 'txtStateCorrectionDetails', canvas_id, 11, 11, 0, 64,
        fontStyle='', fontSize='0.875rem', dynamicHeight='FIXED', overflow='SCROLL',
    )
    set_bind(details, 'text', f'{controller_name}.stateCorrectionDetails()')

    err_txt = clean_cloned_widget(
        tpl_body, page_name, 'txtStateCorrectionError', canvas_id, 22, 4, 0, 64,
        fontStyle='BOLD', fontSize='0.875rem', textColor='#B91C1C',
        dynamicHeight='FIXED', overflow='SCROLL',
    )
    set_bind(err_txt, 'text', f'{controller_name}.stateCorrectionError()')
    set_bind(err_txt, 'isVisible', f'Boolean({controller_name}.stateCorrectionError())')

    btn_decline = clean_cloned_widget(
        tpl_cancel, page_name, 'btnStateCorrectionDecline', canvas_id, 27, 4, 16, 39,
        text=decline_label, buttonVariant='SECONDARY',
    )
    set_trigger(btn_decline, 'onClick', f'{controller_name}.declineStateCorrection()')
    set_bind(btn_decline, 'isDisabled', f'!{controller_name}.canConfirmStateCorrection() && !Boolean({controller_name}.stateCorrectionError())')

    btn_confirm = clean_cloned_widget(
        tpl_confirm, page_name, 'btnStateCorrectionConfirm', canvas_id, 27, 4, 40, 64,
        text=confirm_label, buttonVariant='PRIMARY',
    )
    set_trigger(btn_confirm, 'onClick', f'{controller_name}.confirmStateCorrection()')
    set_bind(btn_confirm, 'isDisabled', f'!{controller_name}.canConfirmStateCorrection()')

    canvas['children'] = [icon_close, title, prompt, details, err_txt, btn_decline, btn_confirm]
    modal['children'] = [canvas]
    return modal


def ensure_state_discrepancy_column(tbl):
    cols = tbl.setdefault('primaryColumns', {})
    if 'state_discrepancy' not in cols:
        action_col = copy.deepcopy(cols['action'])
        action_col.update(
            id='state_discrepancy',
            originalId='state_discrepancy',
            alias='state_discrepancy',
            label='State Check',
            computedValue=(
                '{{(() => { const tableData = tblReconFoundProducts.processedTableData || []; '
                'return tableData.length > 0 ? tableData.map((currentRow, currentIndex) => '
                '(currentRow["state_discrepancy"])) : state_discrepancy })()}}'
            ),
            width=210,
            isVisible=True,
        )
        cols['state_discrepancy'] = action_col

    order = list(tbl.get('columnOrder') or [])
    if 'state_discrepancy' not in order:
        insert_at = order.index('status') + 1 if 'status' in order else len(order)
        order.insert(insert_at, 'state_discrepancy')
        tbl['columnOrder'] = order
    for idx, col_id in enumerate(tbl['columnOrder']):
        if col_id in cols:
            cols[col_id]['index'] = idx

    bindings = tbl.setdefault('dynamicBindingPathList', [])
    key_entry = {'key': 'primaryColumns.state_discrepancy.computedValue'}
    if key_entry not in bindings:
        bindings.append(key_entry)


def render_reconciliation(app):
    pg = page(app, RECONCILE_PAGE)
    for state in PAGE_STATES:
        root = pg[state]['layouts'][0]['dsl']
        root['children'] = [w for w in root['children'] if w['widgetName'] not in ADDED_WIDGETS]
        children = root['children']

        template_modal = named(children, 'modalReconFinalize')
        modal = build_state_correction_modal(
            template_modal,
            RECONCILE_PAGE,
            root['widgetId'],
            'InventoryReconcile',
            'Confirm State Change',
            'Leave Unchanged',
        )
        children.append(modal)

        tbl_found = named(children, 'tblReconFoundProducts')
        ensure_state_discrepancy_column(tbl_found)

    update_collection(app, RECONCILE_PAGE, 'InventoryReconcile', 'inventory_reconcile.js')
    for name, body in RECONCILE_QUERIES.items():
        configure(app, RECONCILE_PAGE, name, body, 'qReconFindProduct')


def render_reconciliation_page(original):
    app = copy.deepcopy(original)
    render_reconciliation(app)
    return app


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', type=Path, default=ROOT / 'appsmith/MushroomProcess.json')
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    rendered = render_reconciliation_page(json.loads(args.source.read_text()))
    args.output.write_text(json.dumps(rendered, indent=2, ensure_ascii=False) + '\n')
