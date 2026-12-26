"""Contract tests for the Harvest page in the canonical Appsmith export (#102)."""
import json
from pathlib import Path
import re
import sys
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
import render_harvest_page as renderer
sys.path.insert(0, str(ROOT / 'scripts/tests'))
import appsmith_graph as graph_model

PAGE = 'Harvest'
STATES = ('unpublishedPage', 'publishedPage')


def widgets(root):
    yield root
    for child in root.get('children', []):
        yield from widgets(child)


class HarvestAppsmithTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = json.loads((ROOT / 'appsmith/MushroomProcess.json').read_text())
        cls.page = next(p for p in cls.app['pageList'] if p['unpublishedPage']['name'] == PAGE)

    def page_widgets(self, state='publishedPage'):
        return {w['widgetName']: w for w in widgets(self.page[state]['layouts'][0]['dsl'])}

    def test_renderer_is_deterministic_and_matches_canonical_export(self):
        rerendered = renderer.render_harvest_page(self.app)
        self.assertEqual(
            json.dumps(self.app, indent=2, ensure_ascii=False),
            json.dumps(rerendered, indent=2, ensure_ascii=False),
        )

    def test_stable_page_and_collection_identities_preserved(self):
        for state in STATES:
            self.assertEqual(self.page[state]['name'], 'Harvest')
            self.assertEqual(self.page[state]['slug'], 'harvest')
        collection = next(c for c in self.app['actionCollectionList'] if c['id'] == 'Harvest_LotsHarvest')
        source = (ROOT / 'appsmith/harvest_lots.js').read_text()
        for state in ('unpublishedCollection', 'publishedCollection'):
            self.assertEqual(collection[state]['body'], source)

    def test_multi_select_enabled_and_no_implicit_first_row_fallback(self):
        for state in STATES:
            w = self.page_widgets(state)
            tbl = w['tblLots']
            self.assertTrue(tbl['multiRowSelection'])
            self.assertEqual(tbl['defaultSelectedRowIndices'], [])
            self.assertEqual(tbl['primaryColumnId'], 'nocopk')
            self.assertIn('LotsHarvest.filteredLots()', tbl['tableData'])
            self.assertIn('LotsHarvest.onSelectionChanged()', tbl['onRowSelected'])
            self.assertIn('!LotsHarvest.canSubmitHarvest()', w['btnSubmitHarvestLot']['isDisabled'])
            self.assertIn('LotsHarvest.previewSummary()', w['txtHarvestPreview']['text'])

    def test_harvest_queries_use_prepared_batch_and_preview_rpcs(self):
        actions = {a['id']: a for a in self.app['actionList']}
        for action_id, expected_sql in (
            ('Harvest_qHarvestFlushNo', 'public.mp_lots_harvest_preview('),
            ('Harvest_qHarvestLot', 'public.mp_lots_harvest_create_tray_products_batch(CAST({{ this.params.payload }} AS jsonb)'),
        ):
            for state in ('unpublishedAction', 'publishedAction'):
                defn = actions[action_id][state]
                self.assertEqual(defn['runBehaviour'], 'MANUAL')
                self.assertEqual(defn['datasource']['name'], 'mushroomprocess-postgres')
                self.assertEqual(defn['actionConfiguration']['pluginSpecifiedTemplates'], [{'value': True}])
                self.assertIn(expected_sql, defn['actionConfiguration']['body'])

    def test_no_widget_overlap_on_harvest_page(self):
        for state in STATES:
            root = self.page[state]['layouts'][0]['dsl']
            children = [
                w for w in root['children']
                if w.get('type') != 'MODAL_WIDGET' and w['widgetName'] != 'navMainNavigation'
            ]
            for i, a in enumerate(children):
                for b in children[i + 1:]:
                    apart = (
                        a['bottomRow'] <= b['topRow']
                        or b['bottomRow'] <= a['topRow']
                        or a['rightColumn'] <= b['leftColumn']
                        or b['rightColumn'] <= a['leftColumn']
                    )
                    self.assertTrue(apart, f"{state}: {a['widgetName']} overlaps {b['widgetName']}")

    def test_event_handlers_are_not_data_bindings(self):
        for state in STATES:
            for widget in self.page_widgets(state).values():
                bound = {e['key'] for e in widget.get('dynamicBindingPathList', [])}
                triggers = {e['key'] for e in widget.get('dynamicTriggerPathList', [])}
                handlers = {k for k in bound if k.split('.')[-1] in renderer.TRIGGERS}
                self.assertEqual(handlers - triggers, set(), (state, widget['widgetName']))

    def test_no_cycles_no_async_bindings_and_no_confusing_negations(self):
        source = (ROOT / 'appsmith/harvest_lots.js').read_text()
        self.assertEqual(graph_model.confusing_negations(source), [])
        # Keep the Harvest JSObject graph strictly one-way (QrScanContext -> LotsHarvest);
        # mutual references between JSObjects crash Appsmith's evalWorker with CYCLICAL_DEPENDENCY_ERROR.
        self.assertNotRegex(
            source,
            r'\bQrScanContext\b',
            'LotsHarvest must not reference QrScanContext directly (causes Appsmith evalWorker cycle)',
        )
        asynchronous = graph_model.async_methods(source)
        self.assertIn('harvestSelectedLot', asynchronous)
        for state in STATES:
            graph, _, _ = graph_model.build_graph(self.app, PAGE, 'LotsHarvest', state)
            self.assertIsNone(graph_model.find_cycle(graph))
            for node, deps in graph.items():
                if node.startswith('LotsHarvest.') or node.endswith('.*') or '.' not in node:
                    continue
                reached, todo = set(), list(deps)
                while todo:
                    current = todo.pop()
                    if current not in reached:
                        reached.add(current)
                        if current.startswith('LotsHarvest.'):
                            todo.extend(graph.get(current, ()))
                called = {r.split('.', 1)[1] for r in reached if r.startswith('LotsHarvest.')}
                self.assertFalse(called & asynchronous, f'{state} {node}: {sorted(called & asynchronous)}')

    def test_every_widget_and_query_reference_resolves(self):
        actions = {
            a['unpublishedAction']['name']
            for a in self.app['actionList']
            if a['unpublishedAction'].get('pageId') == PAGE
        }
        source = (ROOT / 'appsmith/harvest_lots.js').read_text()
        for state in STATES:
            names = set(self.page_widgets(state)) | actions | {'LotsHarvest'}
            for ref in set(re.findall(r'\b((?:q|sel|inp|chk|txt|tbl|btn|dp|modal)[A-Z]\w*)\b', source)):
                self.assertIn(ref, names, f'harvest_lots.js references missing {ref}')
            for w in self.page_widgets(state).values():
                for entry in w.get('dynamicBindingPathList', []) + w.get('dynamicTriggerPathList', []):
                    val = w.get(entry['key'])
                    if isinstance(val, str):
                        for ref in re.findall(r'\b((?:q|sel|inp|chk|txt|tbl|btn|dp|modal)[A-Z]\w*)\b', val):
                            self.assertIn(ref, names, f'{w["widgetName"]}.{entry["key"]} references {ref}')


if __name__ == '__main__':
    unittest.main()
