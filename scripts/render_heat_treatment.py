"""Render the Heat Treatment pages into the canonical Appsmith export (#148).

The pages keep their stable identities ("Sterilizer – In" / "Sterilizer – Out",
slugs, collections and navigation); only their visible titles say Heat
Treatment. Other pages are left byte-identical. Idempotent.
"""
import argparse
import copy
import json
from pathlib import Path
import re

from render_shipping_appsmith import ROOT, git_sync_id
from render_shipment_operations import bind, clone, named, place, tables, update_collection

IN_PAGE = 'Sterilizer – In'
OUT_PAGE = 'Sterilizer – Out'
DATASOURCE = 'mushroomprocess-postgres'
PAGE_STATES = ('unpublishedPage', 'publishedPage')
OPERATOR = "CAST({{ String(appsmith.user.email || appsmith.user.name || '').trim().toLowerCase() }} AS text)"

IN_QUERIES = {
    'qItems': """SELECT
  nocopk,
  item_id,
  name,
  category,
  component_mode,
  size_source,
  default_unit_size_lb,
  default_unit_size_ml,
  default_unit_size_oz,
  default_unit_size_g,
  default_unit_size,
  heat_treatment_default
FROM public.items
WHERE active
  AND category IN (
    'casing',
    'substrate',
    'cordyceps_substrate',
    'grain',
    'all_in_one_bag',
    'agar_flask',
    'lc_flask'
  )
  AND heat_treatment_default IS DISTINCT FROM 'None'
ORDER BY name;""",
    'qHeatTreatmentDefault': (
        "SELECT public.mp_heat_treatment_resolve(CAST({{ this.params.item }} AS bigint), "
        "CAST({{ this.params.recipe }} AS bigint), CAST({{ this.params.size }} AS numeric), "
        "CAST({{ this.params.component_set }} AS text)) AS result;"),
    'qCreateRun': (
        "SELECT public.mp_heat_treatment_start_run(CAST({{ this.params.payload }} AS jsonb) || "
        f"jsonb_build_object('operator', {OPERATOR})) AS result;"),
}
OUT_QUERIES = {
    'qOpenRuns': """SELECT
  sr.nocopk,
  sr.steri_run_id,
  sr.process_type,
  sr.treatment_default,
  sr.treatment_override_reason,
  sr.start_time,
  sr.operator,
  sr.planned_unit_size,
  sr.planned_count,
  i.name AS planned_item_name,
  i.category AS planned_item_category,
  COALESCE(r.name, sr.planned_component_set) AS planned_recipe_name
FROM public.sterilization_runs sr
LEFT JOIN public.items i ON i.nocopk = sr.planned_item_id
LEFT JOIN public.recipes r ON r.nocopk = sr.planned_recipe_id
WHERE sr.end_time IS NULL
  AND sr.cancelled_at IS NULL
  AND lower(btrim(COALESCE(sr.process_type, ''))) <> 'abandoned'
ORDER BY sr.start_time DESC NULLS LAST, sr.nocopk DESC;""",
    'qCompleteRunMP': (
        "SELECT public.mp_heat_treatment_complete_run(CAST({{ this.params.payload }} AS jsonb) || "
        f"jsonb_build_object('operator', {OPERATOR})) AS result;"),
    'qTreatmentCorrection': (
        "SELECT public.mp_lot_treatment_correction(CAST({{ this.params.payload }} AS jsonb) || "
        "jsonb_build_object('operator', CAST({{ String(appsmith.user.email || '').trim().toLowerCase() }} AS text))) "
        "AS result;"),
}
OPEN_RUN_COLUMNS = {
    'steri_run_id': 'Run',
    'process_type': 'Treatment',
    'treatment_default': 'Configured',
    'treatment_override_reason': 'Override reason',
    'planned_item_name': 'Item',
    'planned_recipe_name': 'Recipe / Set',
    'planned_unit_size': 'Unit Size',
    'planned_count': 'Planned',
    'start_time': 'Started',
    'operator': 'Operator',
    'planned_item_category': 'Category',
    'nocopk': 'Run PK',
}
CORRECTION_COLUMNS = {
    'lot_code': 'Lot ID',
    'item_name': 'Item',
    'unit_size': 'Size',
    'current_status': 'Current status',
    'steri_run_id': 'Run',
    'eligibility': 'Eligibility',
}
ADDED_IN = ('txtTreatmentDefault', 'inpOverrideReason', 'chkConfirmOverride')
# Absolute (top row, height) of the existing form widgets below the treatment
# explanation row, so re-rendering is idempotent.
IN_BELOW_EXPLANATION = {
    'txtTargetTempDesc': (26, 4),
    'txtTargetTemp': (26, 4),
    'txtPressureModeDesc': (26, 4),
    'txtPressureMode': (26, 4),
    'inpPlannedCount': (30, 7),
    'inpPlannedUnitSize': (30, 7),
    'inpRunNotes': (30, 10),
    'txtErrIn': (37, 4),
}
# Refresh Lists and Create Run share one row below the override controls.
IN_ACTION_ROW = (53, 5)
ADDED_OUT = ('txtRunTreatment', 'btnOpenTreatmentCorrection', 'modalTreatmentCorrection')
TRIGGERS = ('onClick', 'onRowSelected', 'onCheckChange', 'onTextChanged', 'onOptionChange', 'onSubmit')


