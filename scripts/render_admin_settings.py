"""Render the Administration -> Settings page into the canonical Appsmith export (#91, #210)."""
import argparse
import copy
import json
from pathlib import Path

from render_shipping_appsmith import ROOT, configure_query, git_sync_id
from render_shipment_operations import (
    anchor_hidden_bands,
    bind,
    clone,
    configure_page_load,
    named,
    place,
    tables,
    update_collection,
)

PAGE_NAME = 'Settings'
PAGE_SLUG = 'settings'
DATASOURCE_NAME = 'mushroomprocess-postgres'
COLLECTION_NAME = 'AdminSettings'
POLICY_COLLECTION = 'LocationPolicies'
PAGE_STATES = ('unpublishedPage', 'publishedPage')

OPERATOR_EXPR = "CAST({{ String(appsmith.user.email || appsmith.user.name || '').trim().toLowerCase() }} AS text)"

SETTINGS_COLUMNS = {
    'setting_group': 'Group',
    'display_name': 'Setting',
    'setting_key': 'Key',
    'current_display': 'Current value',
    'default_display': 'Default value',
    'status_badge': 'Status',
    'description': 'Description',
    'updated_at_display': 'Last changed',
    'updated_by_display': 'Changed by',
}

HISTORY_COLUMNS = {
    'changed_at_display': 'Changed at',
    'setting_key': 'Setting',
    'action': 'Action',
    'old_display': 'Old value',
    'new_display': 'New value',
    'changed_by': 'Changed by',
    'change_reason_display': 'Reason',
    'setting_version': 'Ver',
}


POLICY_COLUMNS = {
    'location_name': 'Location',
    'expected_status': 'Expected state',
    'status_display': 'Status',
    'notes': 'Notes',
    'updated_at_display': 'Last changed',
    'updated_by': 'Changed by',
    'version': 'Ver',
    'location_id': 'ID',
}

POLICY_HISTORY_COLUMNS = {
    'changed_at_display': 'Changed at',
    'location_name': 'Location',
    'action': 'Action',
    'old_display': 'Before',
    'new_display': 'After',
    'changed_by': 'Changed by',
    'change_reason': 'Reason',
    'policy_version': 'Ver',
}


def configure_settings_query(action, name, body):
    configure_query(action, name, PAGE_NAME, body)
    for state in ('unpublishedAction', 'publishedAction'):
        definition = action[state]
        definition['datasource'].update(id=DATASOURCE_NAME, name=DATASOURCE_NAME)
        definition['runBehaviour'] = 'MANUAL'
        definition['userSetOnLoad'] = False


def ensure_queries(app):
    template = next(a for a in app['actionList'] if a['id'] == 'Shipment Preparation_qShippingAction')
    specs = [
        (
            'qSettingsList',
            f"SELECT public.mp_settings_admin_list({OPERATOR_EXPR}, NULL::text, NULL::text) AS result;",
        ),
        (
            'qSettingsHistory',
            "SELECT public.mp_settings_admin_history("
            "CAST({{ this.params.setting_key || null }} AS text), "
            "CAST({{ Number(this.params.limit || 100) }} AS integer)) AS result;",
        ),
        (
            'qSettingsAction',
            "SELECT public.mp_settings_admin_action("
            "CAST({{ this.params.payload }} AS jsonb) || "
            f"jsonb_build_object('operator', {OPERATOR_EXPR})) AS result;",
        ),
        (
            'qLocationPolicies',
            'SELECT public.mp_reconciliation_location_state_list(true, true) AS result;',
        ),
        (
            'qLocationPolicyHistory',
            'SELECT public.mp_reconciliation_location_state_history('
            'CAST({{ this.params.location_id ?? null }} AS bigint), 100) AS result;',
        ),
        (
            'qLocationPolicyAction',
            'SELECT public.mp_reconciliation_location_state_admin_action('
            'CAST({{ this.params.payload }} AS jsonb) || '
            f"jsonb_build_object('operator', {OPERATOR_EXPR})) AS result;",
        ),
    ]
    for name, body in specs:
        identity = f'{PAGE_NAME}_{name}'
        action = next((a for a in app['actionList'] if a['id'] == identity), None)
        if action is None:
            action = copy.deepcopy(template)
            app['actionList'].append(action)
        configure_settings_query(action, name, body)


