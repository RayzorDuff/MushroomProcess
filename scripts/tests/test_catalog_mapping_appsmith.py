"""Contract tests for the canonical Inventory & Commerce Mapping Appsmith export (#145)."""
import json
from pathlib import Path
import sys
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
import render_catalog_mapping as renderer
sys.path.insert(0, str(ROOT / 'scripts/tests'))
import appsmith_graph as graph_model

CATALOG_PAGE = 'Inventory - Commerce Mapping'


class CatalogMappingAppsmithTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = json.loads((ROOT / 'appsmith/MushroomProcess.json').read_text())

    def test_restricted_datasource_without_credentials(self):
        ds = next(d for d in self.app['datasourceList'] if d['name'] == 'mushroomprocess-catalog')
        self.assertEqual(ds['pluginId'], 'postgres-plugin')
        self.assertNotIn('datasourceConfiguration', ds)

    def test_lookup_webhook_action(self):
        name = 'mushroomprocess-catalog-lookup'
        [ds] = [d for d in self.app['datasourceList'] if d['name'] == name]
        self.assertEqual(ds['pluginId'], 'restapi-plugin')
        self.assertTrue(ds['datasourceConfiguration']['url'].split('/')[2].endswith('.invalid'))
        self.assertEqual(ds['datasourceConfiguration']['headers'], [])
        self.assertEqual(1, sum(d['gitSyncId'] == ds['gitSyncId'] for d in self.app['datasourceList']))
        [action] = [a for a in self.app['actionList'] if a['id'] == 'Inventory - Commerce Mapping_apiCatalogLookup']
        self.assertEqual(1, sum(a['gitSyncId'] == action['gitSyncId'] for a in self.app['actionList']))
        for state in ('unpublishedAction', 'publishedAction'):
            defn = action[state]
            self.assertEqual((name, 'MANUAL'), (defn['datasource']['name'], defn['runBehaviour']))
            config = defn['actionConfiguration']
            self.assertEqual(('/rootedops/catalog/lookup', 'POST', '{}', [], []), tuple(
                config[k] for k in ('path', 'httpMethod', 'body', 'headers', 'queryParameters')))
            self.assertNotIn('{{', json.dumps(config))

    def test_queries_use_prepared_statements_and_restricted_catalog_rpc_only(self):
        actions = [a for a in self.app['actionList'] if a['id'].startswith('Inventory - Commerce Mapping_q')]
        self.assertEqual({a['id'] for a in actions}, {
            'Inventory - Commerce Mapping_qCatalogList',
            'Inventory - Commerce Mapping_qCatalogDrilldown',
            'Inventory - Commerce Mapping_qCatalogAction',
            'Inventory - Commerce Mapping_qCatalogTaxStatus',
            'Inventory - Commerce Mapping_qCatalogVisibility',
            'Inventory - Commerce Mapping_qCatalogFamily',
            'Inventory - Commerce Mapping_qCatalogLc',
        })
        for a in actions:
            for state in ('unpublishedAction', 'publishedAction'):
                defn = a[state]
                self.assertEqual(defn['datasource']['name'], 'mushroomprocess-catalog')
                self.assertEqual(defn['datasource']['id'], 'mushroomprocess-catalog')
                self.assertEqual(defn['actionConfiguration']['pluginSpecifiedTemplates'], [{'value': True}])
                body = defn['actionConfiguration']['body']
                expected_rpc = {
                    '_qCatalogTaxStatus': 'public.mp_catalog_tax_status',
                    '_qCatalogVisibility': 'public.mp_catalog_visibility(',
                    '_qCatalogFamily': 'public.mp_product_family(',
                    '_qCatalogLc': 'public.mp_lc_admin(',
                }.get(a['id'][a['id'].rindex('_'):], 'public.mp_catalog_operator')
                self.assertIn(expected_rpc, body)
                self.assertNotIn('mp_catalog_visibility_worker', body)
                if a['id'].endswith('_qCatalogList'):
                    self.assertIn('AS boolean)', body)
                self.assertNotIn('mp_shipping_', body)
                self.assertNotIn('mp_catalog_worker', body)

    def test_renderer_is_deterministic_and_matches_canonical_export(self):
        rerendered = renderer.render_catalog_mapping(self.app)
        self.assertEqual(
            json.dumps(self.app, indent=2, ensure_ascii=False),
            json.dumps(rerendered, indent=2, ensure_ascii=False),
        )

    def test_navigation_and_three_principal_views_present(self):
        page = next(p for p in self.app['pageList'] if p['unpublishedPage']['name'] == 'Inventory - Commerce Mapping')
        self.assertEqual(page['unpublishedPage']['slug'], 'inventory-commerce-mapping')
        self.assertEqual(page['publishedPage']['slug'], 'inventory-commerce-mapping')
        widgets = {w['widgetName']: w for w in page['publishedPage']['layouts'][0]['dsl']['children']}
        names = set(widgets)
        for required in (
            'navMainNavigation', 'tblCatalogMappings', 'tblUnmappedSpecs', 'tblCatalogActivity',
            'tblCatalogRequests', 'tblCatalogDrilldown', 'chkIncludeZeroStock', 'chkConfirmLiveImpact',
            'btnLinkErpItem', 'btnLinkErpContent', 'btnLinkErpMapping', 'btnLinkWooAdmin', 'btnLinkWooPublic',
            'txtCatalogComplianceTitle', 'txtCatalogTaxStatus', 'btnCatalogReviewTax', 'txtCatalogGeoEligibility',
            'btnCatPreview', 'btnCatCreateDraft', 'btnCatActivate', 'btnCatPause', 'btnCatDisable', 'btnCatReenable',
        ):
            self.assertIn(required, names)
        self.assertIn({'key': 'isVisible'}, widgets['tblCatalogMappings']['dynamicPropertyPathList'])
        self.assertIn({'key': 'isDisabled'}, widgets['btnCatPreview']['dynamicPropertyPathList'])
        self.assertIn({'key': 'onClick'}, widgets['btnCatPreview']['dynamicPropertyPathList'])
        self.assertIn({'key': 'sourceData'}, widgets['selPubItem']['dynamicPropertyPathList'])
        # Ensure zero stale ShippingOps / qShipping references leaked from cloned templates
        page_blob = json.dumps(page)
        self.assertNotIn('ShippingOps', page_blob)
        self.assertNotIn('qShipping', page_blob)
        self.assertNotIn('mushroomprocess-shipping', page_blob)
        # Ensure TEXT_WIDGETs use FIXED height so they never expand over adjacent buttons
        for w in widgets.values():
            if w['type'] == 'TEXT_WIDGET':
                self.assertEqual(w.get('dynamicHeight'), 'FIXED', w['widgetName'])

    def test_catalog_selector_and_table_layout(self):
        page = next(
            p for p in self.app['pageList']
            if p['publishedPage']['name']
            == 'Inventory - Commerce Mapping'
        )
        for state in ('publishedPage', 'unpublishedPage'):
            widgets = {
                w['widgetName']: w
                for w in page[state]['layouts'][0]['dsl']['children']
            }
            item = widgets['selPubItem']
            self.assertIn('value: ""', item['sourceData'])
            self.assertIn('String(x.id)', item['sourceData'])
            self.assertIn('publishDefault("item")', item['defaultOptionValue'])

            names = (
                'tblCatalogMappings',
                'tblUnmappedSpecs',
                'tblCatalogActivity',
                'tblCatalogRequests',
            )
            for i, name in enumerate(names):
                a = widgets[name]
                for other in names[i + 1:]:
                    b = widgets[other]
                    self.assertTrue(
                        a['bottomRow'] <= b['topRow']
                        or b['bottomRow'] <= a['topRow'],
                        f'{name} overlaps {other}',
                    )

    def test_no_reactive_dependency_misuse_and_manual_queries(self):
        import re
        for name in ('qCatalogList', 'qCatalogDrilldown', 'qCatalogTaxStatus', 'qCatalogAction', 'qCatalogVisibility'):
            action = next(a for a in self.app['actionList'] if a['id'] == f'Inventory - Commerce Mapping_{name}')
            for state in ('unpublishedAction', 'publishedAction'):
                self.assertEqual(action[state]['runBehaviour'], 'MANUAL', name)
        collection = next(c for c in self.app['actionCollectionList']
                          if c['id'] == 'Inventory - Commerce Mapping_CatalogMapping')
        body = collection['publishedCollection']['body']
        for name in ('qCatalogList', 'qCatalogDrilldown', 'qCatalogTaxStatus', 'qCatalogAction', 'qCatalogVisibility'):
            has_run = bool(re.search(rf'\b{name}\.run\b', body))
            has_data = bool(re.search(rf'\b{name}\.data\b', body))
            has_loading = bool(re.search(rf'\b{name}\.isLoading\b', body))
            self.assertFalse(has_run and (has_data or has_loading), f'Reactive misuse for {name}')
        page = next(p for p in self.app['pageList'] if p['publishedPage']['name'] == 'Inventory - Commerce Mapping')
        load_names = [a['name'] for grp in page['publishedPage']['layouts'][0]['layoutOnLoadActions'] for a in grp]
        self.assertEqual(load_names, ['CatalogMapping.loadCatalog'])

    def test_storefront_visibility_controls(self):
        page = next(p for p in self.app['pageList'] if p['publishedPage']['name'] == 'Inventory - Commerce Mapping')
        for state in ('publishedPage', 'unpublishedPage'):
            widgets = {w['widgetName']: w for w in page[state]['layouts'][0]['dsl']['children']}
            select = widgets['selEditVisibility']
            options = json.loads(select['sourceData'])
            self.assertEqual([o['value'] for o in options], ['', 'visible', 'catalog', 'search', 'hidden'])
            self.assertIn('intended_visibility', select['defaultOptionValue'])
            for name, call in (('btnCatSaveVisibility', 'runVisibility("set")'),
                               ('btnCatApplyVisibility', 'runVisibility("request_apply")'),
                               ('btnCatCopyPurchaseLink', 'copyPurchaseLink()')):
                self.assertIn(call, widgets[name]['onClick'])
                self.assertIn({'key': 'isDisabled'}, widgets[name]['dynamicPropertyPathList'])
            self.assertIn('purchase_url', widgets['btnCatCopyPurchaseLink']['isDisabled'])
            self.assertIn('visibilityText()', widgets['txtCatalogVisibility']['text'])
            self.assertIn('chkConfirmVisibility', widgets)
            columns = widgets['tblCatalogMappings']['primaryColumns']
            self.assertIn('visibility_display', columns)
            # Visibility controls sit inside the editor without overlapping their neighbours.
            row = [widgets[n] for n in ('selEditVisibility', 'chkConfirmVisibility', 'btnCatSaveVisibility',
                                        'btnCatApplyVisibility', 'btnCatCopyPurchaseLink')]
            for a, b in zip(row, row[1:]):
                self.assertLessEqual(a['rightColumn'], b['leftColumn'])
            self.assertLessEqual(widgets['txtCatalogVisibility']['bottomRow'], widgets['selEditVisibility']['topRow'])
            self.assertIn('not access control', (ROOT / 'appsmith/catalog_mapping.js').read_text())

    def _widgets(self, state='publishedPage'):
        page = next(p for p in self.app['pageList'] if p['publishedPage']['name'] == 'Inventory - Commerce Mapping')
        return {w['widgetName']: w for w in page[state]['layouts'][0]['dsl']['children']}

    def test_hidden_widgets_never_shift_part_of_a_row(self):
        # Appsmith collapses hidden widgets in view mode and moves only the widgets
        # beneath them; every band holding a conditionally visible widget must be
        # followed by an always-visible full-width anchor so content moves as a whole.
        def hideable(w):
            return isinstance(w.get('isVisible'), str) and '{{' in w['isVisible']
        for state in ('publishedPage', 'unpublishedPage'):
            widgets = sorted(self._widgets(state).values(), key=lambda w: (w['topRow'], w['leftColumn']))
            bands = []
            for w in widgets:
                if bands and w['topRow'] < bands[-1]['bottom']:
                    bands[-1]['members'].append(w)
                    bands[-1]['bottom'] = max(bands[-1]['bottom'], w['bottomRow'])
                else:
                    bands.append({'top': w['topRow'], 'bottom': w['bottomRow'], 'members': [w]})
            for band, following in zip(bands, bands[1:]):
                if not any(hideable(w) for w in band['members']):
                    continue
                anchors = [w for w in following['members'] if not hideable(w) and w['leftColumn'] == 0
                           and w['rightColumn'] == 64 and w['topRow'] == following['top']]
                self.assertTrue(anchors, f"{state}: no full-width anchor after band at row {band['top']} "
                                         f"({[w['widgetName'] for w in band['members']]})")

    def test_no_two_widgets_overlap(self):
        for state in ('publishedPage', 'unpublishedPage'):
            widgets = list(self._widgets(state).values())
            for i, a in enumerate(widgets):
                for b in widgets[i + 1:]:
                    apart = (a['bottomRow'] <= b['topRow'] or b['bottomRow'] <= a['topRow']
                             or a['rightColumn'] <= b['leftColumn'] or b['rightColumn'] <= a['leftColumn'])
                    self.assertTrue(apart, f"{a['widgetName']} overlaps {b['widgetName']}")

    def test_selection_retained_by_mapping_id(self):
        for state in ('publishedPage', 'unpublishedPage'):
            table = self._widgets(state)['tblCatalogMappings']
            self.assertEqual(table['primaryKeyColumn'], 'ecommerce_id')
            self.assertIn('CatalogMapping.selectedRowIndex()', table['defaultSelectedRowIndex'])
            self.assertIn({'key': 'defaultSelectedRowIndex'}, table['dynamicBindingPathList'])
            # The row event hands the clicked ID to the JSObject (event-driven).
            self.assertIn('CatalogMapping.selectMapping(tblCatalogMappings.selectedRow.ecommerce_id)',
                          table['onRowSelected'])
            self.assertIn({'key': 'onRowSelected'}, table['dynamicTriggerPathList'])
            self.assertNotIn({'key': 'onRowSelected'}, table['dynamicBindingPathList'])

    def test_catalog_js_never_reads_mapping_table_selection(self):
        # Reading the table's own selection from the JSObject feeds
        # defaultSelectedRowIndex back into itself (Appsmith: "Cyclic dependency,
        # node was: CatalogMapping.selectedId"). Selection lives in the store only.
        source = graph_model.strip_js((ROOT / 'appsmith/catalog_mapping.js').read_text())
        self.assertNotIn('tblCatalogMappings', source)
        methods = graph_model.js_methods((ROOT / 'appsmith/catalog_mapping.js').read_text())
        self.assertIn('appsmith.store.catalog_selected_id', methods['selectedId'])

    def test_no_cyclic_dependency_on_any_page(self):
        for collection in self.app['actionCollectionList']:
            definition = collection['unpublishedCollection']
            for state in ('unpublishedPage', 'publishedPage'):
                with self.subTest(page=definition['pageId'], state=state):
                    graph, _, _ = graph_model.build_graph(self.app, definition['pageId'], definition['name'], state)
                    self.assertIsNone(graph_model.find_cycle(graph))

    def test_cycle_detector_catches_table_selection_feedback(self):
        # Re-introduce the deployed defect in a copy: the detector must report it.
        app = json.loads(json.dumps(self.app))
        collection = next(c for c in app['actionCollectionList']
                          if c['id'] == f'{CATALOG_PAGE}_CatalogMapping')
        body = collection['unpublishedCollection']['body']
        broken = body.replace(
            "const stored = appsmith.store.catalog_selected_id;",
            "const stored = appsmith.store.catalog_selected_id ?? tblCatalogMappings.selectedRow?.ecommerce_id;", 1)
        self.assertNotEqual(body, broken)
        collection['unpublishedCollection']['body'] = broken
        graph, _, _ = graph_model.build_graph(app, CATALOG_PAGE, 'CatalogMapping')
        cycle = graph_model.find_cycle(graph)
        self.assertIsNotNone(cycle)
        self.assertIn('CatalogMapping.selectedId', cycle)
        self.assertIn('tblCatalogMappings.defaultSelectedRowIndex', cycle)

    def test_data_bindings_never_call_async_functions(self):
        # Appsmith refuses Promises in data fields; async work belongs in events.
        body = (ROOT / 'appsmith/catalog_mapping.js').read_text()
        asynchronous = graph_model.async_methods(body)
        self.assertIn('selectMapping', asynchronous)
        for state in ('publishedPage', 'unpublishedPage'):
            graph, _, methods = graph_model.build_graph(self.app, CATALOG_PAGE, 'CatalogMapping', state)
            for node, deps in graph.items():
                if node.startswith('CatalogMapping.') or '.' not in node or node.endswith('.*'):
                    continue
                reached, todo = set(), list(deps)
                while todo:
                    current = todo.pop()
                    if current in reached:
                        continue
                    reached.add(current)
                    if current.startswith('CatalogMapping.'):
                        todo.extend(graph.get(current, ()))
                called = {r.split('.', 1)[1] for r in reached if r.startswith('CatalogMapping.')}
                self.assertFalse(called & asynchronous, f'{node} evaluates {sorted(called & asynchronous)}')

    def test_catalog_js_has_no_confusing_negation(self):
        # Appsmith lint: "Confusing use of '!'" (JSHint W018).
        self.assertEqual(graph_model.confusing_negations((ROOT / 'appsmith/catalog_mapping.js').read_text()), [])
        self.assertEqual(graph_model.confusing_negations('if (w && !(Number(w) > 0)) bad();'),
                         ['!(Number(w) > 0)'])

    def test_new_product_and_link_workflows_are_separate_and_gated(self):
        for state in ('publishedPage', 'unpublishedPage'):
            w = self._widgets(state)
            calls = {
                'btnCatRetryRequest': 'run("retry_request")',
                'btnCatCancelRequest': 'run("cancel_request")',
                'btnCatLinkExisting': 'run("request_link_verification")',
                'btnCatAbandon': 'run("abandon_draft")',
                'btnCatActivate': 'run("activate")',
                'btnCatCreateDraft': 'run("create_draft")',
            }
            for name, call in calls.items():
                self.assertIn(call, w[name]['onClick'], name)
                self.assertIn('CatalogMapping.issue(', w[name]['isDisabled'], name)
                self.assertIn({'key': 'isDisabled'}, w[name]['dynamicPropertyPathList'], name)
            # Prerequisites and stage are visible text, not only tooltips.
            self.assertIn('stageText()', w['txtCatalogStage']['text'])
            self.assertIn('workflowText()', w['txtCatalogWorkflow']['text'])
            self.assertIn('linkChecklist()', w['txtCatLinkStatus']['text'])
            # The optional identity overrides precede the separate link section.
            self.assertLessEqual(w['inpNewSku']['bottomRow'], w['txtCatLinkStatus']['topRow'])
            self.assertLessEqual(w['txtCatLinkStatus']['bottomRow'], w['inpEditSku']['topRow'])
            self.assertIn('suggested_sku', w['inpNewSku']['placeholderText'])
            options = json.loads(w['selPubStatus']['sourceData'])
            self.assertEqual(options[0], {'label': 'Choose what will be sold', 'value': 'CHOOSE'})
            self.assertEqual(options[1], {'label': 'Products only (no lots)', 'value': ''})
            self.assertTrue(all('lots + matching Products' in o['label'] for o in options[2:]))
            self.assertIn('Abandoned', w['selCatStatusFilter']['sourceData'])
            for name in ('chkConfirmRemoteReviewed', 'chkConfirmSourceKeyWrite', 'chkConfirmAbandon', 'chkAllowDuplicateDraft'):
                self.assertEqual(w[name]['type'], 'CHECKBOX_WIDGET', name)
        js = (ROOT / 'appsmith/catalog_mapping.js').read_text()
        self.assertIn('packet.confirm_source_key_write = Boolean(chkConfirmSourceKeyWrite.isChecked)', js)
        self.assertIn('packet.confirm_remote_reviewed = Boolean(chkConfirmRemoteReviewed.isChecked)', js)


    def test_numeric_inputs_are_normalised_not_trimmed_directly(self):
        # Appsmith Number inputs return numbers; widget text is read only through fieldText().
        js = (ROOT / 'appsmith/catalog_mapping.js').read_text()
        import re
        self.assertEqual(re.findall(r"\b(?:inp|sel)\w+\.text\s*\|\|", js), [])
        self.assertNotRegex(js, r"\.text\)?\.trim\(")
        self.assertIn('fieldText(widget, fallback', js)
        for state in ('publishedPage', 'unpublishedPage'):
            w = self._widgets(state)
            self.assertEqual(w['inpPubPrice']['inputType'], 'NUMBER')
            self.assertEqual(w['inpPubWeight']['inputType'], 'NUMBER')

    def test_item_group_is_an_authoritative_confirmed_dropdown(self):
        for state in ('publishedPage', 'unpublishedPage'):
            w = self._widgets(state)
            self.assertNotIn('inpNewCategory', w)
            sel = w['selPubItemGroup']
            self.assertEqual(sel['type'], 'SELECT_WIDGET')
            self.assertIn('CatalogMapping.itemGroupOptions()', sel['sourceData'])
            self.assertNotIn('selPubItemGroup', sel['defaultOptionValue'])
            self.assertIn('itemGroupText()', w['txtCatItemGroups']['text'])
            self.assertNotIn('btnCatReloadItemGroups', w)
            self.assertIn('requestItemGroupRefresh()', w['btnPubRefreshLists']['onClick'])
            self.assertIn('itemGroupRefreshIssue()', w['btnPubRefreshLists']['isDisabled'])
            self.assertIn('requestFeedbackText()', w['txtCatRequestFeedback']['text'])
            self.assertIn('run("reconcile_local_disable")', w['btnCatClearShutdown']['onClick'])
            self.assertIn('CatalogMapping.issue("reconcile_local_disable")', w['btnCatClearShutdown']['isDisabled'])
            self.assertEqual(w['chkConfirmLocalOnly']['type'], 'CHECKBOX_WIDGET')
        js = (ROOT / 'appsmith/catalog_mapping.js').read_text()
        # Item groups come through the restricted catalog RPC; no ERP endpoint or credential in the browser.
        self.assertIn("action: 'item_groups'", js)
        self.assertNotRegex(js.lower(), r"api/resource|authorization\W?\s*:|bearer |api_key|api_secret")
        self.assertIn('packet.confirm_local_only = Boolean(chkConfirmLocalOnly.isChecked)', js)

    def test_readiness_tracks_publication_and_storefront_links(self):
        for state in ('publishedPage', 'unpublishedPage'):
            w = self._widgets(state)
            # Publication is its own reviewed request, separate from activation.
            for name, act in (('btnCatRequestPublication', 'request_publication'),
                              ('btnCatEditorialCheck', 'request_editorial_check'),
                              ('btnCatCancelPublication', 'cancel_publication')):
                self.assertIn(f'run("{act}")', w[name]['onClick'])
                self.assertIn(f'CatalogMapping.issue("{act}")', w[name]['isDisabled'])
            self.assertIn('publicationText()', w['txtCatalogPublication']['text'])
            self.assertEqual(w['chkConfirmPublication']['type'], 'CHECKBOX_WIDGET')
            self.assertEqual(w['chkConfirmPubRemoteReviewed']['type'], 'CHECKBOX_WIDGET')
            self.assertEqual(w['inpPubReason']['type'], w['inpCatReason']['type'])
            self.assertLessEqual(w['inpPubReason']['bottomRow'], w['btnCatRequestPublication']['topRow'])
            # Advisory items are acknowledged next to the activation controls.
            self.assertIn('advisorySummary()', w['txtCatAdvisories']['text'])
            self.assertEqual(w['chkAckAdvisories']['type'], 'CHECKBOX_WIDGET')
            self.assertLessEqual(w['chkAckAdvisories']['bottomRow'], w['btnCatActivate']['topRow'])
            # The public page is disabled with the reason until publication; drafts get the preview.
            self.assertIn('publicPageIssue()', w['btnLinkWooPublic']['isDisabled'])
            self.assertIn('publicPageIssue()', w['btnLinkWooPublic']['tooltip'])
            self.assertIn('openLink("woo_preview_url")', w['btnLinkWooPreview']['onClick'])
            self.assertIn('previewIssue()', w['btnLinkWooPreview']['isDisabled'])
            for name in ('btnLinkErpItem', 'btnLinkErpContent', 'btnLinkErpMapping', 'btnLinkWooAdmin'):
                self.assertIn('links?.', w[name]['isDisabled'], name)
                self.assertIn('links?.', w[name]['isVisible'], name)
            # Storefront links appear once a Woo product exists; their reasons sit directly below.
            for name in ('btnLinkWooPublic', 'btnLinkWooPreview'):
                self.assertIn('woo_admin_edit_url', w[name]['isVisible'], name)
            self.assertIn('linksReason()', w['txtCatLinksReason']['text'])
            self.assertGreaterEqual(w['txtCatLinksReason']['topRow'], w['btnLinkWooPublic']['bottomRow'])
            self.assertLessEqual(w['txtCatLinksReason']['topRow'] - w['btnLinkWooPublic']['bottomRow'], 2)
        js = (ROOT / 'appsmith/catalog_mapping.js').read_text()
        self.assertIn('r.workflow.map(', js)
        self.assertIn("packet.acknowledged_warnings = chkAckAdvisories.isChecked", js)
        self.assertIn('packet.confirm_publication = Boolean(chkConfirmPublication.isChecked)', js)
        self.assertIn('result.unchanged', js)


    def test_one_product_form_and_family_variations_in_the_standard_view(self):
        removed = ('selEditItem', 'selEditStrain', 'selEditStatus', 'selEditRecipe', 'inpNewTitle', 'selNewItemGroup',
                   'inpNewPrice', 'inpNewCurrency', 'inpNewUom', 'inpNewWeightOz', 'selNewVisibility', 'btnCatRequestNew',
                   'chkConfirmItemGroup', 'btnCatRefreshItemGroups')
        for state in ('publishedPage', 'unpublishedPage'):
            w = self._widgets(state)
            self.assertEqual([name for name in removed if name in w], [])
            self.assertEqual([x['widgetName'] for x in w.values() if x.get('label') == 'Price (USD)'], ['inpPubPrice'])
            for name in ('selPubFamily', 'inpPubValues', 'chkShowFamilies', 'btnFamilySave', 'btnFamilyNewVariation',
                         'selCatProviderFilter'):
                self.assertNotIn('adminView', str(w[name].get('isVisible')), name)
            channel = w['selCatProviderFilter']
            self.assertEqual(channel['defaultOptionValue'], 'ACTIVE')
            self.assertIn('channelOptions()', channel['sourceData'])
            self.assertNotIn('ecwid', json.dumps(channel).lower())
            self.assertIn('selectUnmapped()', w['tblUnmappedSpecs']['onRowSelected'])
            self.assertEqual(w['selLcCategory']['label'], 'Culture Category')
            self.assertIn('lcApplicable()', w['inpLcSyringe']['isVisible'])

    def test_automatic_processing_status_and_controls(self):
        for state in ('publishedPage', 'unpublishedPage'):
            w = self._widgets(state)
            self.assertIn('CatalogMapping.automationText()', w['txtCatalogAutomation']['text'])
            self.assertIn('CatalogMapping.refreshStatus()', w['btnCatRefreshStatus']['onClick'])
            self.assertIn('cancelVisibilityRequest()', w['btnCatCancelVisibility']['onClick'])
            self.assertIn('visibilityCancelIssue()', w['btnCatCancelVisibility']['isDisabled'])
            self.assertEqual(w['chkConfirmVisRemoteReviewed']['type'], 'CHECKBOX_WIDGET')
        js = (ROOT / 'appsmith/catalog_mapping.js').read_text()
        # Polling is bounded, keyed and cleared; it reloads by mapping ID and never runs remote work.
        self.assertIn("setInterval(() => CatalogMapping.autoRefreshTick(), 15000, 'catalogAutoRefresh')", js)
        self.assertIn("clearInterval('catalogAutoRefresh')", js)
        self.assertIn('10 * 60 * 1000', js)
        for action in ('request_item_group_refresh', 'cancel_visibility_request'):
            self.assertIn(f"action: '{action}'", js)
        # No operator text asks for a terminal command.
        self.assertNotRegex(js, r'(?i)catalog request worker|run the worker|--refresh-item-groups|--confirm-live')


    ADMIN_WIDGETS = (
        'btnViewActivity', 'tblCatalogActivity', 'tblCatalogRequests', 'btnCatPause', 'btnCatResume',
        'chkConfirmLocalOnly', 'btnCatClearShutdown', 'txtCatShutdownReason', 'chkAllowDuplicateDraft',
        'chkConfirmAbandon', 'btnCatAbandon', 'btnCatRetryRequest', 'btnCatCancelRequest', 'chkConfirmRemoteReviewed',
        'btnCatCancelPublication', 'chkConfirmPubRemoteReviewed', 'btnCatCancelVisibility', 'chkConfirmVisRemoteReviewed',
    )
    # The ordinary workflow never needs the switch.
    PUBLISH_WIDGETS = (
        'txtPublishTitle', 'txtPublishHeading', 'btnPubNewProduct', 'selPubItem', 'selPubStrain', 'selPubStatus', 'selPubRecipe',
        'inpPubTitle', 'selPubItemGroup', 'inpPubWeight', 'inpPubShort', 'inpPubFull', 'inpPubPrice', 'selPubVisibility', 'selPubTax',
        'btnPubSaveTax', 'btnPubRefreshLists', 'txtPubClassification', 'txtPubReview', 'chkPubApprove', 'chkPubAcknowledge',
        'btnPublishActivate', 'btnPubCancel', 'btnPubCheckAgain', 'txtPubIssue', 'txtPubProgress', 'txtPubReadiness',
        'txtCatAdminHint', 'btnCatShowAdmin',
    )
    # Reviews and confirmations of the individual operations stay beside those operations.
    ADVANCED_REVIEW_WIDGETS = (
        'inpCatReason', 'chkConfirmLiveImpact', 'txtCatAdvisories', 'chkAckAdvisories', 'chkConfirmVisibility',
        'chkConfirmPublication', 'inpPubReason', 'chkConfirmSourceKeyWrite',
        'txtCatalogStage', 'txtCatalogWorkflow', 'txtCatalogState',
    )

    def test_admin_view_switch_is_store_backed_and_persisted(self):
        js = (ROOT / 'appsmith/catalog_mapping.js').read_text()
        for state in ('publishedPage', 'unpublishedPage'):
            chk = self._widgets(state)['chkCatAdminView']
            self.assertEqual(chk['type'], 'CHECKBOX_WIDGET')
            self.assertEqual(chk['label'], 'Advanced Administration')
            self.assertIn('CatalogMapping.adminView()', chk['defaultCheckedState'])
            self.assertIn({'key': 'defaultCheckedState'}, chk['dynamicBindingPathList'])
            self.assertIn('CatalogMapping.setAdminView(chkCatAdminView.isChecked)', chk['onCheckChange'])
            self.assertIn({'key': 'onCheckChange'}, chk['dynamicTriggerPathList'])
            self.assertTrue(chk['isVisible'])
        methods = graph_model.js_methods(js)
        self.assertIn('appsmith.store.catalog_admin_view === true', methods['adminView'])
        # Persisted: storeValue without the "false" (session-only) flag.
        self.assertIn("await storeValue('catalog_admin_view', on === true);", js)
        self.assertIn('storeValue(', methods['setAdminView'])
        self.assertIn('PRESENTATION ONLY', js)

    def test_publish_section_is_one_action_with_dynamic_classifications(self):
        js = (ROOT / 'appsmith/catalog_mapping.js').read_text()
        for state in ('publishedPage', 'unpublishedPage'):
            w = self._widgets(state)
            self.assertLess(w['txtPublishTitle']['topRow'], w['txtAdvancedTitle']['topRow'])
            self.assertIn('CatalogMapping.publishAndActivate()', w['btnPublishActivate']['onClick'])
            self.assertIn('!!CatalogMapping.publishIssue()', w['btnPublishActivate']['isDisabled'])
            self.assertEqual(w['selPubTax']['type'], 'SELECT_WIDGET')
            self.assertIn('CatalogMapping.taxOptions()', w['selPubTax']['sourceData'])
            self.assertIn('CatalogMapping.saveClassification()', w['btnPubSaveTax']['onClick'])
            for name in ('inpPubShort', 'inpPubFull'):
                self.assertEqual(w[name]['inputType'], 'MULTI_LINE_TEXT')
            # Every widget below the Advanced Administration title needs the switch.
            for widget in w.values():
                if widget['topRow'] > w['txtAdvancedTitle']['topRow'] and not widget['widgetName'].startswith('spcCatBand'):
                    self.assertIn('CatalogMapping.adminView()', str(widget['isVisible']), widget['widgetName'])
        # The choices come from ERPNext only.
        self.assertNotRegex(js, r"cultivation_supply', *label|Labeled dietary supplement|labeled_dietary")
        self.assertIn("action: 'save_classification'", js)

    def test_admin_controls_follow_the_switch_and_safeguards_do_not(self):
        for state in ('publishedPage', 'unpublishedPage'):
            w = self._widgets(state)
            for name in self.ADMIN_WIDGETS + self.ADVANCED_REVIEW_WIDGETS:
                visible = w[name]['isVisible']
                self.assertIsInstance(visible, str, name)
                self.assertTrue(visible.startswith('{{ CatalogMapping.adminView()'), f'{name}: {visible}')
                self.assertIn({'key': 'isVisible'}, w[name]['dynamicBindingPathList'], name)
                self.assertIn({'key': 'isVisible'}, w[name]['dynamicPropertyPathList'], name)
            for name in self.PUBLISH_WIDGETS:
                self.assertNotIn('adminView', str(w[name].get('isVisible')), name)
            # Hidden is presentation only: admin buttons keep their prerequisite checks.
            for name, act in (('btnCatClearShutdown', 'reconcile_local_disable'), ('btnCatAbandon', 'abandon_draft'),
                              ('btnCatRetryRequest', 'retry_request'), ('btnCatCancelRequest', 'cancel_request'),
                              ('btnCatPause', 'pause_sync'), ('btnCatResume', 'resume_sync'),
                              ('btnCatCancelPublication', 'cancel_publication')):
                self.assertIn(f'CatalogMapping.issue("{act}")', w[name]['isDisabled'], name)
            self.assertIn('visibilityCancelIssue()', w['btnCatCancelVisibility']['isDisabled'])
            # The hint and its reveal button appear only when a hidden operation is needed.
            self.assertIn('!!CatalogMapping.adminHint()', w['txtCatAdminHint']['isVisible'])
            self.assertIn('CatalogMapping.revealAdmin()', w['btnCatShowAdmin']['onClick'])
            self.assertIn('!!CatalogMapping.adminHint()', w['btnCatShowAdmin']['isVisible'])

    def test_inapplicable_buttons_are_hidden_and_reasons_sit_beside_their_group(self):
        groups = {
            'txtCatLifecycleReason': ('lifecycle', ('btnCatActivate', 'btnCatPause', 'btnCatResume', 'btnCatDisable', 'btnCatReenable')),
            'txtCatShutdownReason': ('shutdown', ('btnCatClearShutdown',)),
            'txtCatDraftReason': ('draft', ('btnCatPreview', 'btnCatCreateDraft', 'btnCatUpdateDraft', 'btnCatAbandon')),
            'txtCatRequestReason': ('request', ('btnCatRetryRequest', 'btnCatCancelRequest')),
            'txtCatLinkReason': ('link', ('btnCatLinkExisting',)),
            'txtCatVisibilityReason': ('visibility', ('btnCatSaveVisibility', 'btnCatApplyVisibility', 'btnCatCancelVisibility')),
            'txtCatPublicationReason': ('publication', ('btnCatRequestPublication', 'btnCatEditorialCheck', 'btnCatCancelPublication')),
        }
        for state in ('publishedPage', 'unpublishedPage'):
            w = self._widgets(state)
            for reason, (group, buttons) in groups.items():
                self.assertIn(f'CatalogMapping.groupReason("{group}")', w[reason]['text'], reason)
                self.assertIn(f'!!CatalogMapping.groupReason("{group}")', w[reason]['isVisible'], reason)
                # Adjacent: on the same rows as one of its buttons, or directly below the group.
                # A one-row layout spacer (spcCatBand*, see anchor_hidden_bands) may sit between them.
                spacer_rows = {x['topRow'] for name, x in w.items() if name.startswith('spcCatBand')}
                def below_gap(b):
                    gap = w[reason]['topRow'] - w[b]['bottomRow'] - 1
                    return gap - 1 if gap >= 1 and (w[b]['bottomRow'] in spacer_rows or w[b]['bottomRow'] + 1 in spacer_rows) else gap
                gap = min(abs(below_gap(b)) if w[reason]['topRow'] > w[b]['topRow']
                          else abs(w[reason]['topRow'] - w[b]['topRow']) for b in buttons)
                self.assertLessEqual(gap, 1, f'{reason} is not beside its buttons')
                for b in buttons:
                    self.assertIn('CatalogMapping.relevant(', w[b]['isVisible'], b)

    def test_bound_text_scrolls_instead_of_clipping(self):
        for state in ('publishedPage', 'unpublishedPage'):
            for w in self._widgets(state).values():
                if w['type'] == 'TEXT_WIDGET' and '{{' in str(w.get('text')):
                    self.assertEqual(w.get('overflow'), 'SCROLL', w['widgetName'])
                    self.assertGreaterEqual(w['bottomRow'] - w['topRow'], 4, w['widgetName'])

    def test_renderer_is_idempotent(self):
        once = renderer.render_catalog_mapping(self.app)
        twice = renderer.render_catalog_mapping(once)
        self.assertEqual(json.dumps(once, sort_keys=True), json.dumps(twice, sort_keys=True))

    def test_every_action_refreshes_after_success_and_failure(self):
        methods = graph_model.js_methods((ROOT / 'appsmith/catalog_mapping.js').read_text())
        for name in ('run', 'submit', 'runVisibility', 'cancelVisibilityRequest'):
            body = methods[name]
            catch = body[body.rindex('catch (error)'):]
            self.assertIn('this.refreshAfterAction()', body[:body.rindex('catch (error)')], name)
            self.assertIn('this.refreshAfterAction()', catch, name)
        refresh_groups = methods['requestItemGroupRefresh']
        self.assertIn('this.loadItemGroups()', refresh_groups[refresh_groups.rindex('catch (error)'):])

if __name__ == '__main__':
    unittest.main()