def find(widget, name):
    if widget.get('widgetName') == name:
        return widget
    for child in widget.get('children', []):
        found = find(child, name)
        if found:
            return found
    return None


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
        if created:
            definition.update(runBehaviour='MANUAL', userSetOnLoad=False)
        definition.update(name=name, fullyQualifiedName=name, pageId=page_name, confirmBeforeExecute=False,
                          dynamicBindingPathList=[{'key': 'body'}] if keys else [], jsonPathKeys=keys)
        definition['datasource'].update(id=DATASOURCE, name=DATASOURCE)
        config = definition['actionConfiguration']
        config.update(body=body, pluginSpecifiedTemplates=[{'value': True}])
        definition.pop('collectionId', None)
        definition.pop('createdAt', None)


def set_trigger(widget, key, code):
    widget[key] = '{{ ' + code + ' }}'
    for list_name in ('dynamicTriggerPathList',):
        entries = widget.setdefault(list_name, [])
        if {'key': key} not in entries:
            entries.append({'key': key})
    widget['dynamicBindingPathList'] = [e for e in widget.get('dynamicBindingPathList', []) if e['key'] != key]
    props = widget.setdefault('dynamicPropertyPathList', [])
    if {'key': key} not in props:
        props.append({'key': key})


def set_bind(widget, key, expression):
    bind(widget, key, expression)
    if key in ('isVisible', 'isDisabled', 'sourceData'):
        props = widget.setdefault('dynamicPropertyPathList', [])
        if {'key': key} not in props:
            props.append({'key': key})


def make(template, page_name, name, parent, row, height, left, right, **props):
    widget = clone(template, page_name, name, **props)
    widget['parentId'] = parent
    widget.pop('children', None) if template.get('type') != 'MODAL_WIDGET' else None
    for key in ('dynamicBindingPathList', 'dynamicTriggerPathList', 'dynamicPropertyPathList'):
        widget[key] = [entry for entry in widget.get(key, []) if entry['key'] in ('borderRadius', 'boxShadow', 'accentColor')]
    for key in TRIGGERS:
        widget.pop(key, None)
    widget.pop('jsonPathKeys', None)
    widget['isVisible'] = True
    widget['isDisabled'] = False
    place(widget, row, height, left, right)
    return widget