def ensure_page_shell(app):
    for key in ('pages', 'publishedPages'):
        entries = app['exportedApplication'][key]
        if not any(item['id'] == PAGE_NAME for item in entries):
            entries.append({'id': PAGE_NAME, 'isDefault': False})
    existing = next((p for p in app['pageList'] if p['unpublishedPage']['name'] == PAGE_NAME), None)
    if existing is not None:
        return existing
    template = next(p for p in app['pageList'] if p['unpublishedPage']['name'] == 'Shipment Preparation')
    page = copy.deepcopy(template)
    page['gitSyncId'] = git_sync_id('page', PAGE_NAME)
    for state in PAGE_STATES:
        page[state]['name'] = PAGE_NAME
        page[state]['slug'] = PAGE_SLUG
        page[state]['uniqueSlug'] = PAGE_SLUG
        page[state]['layouts'][0]['id'] = PAGE_NAME
        page[state]['layouts'][0]['dsl']['children'] = []
        page[state]['layouts'][0]['layoutOnLoadActions'] = []
        page[state]['layouts'][0]['validOnPageLoadActions'] = True
    app['pageList'].append(page)
    return page


def build_widgets(app, page_obj, prep_root, nav_widget):
    prep_children = prep_root['children']
    reviews = next(p for p in app['pageList'] if p['unpublishedPage']['name'] == 'Personnel - Reviews')
    multi_template = named(reviews['unpublishedPage']['layouts'][0]['dsl']['children'], 'msPRTags')
    templates = {
        'title': named(prep_children, 'txtShippingTitle'),
        'text': named(prep_children, 'txtShipQuote'),
        'button': named(prep_children, 'btnShippingRefresh'),
        'table': named(prep_children, 'tblShippingBoxes'),
        'input': named(prep_children, 'inpShipNote'),
        'select': named(prep_children, 'selShipService'),
        'checkbox': named(prep_children, 'chkShipDetails'),
        'multiselect': multi_template,
    }

    def mk(kind, name, row, height, left, right, **props):
        defaults = {'isDisabled': False}
        if kind == 'button':
            defaults = {'isDisabled': False, 'tooltip': '', 'onClick': ''}
        elif kind == 'table':
            defaults = {'onRowSelected': ''}
        elif kind in ('title', 'text'):
            defaults = {'dynamicHeight': 'FIXED', 'overflow': 'NONE'}
        defaults.update(props)
        w = clone(templates[kind], PAGE_NAME, name, **defaults)
        if kind == 'table':
            for key in tuple(w):
                if key.startswith('primaryColumns.'):
                    del w[key]
        for key in ('dynamicBindingPathList', 'dynamicTriggerPathList', 'dynamicPropertyPathList'):
            w[key] = []
        for k, v in w.items():
            if isinstance(v, str) and '{{' in v and k not in (
                'onClick', 'onRowSelected', 'onCheckChange', 'onTextChanged', 'onOptionChange', 'onSubmit',
            ):
                w['dynamicBindingPathList'].append({'key': k})
        w['isVisible'] = True
        place(w, row, height, left, right)
        return w

    def bind_js(widget, key, expression, paths='dynamicBindingPathList'):
        bind(widget, key, expression, paths)
        if key in ('isVisible', 'isDisabled', 'sourceData', 'onClick', 'onRowSelected', 'onCheckChange', 'onOptionChange', 'onTextChanged'):
            dp = widget.setdefault('dynamicPropertyPathList', [])
            if {'key': key} not in dp:
                dp.append({'key': key})

    for state in PAGE_STATES:
        layout = page_obj[state]['layouts'][0]
        root = layout['dsl']
        widgets = []
        row = 0

        title = mk('title', 'txtSettingsTitle', row, 4, 0, 50, text='Administration — Settings')
        btn_refresh = mk('button', 'btnSettingsRefresh', row, 4, 50, 64, text='Refresh Settings')
        bind_js(btn_refresh, 'onClick', 'AdminSettings.refresh()', 'dynamicTriggerPathList')
        bind_js(btn_refresh, 'isDisabled', 'AdminSettings.busy()')
        widgets.extend([title, btn_refresh])
        row += 5

        nav = clone(nav_widget, PAGE_NAME, 'navMainNavigation')
        place(nav, row, 5, 0, 64)
        widgets.append(nav)
        row += 6

        banner = mk('text', 'txtSettingsBanner', row, 6, 0, 64, overflow='SCROLL')
        bind_js(banner, 'text', 'AdminSettings.bannerText()')
        widgets.append(banner)
        row += 7

        # Group, search, and modified-only filter bar
        sel_group = mk(
            'select', 'selSettingsGroup', row, 7, 0, 20,
            label='Group', labelText='Group',
            optionLabel='label', optionValue='value',
            defaultOptionValue='ALL',
        )
        bind_js(sel_group, 'sourceData', 'AdminSettings.groupOptions()')
        bind_js(sel_group, 'onOptionChange', 'AdminSettings.onFilterChange()', 'dynamicTriggerPathList')

        inp_search = mk(
            'input', 'inpSettingsSearch', row, 7, 21, 47,
            label='Search settings', labelText='Search settings',
            placeholderText='Filter by key, name, group, or description',
            defaultText='', inputType='TEXT', onSubmit='',
        )
        bind_js(inp_search, 'onTextChanged', 'AdminSettings.onFilterChange()', 'dynamicTriggerPathList')

        chk_mod = mk(
            'checkbox', 'chkModifiedOnly', row, 5, 48, 64,
            label='Modified only', defaultCheckedState=False,
        )
        bind_js(chk_mod, 'onCheckChange', 'AdminSettings.onFilterChange()', 'dynamicTriggerPathList')
        widgets.extend([sel_group, inp_search, chk_mod])
        row += 8

        # Main settings registry table
        tbl_settings = mk(
            'table', 'tblSettings', row, 28, 0, 64,
            primaryColumnId='setting_key',
            multiRowSelection=False,
            isVisibleDownload=False,
            isVisibleSearch=False,
            isVisibleFilters=False,
            defaultSelectedRowIndex=0,
        )
        bind_js(tbl_settings, 'tableData', 'AdminSettings.filteredSettings()')
        bind_js(tbl_settings, 'defaultSelectedRowIndex', 'AdminSettings.selectedRowIndex()')
        bind_js(tbl_settings, 'onRowSelected', 'AdminSettings.selectSetting()', 'dynamicTriggerPathList')
        tables(tbl_settings, SETTINGS_COLUMNS)
        tbl_settings['columnWidthMap'] = {
            'setting_group': 115,
            'display_name': 210,
            'setting_key': 220,
            'current_display': 155,
            'default_display': 140,
            'status_badge': 170,
            'description': 300,
            'updated_at_display': 140,
            'updated_by_display': 170,
        }
        widgets.append(tbl_settings)
        row += 29

        # Selected setting details
        sel_heading = mk('text', 'txtSelectedHeading', row, 4, 0, 64, overflow='SCROLL')
        bind_js(sel_heading, 'text', 'AdminSettings.selectedHeading()')
        widgets.append(sel_heading)
        row += 5

        sel_desc = mk('text', 'txtSelectedDescription', row, 8, 0, 64, overflow='SCROLL')
        bind_js(sel_desc, 'text', 'AdminSettings.selectedDetailsText()')
        widgets.append(sel_desc)
        row += 9

        # Metadata-driven editors: each control renders only for its declared setting type.
        chk_bool = mk(
            'checkbox', 'chkEditBoolean', row, 5, 0, 32,
            label='Enabled / True',
        )
        bind_js(chk_bool, 'isVisible', 'AdminSettings.editorKind() === "boolean"')
        bind_js(chk_bool, 'defaultCheckedState', 'AdminSettings.draftBoolean()')
        bind_js(chk_bool, 'isDisabled', '!AdminSettings.canEditSelected()')
        bind_js(chk_bool, 'onCheckChange', 'AdminSettings.onDraftChange("boolean")', 'dynamicTriggerPathList')
        widgets.append(chk_bool)
        row += 6

        sel_allowed = mk(
            'select', 'selEditAllowed', row, 7, 0, 32,
            label='Selected value', labelText='Selected value',
            optionLabel='label', optionValue='value',
        )
        bind_js(sel_allowed, 'isVisible', 'AdminSettings.editorKind() === "select"')
        bind_js(sel_allowed, 'sourceData', 'AdminSettings.allowedOptions()')
        bind_js(sel_allowed, 'defaultOptionValue', 'AdminSettings.draftSelect()')
        bind_js(sel_allowed, 'isDisabled', '!AdminSettings.canEditSelected()')
        bind_js(sel_allowed, 'onOptionChange', 'AdminSettings.onDraftChange("select")', 'dynamicTriggerPathList')
        widgets.append(sel_allowed)
        row += 8

        inp_num = mk(
            'input', 'inpEditNumber', row, 7, 0, 32,
            label='Numeric value', labelText='Numeric value',
            inputType='NUMBER', onSubmit='',
        )
        bind_js(inp_num, 'isVisible', 'AdminSettings.editorKind() === "integer" || AdminSettings.editorKind() === "numeric"')
        bind_js(inp_num, 'defaultText', 'AdminSettings.draftText()')
        bind_js(inp_num, 'isDisabled', '!AdminSettings.canEditSelected()')
        bind_js(inp_num, 'onTextChanged', 'AdminSettings.onDraftChange("number")', 'dynamicTriggerPathList')
        widgets.append(inp_num)
        row += 8

        inp_text = mk(
            'input', 'inpEditText', row, 7, 0, 48,
            label='Text value', labelText='Text value',
            inputType='TEXT', onSubmit='',
        )
        bind_js(inp_text, 'isVisible', 'AdminSettings.editorKind() === "text"')
        bind_js(inp_text, 'defaultText', 'AdminSettings.draftText()')
        bind_js(inp_text, 'isDisabled', '!AdminSettings.canEditSelected()')
        bind_js(inp_text, 'onTextChanged', 'AdminSettings.onDraftChange("text")', 'dynamicTriggerPathList')
        widgets.append(inp_text)
        row += 8

        ms_dims = mk(
            'multiselect', 'msEditDimensions', row, 7, 0, 48,
            label='Allowlisted grouping dimensions', labelText='Allowlisted grouping dimensions',
            optionLabel='label', optionValue='value',
        )
        bind_js(ms_dims, 'isVisible', 'AdminSettings.editorKind() === "dimension_multi"')
        bind_js(ms_dims, 'sourceData', 'AdminSettings.dimensionOptions()')
        bind_js(ms_dims, 'defaultOptionValue', 'AdminSettings.draftDimensions()')
        bind_js(ms_dims, 'isDisabled', '!AdminSettings.canEditSelected()')
        bind_js(ms_dims, 'onOptionChange', 'AdminSettings.onDraftChange("dimension_multi")', 'dynamicTriggerPathList')
        widgets.append(ms_dims)
        row += 8

        inp_json = mk(
            'input', 'inpEditJson', row, 10, 0, 48,
            label='Structured JSON value', labelText='Structured JSON value',
            inputType='MULTI_LINE_TEXT', onSubmit='',
        )
        bind_js(inp_json, 'isVisible', 'AdminSettings.editorKind() === "json"')
        bind_js(inp_json, 'defaultText', 'AdminSettings.draftText()')
        bind_js(inp_json, 'isDisabled', '!AdminSettings.canEditSelected()')
        bind_js(inp_json, 'onTextChanged', 'AdminSettings.onDraftChange("json")', 'dynamicTriggerPathList')
        widgets.append(inp_json)
        row += 11

        # Audit reason and Save / Reset actions
        inp_reason = mk(
            'input', 'inpChangeReason', row, 7, 0, 48,
            label='Change reason (optional, saved to audit history)',
            labelText='Change reason (optional, saved to audit history)',
            placeholderText='Explain why this policy setting is changing',
            inputType='TEXT', onSubmit='',
        )
        bind_js(inp_reason, 'defaultText', 'AdminSettings.draftReason()')
        bind_js(inp_reason, 'isDisabled', '!AdminSettings.canEditSelected()')
        bind_js(inp_reason, 'onTextChanged', 'AdminSettings.onDraftChange("reason")', 'dynamicTriggerPathList')
        widgets.append(inp_reason)
        row += 8

        btn_save = mk('button', 'btnSaveSetting', row, 5, 0, 18, text='Save Setting')
        bind_js(btn_save, 'onClick', 'AdminSettings.saveSelected()', 'dynamicTriggerPathList')
        bind_js(btn_save, 'isDisabled', '!AdminSettings.canSave()')
        bind_js(btn_save, 'tooltip', 'AdminSettings.saveIssue() || "Save validated setting to PostgreSQL"')

        btn_reset = mk('button', 'btnResetSetting', row, 5, 19, 37, text='Reset to Default', buttonVariant='SECONDARY')
        bind_js(btn_reset, 'onClick', 'AdminSettings.resetSelected()', 'dynamicTriggerPathList')
        bind_js(btn_reset, 'isDisabled', '!AdminSettings.canReset()')
        bind_js(btn_reset, 'tooltip', 'AdminSettings.resetIssue() || "Restore default value with audit entry"')
        widgets.extend([btn_save, btn_reset])
        row += 6

        status_txt = mk('text', 'txtActionStatus', row, 5, 0, 64, overflow='SCROLL')
        bind_js(status_txt, 'text', 'AdminSettings.statusMessage()')
        widgets.append(status_txt)
        row += 6

        # Change history section
        hist_heading = mk('text', 'txtHistoryHeading', row, 4, 0, 44, overflow='NONE')
        bind_js(hist_heading, 'text', 'AdminSettings.historyHeading()')
        chk_hist_sel = mk(
            'checkbox', 'chkHistorySelectedOnly', row, 4, 45, 64,
            label='Selected setting only', defaultCheckedState=True,
        )
        bind_js(chk_hist_sel, 'onCheckChange', 'AdminSettings.refreshHistory()', 'dynamicTriggerPathList')
        widgets.extend([hist_heading, chk_hist_sel])
        row += 5

        tbl_history = mk(
            'table', 'tblSettingHistory', row, 24, 0, 64,
            primaryColumnId='history_id',
            multiRowSelection=False,
            isVisibleDownload=False,
            isVisibleSearch=False,
            isVisibleFilters=False,
            defaultSelectedRowIndex=-1,
        )
        bind_js(tbl_history, 'tableData', 'AdminSettings.historyRows()')
        tables(tbl_history, HISTORY_COLUMNS)
        tbl_history['columnWidthMap'] = {
            'changed_at_display': 150,
            'setting_key': 220,
            'action': 95,
            'old_display': 160,
            'new_display': 160,
            'changed_by': 185,
            'change_reason_display': 240,
            'setting_version': 70,
        }
        widgets.append(tbl_history)
        row += 25

        row = location_policy_widgets(widgets, mk, bind_js, row)

        def spacer(name, top):
            widget = mk('text', name, top, 1, 0, 64, text='')
            widget['rootedopsSpacer'] = True
            return widget

        row += anchor_hidden_bands(widgets, spacer, prefix='spcSetBand')
        for widget in widgets:
            widget.pop('rootedopsSpacer', None)

        root['children'] = widgets
        root['bottomRow'] = max(root.get('bottomRow', 1200), (row + 2) * 10)
        configure_page_load(app, layout, state, PAGE_NAME, 'AdminSettings.init', 'qSettingsList')


