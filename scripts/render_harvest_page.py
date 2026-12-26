"""Render the Harvest page into the canonical Appsmith export (#102).

Preserves stable page identity ("Harvest", slug "harvest"), collection identity
("Harvest_LotsHarvest"), navigation, and all unrelated pages byte-identically.
Idempotent.
"""
import argparse
import copy
import json
from pathlib import Path
import re

from render_shipping_appsmith import ROOT, git_sync_id
from render_shipment_operations import bind, clone, named, place, update_collection
from render_reconciliation_page import build_state_correction_modal

HARVEST_PAGE = 'Harvest'
DATASOURCE = 'mushroomprocess-postgres'
PAGE_STATES = ('unpublishedPage', 'publishedPage')
OPERATOR = "CAST({{ String(appsmith.user.email || appsmith.user.name || 'system').trim().toLowerCase() }} AS text)"
ADDED_WIDGETS = ('txtHarvestPreview', 'modalStateCorrection')
TRIGGERS = ('onClick', 'onRowSelected', 'onCheckChange', 'onTextChanged', 'onOptionChange', 'onSubmit')

HARVEST_QUERIES = {
    'qHarvestFlushNo': (
        "SELECT public.mp_lots_harvest_preview("
        "ARRAY(SELECT jsonb_array_elements_text(CAST({{ this.params.lotIdsJson || '[]' }} AS jsonb))::bigint)"
        ") AS preview;"
    ),
    'qHarvestLot': (
        "SELECT public.mp_lots_harvest_create_tray_products_batch("
        "CAST({{ this.params.payload }} AS jsonb) || "
        f"jsonb_build_object('operator', {OPERATOR})) AS result;"
    ),
    'qHarvestEvaluateLotState': (
        "SELECT public.mp_lot_evaluate_state_discrepancy("
        "CAST({{ this.params.lot_nocopk }} AS bigint), "
        "'harvest_selection', "
        "NULL::bigint"
        ") AS evaluation;"
    ),
    'qHarvestCorrectLotState': (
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
    if key in ('isVisible', 'isDisabled', 'sourceData', 'tableData', 'text', 'defaultText'):
        props = widget.setdefault('dynamicPropertyPathList', [])
        if {'key': key} not in props:
            props.append({'key': key})


def make(template, page_name, name, parent, row, height, left, right, **props):
    widget = clone(template, page_name, name, **props)
    widget['parentId'] = parent
    widget.pop('children', None)
    for key in ('dynamicBindingPathList', 'dynamicTriggerPathList', 'dynamicPropertyPathList'):
        widget[key] = [
            entry for entry in widget.get(key, [])
            if entry['key'] in ('borderRadius', 'boxShadow', 'accentColor', 'fontFamily')
        ]
    for key in TRIGGERS:
        widget.pop(key, None)
    widget.pop('jsonPathKeys', None)
    widget['isVisible'] = True
    widget['isDisabled'] = False
    place(widget, row, height, left, right)
    return widget


def render_harvest(app):
    pg = page(app, HARVEST_PAGE)
    recon_pg = page(app, 'Inventory - Reconcile')
    for state in PAGE_STATES:
        root = pg[state]['layouts'][0]['dsl']
        root['children'] = [w for w in root['children'] if w['widgetName'] not in ADDED_WIDGETS]
        children = root['children']
        template_modal = named(recon_pg[state]['layouts'][0]['dsl']['children'], 'modalReconFinalize')

        title = named(children, 'txtTitle')
        title.update(text='Harvest Lots')
        place(title, 5, 4, 0, 24)

        # Rows 9..16 are reserved for the #204 QR Context bar (rendered by render_qr_scanning.py).
        content = named(children, 'txtHarvestContent')
        place(content, 17, 7, 0, 64)
        content.update(dynamicHeight='FIXED', overflow='SCROLL', fontSize='0.875rem')
        set_bind(content, 'text', 'LotsHarvest.formatSelectedLots()')

        strains = named(children, 'inpStrains')
        place(strains, 25, 7, 0, 19)
        set_trigger(strains, 'onOptionChange', 'LotsHarvest.onFilterChanged()')

        chk_reg = named(children, 'chkRegulated')
        place(chk_reg, 25, 4, 19, 31)
        set_trigger(chk_reg, 'onCheckChange', 'LotsHarvest.onFilterChanged()')

        chk_unreg = named(children, 'chkUnRegulated')
        place(chk_unreg, 29, 4, 19, 31)
        set_trigger(chk_unreg, 'onCheckChange', 'LotsHarvest.onFilterChanged()')

        refresh = named(children, 'btnRefreshSources')
        place(refresh, 25, 4, 50, 64)
        set_trigger(refresh, 'onClick', 'LotsHarvest.refresh()')
        set_bind(
            refresh,
            'isDisabled',
            'qLots.isLoading || qHarvestFlushNo.isLoading || qProductLocations.isLoading || appsmith.store.harvest_submitting === true',
        )

        chk_term = named(children, 'chkShowTerminalHarvestLots')
        place(chk_term, 29, 4, 31, 64)
        set_trigger(chk_term, 'onCheckChange', 'LotsHarvest.refresh()')

        tbl = named(children, 'tblLots')
        place(tbl, 33, 29, 0, 64)
        tbl.update(
            multiRowSelection=True,
            defaultSelectedRowIndex=-1,
            defaultSelectedRowIndices=[],
            primaryColumnId='nocopk',
        )
        set_bind(tbl, 'tableData', 'LotsHarvest.filteredLots()')
        set_trigger(tbl, 'onRowSelected', 'LotsHarvest.onSelectionChanged()')

        fresh_cnt = named(children, 'inpHarvestFreshTrayCount')
        place(fresh_cnt, 62, 7, 0, 14)
        fresh_cnt.update(defaultText='0')
        set_trigger(fresh_cnt, 'onTextChanged', 'LotsHarvest.onHarvestCountsChanged()')

        frozen_cnt = named(children, 'inpHarvestFrozenTrayCount')
        place(frozen_cnt, 62, 7, 15, 30)
        frozen_cnt.update(defaultText='1')
        set_trigger(frozen_cnt, 'onTextChanged', 'LotsHarvest.onHarvestCountsChanged()')

        fresh_loc = named(children, 'selHarvestFreshStorageLocation')
        place(fresh_loc, 62, 7, 31, 64)
        set_bind(fresh_loc, 'isVisible', 'LotsHarvest.harvestFreshTrayCount() > 0')
        set_trigger(fresh_loc, 'onOptionChange', 'LotsHarvest.onFormChanged()')

        flush = named(children, 'inpHarvestFlushNo')
        place(flush, 69, 7, 0, 14)
        flush.update(label='Next Flush(es)', isDisabled=True)
        set_bind(flush, 'defaultText', 'appsmith.store.harvest_flush_no || ""')

        weight = named(children, 'inpHarvestWeightG')
        place(weight, 69, 7, 15, 30)
        weight.update(label='Total Harvest Weight (g)')
        set_trigger(weight, 'onTextChanged', 'LotsHarvest.onFormChanged()')

        frozen_loc = named(children, 'selHarvestFrozeStorageLocation')
        place(frozen_loc, 69, 7, 31, 64)
        set_bind(frozen_loc, 'isVisible', 'LotsHarvest.harvestFrozenTrayCount() > 0')
        set_trigger(frozen_loc, 'onOptionChange', 'LotsHarvest.onFormChanged()')

        notes = named(children, 'inpHarvestNotes')
        place(notes, 76, 10, 0, 30)
        set_trigger(notes, 'onTextChanged', 'LotsHarvest.onFormChanged()')

        preview = make(content, HARVEST_PAGE, 'txtHarvestPreview', root['widgetId'], 76, 10, 31, 64)
        preview.update(dynamicHeight='FIXED', overflow='SCROLL', fontSize='0.875rem', fontStyle='')
        set_bind(preview, 'text', 'LotsHarvest.previewSummary()')
        qr_idx = next((i for i, w in enumerate(children) if w.get('widgetName') in ('scnQrScan', 'inpQrCode', 'btnQrLookup', 'btnQrClear', 'txtQrContext')), len(children))
        children.insert(qr_idx, preview)

        submit = named(children, 'btnSubmitHarvestLot')
        place(submit, 87, 4, 46, 64)
        set_bind(submit, 'text', 'LotsHarvest.submitButtonText()')
        set_bind(submit, 'isDisabled', '!LotsHarvest.canSubmitHarvest()')
        set_trigger(submit, 'onClick', 'LotsHarvest.harvestSelectedLot()')

        state_modal = build_state_correction_modal(
            template_modal,
            HARVEST_PAGE,
            root['widgetId'],
            'LotsHarvest',
            'Change to Fruiting',
            'Leave Unchanged',
        )
        qr_idx_modal = next((i for i, w in enumerate(children) if w.get('widgetName') in ('scnQrScan', 'inpQrCode', 'btnQrLookup', 'btnQrClear', 'txtQrContext')), len(children))
        children.insert(qr_idx_modal, state_modal)

        for widget in children:
            if widget.get('widgetName') in ('navMainNavigation', 'scnQrScan', 'inpQrCode', 'btnQrLookup', 'btnQrClear', 'txtQrContext', 'modalStateCorrection'):
                continue
            handlers = {e['key'] for e in widget.get('dynamicTriggerPathList', [])} | set(TRIGGERS)
            if 'dynamicBindingPathList' in widget:
                widget['dynamicBindingPathList'] = [
                    e for e in widget['dynamicBindingPathList'] if e['key'] not in handlers
                ]

        root['bottomRow'] = max(root.get('bottomRow', 0), 960)
        root['minHeight'] = max(root.get('minHeight', 0), 960)

    update_collection(app, HARVEST_PAGE, 'LotsHarvest', 'harvest_lots.js')
    for name, body in HARVEST_QUERIES.items():
        template_name = name if action(app, HARVEST_PAGE, name) is not None else 'qHarvestFlushNo'
        configure(app, HARVEST_PAGE, name, body, template_name)


def render_harvest_page(original):
    app = copy.deepcopy(original)
    render_harvest(app)
    return app


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', type=Path, default=ROOT / 'appsmith/MushroomProcess.json')
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    rendered = render_harvest_page(json.loads(args.source.read_text()))
    args.output.write_text(json.dumps(rendered, indent=2, ensure_ascii=False) + '\n')