def render_in(app):
    pg = page(app, IN_PAGE)
    for state in PAGE_STATES:
        root = pg[state]['layouts'][0]['dsl']
        form = find(root, 'SterilizeForm')
        canvas = form['children'][0]
        canvas['children'] = [w for w in canvas['children'] if w['widgetName'] not in ADDED_IN]
        children = canvas['children']
        text_t = named(children, 'txtTargetTempDesc')
        input_t = named(children, 'inpRunNotes')
        checkbox_t = find(page(app, 'Lots')[state]['layouts'][0]['dsl'], 'chkSterilized')

        named(children, 'txtTitle').update(text='Heat Treatment – In (Sterilize / Pasteurize)')
        treatment = named(children, 'selProcessType')
        treatment.update(labelText='Treatment', defaultOptionValue='', placeholderText='Choose treatment')
        set_trigger(treatment, 'onOptionChange', 'SterilizerIn.markFormChanged()')
        recipe = named(children, 'selPlannedRecipe')
        set_trigger(recipe, 'onOptionChange', 'SterilizerIn.onRecipeChanged()')

        # The configured-treatment explanation gets its own full-width row under
        # Recipe / Start Time. Fixed height with scrolling keeps it from growing
        # over its neighbours at any width, before and after resolution.
        info = make(text_t, IN_PAGE, 'txtTreatmentDefault', canvas['widgetId'], 20, 6, 0, 64)
        set_bind(info, 'text', 'SterilizerIn.defaultText()')
        info.update(overflow='SCROLL', fontSize='0.875rem', fontStyle='', dynamicHeight='FIXED')
        for name, (top, height) in IN_BELOW_EXPLANATION.items():
            widget = named(children, name)
            place(widget, top, height, widget['leftColumn'], widget['rightColumn'])
        reason = make(input_t, IN_PAGE, 'inpOverrideReason', canvas['widgetId'], 45, 7, 0, 40,
                      label='Override reason (required when the treatment differs)', defaultText='',
                      inputType='TEXT', placeholderText='Why does this run differ from the configured treatment?')
        set_bind(reason, 'isVisible', 'SterilizerIn.isOverride()')
        set_trigger(reason, 'onTextChanged', 'SterilizerIn.markFormChanged()')
        confirm = make(checkbox_t, IN_PAGE, 'chkConfirmOverride', canvas['widgetId'], 46, 4, 40, 64,
                       label='I confirm this treatment override', defaultCheckedState=False)
        set_bind(confirm, 'isVisible', 'SterilizerIn.isOverride()')
        set_trigger(confirm, 'onCheckChange', 'SterilizerIn.markFormChanged()')
        children.extend([info, reason, confirm])

        refresh = named(children, 'btnRefreshIn')
        place(refresh, *IN_ACTION_ROW, refresh['leftColumn'], refresh['rightColumn'])
        set_trigger(refresh, 'onClick', 'SterilizerIn.refresh()')
        button = named(children, 'btnCreateRun')
        place(button, *IN_ACTION_ROW, 49, 64)
        set_bind(button, 'isDisabled', '!SterilizerIn.canCreateRun()')
        set_bind(button, 'text', 'appsmith.store.ster_in_submitting ? "Creating..." : "Create Run"')
        # Event handlers must never be data bindings: Appsmith would evaluate
        # them and report "Found a Promise() during evaluation".
        for widget in children:
            handlers = {e['key'] for e in widget.get('dynamicTriggerPathList', [])} | set(TRIGGERS)
            if 'dynamicBindingPathList' in widget:
                widget['dynamicBindingPathList'] = [e for e in widget['dynamicBindingPathList']
                                                    if e['key'] not in handlers]
        place(form, form['topRow'], 56, form['leftColumn'], form['rightColumn'])
        canvas['bottomRow'] = max(canvas['bottomRow'], 600)
        canvas['minHeight'] = max(canvas.get('minHeight', 0), 600)
        root['bottomRow'] = max(root['bottomRow'], 700)

    update_collection(app, IN_PAGE, 'SterilizerIn', 'heat_treatment_in.js')
    configure(app, IN_PAGE, 'qItems', IN_QUERIES['qItems'], 'qItems')
    configure(app, IN_PAGE, 'qHeatTreatmentDefault', IN_QUERIES['qHeatTreatmentDefault'], 'qItems')
    configure(app, IN_PAGE, 'qCreateRun', IN_QUERIES['qCreateRun'], 'qCreateRun')