def location_policy_widgets(widgets, mk, bind_js, row):
    """Expected lot state by location: table, audited editor and history (#210)."""
    def add(widget, **bindings):
        for key, expression in bindings.items():
            trigger = key.startswith('on')
            bind_js(widget, key, f'{POLICY_COLLECTION}.{expression}',
                    'dynamicTriggerPathList' if trigger else 'dynamicBindingPathList')
        widgets.append(widget)
        return widget

    plain_table = dict(multiRowSelection=False, isVisibleDownload=False, isVisibleFilters=False)
    add(mk('text', 'txtPolicyHeading', row, 6, 0, 64, overflow='SCROLL'), text='heading()')
    row += 7
    table = mk('table', 'tblLocationPolicies', row, 28, 0, 64, primaryColumnId='location_id',
               isVisibleSearch=False, defaultSelectedRowIndex=0, **plain_table)
    add(table, tableData='rows()', defaultSelectedRowIndex='selectedRowIndex()', onRowSelected='select()')
    tables(table, POLICY_COLUMNS, hidden=('location_id',))
    table['columnWidthMap'] = {'location_name': 220, 'expected_status': 140, 'status_display': 190, 'notes': 280,
                               'updated_at_display': 140, 'updated_by': 190, 'version': 60}
    row += 29
    add(mk('text', 'txtPolicySelected', row, 4, 0, 64, overflow='SCROLL'), text='selectedText()')
    row += 5
    add(mk('select', 'selPolicyState', row, 7, 0, 24, label='Expected state', labelText='Expected state',
           optionLabel='label', optionValue='value'),
        sourceData='stateOptions()', defaultOptionValue='draft().state', isDisabled='editIssue() !== ""',
        onOptionChange='edit("state")')
    add(mk('checkbox', 'chkPolicyEnabled', row, 7, 25, 40, label='Enabled'),
        defaultCheckedState='draft().enabled', isDisabled='editIssue() !== ""', onCheckChange='edit("enabled")')
    row += 8
    add(mk('input', 'inpPolicyNotes', row, 7, 0, 32, label='Notes', labelText='Notes', inputType='TEXT', onSubmit=''),
        defaultText='draft().notes', isDisabled='editIssue() !== ""', onTextChanged='edit("notes")')
    add(mk('input', 'inpPolicyReason', row, 7, 33, 64, label='Change reason (saved to audit history)',
           labelText='Change reason (saved to audit history)', inputType='TEXT', onSubmit=''),
        defaultText='draft().reason', isDisabled='editIssue() !== ""', onTextChanged='edit("reason")')
    row += 8
    add(mk('button', 'btnPolicySave', row, 5, 0, 18, text='Save Mapping'),
        isDisabled='saveIssue() !== ""', tooltip='saveIssue()', onClick='save()')
    add(mk('button', 'btnPolicyRemove', row, 5, 19, 37, text='Remove Mapping', buttonVariant='SECONDARY'),
        isDisabled='removeIssue() !== ""', tooltip='removeIssue()', onClick='remove()')
    add(mk('checkbox', 'chkPolicyRemove', row, 5, 38, 64, label='Confirm removal'),
        defaultCheckedState='draft().confirmRemove', isDisabled='editIssue() !== ""', onCheckChange='edit("remove")')
    row += 6
    add(mk('text', 'txtPolicyStatus', row, 5, 0, 64, overflow='SCROLL'), text='statusText()')
    row += 6
    widgets.append(mk('text', 'txtPolicyHistoryHeading', row, 4, 0, 44, text='Location mapping history'))
    add(mk('checkbox', 'chkPolicyHistoryAll', row, 4, 45, 64, label='All locations', defaultCheckedState=False),
        onCheckChange='toggleHistory()')
    row += 5
    history = mk('table', 'tblLocationPolicyHistory', row, 24, 0, 64, primaryColumnId='history_id',
                 isVisibleSearch=False, defaultSelectedRowIndex=-1, **plain_table)
    add(history, tableData='historyRows()')
    tables(history, POLICY_HISTORY_COLUMNS)
    history['columnWidthMap'] = {'changed_at_display': 150, 'location_name': 200, 'action': 95, 'old_display': 170,
                                 'new_display': 170, 'changed_by': 190, 'change_reason': 260, 'policy_version': 60}
    return row + 25


def render_admin_settings(original):
    app = copy.deepcopy(original)
    page_obj = ensure_page_shell(app)
    ensure_queries(app)
    update_collection(app, PAGE_NAME, COLLECTION_NAME, 'admin_settings.js')
    update_collection(app, PAGE_NAME, POLICY_COLLECTION, 'location_state_policies.js')
    pages = {p['unpublishedPage']['name']: p for p in app['pageList']}
    prep_root = pages['Shipment Preparation']['unpublishedPage']['layouts'][0]['dsl']
    nav_widget = named(pages['Fulfillment']['unpublishedPage']['layouts'][0]['dsl']['children'], 'navMainNavigation')
    build_widgets(app, page_obj, prep_root, nav_widget)
    return app


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', type=Path, default=ROOT / 'appsmith/MushroomProcess.json')
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    rendered = render_admin_settings(json.loads(args.source.read_text()))
    args.output.write_text(json.dumps(rendered, indent=2, ensure_ascii=False) + '\n')
