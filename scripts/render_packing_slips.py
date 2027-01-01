#!/usr/bin/env python3
"""Add the packing slip section to the end of Product Fulfillment (#181). Every other page and widget is preserved."""
import argparse
import copy
import json
from pathlib import Path

from render_shipment_operations import (PAGE_STATES, bind, clone, configure_query, git_sync_id, named, place,
                                        update_collection)

ROOT = Path(__file__).resolve().parents[1]
PAGE = 'Fulfillment'
NAMES = ('txtSlipTitle', 'txtSlipStatus', 'selSlipFor', 'selSlip', 'inpSlipReason', 'btnSlipLoad', 'btnSlipPrepare',
         'btnSlipDownload', 'btnSlipPrint', 'btnSlipConfirm', 'btnSlipRecover')
QUERY = """SELECT public.mp_packing_slip({{ this.params.payload }}::jsonb || jsonb_build_object(
        'operator',{{ String(appsmith.user.email || appsmith.user.name || '') }}::text)) AS result;"""
CLEARED = {'text', 'label', 'placeholderText', 'defaultText', 'defaultOptionValue', 'sourceData', 'options', 'isDisabled',
           'isVisible', 'tooltip', 'onClick', 'onOptionChange', 'onTextChanged', 'onSubmit'}


def add_section(root):
    children = root['children']
    children[:] = [w for w in children if w['widgetName'] not in NAMES]
    top = max(w['bottomRow'] for w in children) + 2
    section = []

    def add(template, name, row, height, left, right, **props):
        widget = clone(named(children, template), PAGE, name, dynamicHeight='FIXED', **props)
        for key in ('dynamicBindingPathList', 'dynamicTriggerPathList', 'dynamicPropertyPathList'):
            widget[key] = [entry for entry in widget.get(key, []) if entry['key'] not in CLEARED]
        widget['isVisible'] = True
        place(widget, top + row, height, left, right)
        section.append(widget)
        return widget

    add('txtWooAssignTitle', 'txtSlipTitle', 0, 4, 0, 64, text='Packing slips')
    status = add('txtWooProgress', 'txtSlipStatus', 4, 11, 0, 64, overflow='SCROLL')
    bind(status, 'text', 'PackingSlips.summary()')
    for name, label, left, right, source, default in (
            ('selSlipFor', 'Prepare for', 0, 21, 'PackingSlips.targets()', '"order"'),
            ('selSlip', 'Packing slip', 21, 42, 'PackingSlips.slips()', 'PackingSlips.slips()[0]?.value || ""')):
        select = add('selWooMethod', name, 16, 7, left, right, label=label, labelText=label, onOptionChange='')
        bind(select, 'sourceData', source)
        bind(select, 'defaultOptionValue', default)
    add('inpWooScan', 'inpSlipReason', 16, 7, 42, 64, label='Reason or printer check', labelText='Reason or printer check',
        placeholderText='', defaultText='', onTextChanged='', onSubmit='')
    for index, (name, label, action) in enumerate((
            ('Load', 'Show packing slips', 'load'), ('Prepare', 'Prepare', 'prepare'), ('Download', 'Download PDF', 'download'),
            ('Print', 'Print on sheet printer', 'print'), ('Confirm', 'Confirm paper copy', 'confirm'),
            ('Recover', 'Close unanswered print', 'recover'))):
        row, column = divmod(index, 3)
        button = add('btnWooRefresh', 'btnSlip' + name, 24 + row * 6, 5, column * 21, 64 if column == 2 else (column + 1) * 21, text=label)
        bind(button, 'onClick', f'PackingSlips.run("{action}")', 'dynamicTriggerPathList')
        bind(button, 'isDisabled', f'!!PackingSlips.issue("{action}")')
        bind(button, 'tooltip', f'PackingSlips.issue("{action}")')
    # Not at the end of the list: render_woo_admission_decisions.py appends its own widgets there again.
    after = children.index(named(children, 'btnWooLabel')) + 1
    children[after:after] = section
    root['bottomRow'] = (max(w['bottomRow'] for w in children) + 2) * 10


def render(original):
    app = copy.deepcopy(original)
    update_collection(app, PAGE, 'PackingSlips', 'packing_slips.js')
    identity = f'{PAGE}_qPackingSlip'
    action = next((a for a in app['actionList'] if a['id'] == identity), None)
    if action is None:
        action = copy.deepcopy(next(a for a in app['actionList'] if a['id'] == 'Shipment Preparation_qShippingAction'))
        app['actionList'].append(action)
    configure_query(action, 'qPackingSlip', PAGE, QUERY)
    action['gitSyncId'] = git_sync_id('action', identity)
    page = next(p for p in app['pageList'] if p['unpublishedPage']['name'] == PAGE)
    for state in PAGE_STATES:
        add_section(page[state]['layouts'][0]['dsl'])
    return app


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', type=Path, default=ROOT / 'appsmith/MushroomProcess.json')
    parser.add_argument('--output', type=Path, required=True)
    options = parser.parse_args()
    options.output.write_text(json.dumps(render(json.loads(options.source.read_text())), indent=2, ensure_ascii=False) + '\n')