def correction_modal(app, state, canvas_root):
    template = find(canvas_root, 'modalCancelSterilizerRun')
    modal = clone(template, OUT_PAGE, 'modalTreatmentCorrection')
    modal.update(height=720, minHeight=720, width=960)
    place(modal, template['topRow'], 72, template['leftColumn'], template['rightColumn'])
    inner_t = template['children'][0]
    inner = clone(inner_t, OUT_PAGE, 'CanvasTreatmentCorrection')
    inner.update(parentId=modal['widgetId'], bottomRow=720, minHeight=720, children=[])
    modal['children'] = [inner]
    parent = inner['widgetId']
    by_name = {w['widgetName']: w for w in inner_t['children']}
    out_root = canvas_root
    title_t = by_name['txtTitleCancelSterilizerRun']
    text_t = by_name['txtCancelSterilizerRunSummary']
    input_t = by_name['inpCancelRunReason']
    button_t = by_name['btnConfirmCancelSterilizerRun']
    close_t = by_name['btnCloseCancelSterilizerRun']
    icon_t = by_name['iconCloseCancelSterilizerRun']
    select_t = find(page(app, IN_PAGE)[state]['layouts'][0]['dsl'], 'selProcessType')
    table_t = find(out_root, 'tblOpenRuns')

    w = []
    icon = make(icon_t, OUT_PAGE, 'iconCloseTreatmentCorrection', parent, 0, 4, 58, 64)
    set_trigger(icon, 'onClick', 'closeModal(modalTreatmentCorrection.name)')
    w.append(icon)
    w.append(make(title_t, OUT_PAGE, 'txtTitleTreatmentCorrection', parent, 1, 4, 1, 50,
                  text='Correct historical lot treatment status'))
    intro = make(text_t, OUT_PAGE, 'txtTreatmentCorrectionIntro', parent, 5, 5, 1, 63,
                 text='For reviewed records only. Each lot keeps its identity, quantity, recipe, size and history; '
                      'reserved, assigned, dispatched or consumed lots are refused. No Woo product, mapping or ERP '
                      'record is changed.')
    w.append(intro)
    lots = make(input_t, OUT_PAGE, 'inpCorrectionLots', parent, 10, 9, 1, 40, label='Exact Lot IDs (one per line)',
                inputType='MULTI_LINE_TEXT', defaultText='', placeholderText='LOT-260622-lkCI')
    set_trigger(lots, 'onTextChanged', 'SterilizerOut.onCorrectionInputChanged()')
    w.append(lots)
    expected = make(select_t, OUT_PAGE, 'selCorrectionExpected', parent, 10, 7, 41, 63,
                    labelText='Recorded status', defaultOptionValue='Sterilized', placeholderText='Recorded status')
    set_bind(expected, 'sourceData',
             '[{label: "Sterilized", value: "Sterilized"}, {label: "Pasteurized", value: "Pasteurized"}]')
    set_trigger(expected, 'onOptionChange', 'SterilizerOut.onCorrectionInputChanged()')
    w.append(expected)
    target = make(text_t, OUT_PAGE, 'txtCorrectionTarget', parent, 17, 3, 41, 63)
    set_bind(target, 'text', '"Corrected status: " + (SterilizerOut.correctionTarget() || "-")')
    w.append(target)
    preview_btn = make(close_t, OUT_PAGE, 'btnPreviewCorrection', parent, 20, 4, 41, 63, text='Preview correction')
    set_trigger(preview_btn, 'onClick', 'SterilizerOut.previewCorrection()')
    set_bind(preview_btn, 'isDisabled', '!SterilizerOut.canPreviewCorrection()')
    w.append(preview_btn)
    table = make(table_t, OUT_PAGE, 'tblCorrectionPreview', parent, 25, 28, 1, 63)
    for key in tuple(table):
        if key.startswith('primaryColumns.'):
            del table[key]
    table['dynamicBindingPathList'] = [e for e in table_t['dynamicBindingPathList'] if not e['key'].startswith('primaryColumns.')
                                       and e['key'] != 'tableData']
    tables(table, CORRECTION_COLUMNS)
    set_bind(table, 'tableData', 'SterilizerOut.correctionRows()')
    table.update(defaultSelectedRowIndex='', isVisibleSearch=False, isVisibleFilters=False, isVisibleDownload=False)
    w.append(table)
    summary = make(text_t, OUT_PAGE, 'txtCorrectionSummary', parent, 53, 4, 1, 63)
    set_bind(summary, 'text', 'SterilizerOut.correctionSummary()')
    w.append(summary)
    reason = make(input_t, OUT_PAGE, 'inpCorrectionReason', parent, 57, 7, 1, 63,
                  label='Reason (at least 10 characters)', defaultText='', inputType='TEXT')
    w.append(reason)
    confirm = make(input_t, OUT_PAGE, 'inpCorrectionConfirm', parent, 64, 7, 1, 40,
                   label='Type the confirmation shown above', defaultText='', inputType='TEXT')
    w.append(confirm)
    close = make(close_t, OUT_PAGE, 'btnCloseTreatmentCorrection', parent, 66, 4, 41, 51, text='Close')
    set_trigger(close, 'onClick', 'closeModal(modalTreatmentCorrection.name)')
    w.append(close)
    apply_btn = make(button_t, OUT_PAGE, 'btnApplyCorrection', parent, 66, 4, 52, 63, text='Apply correction')
    set_trigger(apply_btn, 'onClick', 'SterilizerOut.applyCorrection()')
    set_bind(apply_btn, 'isDisabled', '!SterilizerOut.canApplyCorrection()')
    w.append(apply_btn)
    inner['children'] = w
    return modal


