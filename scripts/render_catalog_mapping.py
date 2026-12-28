"""Render the Inventory & Commerce Mapping page into the canonical Appsmith export (#145)."""
import argparse
import copy
import hashlib
import json
from pathlib import Path
import re
import subprocess

from render_shipping_appsmith import ROOT, configure_query, git_sync_id
from render_shipment_operations import (anchor_hidden_bands, bind, clone, configure_page_load, named, place, tables,
                                        update_collection)

PAGE_NAME = 'Inventory - Commerce Mapping'
PAGE_SLUG = 'inventory-commerce-mapping'
DATASOURCE_NAME = 'mushroomprocess-catalog'
COLLECTION_NAME = 'CatalogMapping'
FAMILY_COLLECTION_NAME = 'ProductFamilies'
PAGE_STATES = ('unpublishedPage', 'publishedPage')

MAPPING_COLUMNS = {
    'item_name': 'Inventory Item',
    'strain_name': 'Strain',
    'size_display': 'Size / UoM',
    'lot_status': 'Sellable Inventory',
    'recipe_spec': 'Recipe',
    'erp_public_title': 'Store Title',
    'product_status': 'Status',
    'woo_title': 'Woo Title',
    'external_sku': 'SKU',
    'woo_identity': 'Woo ID / Variation',
    'erp_item_code': 'ERP Item',
    'display_status': 'State',
    'publish_display': 'Publish & Activate',
    'identity_display': 'Identities',
    'request_display': 'Latest Request',
    'visibility_display': 'Storefront Visibility',
    'eligible_products': 'Products',
    'eligible_lots': 'Lots',
    'holds_total': 'Holds',
    'net_sellable_qty': 'In Stock',
    'last_verified_stock': 'Last Woo Stock',
    'last_synced_display': 'Last Sync',
    'editorial_drift_status': 'Editorial Status',
    'last_sync_error': 'Sync Error',
    'ecommerce_id': 'Mapping ID',
    'revision': 'Rev',
}

# What an operator needs every day. The other columns are shown in the admin view.
EVERYDAY_COLUMNS = ('item_name', 'strain_name', 'size_display', 'erp_public_title', 'product_status', 'net_sellable_qty',
                    'visibility_display')

UNMAPPED_COLUMNS = {
    'item_name': 'Inventory Item',
    'item_code': 'Item Code',
    'strain_name': 'Strain',
    'lot_status': 'Sellable Inventory',
    'default_size': 'Default Size',
    'elig_products': 'Eligible Products',
    'elig_lots': 'Eligible Lots',
    'total_units': 'Total Units',
    'discovery_status': 'Classification',
    'item_id': 'Item PK',
    'strain_id': 'Strain PK',
    'status_value': 'Lot Status Value',
}

# A blank status means Products only; a lot stage adds that stage's lots to the
# item's Products (the 058 inventory pool). Labels state that explicitly.
SPEC_STATUS_OPTIONS = [
    {'label': 'Products only (no lots)', 'value': ''},
    {'label': 'Sterilized lots + matching Products', 'value': 'Sterilized'},
    {'label': 'Pasteurized lots + matching Products', 'value': 'Pasteurized'},
    {'label': 'Fully Colonized lots + matching Products', 'value': 'Fully Colonized'},
    {'label': 'Inoculated lots + matching Products', 'value': 'Inoculated'},
]

VISIBILITY_OPTIONS = [
    {'label': 'Choose visibility', 'value': ''},
    {'label': 'Visible: shop and search', 'value': 'visible'},
    {'label': 'Catalog only: shop, not search', 'value': 'catalog'},
    {'label': 'Search only: search, not shop', 'value': 'search'},
    {'label': 'Hidden: direct link only', 'value': 'hidden'},
]

DRILLDOWN_COLUMNS = {
    'kind': 'Kind',
    'code': 'Unit Code',
    'eligible': 'Eligibility',
    'exclusion_reason': 'Reason',
    'location': 'Location',
    'status': 'Stage / Material',
    'use_by': 'Use By',
    'size': 'Size',
    'recipe': 'Recipe',
    'assigned_order': 'Order',
}

ACTIVITY_COLUMNS = {
    'when': 'When',
    'mapping_name': 'Mapping',
    'revision': 'Rev',
    'action': 'Action',
    'actor': 'Operator',
    'reason': 'Reason',
    'receipt_id': 'Receipt',
}

REQUEST_COLUMNS = {
    'when': 'When',
    'request_kind': 'Request',
    'status': 'Status',
    'provider_site': 'Channel',
    'requested_by': 'Operator',
    'reason': 'Reason',
    'error': 'Error',
    'request_id': 'Request ID',
}


def ensure_datasource(app):
    if any(ds['name'] == DATASOURCE_NAME for ds in app['datasourceList']):
        return
    shipping_ds = next(ds for ds in app['datasourceList'] if ds['name'] == 'mushroomprocess-shipping')
    ds = copy.deepcopy(shipping_ds)
    ds['name'] = DATASOURCE_NAME
    ds['gitSyncId'] = git_sync_id('datasource', DATASOURCE_NAME)
    ds.pop('datasourceConfiguration', None)
    app['datasourceList'].append(ds)


def configure_catalog_query(action, name, body, *, auto_load=False):
    configure_query(action, name, PAGE_NAME, body)
    for state in ('unpublishedAction', 'publishedAction'):
        definition = action[state]
        definition['datasource'].update(id=DATASOURCE_NAME, name=DATASOURCE_NAME)
        definition['runBehaviour'] = 'AUTOMATIC' if auto_load else 'MANUAL'
        definition['userSetOnLoad'] = auto_load


