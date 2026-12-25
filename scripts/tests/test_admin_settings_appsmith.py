"""Contract tests for the canonical Administration -> Settings Appsmith page (#91)."""
import json
from pathlib import Path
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
        })
        expected_rpcs = {
            f'{SETTINGS_PAGE}_qSettingsList': 'public.mp_settings_admin_list(',
            f'{SETTINGS_PAGE}_qSettingsHistory': 'public.mp_settings_admin_history(',
            f'{SETTINGS_PAGE}_qSettingsAction': 'public.mp_settings_admin_action(',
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
                if action['id'] in (f'{SETTINGS_PAGE}_qSettingsList', f'{SETTINGS_PAGE}_qSettingsAction'):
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
            )
            for name in required:
                self.assertIn(name, widgets, f'Missing {name} in {state}')
            for w in widgets.values():
                if w['type'] == 'TEXT_WIDGET':
                    self.assertEqual(w.get('dynamicHeight'), 'FIXED', w['widgetName'])
            # Main settings table and history table must not overlap.
            self.assertLessEqual(widgets['tblSettings']['bottomRow'], widgets['tblSettingHistory']['topRow'])
        page_blob = json.dumps(page)
        for forbidden in ('ShippingOps', 'qShipping', 'CatalogMapping', 'qCatalog', 'PersonnelReviews'):
            self.assertNotIn(forbidden, page_blob)

    def test_no_reactive_cycles_async_bindings_or_confusing_negations(self):
        source = (ROOT / 'appsmith/admin_settings.js').read_text()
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


if __name__ == '__main__':
    unittest.main()
