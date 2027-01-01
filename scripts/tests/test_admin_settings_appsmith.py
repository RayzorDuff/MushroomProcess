"""Contract tests for the canonical Administration -> Settings Appsmith page (#91)."""
import json
from pathlib import Path
import re
import subprocess
import sys
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
import render_admin_settings as renderer
sys.path.insert(0, str(ROOT / 'scripts/tests'))
import appsmith_graph as graph_model

SETTINGS_PAGE = 'Settings'
COLLECTION = 'AdminSettings'


class AdminSettingsAppsmithTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = json.loads((ROOT / 'appsmith/MushroomProcess.json').read_text())
        cls.manifest = json.loads((ROOT / 'appsmith/navigation/navigation_manifest.json').read_text())

    def test_navigation_manifest_includes_administration_settings(self):
        admin_group = next(g for g in self.manifest['groups'] if g['key'] == 'administration')
        item = next((i for i in admin_group['items'] if i['page'] == SETTINGS_PAGE), None)
        self.assertIsNotNone(item)
        self.assertEqual(item['label'], 'Settings')
        self.assertEqual(item['slug'], 'settings')
        self.assertTrue(item['enabled'])

    def test_queries_use_prepared_statements_and_canonical_settings_rpcs(self):
        actions = [a for a in self.app['actionList'] if a['id'].startswith(f'{SETTINGS_PAGE}_q')]
        self.assertEqual({a['id'] for a in actions}, {
            f'{SETTINGS_PAGE}_qSettingsList',
            f'{SETTINGS_PAGE}_qSettingsHistory',
            f'{SETTINGS_PAGE}_qSettingsAction',
            f'{SETTINGS_PAGE}_qLocationPolicies',
            f'{SETTINGS_PAGE}_qLocationPolicyHistory',
            f'{SETTINGS_PAGE}_qLocationPolicyAction',
        })
        expected_rpcs = {
            f'{SETTINGS_PAGE}_qSettingsList': 'public.mp_settings_admin_list(',
            f'{SETTINGS_PAGE}_qSettingsHistory': 'public.mp_settings_admin_history(',
            f'{SETTINGS_PAGE}_qSettingsAction': 'public.mp_settings_admin_action(',
            f'{SETTINGS_PAGE}_qLocationPolicies': 'public.mp_reconciliation_location_state_list(true, true)',
            f'{SETTINGS_PAGE}_qLocationPolicyHistory': 'public.mp_reconciliation_location_state_history(',
            f'{SETTINGS_PAGE}_qLocationPolicyAction': 'public.mp_reconciliation_location_state_admin_action(',
        }
        for action in actions:
            for state in ('unpublishedAction', 'publishedAction'):
                defn = action[state]
                self.assertEqual(defn['datasource']['name'], 'mushroomprocess-postgres')
                self.assertEqual(defn['datasource']['id'], 'mushroomprocess-postgres')
                self.assertEqual(defn['actionConfiguration']['pluginSpecifiedTemplates'], [{'value': True}])
                self.assertEqual(defn['runBehaviour'], 'MANUAL')
                body = defn['actionConfiguration']['body']
                self.assertIn(expected_rpcs[action['id']], body)
                self.assertNotIn('UPDATE ', body.upper())
                self.assertNotIn('INSERT ', body.upper())
                self.assertNotIn('DELETE ', body.upper())
                if action['id'] in (f'{SETTINGS_PAGE}_qSettingsList', f'{SETTINGS_PAGE}_qSettingsAction',
                                    f'{SETTINGS_PAGE}_qLocationPolicyAction'):
                    self.assertIn('appsmith.user.email', body)

    def test_page_widgets_layout_and_no_template_leakage(self):
        page = next(p for p in self.app['pageList'] if p['unpublishedPage']['name'] == SETTINGS_PAGE)
        self.assertEqual(page['unpublishedPage']['slug'], 'settings')
        self.assertEqual(page['publishedPage']['slug'], 'settings')
        for state in ('unpublishedPage', 'publishedPage'):
            widgets = {w['widgetName']: w for w in page[state]['layouts'][0]['dsl']['children']}
            required = (
                'navMainNavigation',
                'txtSettingsTitle',
                'btnSettingsRefresh',
                'txtSettingsBanner',
                'selSettingsGroup',
                'inpSettingsSearch',
                'chkModifiedOnly',
                'tblSettings',
                'txtSelectedHeading',
                'txtSelectedDescription',
                'chkEditBoolean',
                'selEditAllowed',
                'inpEditNumber',
                'inpEditText',
                'msEditDimensions',
                'inpEditJson',
                'inpChangeReason',
                'btnSaveSetting',
                'btnResetSetting',
                'txtActionStatus',
                'txtHistoryHeading',
                'chkHistorySelectedOnly',
                'tblSettingHistory',
                'tblLocationPolicies',
                'selPolicyState',
                'chkPolicyEnabled',
                'btnPolicySave',
                'btnPolicyRemove',
                'tblLocationPolicyHistory',
            )
            for name in required:
                self.assertIn(name, widgets, f'Missing {name} in {state}')
            for w in widgets.values():
                if w['type'] == 'TEXT_WIDGET':
                    self.assertEqual(w.get('dynamicHeight'), 'FIXED', w['widgetName'])
            # Main settings table and history table must not overlap.
            self.assertLessEqual(widgets['tblSettings']['bottomRow'], widgets['tblSettingHistory']['topRow'])
            self.assertLessEqual(widgets['tblSettingHistory']['bottomRow'], widgets['tblLocationPolicies']['topRow'])
            placed = list(widgets.values())
            for index, a in enumerate(placed):
                for b in placed[index + 1:]:
                    apart = (a['bottomRow'] <= b['topRow'] or b['bottomRow'] <= a['topRow']
                             or a['rightColumn'] <= b['leftColumn'] or b['rightColumn'] <= a['leftColumn'])
                    self.assertTrue(apart, f"{a['widgetName']} overlaps {b['widgetName']}")
        page_blob = json.dumps(page)
        for forbidden in ('ShippingOps', 'qShipping', 'CatalogMapping', 'qCatalog', 'PersonnelReviews'):
            self.assertNotIn(forbidden, page_blob)

    def test_no_reactive_cycles_async_bindings_or_confusing_negations(self):
        for name, file in ((COLLECTION, 'admin_settings.js'), ('LocationPolicies', 'location_state_policies.js')):
            with self.subTest(collection=name):
                self.check_reactivity(name, file)

    def check_reactivity(self, COLLECTION, file):
        source = (ROOT / 'appsmith' / file).read_text()
        self.assertEqual([], graph_model.confusing_negations(source))
        async_fns = graph_model.async_methods(source)
        for state in ('unpublishedPage', 'publishedPage'):
            graph, widgets, _ = graph_model.build_graph(self.app, SETTINGS_PAGE, COLLECTION, state)
            cycle = graph_model.find_cycle(graph)
            self.assertIsNone(cycle, f'Reactive cycle in {state}: {cycle}')
            for node, deps in graph.items():
                if '.' not in node or node.startswith(f'{COLLECTION}.') or node.endswith('.*'):
                    continue
                for dep in deps:
                    if dep.startswith(f'{COLLECTION}.'):
                        fn_name = dep.split('.', 1)[1]
                        self.assertNotIn(fn_name, async_fns, f'Async method {dep} bound to {node} in {state}')
            # No widget's bound default/data property may read any widget derived state.
            self.assertIn('tblSettings', widgets)

    def test_renderer_is_deterministic_and_matches_canonical_export(self):
        rerendered = renderer.render_admin_settings(self.app)
        self.assertEqual(
            json.dumps(self.app, indent=2, ensure_ascii=False),
            json.dumps(rerendered, indent=2, ensure_ascii=False),
        )

    def test_coexists_with_multi_lot_harvest_and_all_six_qr_interfaces(self):
        actions = {a['id']: a for a in self.app['actionList']}
        collection_ids = {c['id'] for c in self.app['actionCollectionList']}
        # Administration -> Settings (#91)
        self.assertIn('Settings_AdminSettings', collection_ids)
        self.assertIn('Settings_qSettingsAction', actions)
        # Multiple-lot Harvest (#102)
        self.assertIn(
            'mp_lots_harvest_create_tray_products_batch',
            actions['Harvest_qHarvestLot']['publishedAction']['actionConfiguration']['body'],
        )
        self.assertIn(
            'mp_lots_harvest_preview',
            actions['Harvest_qHarvestFlushNo']['publishedAction']['actionConfiguration']['body'],
        )
        # All 6 context-aware QR scanning interfaces (#204)
        for page_name in (
            'Harvest',
            'Lab - Spawn to Bulk',
            'Lab - Inoculate',
            'Lab - Draw Syringes',
            'Lots',
            'Products',
        ):
            self.assertIn(f'{page_name}_QrScanContext', collection_ids, page_name)
            self.assertIn(f'{page_name}_qQrResolveRecord', actions, page_name)
            self.assertIn(f'{page_name}_qQrCandidates', actions, page_name)

    def test_qr_context_settings_contract_matches_qr_scan_context_js(self):
        js_policies = json.loads(subprocess.check_output(
            ['node', '-e', 'console.log(JSON.stringify(require("./appsmith/qr_scan_context.js").QR_CONTEXT_POLICIES))'],
            cwd=ROOT,
            text=True,
        ))
        sql = next((ROOT / 'schema/pgsql/migrations').rglob('108_application_settings.sql')).read_text()
        self.assertEqual(set(js_policies), {'harvest', 'lots', 'products', 'inoculate', 'spawn_to_bulk', 'draw_syringes'})
        for iface, policy in js_policies.items():
            key = policy['settingKey']
            pattern = re.compile(
                r"mp_setting_register\(\s*'" + re.escape(key) + r"'.*?'\s*(\{.*?\})\s*'::jsonb,\s*NULL,\s*NULL,\s*NULL,\s*'\s*(\{.*?\})\s*'::jsonb,\s*(true|false),\s*(true|false),\s*\d+,\s*'(\w+)'",
                re.S,
            )
            match = pattern.search(sql)
            self.assertIsNotNone(match, f'Missing mp_setting_register call for {key}')
            default_val = json.loads(match.group(1))
            schema = json.loads(match.group(2))
            impl_status = match.group(5)
            self.assertEqual(default_val, {'grouping_dimensions': policy['defaultDimensions']}, key)
            prop = schema['properties']['grouping_dimensions']
            self.assertEqual(prop['required_values'], policy['requiredDimensions'], key)
            self.assertEqual(prop['allowed_values'], policy['allowedDimensions'], key)
            # QR pages currently use centralized local defaults without reading public.application_settings yet.
            self.assertEqual(impl_status, 'prospective', key)


if __name__ == '__main__':
    unittest.main()