def ensure_queries(app):
    template = next(a for a in app['actionList'] if a['id'] == 'Shipment Preparation_qShippingAction')
    specs = [
        ('qCatalogList',
         "SELECT public.mp_catalog_operator(jsonb_build_object('action','list','include_zero_stock',CAST({{ chkIncludeZeroStock.isChecked === true }} AS boolean))) AS result;",
         False),
        ('qCatalogDrilldown',
         "SELECT public.mp_catalog_operator(CAST({{ this.params.payload }} AS jsonb)) AS result;",
         False),
        ('qCatalogTaxStatus',
         "SELECT public.mp_catalog_tax_status({{ this.params.ecommerce_id }}::bigint) AS result;",
         False),
        ('qCatalogAction',
         "SELECT public.mp_catalog_operator(CAST({{ this.params.payload }} AS jsonb) || jsonb_build_object('operator', CAST({{ String(appsmith.user.email || appsmith.user.name || '') }} AS text))) AS result;",
         False),
        ('qCatalogVisibility',
         "SELECT public.mp_catalog_visibility(CAST({{ this.params.payload }} AS jsonb) || jsonb_build_object('operator', CAST({{ String(appsmith.user.email || appsmith.user.name || '') }} AS text))) AS result;",
         False),
        ('qCatalogFamily',
         "SELECT public.mp_product_family(CAST({{ this.params.payload }} AS jsonb) || jsonb_build_object('operator', CAST({{ String(appsmith.user.email || appsmith.user.name || '') }} AS text))) AS result;",
         False),
        ('qCatalogLc',
         "SELECT public.mp_lc_admin(CAST({{ this.params.payload }} AS jsonb) || jsonb_build_object('operator', CAST({{ String(appsmith.user.email || appsmith.user.name || '') }} AS text))) AS result;",
         False),
    ]
    for name, body, auto_load in specs:
        identity = f'{PAGE_NAME}_{name}'
        action = next((a for a in app['actionList'] if a['id'] == identity), None)
        if action is None:
            action = copy.deepcopy(template)
            app['actionList'].append(action)
        configure_catalog_query(action, name, body, auto_load=auto_load)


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
    category_template = named(reviews['unpublishedPage']['layouts'][0]['dsl']['children'], 'msPRTags')
    templates = {
        'title': named(prep_children, 'txtShippingTitle'),
        'text': named(prep_children, 'txtShipQuote'),
        'button': named(prep_children, 'btnShippingRefresh'),
        'table': named(prep_children, 'tblShippingBoxes'),
        'input': named(prep_children, 'inpShipNote'),
        'select': named(prep_children, 'selShipService'),
        'checkbox': named(prep_children, 'chkShipDetails'),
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
            # The shipping renderer adds flattened per-column bindings as well
            # as column definitions. Catalog tables generate their own columns.
            for key in tuple(w):
                if key.startswith('primaryColumns.'):
                    del w[key]
        for key in ('dynamicBindingPathList', 'dynamicTriggerPathList', 'dynamicPropertyPathList'):
            w[key] = []
        for k, v in w.items():
            if isinstance(v, str) and '{{' in v and k not in ('onClick', 'onRowSelected', 'onCheckChange', 'onTextChanged', 'onOptionChange', 'onSubmit'):
                w['dynamicBindingPathList'].append({'key': k})
        w['isVisible'] = True
        place(w, row, height, left, right)
        return w

    def bind_js(widget, key, expression, paths='dynamicBindingPathList'):
        bind(widget, key, expression, paths)
        if key in ('isVisible', 'isDisabled', 'sourceData', 'onClick', 'onRowSelected', 'onCheckChange'):
            dp = widget.setdefault('dynamicPropertyPathList', [])
            if {'key': key} not in dp:
                dp.append({'key': key})

    for state in PAGE_STATES:
        layout = page_obj[state]['layouts'][0]
        root = layout['dsl']
        widgets = []
        row = 0

        title = mk('title', 'txtCatalogTitle', row, 4, 0, 64, text='Inventory & Commerce Mapping')
        widgets.append(title)
        row += 5

        nav = clone(nav_widget, PAGE_NAME, 'navMainNavigation')
        place(nav, row, 5, 0, 64)
        widgets.append(nav)
        row += 6

        # Text bound to page logic can grow with the data: it scrolls instead of clipping.
        def info(name, expression, top, height, left, right):
            widget = mk('text', name, top, height, left, right, overflow='SCROLL')
            bind_js(widget, 'text', expression)
            widgets.append(widget)
            return widget

        # Normal view vs admin view (presentation only; see CatalogMapping.adminView).
        admin = 'CatalogMapping.adminView()'

        def show_when(widget, expression, admin_only=False):
            bind_js(widget, 'isVisible', f'{admin} && {expression}' if admin_only else expression)

        def action_buttons(specs, spans, top, admin_actions=()):
            for (wname, label, act), (left_c, right_c) in zip(specs, spans):
                btn = mk('button', wname, top, 5, left_c, right_c, text=label)
                bind_js(btn, 'onClick', f'CatalogMapping.run("{act}")', 'dynamicTriggerPathList')
                bind_js(btn, 'isDisabled', f'!!CatalogMapping.issue("{act}")')
                bind_js(btn, 'tooltip', f'CatalogMapping.issue("{act}")')
                show_when(btn, f'CatalogMapping.relevant("{act}")', act in admin_actions)
                widgets.append(btn)

        # Why a button group is unavailable, placed directly beside that group.
        def group_reason(name, group, top, height, left, right, admin_only=False):
            widget = info(name, f'CatalogMapping.groupReason("{group}")', top, height, left, right)
            show_when(widget, f'!!CatalogMapping.groupReason("{group}")', admin_only)
            return widget

        info('txtCatalogSummary', 'CatalogMapping.summaryLine()', row, 4, 0, 52)
        btn_status = mk('button', 'btnCatRefreshStatus', row, 4, 52, 64, text='Refresh Status',
                        tooltip='Reload products and request status without changing the selected product')
        bind_js(btn_status, 'onClick', 'CatalogMapping.refreshStatus()', 'dynamicTriggerPathList')
        widgets.append(btn_status)
        row += 5

        # Automatic processing (MushroomProcess 099): status only; n8n runs the requests.
        show_when(info('txtCatalogAutomation', 'CatalogMapping.automationText()', row, 6, 0, 64),
                  'CatalogMapping.showAutomation()')
        row += 7

        for wname, label, vname, (left_c, right_c) in (
            ('btnViewMappings', 'Products', 'mappings', (0, 14)),
            ('btnViewUnmapped', 'Inventory Not in the Store', 'unmapped', (14, 28)),
            ('btnViewActivity', 'Synchronization & Activity', 'activity', (28, 42)),
        ):
            btn = mk('button', wname, row, 5, left_c, right_c, text=label)
            bind_js(btn, 'onClick', f'CatalogMapping.switchView("{vname}")', 'dynamicTriggerPathList')
            if vname == 'activity':
                bind_js(btn, 'isVisible', admin)
            widgets.append(btn)
        # Store-backed and persisted, so the chosen view survives a page refresh.
        chk_admin = mk('checkbox', 'chkCatAdminView', row, 5, 46, 64, label='Advanced Administration')
        bind_js(chk_admin, 'defaultCheckedState', 'CatalogMapping.adminView()')
        bind_js(chk_admin, 'onCheckChange', 'CatalogMapping.setAdminView(chkCatAdminView.isChecked)', 'dynamicTriggerPathList')
        widgets.append(chk_admin)
        row += 6

        # Search and filter bar
        inp_search = mk('input', 'inpCatSearch', row, 6, 0, 30, label='Search', labelText='Search',
                        defaultText='', placeholderText='Item, strain, title, SKU or product ID', onTextChanged='', onSubmit='')
        sel_status = mk('select', 'selCatStatusFilter', row, 6, 30, 42, label='State', labelText='State',
                        defaultOptionValue='ALL', onOptionChange='',
                        sourceData=json.dumps([
                            {'label': 'All states', 'value': 'ALL'},
                            {'label': 'Active', 'value': 'active'},
                            {'label': 'Paused', 'value': 'paused'},
                            {'label': 'Disable pending', 'value': 'disable_pending'},
                            {'label': 'Disabled', 'value': 'disabled'},
                            {'label': 'Draft', 'value': 'draft'},
                            {'label': 'Incomplete', 'value': 'incomplete'},
                            {'label': 'Review required', 'value': 'review_required'},
                            {'label': 'Shared-pool alias', 'value': 'shared_pool_alias'},
                            {'label': 'Abandoned (audit only)', 'value': 'abandoned'},
                        ]))
        sel_provider = mk('select', 'selCatProviderFilter', row + 7, 6, 0, 16, label='Channel', labelText='Channel',
                          defaultOptionValue='ALL', onOptionChange='',
                          sourceData=json.dumps([
                              {'label': 'All channels', 'value': 'ALL'},
                              {'label': 'WooCommerce', 'value': 'woocommerce'},
                              {'label': 'Ecwid (legacy)', 'value': 'ecwid'},
                          ]))
        sel_drift = mk('select', 'selCatDriftFilter', row + 7, 6, 16, 32, label='Editorial', labelText='Editorial',
                       defaultOptionValue='ALL', onOptionChange='',
                       sourceData=json.dumps([
                           {'label': 'All editorial', 'value': 'ALL'},
                           {'label': 'In sync', 'value': 'in_sync'},
                           {'label': 'Pending projection', 'value': 'pending_projection'},
                           {'label': 'Drift detected', 'value': 'drift_detected'},
                           {'label': 'Unknown', 'value': 'unknown'},
                       ]))
        sel_stock = mk('select', 'selCatStockFilter', row, 6, 42, 54, label='Stock', labelText='Stock',
                       defaultOptionValue='ALL', onOptionChange='',
                       sourceData=json.dumps([
                           {'label': 'All stock', 'value': 'ALL'},
                           {'label': 'In stock (>0)', 'value': 'IN_STOCK'},
                           {'label': 'Zero stock', 'value': 'ZERO_STOCK'},
                           {'label': 'Stock drift', 'value': 'DRIFT'},
                       ]))
        show_when(sel_provider, admin)
        show_when(sel_drift, admin)
        widgets.extend([inp_search, sel_status, sel_provider, sel_drift, sel_stock])

        # A product can be created before there is stock. This only lists such inventory; nothing physical changes.
        chk_zero = mk('checkbox', 'chkIncludeZeroStock', row, 6, 54, 64, label='Include items without stock',
                      defaultCheckedState=False)
        show_when(chk_zero, 'CatalogMapping.view() === "unmapped"')
        bind_js(chk_zero, 'onCheckChange', 'CatalogMapping.refresh()', 'dynamicTriggerPathList')
        widgets.append(chk_zero)
        row += 14

        # View 1: Inventory Mappings table + detail + trusted admin links + drilldown
        tbl_map = mk('table', 'tblCatalogMappings', row, 22, 0, 64, multiRowSelection=False,
                     primaryKeyColumn='ecommerce_id', isLoading=False)
        tables(tbl_map, MAPPING_COLUMNS, hidden=('revision',))
        for key in MAPPING_COLUMNS:
            if key != 'revision' and key not in EVERYDAY_COLUMNS:
                for prop in ('isVisible', 'isCellVisible'):
                    tbl_map['primaryColumns'][key][prop] = '{{ ' + admin + ' }}'
                    tbl_map['dynamicBindingPathList'].append({'key': f'primaryColumns.{key}.{prop}'})
                    tbl_map['dynamicPropertyPathList'].append({'key': f'primaryColumns.{key}.{prop}'})
        bind_js(tbl_map, 'tableData', 'CatalogMapping.filteredMappings()')
        # Selection is kept by mapping ID in the store, so refresh, pagination,
        # filters and a newly created draft never move it to another row. The
        # row event writes the store and the default index only reads it; the
        # JSObject never reads this table's selection (no reactive cycle).
        bind_js(tbl_map, 'defaultSelectedRowIndex', 'CatalogMapping.selectedRowIndex()')
        bind_js(tbl_map, 'isVisible', 'CatalogMapping.view() === "mappings"')
        bind_js(tbl_map, 'onRowSelected', 'CatalogMapping.selectMapping(tblCatalogMappings.selectedRow.ecommerce_id)',
                'dynamicTriggerPathList')
        widgets.append(tbl_map)

        row += 23

        # View 2: Unmapped Inventory specifications
        tbl_unmap = mk('table', 'tblUnmappedSpecs', row, 28, 0, 64, multiRowSelection=False,
                       defaultSelectedRowIndex=-1, isLoading=False)
        tables(tbl_unmap, UNMAPPED_COLUMNS, hidden=('item_id', 'strain_id', 'status_value'))
        bind_js(tbl_unmap, 'tableData', 'CatalogMapping.filteredUnmapped()')
        bind_js(tbl_unmap, 'isVisible', 'CatalogMapping.view() === "unmapped"')
        bind_js(tbl_unmap, 'onRowSelected', 'CatalogMapping.loadDrilldown(true)', 'dynamicTriggerPathList')
        widgets.append(tbl_unmap)

        row += 29

        # View 3: Synchronization & Activity (raw audit history; admin view only)
        tbl_act = mk('table', 'tblCatalogActivity', row, 28, 0, 64, multiRowSelection=False,
                     defaultSelectedRowIndex=-1, isLoading=False)
        tables(tbl_act, ACTIVITY_COLUMNS)
        bind_js(tbl_act, 'tableData', 'CatalogMapping.activityRows()')
        show_when(tbl_act, 'CatalogMapping.view() === "activity"', admin_only=True)
        widgets.append(tbl_act)
        row += 29

        # Unmapped quick actions / Activity requests table
        btn_prefill = mk('button', 'btnPrefillDraft', row, 5, 0, 32, text='Start New Product from Selected Inventory')
        bind_js(btn_prefill, 'onClick', 'CatalogMapping.prefillFromUnmapped()', 'dynamicTriggerPathList')
        bind_js(btn_prefill, 'isVisible', 'CatalogMapping.view() === "unmapped"')
        btn_unmap_drill = mk('button', 'btnUnmappedDrilldown', row, 5, 32, 64, text='Show Physical Units')
        bind_js(btn_unmap_drill, 'onClick', 'CatalogMapping.loadDrilldown(true)', 'dynamicTriggerPathList')
        bind_js(btn_unmap_drill, 'isVisible', 'CatalogMapping.view() === "unmapped"')
        widgets.extend([btn_prefill, btn_unmap_drill])

        row += 6

        tbl_req = mk('table', 'tblCatalogRequests', row, 16, 0, 64, multiRowSelection=False,
                     defaultSelectedRowIndex=-1, isLoading=False)
        tables(tbl_req, REQUEST_COLUMNS, hidden=('request_id',))
        bind_js(tbl_req, 'tableData', 'CatalogMapping.requestRows()')
        show_when(tbl_req, 'CatalogMapping.view() === "activity"', admin_only=True)
        widgets.append(tbl_req)
        row += 17

        # Publish & Activate Product: the ordinary workflow (MushroomProcess 105).
        # Business inputs and approvals only; the server runs the technical operations.
        new_only = 'CatalogMapping.newProduct()'
        widgets.append(mk('title', 'txtPublishTitle', row, 4, 0, 64, text='Publish & Activate Product'))
        row += 5
        info('txtPublishHeading', 'CatalogMapping.publishHeading()', row, 4, 0, 50)
        btn_new = mk('button', 'btnPubNewProduct', row, 4, 50, 64, text='New Product')
        bind_js(btn_new, 'onClick', 'CatalogMapping.startNewProduct()', 'dynamicTriggerPathList')
        widgets.append(btn_new)
        row += 5

        def select(name, label, top, left, right, source=None, default=None, options=None, visible=None):
            widget = mk('select', name, top, 6, left, right, label=label, labelText=label, onOptionChange='',
                        **({'sourceData': json.dumps(options)} if options is not None else {}))
            if source:
                bind_js(widget, 'sourceData', source)
            bind_js(widget, 'defaultOptionValue', default)
            if visible:
                show_when(widget, visible)
            widgets.append(widget)

        def field(name, label, top, height, left, right, default, visible=None, **props):
            widget = mk('input', name, top, height, left, right, label=label, labelText=label, onTextChanged='', onSubmit='', **props)
            bind_js(widget, 'defaultText', default)
            if visible:
                show_when(widget, visible)
            widgets.append(widget)

        # Inventory specification: chosen once for a new product; an existing mapping keeps its own.
        no_mapping = '!CatalogMapping.selectedMapping()'
        lookup = '[{{label: "{}", value: ""}}].concat((CatalogMapping.data().lookups?.{} || []).map(x => ({{label: {}, value: String(x.id)}})))'
        select('selPubItem', 'Inventory Item', row, 0, 16, visible=no_mapping,
               source=lookup.format('Select inventory item', 'items', 'x.name + " (" + x.code + ")"'),
               default='String(appsmith.store.catalog_draft_prefill?.item_id || "")')
        select('selPubStrain', 'Strain (optional)', row, 16, 32, visible=no_mapping,
               source=lookup.format('(None)', 'strains', 'x.name'),
               default='String(appsmith.store.catalog_draft_prefill?.strain_id || "")')
        select('selPubStatus', 'Sellable Inventory', row, 32, 48, visible=no_mapping,
               options=[{'label': 'Choose what will be sold', 'value': 'CHOOSE'}] + SPEC_STATUS_OPTIONS,
               default='appsmith.store.catalog_draft_prefill?.choose_status ? "CHOOSE" : appsmith.store.catalog_draft_prefill?.status || ""')
        select('selPubRecipe', 'Recipe (optional)', row, 48, 64, visible=no_mapping,
               source=lookup.format('(Any)', 'recipes', 'x.name + " (" + x.code + ")"'), default='""')
        row += 7

        field('inpPubTitle', 'Title', row, 6, 0, 30, 'CatalogMapping.publishDefault("title")', new_only)
        select('selPubItemGroup', 'ERPNext Item Group', row, 30, 50, source='CatalogMapping.itemGroupOptions()',
               default='CatalogMapping.publishDefault("item_group")', visible=new_only)
        field('inpPubWeight', 'Weight (oz, optional)', row, 6, 50, 64, 'String(CatalogMapping.publishDefault("weight_oz") ?? "")', new_only, inputType='NUMBER')
        row += 7
        field('inpPubShort', 'Short Description', row, 9, 0, 24, 'CatalogMapping.publishDefault("short_description")', new_only,
              inputType='MULTI_LINE_TEXT')
        field('inpPubFull', 'Full Description (blank line starts a paragraph)', row, 9, 24, 64,
              'CatalogMapping.publishDefault("full_description")', new_only, inputType='MULTI_LINE_TEXT')
        row += 10

        # WooCommerce's own categories (106), and the optional search-engine texts of the ERPNext content.
        categories = clone(category_template, PAGE_NAME, 'selPubCategories', labelText='WooCommerce Categories (optional)',
                           placeholderText='Choose one or more', onOptionChange='', isDisabled=False,
                           dynamicBindingPathList=[e for e in category_template['dynamicBindingPathList'] if e['key'] != 'sourceData'],
                           dynamicTriggerPathList=[], dynamicPropertyPathList=[])
        place(categories, row, 7, 0, 24)
        bind_js(categories, 'sourceData', 'CatalogMapping.categoryOptions()')
        bind_js(categories, 'defaultOptionValue', 'CatalogMapping.publishDefault("categories")')
        show_when(categories, new_only)
        widgets.append(categories)
        field('inpPubSeoTitle', 'Search Title (optional)', row, 7, 24, 40, 'CatalogMapping.publishDefault("seo_title")', new_only)
        field('inpPubSeoDescription', 'Search Description (optional)', row, 7, 40, 64,
              'CatalogMapping.publishDefault("seo_description")', new_only)
        row += 8
        show_when(info('txtPubCategories', 'CatalogMapping.categoryText()', row, 4, 0, 64),
                  f'{new_only} && !!CatalogMapping.categoryText()')
        row += 5

        # Price, visibility and the ERPNext tax classification: the inputs for every product.
        field('inpPubPrice', 'Price (USD)', row, 6, 0, 12, 'CatalogMapping.publishDefault("price")', inputType='NUMBER')
        select('selPubVisibility', 'Storefront Visibility', row, 12, 28, options=VISIBILITY_OPTIONS,
               default='CatalogMapping.publishDefault("visibility")')
        select('selPubTax', 'Tax Classification', row, 28, 44, source='CatalogMapping.taxOptions()',
               default='CatalogMapping.savedClassification()')

        def action_button(name, label, top, left, right, call, issue=None, visible=None):
            btn = mk('button', name, top, 5, left, right, text=label)
            bind_js(btn, 'onClick', f'CatalogMapping.{call}()', 'dynamicTriggerPathList')
            if issue:
                bind_js(btn, 'isDisabled', f'!!CatalogMapping.{issue}()')
                bind_js(btn, 'tooltip', f'CatalogMapping.{issue}()')
            if visible:
                show_when(btn, visible)
            widgets.append(btn)
        action_button('btnPubSaveTax', 'Save Classification', row + 1, 44, 54, 'saveClassification', 'saveClassificationIssue',
                      'CatalogMapping.selectedMapping() !== null')
        action_button('btnPubRefreshLists', 'Refresh Lists', row + 1, 54, 64, 'requestItemGroupRefresh', 'itemGroupRefreshIssue')
        row += 7
        info('txtPubClassification', 'CatalogMapping.classificationText()', row, 7, 0, 64)
        row += 8

        info('txtPubReview', 'CatalogMapping.publishReviewText()', row, 9, 0, 40)
        chk_ok = mk('checkbox', 'chkPubApprove', row, 4, 40, 64, label='I approve this title and description for the store',
                    defaultCheckedState=False, onCheckChange='')
        show_when(chk_ok, 'CatalogMapping.needsContentApproval()')
        chk_ack_pub = mk('checkbox', 'chkPubAcknowledge', row + 4, 5, 40, 64, label='I accept the points listed under "To decide"',
                         defaultCheckedState=False, onCheckChange='')
        show_when(chk_ack_pub, 'CatalogMapping.publishDecisions("acknowledge").length > 0')
        widgets.extend([chk_ok, chk_ack_pub])
        row += 10

        action_button('btnPublishActivate', 'Publish & Activate Product', row, 0, 24, 'publishAndActivate', 'publishIssue')
        action_button('btnPubCancel', 'Cancel Publication', row, 24, 38, 'cancelPublish', visible='CatalogMapping.publishOpen()')
        action_button('btnPubCheckAgain', 'Check WooCommerce Again', row, 38, 54, 'recheckPublication', visible='CatalogMapping.canRecheck()')
        row += 6
        why = info('txtPubIssue', 'CatalogMapping.publishIssue()', row, 5, 0, 64)
        show_when(why, '!!CatalogMapping.publishIssue()')
        row += 6
        info('txtPubProgress', 'CatalogMapping.publishProgressText()', row, 16, 0, 32)
        info('txtPubReadiness', 'CatalogMapping.publishReadinessText()', row, 16, 32, 64)
        row += 17

        # Direct links (public page only once published).

        five_spans = [(0, 13), (13, 26), (26, 39), (39, 52), (52, 64)]
        six_spans = [(0, 11), (11, 22), (22, 33), (33, 43), (43, 54), (54, 64)]
        for i, (wname, label, lkey) in enumerate([
            ('btnLinkErpItem', 'ERPNext Item', 'erp_item_url'),
            ('btnLinkErpContent', 'Edit Title & Description', 'erp_content_url'),
            ('btnLinkErpMapping', 'ERP Channel Mapping', 'erp_channel_mapping_url'),
            ('btnLinkWooAdmin', 'Edit Images in WooCommerce', 'woo_admin_edit_url'),
        ]):
            left_c, right_c = six_spans[i]
            btn = mk('button', wname, row, 5, left_c, right_c, text=label)
            bind_js(btn, 'onClick', f'CatalogMapping.openLink("{lkey}")', 'dynamicTriggerPathList')
            bind_js(btn, 'isDisabled', f'!CatalogMapping.selectedMapping()?.links?.{lkey}')
            # Shown only when its target exists (no unavailable link buttons).
            show_when(btn, f'!!CatalogMapping.selectedMapping()?.links?.{lkey}', lkey == 'erp_channel_mapping_url')
            widgets.append(btn)
        for (left_c, right_c), (wname, label, lkey, issue) in zip(six_spans[4:], [
            ('btnLinkWooPublic', 'Public Product Page', 'woo_public_url', 'publicPageIssue'),
            ('btnLinkWooPreview', 'Preview Draft (Woo sign-in)', 'woo_preview_url', 'previewIssue'),
        ]):
            btn = mk('button', wname, row, 5, left_c, right_c, text=label)
            bind_js(btn, 'onClick', f'CatalogMapping.openLink("{lkey}")', 'dynamicTriggerPathList')
            bind_js(btn, 'isDisabled', f'!!CatalogMapping.{issue}()')
            bind_js(btn, 'tooltip', f'CatalogMapping.{issue}()')
            # Once a WooCommerce product exists, shown with the reason beside it while unavailable.
            bind_js(btn, 'isVisible', '!!CatalogMapping.selectedMapping()?.links?.woo_admin_edit_url')
            widgets.append(btn)
        row += 6
        links_reason = info('txtCatLinksReason', 'CatalogMapping.linksReason()', row, 4, 0, 64)
        bind_js(links_reason, 'isVisible', '!!CatalogMapping.linksReason()')
        row += 5

        # An operation the situation needs is only in the admin view: one line and a direct way to show it.
        hint = info('txtCatAdminHint', 'CatalogMapping.adminHint()', row, 5, 0, 50)
        show_when(hint, '!!CatalogMapping.adminHint()')
        btn_hint = mk('button', 'btnCatShowAdmin', row, 5, 50, 64, text='Show Advanced')
        bind_js(btn_hint, 'onClick', 'CatalogMapping.revealAdmin()', 'dynamicTriggerPathList')
        show_when(btn_hint, '!!CatalogMapping.adminHint()')
        widgets.append(btn_hint)
        row += 6

        # Everything below is Advanced Administration: the individual operations with their own
        # reviews and confirmations, for troubleshooting, reconciliation and exceptions.
        advanced = len(widgets)
        widgets.append(mk('title', 'txtAdvancedTitle', row, 4, 0, 64, text='Advanced Administration'))
        row += 5
        info('txtCatalogSelected', 'CatalogMapping.selectedDetail()', row, 12, 0, 64)
        row += 13
        # Declared, pending and verified state per track.
        info('txtCatalogState', 'CatalogMapping.stateText()', row, 11, 0, 64)
        row += 12

        # Physical unit drill-down table (eligible & excluded units with reasons)
        tbl_drill = mk('table', 'tblCatalogDrilldown', row, 24, 0, 64, multiRowSelection=False,
                       defaultSelectedRowIndex=-1, isLoading=False)
        tables(tbl_drill, DRILLDOWN_COLUMNS)
        bind_js(tbl_drill, 'tableData', 'CatalogMapping.drilldownUnits()')
        widgets.append(tbl_drill)
        row += 25

        # Mapping Editor & Lifecycle Controls
        hdr_edit = mk('title', 'txtEditorHeader', row, 4, 0, 64, text='Mapping Editor & Lifecycle Controls')
        widgets.append(hdr_edit)
        row += 5

        # Current stage, next action and outstanding requirements (server readiness).
        # One line per readiness track: identity, content, price, tax, visibility,
        # publication, activation and storefront availability are separate.
        info('txtCatalogWorkflow', 'CatalogMapping.workflowText()', row, 22, 0, 64)
        row += 23
        info('txtCatalogStage', 'CatalogMapping.stageText()', row, 14, 0, 64)
        row += 15

        inp_reason = mk('input', 'inpCatReason', row, 6, 0, 36, label='Operator Review Reason', labelText='Operator Review Reason',
                        defaultText='', onTextChanged='', onSubmit='')
        chk_confirm = mk('checkbox', 'chkConfirmLiveImpact', row, 6, 36, 64,
                         label='I reviewed affected stock/orders and confirm live availability change',
                         defaultCheckedState=False, onCheckChange='')
        widgets.extend([inp_reason, chk_confirm])
        row += 7

        # Advisory items do not block activation but must be acknowledged; the
        # acknowledgement is recorded in the mapping history.
        info('txtCatAdvisories', 'CatalogMapping.advisorySummary()', row, 8, 0, 40)
        chk_ack = mk('checkbox', 'chkAckAdvisories', row, 8, 40, 64,
                     label='I reviewed and acknowledge the advisory items (recorded with the activation)',
                     defaultCheckedState=False, onCheckChange='')
        widgets.append(chk_ack)
        row += 9

        action_buttons([
            ('btnCatActivate', 'Activate Mapping', 'activate'),
            ('btnCatPause', 'Pause Sync Only', 'pause_sync'),
            ('btnCatResume', 'Resume Sync', 'resume_sync'),
            ('btnCatDisable', 'Disable Sellability', 'disable'),
            ('btnCatReenable', 'Re-enable Mapping', 'reenable'),
        ], five_spans, row, admin_actions=('pause_sync', 'resume_sync'))
        row += 6
        group_reason('txtCatLifecycleReason', 'lifecycle', row, 5, 0, 64)
        row += 6

        # A mapping that never reached WooCommerce cannot have its shutdown
        # confirmed by the stock readback; clear it with evidence instead (admin view).
        chk_local = mk('checkbox', 'chkConfirmLocalOnly', row, 6, 0, 28,
                       label='I confirm this mapping never reached ERPNext or WooCommerce (evidence above)',
                       defaultCheckedState=False, onCheckChange='')
        show_when(chk_local, 'CatalogMapping.relevant("reconcile_local_disable")', admin_only=True)
        widgets.append(chk_local)
        action_buttons([
            ('btnCatClearShutdown', 'Clear Stale Shutdown', 'reconcile_local_disable'),
        ], [(28, 40)], row, admin_actions=('reconcile_local_disable',))
        group_reason('txtCatShutdownReason', 'shutdown', row, 6, 40, 64, admin_only=True)
        row += 7

        # Steps 1-4: specification, preview and local draft.
        spec_title = mk('text', 'txtCatalogSpecTitle', row, 4, 0, 64,
                        text='Inventory specification and local draft (steps 1-4)')
        widgets.append(spec_title)
        row += 5

        sel_item = mk('select', 'selEditItem', row, 6, 0, 16, label='Inventory Item', labelText='Inventory Item', onOptionChange='')
        bind_js(sel_item, 'sourceData', '[{label: "Select inventory item", value: ""}].concat((CatalogMapping.data().lookups?.items || []).map(x => ({label: x.name + " (" + x.code + ")", value: String(x.id)})))')
        bind_js(sel_item, 'defaultOptionValue', 'String(appsmith.store.catalog_draft_prefill?.item_id || CatalogMapping.selectedMapping()?.item_id || "")')

        sel_strain = mk('select', 'selEditStrain', row, 6, 16, 32, label='Strain (optional)', labelText='Strain (optional)', onOptionChange='')
        bind_js(sel_strain, 'sourceData', '[{label: "(None)", value: ""}].concat((CatalogMapping.data().lookups?.strains || []).map(x => ({label: x.name, value: x.id})))')
        bind_js(sel_strain, 'defaultOptionValue', 'appsmith.store.catalog_draft_prefill?.strain_id ?? CatalogMapping.selectedMapping()?.strain_id ?? ""')

        sel_lstatus = mk('select', 'selEditStatus', row, 6, 32, 48, label='Sellable Inventory', labelText='Sellable Inventory', onOptionChange='',
                         sourceData=json.dumps([{'label': 'Choose what will be sold', 'value': 'CHOOSE'}] + SPEC_STATUS_OPTIONS))
        bind_js(sel_lstatus, 'defaultOptionValue', 'appsmith.store.catalog_draft_prefill?.choose_status ? "CHOOSE" : appsmith.store.catalog_draft_prefill?.status ?? CatalogMapping.selectedMapping()?.lot_status ?? ""')

        sel_recipe = mk('select', 'selEditRecipe', row, 6, 48, 64, label='Recipe Spec (optional)', labelText='Recipe Spec (optional)', onOptionChange='')
        bind_js(sel_recipe, 'sourceData', '[{label: "(Any)", value: ""}].concat((CatalogMapping.data().lookups?.recipes || []).map(x => ({label: x.name + " (" + x.code + ")", value: x.id})))')
        bind_js(sel_recipe, 'defaultOptionValue', 'CatalogMapping.selectedMapping()?.recipe_id || ""')
        widgets.extend([sel_item, sel_strain, sel_lstatus, sel_recipe])
        row += 7

        sel_prov = mk('select', 'selEditProvider', row, 6, 0, 12, label='Channel', labelText='Channel', defaultOptionValue='woocommerce', onOptionChange='',
                      sourceData=json.dumps([
                          {'label': 'WooCommerce', 'value': 'woocommerce'},
                          {'label': 'Goodie Bag (future)', 'value': 'goodie_bag'},
                      ]))
        inp_site = mk('input', 'inpEditSiteKey', row, 6, 12, 24, label='Ledger Site Key', labelText='Ledger Site Key', onTextChanged='', onSubmit='')
        bind_js(inp_site, 'defaultText', 'CatalogMapping.selectedMapping()?.site_key || "danks.store"')
        chk_dup = mk('checkbox', 'chkAllowDuplicateDraft', row, 6, 24, 44,
                     label='Create another draft for this specification (reason required)',
                     defaultCheckedState=False, onCheckChange='')
        show_when(chk_dup, 'CatalogMapping.relevant("allow_duplicate_draft")', admin_only=True)
        chk_abandon = mk('checkbox', 'chkConfirmAbandon', row, 6, 44, 64,
                         label='Abandon this unlinked draft (history is kept)',
                         defaultCheckedState=False, onCheckChange='')
        show_when(chk_abandon, 'CatalogMapping.relevant("abandon_draft")', admin_only=True)
        widgets.extend([sel_prov, inp_site, chk_dup, chk_abandon])
        row += 7

        info('txtCatalogPreview', 'CatalogMapping.previewSummary()', row, 6, 0, 64)
        row += 7

        action_buttons([
            ('btnCatPreview', 'Preview Inventory', 'preview'),
            ('btnCatCreateDraft', 'Create Draft', 'create_draft'),
            ('btnCatUpdateDraft', 'Save Draft Edit', 'update_draft'),
            ('btnCatAbandon', 'Abandon Draft', 'abandon_draft'),
        ], five_spans[:4], row, admin_actions=('abandon_draft',))
        row += 6
        group_reason('txtCatDraftReason', 'draft', row, 5, 0, 64)
        row += 6

        # Steps 5-7: create new ERPNext + WooCommerce products.
        # Only for a mapping that can still request new products (its button has the same rule).
        show_when(info('txtCatCreateStatus', 'CatalogMapping.createChecklist()', row, 8, 0, 64),
                  'CatalogMapping.relevant("request_creation")')
        row += 9

        inp_title = mk('input', 'inpNewTitle', row, 6, 0, 20, label='Public Title (ERP)', labelText='Public Title (ERP)', onTextChanged='', onSubmit='')
        bind_js(inp_title, 'defaultText', 'CatalogMapping.suggestedTitle()')
        # Authoritative ERPNext leaf Item Groups, read by the catalog worker
        # (no ERP credentials in Appsmith); the operator confirms the choice.
        inp_cat = mk('select', 'selNewItemGroup', row, 6, 20, 34, label='ERPNext Item Group', labelText='ERPNext Item Group',
                     onOptionChange='')
        bind_js(inp_cat, 'sourceData', 'CatalogMapping.itemGroupOptions()')
        bind_js(inp_cat, 'defaultOptionValue', 'CatalogMapping.suggestedItemGroup()')
        inp_price = mk('input', 'inpNewPrice', row, 6, 34, 44, label='Reviewed Price', labelText='Reviewed Price', inputType='NUMBER', defaultText='', onTextChanged='', onSubmit='')
        inp_cur = mk('input', 'inpNewCurrency', row, 6, 44, 52, label='Currency', labelText='Currency', defaultText='USD', onTextChanged='', onSubmit='')
        inp_uom = mk('input', 'inpNewUom', row, 6, 52, 64, label='UoM', labelText='UoM', defaultText='Nos', onTextChanged='', onSubmit='')
        widgets.extend([inp_title, inp_cat, inp_price, inp_cur, inp_uom])
        row += 7

        info('txtCatItemGroups', 'CatalogMapping.itemGroupText()', row, 6, 0, 36)
        chk_group = mk('checkbox', 'chkConfirmItemGroup', row, 5, 36, 54,
                       label='I confirm this ERPNext Item Group', defaultCheckedState=False, onCheckChange='')
        btn_groups = mk('button', 'btnCatRefreshItemGroups', row, 5, 54, 64, text='Refresh Lists')
        bind_js(btn_groups, 'onClick', 'CatalogMapping.requestItemGroupRefresh()', 'dynamicTriggerPathList')
        bind_js(btn_groups, 'isDisabled', '!!CatalogMapping.itemGroupRefreshIssue()')
        bind_js(btn_groups, 'tooltip', 'CatalogMapping.itemGroupRefreshIssue() || "Ask ERPNext for fresh Item Groups and tax classifications"')
        widgets.extend([chk_group, btn_groups])
        row += 7

        inp_nsku = mk('input', 'inpNewSku', row, 6, 0, 16, label='SKU override (optional)', labelText='SKU override (optional)', defaultText='', onTextChanged='', onSubmit='')
        bind_js(inp_nsku, 'placeholderText', 'CatalogMapping.readiness()?.identity?.suggested_sku || "Generated from item, strain and mapping"')
        inp_nerp = mk('input', 'inpNewErpItem', row, 6, 16, 32, label='ERP Item override (optional)', labelText='ERP Item override (optional)', defaultText='', placeholderText='Same as SKU', onTextChanged='', onSubmit='')
        inp_wt = mk('input', 'inpNewWeightOz', row, 6, 32, 44, label='Weight (oz, optional)', labelText='Weight (oz, optional)', inputType='NUMBER', defaultText='', onTextChanged='', onSubmit='')
        # The creation request declares this as the intended visibility (with the operator's name).
        sel_new_vis = mk('select', 'selNewVisibility', row, 6, 44, 64, label='Storefront Visibility (declared)',
                         labelText='Storefront Visibility (declared)', onOptionChange='',
                         sourceData=json.dumps(VISIBILITY_OPTIONS[1:]))
        bind_js(sel_new_vis, 'defaultOptionValue', 'CatalogMapping.selectedVisibility()?.intended_visibility || "hidden"')
        widgets.extend([inp_nsku, inp_nerp, inp_wt, sel_new_vis])
        row += 7

        action_buttons([
            ('btnCatRequestNew', 'Request New ERP + Woo Drafts', 'request_creation'),
            ('btnCatRetryRequest', 'Retry Failed Request', 'retry_request'),
            ('btnCatCancelRequest', 'Cancel Request', 'cancel_request'),
        ], [(0, 17), (17, 31), (31, 43)], row, admin_actions=('retry_request', 'cancel_request'))
        chk_remote = mk('checkbox', 'chkConfirmRemoteReviewed', row, 6, 43, 64,
                        label='I checked ERPNext and Woo for the reserved SKU (stopped reconciliation only)',
                        defaultCheckedState=False, onCheckChange='')
        show_when(chk_remote, 'CatalogMapping.relevant("confirm_remote_reviewed")', admin_only=True)
        widgets.append(chk_remote)
        row += 7
        group_reason('txtCatRequestReason', 'request', row, 5, 0, 64)
        row += 6

        # Persistent request feedback: last submission and live request status.
        info('txtCatRequestFeedback', 'CatalogMapping.requestFeedbackText()', row, 8, 0, 64)
        row += 9

        # Separate workflow: link products that already exist, then verify them remotely.
        info('txtCatLinkStatus', 'CatalogMapping.linkChecklist()', row, 7, 0, 64)
        row += 8

        inp_sku = mk('input', 'inpEditSku', row, 6, 0, 12, label='Existing SKU', labelText='Existing SKU', onTextChanged='', onSubmit='')
        bind_js(inp_sku, 'defaultText', 'CatalogMapping.selectedMapping()?.external_sku || ""')
        inp_woo_p = mk('input', 'inpEditWooProductId', row, 6, 12, 22, label='Woo Product ID', labelText='Woo Product ID', onTextChanged='', onSubmit='')
        bind_js(inp_woo_p, 'defaultText', 'CatalogMapping.selectedMapping()?.external_product_id || ""')
        inp_woo_v = mk('input', 'inpEditWooVariationId', row, 6, 22, 32, label='Woo Variation ID', labelText='Woo Variation ID', onTextChanged='', onSubmit='')
        bind_js(inp_woo_v, 'defaultText', 'CatalogMapping.selectedMapping()?.external_variation_id || ""')
        inp_erp = mk('input', 'inpEditErpItem', row, 6, 32, 44, label='ERP Item Code', labelText='ERP Item Code', onTextChanged='', onSubmit='')
        bind_js(inp_erp, 'defaultText', 'CatalogMapping.selectedMapping()?.erp_item_code || ""')
        inp_skey = mk('input', 'inpEditSourceKey', row, 6, 44, 64, label='Canonical Source Key', labelText='Canonical Source Key', onTextChanged='', onSubmit='')
        bind_js(inp_skey, 'defaultText', 'CatalogMapping.selectedMapping()?.source_key || ""')
        widgets.extend([inp_sku, inp_woo_p, inp_woo_v, inp_erp, inp_skey])
        row += 7

        action_buttons([
            ('btnCatLinkExisting', 'Save Link + Request Verification', 'request_link_verification'),
        ], [(0, 22)], row)
        chk_skey = mk('checkbox', 'chkConfirmSourceKeyWrite', row, 5, 22, 64,
                      label='Write the canonical source key to the Woo product if it has none',
                      defaultCheckedState=False, onCheckChange='')
        widgets.append(chk_skey)
        row += 6
        group_reason('txtCatLinkReason', 'link', row, 4, 0, 64)
        row += 5

        tax_title = mk('text', 'txtCatalogComplianceTitle', row, 4, 0, 64, text='Commercial Compliance (tax classification)')
        widgets.append(tax_title)
        row += 5
        info('txtCatalogTaxStatus', 'CatalogMapping.taxStatusText()', row, 7, 0, 42)
        review_tax = mk('button', 'btnCatalogReviewTax', row, 5, 42, 56, text='Review in ERPNext')
        bind_js(review_tax, 'onClick', 'CatalogMapping.openLink("erp_item_url")', 'dynamicTriggerPathList')
        bind_js(review_tax, 'isDisabled', '!CatalogMapping.selectedMapping()?.links?.erp_item_url')
        refresh_tax = mk('button', 'btnCatalogRefreshTax', row, 5, 56, 64, text='Refresh')
        bind_js(refresh_tax, 'onClick', 'CatalogMapping.loadTaxStatus()', 'dynamicTriggerPathList')
        widgets.extend([review_tax, refresh_tax])
        row += 8
        info('txtCatalogGeoEligibility', 'CatalogMapping.geoStatusText()', row, 4, 0, 64)
        row += 5

        # Storefront visibility: intent is independent of lifecycle and stock.
        vis_title = mk('text', 'txtCatalogVisibilityTitle', row, 4, 0, 64, text='Storefront Visibility')
        widgets.append(vis_title)
        row += 5
        info('txtCatalogVisibility', 'CatalogMapping.visibilityText()', row, 10, 0, 64)
        row += 11
        sel_vis = mk('select', 'selEditVisibility', row, 7, 0, 16, label='WooCommerce Catalog Visibility',
                     labelText='WooCommerce Catalog Visibility', onOptionChange='',
                     sourceData=json.dumps(VISIBILITY_OPTIONS))
        bind_js(sel_vis, 'defaultOptionValue', 'CatalogMapping.selectedVisibility()?.intended_visibility || ""')
        chk_vis = mk('checkbox', 'chkConfirmVisibility', row, 7, 16, 40,
                     label='I reviewed this storefront visibility change, including every variation of the same Woo parent product',
                     defaultCheckedState=False, onCheckChange='')
        widgets.extend([sel_vis, chk_vis])
        for left_c, right_c, wname, label, act in (
            (40, 48, 'btnCatSaveVisibility', 'Save Visibility', 'set'),
            (48, 56, 'btnCatApplyVisibility', 'Apply to Woo', 'request_apply'),
        ):
            btn = mk('button', wname, row, 6, left_c, right_c, text=label)
            bind_js(btn, 'onClick', f'CatalogMapping.runVisibility("{act}")', 'dynamicTriggerPathList')
            bind_js(btn, 'isDisabled', f'!!CatalogMapping.visibilityIssue("{act}")')
            bind_js(btn, 'tooltip', f'CatalogMapping.visibilityIssue("{act}")')
            show_when(btn, f'CatalogMapping.relevant("{act}")')
            widgets.append(btn)
        btn_copy = mk('button', 'btnCatCopyPurchaseLink', row, 6, 56, 64, text='Copy Purchase Link')
        bind_js(btn_copy, 'onClick', 'CatalogMapping.copyPurchaseLink()', 'dynamicTriggerPathList')
        bind_js(btn_copy, 'isDisabled', '!CatalogMapping.selectedVisibility()?.purchase_url')
        bind_js(btn_copy, 'tooltip', 'CatalogMapping.selectedVisibility()?.purchase_url_issue || "Copy the direct add-to-cart link"')
        widgets.append(btn_copy)
        row += 8
        group_reason('txtCatVisibilityReason', 'visibility', row, 6, 0, 30)
        chk_vis_remote = mk('checkbox', 'chkConfirmVisRemoteReviewed', row, 6, 30, 50,
                            label='I checked the catalog visibility in WooCommerce (stopped reconciliation only)',
                            defaultCheckedState=False, onCheckChange='')
        show_when(chk_vis_remote, 'CatalogMapping.relevant("confirm_vis_remote_reviewed")', admin_only=True)
        btn_cancel_vis = mk('button', 'btnCatCancelVisibility', row, 5, 50, 64, text='Cancel Visibility Change')
        bind_js(btn_cancel_vis, 'onClick', 'CatalogMapping.cancelVisibilityRequest()', 'dynamicTriggerPathList')
        bind_js(btn_cancel_vis, 'isDisabled', '!!CatalogMapping.visibilityCancelIssue()')
        bind_js(btn_cancel_vis, 'tooltip', 'CatalogMapping.visibilityCancelIssue()')
        show_when(btn_cancel_vis, 'CatalogMapping.relevant("cancel_visibility_request")', admin_only=True)
        widgets.extend([chk_vis_remote, btn_cancel_vis])
        row += 7

        # Reviewed storefront publication: separate from activation and stock.
        pub_title = mk('text', 'txtCatalogPublicationTitle', row, 4, 0, 64, text='Storefront Publication (reviewed)')
        widgets.append(pub_title)
        row += 5
        info('txtCatalogPublication', 'CatalogMapping.publicationText()', row, 12, 0, 64)
        row += 13
        inp_pub_reason = mk('input', 'inpPubReason', row, 7, 0, 28, label='Publication Review Reason',
                            labelText='Publication Review Reason', defaultText='', onTextChanged='', onSubmit='')
        chk_pub = mk('checkbox', 'chkConfirmPublication', row, 7, 28, 64,
                     label='I reviewed the ERPNext content and SEO, price, tax and visibility; publish this product in WooCommerce',
                     defaultCheckedState=False, onCheckChange='')
        widgets.extend([inp_pub_reason, chk_pub])
        row += 8
        action_buttons([
            ('btnCatRequestPublication', 'Request Publication', 'request_publication'),
            ('btnCatEditorialCheck', 'Check Editorial Content', 'request_editorial_check'),
            ('btnCatCancelPublication', 'Cancel Publication Request', 'cancel_publication'),
        ], [(0, 20), (20, 40), (40, 60)], row, admin_actions=('cancel_publication',))
        row += 6
        group_reason('txtCatPublicationReason', 'publication', row, 6, 0, 36)
        chk_pub_remote = mk('checkbox', 'chkConfirmPubRemoteReviewed', row, 6, 36, 64,
                            label='I checked the product in WooCommerce (only to cancel a publication whose reconciliation stopped)',
                            defaultCheckedState=False, onCheckChange='')
        show_when(chk_pub_remote, 'CatalogMapping.relevant("confirm_pub_remote_reviewed")', admin_only=True)
        widgets.append(chk_pub_remote)
        row += 7

        for widget in widgets[advanced:]:
            if widget['widgetName'] == 'tblCatalogDrilldown':  # also shown for "Inspect Physical Units"
                show_when(widget, f'{admin} || CatalogMapping.view() === "unmapped"')
                continue
            shown = widget.get('isVisible')
            if not isinstance(shown, str):
                show_when(widget, admin)
            elif 'CatalogMapping.adminView()' not in shown:
                show_when(widget, f'{admin} && ({shown.strip()[2:-2].strip()})')

        # Product families and package-to-order culture (#151, #152). Parent-level settings live here; each
        # variation is still one product above, created and published with Publish & Activate.
        shown = 'ProductFamilies.open()'

        def section(widget):
            show_when(widget, f'{admin} && {shown}')
            widgets.append(widget)
            return widget

        def field(name, label, height, left, right, default=None, **props):
            widget = mk('input', name, row, height, left, right, label=label, labelText=label, defaultText='',
                        onTextChanged='', onSubmit='', **props)
            if default:
                bind_js(widget, 'defaultText', default)
            bind_js(widget, 'isDisabled', 'appsmith.store.families_loading === true')
            return section(widget)

        def choice(name, label, height, left, right, options, default):
            widget = mk('select', name, row, height, left, right, label=label, labelText=label, onOptionChange='')
            bind_js(widget, 'sourceData', options)
            bind_js(widget, 'defaultOptionValue', default)
            bind_js(widget, 'isDisabled', 'appsmith.store.families_loading === true')
            return section(widget)

        def act(name, label, call, left, right):
            widget = mk('button', name, row, 5, left, right, text=label)
            bind_js(widget, 'onClick', f'ProductFamilies.{call}', 'dynamicTriggerPathList')
            bind_js(widget, 'isDisabled',
                    'appsmith.store.families_busy === true || appsmith.store.families_loading === true')
            return section(widget)

        def words(name, expression, height):
            widget = mk('text', name, row, height, 0, 64, overflow='SCROLL')
            bind_js(widget, 'text', expression)
            return section(widget)

        toggle = mk('checkbox', 'chkShowFamilies', row, 5, 0, 30, label='Product Families & Liquid Culture')
        bind_js(toggle, 'defaultCheckedState', 'ProductFamilies.open()')
        bind_js(toggle, 'onCheckChange', 'ProductFamilies.toggle(chkShowFamilies.isChecked)', 'dynamicTriggerPathList')
        show_when(toggle, admin)
        widgets.append(toggle)
        row += 6
        family = choice('selFamily', 'Product family', 7, 0, 32, 'ProductFamilies.familyOptions()',
                        'appsmith.store.families_key || ""')
        bind_js(family, 'onOptionChange', 'ProductFamilies.select(selFamily.selectedOptionValue)',
                'dynamicTriggerPathList')
        row += 8
        words('txtFamilyStatus', 'ProductFamilies.familyText()', 12)
        row += 13
        field('inpFamilyTitle', 'Family page title', 7, 0, 24, 'ProductFamilies.field("title")')
        field('inpFamilyAttributes', 'Variation attributes', 7, 24, 48, 'ProductFamilies.attributeText()')
        choice('selFamilyVisibility', 'Storefront visibility', 7, 48, 64,
               json.dumps(VISIBILITY_OPTIONS[1:]), 'ProductFamilies.field("catalog_visibility") || "hidden"')
        row += 8
        field('inpFamilyShort', 'Short description', 7, 0, 24, 'ProductFamilies.field("short_description")')
        field('inpFamilyFull', 'Full description', 7, 24, 64, 'ProductFamilies.field("full_description")')
        row += 8
        act('btnFamilySave', 'Save Family', 'saveFamily()', 0, 14)
        act('btnFamilyApprove', 'Approve Family', 'setState("approve")', 14, 28)
        act('btnFamilyRetire', 'Retire Family', 'setState("retire")', 28, 42)
        row += 7
        words('txtFamilyMember', 'ProductFamilies.memberText()', 6)
        row += 7
        field('inpVariationValues', 'Variation values (Attribute=value; ...)', 7, 0, 30)
        act('btnFamilyAddVariation', 'Add Selected Product as Variation', 'addVariation()', 30, 50)
        act('btnFamilyRetireVariation', 'Retire Variation', 'retireVariation()', 50, 64)
        row += 8
        words('txtLcStatus', 'ProductFamilies.specText()', 12)
        row += 13
        for name, label, key, left, right in (
                ('inpLcSyringe', 'Syringe volume (ml)', 'syringe_ml', 0, 13),
                ('inpLcLoss', 'Loss per syringe (ml)', 'loss_ml', 13, 26),
                ('inpLcResidual', 'Dead volume per flask (ml)', 'residual_ml', 26, 39),
                ('inpLcReserve', 'Cultivation reserve per flask (ml)', 'reserve_ml', 39, 52),
                ('inpLcShelf', 'Shelf life (days)', 'shelf_life_days', 52, 64)):
            field(name, label, 7, left, right, f'ProductFamilies.specValue("{key}")')
        row += 8
        field('inpLcStages', 'Usable flask stages (FullyColonized, Fridge, ColdShock)', 7, 0, 28,
              'ProductFamilies.specValue("flask_stages")')
        choice('selLcCategory', 'Lawful culture category', 7, 28, 44,
               json.dumps([{'label': 'Choose', 'value': ''}, {'label': 'Gourmet', 'value': 'gourmet'},
                           {'label': 'Functional', 'value': 'functional'}]),
               'ProductFamilies.specValue("eligibility_category")')
        field('inpLcNote', 'Eligibility review note', 7, 44, 64, 'ProductFamilies.specValue("eligibility_note")')
        row += 8
        confirm = mk('checkbox', 'chkLcEligibility', row, 5, 0, 40, defaultCheckedState=False, onCheckChange='',
                     label='I confirm this is a lawful gourmet or functional culture approved for sale')
        section(confirm)
        act('btnLcSave', 'Save Specification', 'saveSpec()', 40, 52)
        act('btnLcDisable', 'Disable Package-to-Order', 'disableSpec()', 52, 64)
        row += 7

        def spacer(name, top):
            widget = mk('text', name, top, 1, 0, 64, text='')
            widget['rootedopsSpacer'] = True
            return widget
        row += anchor_hidden_bands(widgets, spacer)
        for widget in widgets:
            widget.pop('rootedopsSpacer', None)
        root['children'] = widgets
        root['bottomRow'] = max(root.get('bottomRow', 1200), (row + 2) * 10)
        configure_page_load(app, layout, state, PAGE_NAME, 'CatalogMapping.loadCatalog', 'qCatalogList')


def render_catalog_mapping(original):
    app = copy.deepcopy(original)
    ensure_datasource(app)
    page_obj = ensure_page_shell(app)
    ensure_queries(app)
    update_collection(app, PAGE_NAME, COLLECTION_NAME, 'catalog_mapping.js')
    update_collection(app, PAGE_NAME, FAMILY_COLLECTION_NAME, 'product_families.js')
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
    rendered = render_catalog_mapping(json.loads(args.source.read_text()))
    args.output.write_text(json.dumps(rendered, indent=2, ensure_ascii=False) + '\n')
