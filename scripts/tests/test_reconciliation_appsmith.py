"""Contract tests for #208 Lifecycle State Reconciliation across Inventory - Reconcile and Harvest."""
import json
from pathlib import Path
import re
import sys
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
import render_reconciliation_page as recon_renderer
sys.path.insert(0, str(ROOT / 'scripts/tests'))
import appsmith_graph as graph_model

RECON_PAGE = 'Inventory - Reconcile'
HARVEST_PAGE = 'Harvest'
STATES = ('unpublishedPage', 'publishedPage')


def widgets(root):
    yield root
    for child in root.get('children', []) or []:
        yield from widgets(child)


class LifecycleStateReconciliationAppsmithTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = json.loads((ROOT / 'appsmith/MushroomProcess.json').read_text())
        cls.pages = {p['unpublishedPage']['name']: p for p in cls.app['pageList']}
        cls.actions = {a['id']: a for a in cls.app['actionList']}
        cls.collections = {c['id']: c for c in cls.app['actionCollectionList']}

    def page_widgets(self, page_name, state='publishedPage'):
        return {w['widgetName']: w for w in widgets(self.pages[page_name][state]['layouts'][0]['dsl'])}

    def test_reconciliation_renderer_is_deterministic_and_matches_export(self):
        rerendered = recon_renderer.render_reconciliation_page(self.app)
        self.assertEqual(
            json.dumps(self.app, indent=2, ensure_ascii=False),
            json.dumps(rerendered, indent=2, ensure_ascii=False),
        )

    def test_inventory_reconcile_collection_and_identities_synchronized(self):
        col = self.collections['Inventory - Reconcile_InventoryReconcile']
        source = (ROOT / 'appsmith/inventory_reconcile.js').read_text()
        for state in ('unpublishedCollection', 'publishedCollection'):
            self.assertEqual(col[state]['body'], source)
            self.assertEqual(col[state]['name'], 'InventoryReconcile')
            self.assertEqual(col[state]['pageId'], RECON_PAGE)

    def test_shared_state_correction_modal_present_on_both_pages(self):
        for page_name, controller in (
            (RECON_PAGE, 'InventoryReconcile'),
            (HARVEST_PAGE, 'LotsHarvest'),
        ):
            for state in STATES:
                w = self.page_widgets(page_name, state)
                self.assertIn('modalStateCorrection', w)
                self.assertEqual(w['modalStateCorrection']['type'], 'MODAL_WIDGET')
                self.assertIn(f'{controller}.stateCorrectionPrompt()', w['txtStateCorrectionPrompt']['text'])
                self.assertIn(f'{controller}.stateCorrectionDetails()', w['txtStateCorrectionDetails']['text'])
                self.assertIn(f'{controller}.stateCorrectionError()', w['txtStateCorrectionError']['text'])
                self.assertIn(f'{controller}.confirmStateCorrection()', w['btnStateCorrectionConfirm']['onClick'])
                self.assertIn(f'{controller}.declineStateCorrection()', w['btnStateCorrectionDecline']['onClick'])
                self.assertIn(f'{controller}.canConfirmStateCorrection()', w['btnStateCorrectionConfirm']['isDisabled'])

    def test_prepared_queries_use_canonical_migration_110_rpcs(self):
        expected = {
            f'{RECON_PAGE}_qReconLocationPolicy': 'public.mp_reconciliation_location_state_get(',
            f'{RECON_PAGE}_qReconEvaluateLotState': "public.mp_lot_evaluate_state_discrepancy(",
            f'{RECON_PAGE}_qReconCorrectLotState': 'public.mp_lot_correct_lifecycle_state(',
            f'{HARVEST_PAGE}_qHarvestEvaluateLotState': "public.mp_lot_evaluate_state_discrepancy(",
            f'{HARVEST_PAGE}_qHarvestCorrectLotState': 'public.mp_lot_correct_lifecycle_state(',
        }
        for action_id, needle in expected.items():
            self.assertIn(action_id, self.actions)
            for state in ('unpublishedAction', 'publishedAction'):
                defn = self.actions[action_id][state]
                self.assertEqual(defn['runBehaviour'], 'MANUAL')
                self.assertEqual(defn['datasource']['name'], 'mushroomprocess-postgres')
                self.assertEqual(defn['actionConfiguration']['pluginSpecifiedTemplates'], [{'value': True}])
                self.assertIn(needle, defn['actionConfiguration']['body'])

    def test_found_table_exposes_state_discrepancy_column(self):
        for state in STATES:
            tbl = self.page_widgets(RECON_PAGE, state)['tblReconFoundProducts']
            self.assertIn('state_discrepancy', tbl['primaryColumns'])
            self.assertIn('state_discrepancy', tbl['columnOrder'])

    def test_reconciliation_no_cycles_no_async_bindings_no_confusing_negations(self):
        source = (ROOT / 'appsmith/inventory_reconcile.js').read_text()
        self.assertEqual(graph_model.confusing_negations(source), [])
        asynchronous = graph_model.async_methods(source)
        self.assertIn('confirmStateCorrection', asynchronous)
        self.assertIn('declineStateCorrection', asynchronous)
        for state in STATES:
            graph, _, _ = graph_model.build_graph(self.app, RECON_PAGE, 'InventoryReconcile', state)
            self.assertIsNone(graph_model.find_cycle(graph))
            for node, deps in graph.items():
                if node.startswith('InventoryReconcile.') or node.endswith('.*') or '.' not in node:
                    continue
                reached, todo = set(), list(deps)
                while todo:
                    current = todo.pop()
                    if current not in reached:
                        reached.add(current)
                        if current.startswith('InventoryReconcile.'):
                            todo.extend(graph.get(current, ()))
                called = {r.split('.', 1)[1] for r in reached if r.startswith('InventoryReconcile.')}
                self.assertFalse(called & asynchronous, f'{state} {node}: {sorted(called & asynchronous)}')

    def test_every_reconciliation_reference_resolves(self):
        actions = {
            a['unpublishedAction']['name']
            for a in self.app['actionList']
            if a['unpublishedAction'].get('pageId') == RECON_PAGE
        }
        source = (ROOT / 'appsmith/inventory_reconcile.js').read_text()
        for state in STATES:
            names = set(self.page_widgets(RECON_PAGE, state)) | actions | {'InventoryReconcile'}
            for ref in set(re.findall(r'\b((?:q|sel|inp|chk|txt|tbl|btn|scn|dp|modal)[A-Z]\w*)\b', source)):
                self.assertIn(ref, names, f'inventory_reconcile.js references missing {ref}')


if __name__ == '__main__':
    unittest.main()