def render_out(app):
    pg = page(app, OUT_PAGE)
    for state in PAGE_STATES:
        root = pg[state]['layouts'][0]['dsl']
        root['children'] = [w for w in root['children'] if w['widgetName'] not in ADDED_OUT]
        form = find(root, 'SterilizedForm')
        canvas = form['children'][0]
        canvas['children'] = [w for w in canvas['children'] if w['widgetName'] not in ADDED_OUT]
        children = canvas['children']
        named(root['children'], 'txtTitle').update(text='Heat Treatment – Out')
        named(root['children'], 'txtTitle')['rightColumn'] = 30

        table = named(children, 'tblOpenRuns')
        tables(table, OPEN_RUN_COLUMNS, hidden=('nocopk', 'planned_item_category'))
        set_bind(table, 'tableData', 'qOpenRuns.data || []')
        set_trigger(table, 'onRowSelected', 'SterilizerOut.onRunSelected()')

        text_t = named(children, 'txtErrOut')
        info = make(text_t, OUT_PAGE, 'txtRunTreatment', canvas['widgetId'], 50, 5, 0, 64)
        set_bind(info, 'text', 'SterilizerOut.runTreatmentText()')
        children.append(info)
        error = named(children, 'txtErrOut')
        set_bind(error, 'text', 'appsmith.store.ster_out_error || ""')
        complete = named(children, 'btnCompleteRun')
        set_bind(complete, 'isDisabled', '!SterilizerOut.canCompleteRun()')
        set_trigger(complete, 'onClick', 'SterilizerOut.completeRun()')

        opener_t = named(children, 'btnRefreshOut')
        opener = make(opener_t, OUT_PAGE, 'btnOpenTreatmentCorrection', canvas['widgetId'], 2, 4, 25, 48,
                      text='Correct historical status')
        set_trigger(opener, 'onClick', 'SterilizerOut.openCorrection()')
        children.append(opener)
        place(form, form['topRow'], 58, form['leftColumn'], form['rightColumn'])
        canvas['bottomRow'] = max(canvas['bottomRow'], 580)
        canvas['minHeight'] = max(canvas.get('minHeight', 0), 580)
        root['children'].append(correction_modal(app, state, root))
        root['bottomRow'] = max(root['bottomRow'], 680)

    update_collection(app, OUT_PAGE, 'SterilizerOut', 'heat_treatment_out.js')
    for name, body in OUT_QUERIES.items():
        template = 'qCompleteRunMP' if name == 'qTreatmentCorrection' else name
        configure(app, OUT_PAGE, name, body, template)


def render_heat_treatment(original):
    app = copy.deepcopy(original)
    render_in(app)
    render_out(app)
    return app


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', type=Path, default=ROOT / 'appsmith/MushroomProcess.json')
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    rendered = render_heat_treatment(json.loads(args.source.read_text()))
    args.output.write_text(json.dumps(rendered, indent=2, ensure_ascii=False) + '\n')
