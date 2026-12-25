"""Contract tests for context-aware QR scanning across all 6 production pages (#204)."""
import json
from pathlib import Path
import re
import sys
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
import render_qr_scanning as renderer
sys.path.insert(0, str(ROOT / 'scripts/tests'))
import appsmith_graph as graph_model

PAGES = tuple(renderer.PAGE_SPECS.keys())
STATES = ('unpublishedPage', 'publishedPage')


def widgets(root):
    yield root
    for child in root.get('children', []) or []:
        yield from widgets(child)


class QrScanningAppsmithTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = json.loads((ROOT / 'appsmith/MushroomProcess.json').read_text())
        cls.pages = {p['unpublishedPage']['name']: p for p in cls.app['pageList']}

    def page_widgets(self, name, state='publishedPage'):
        return {w['widgetName']: w for w in widgets(self.pages[name][state]['layouts'][0]['dsl'])}

    def test_renderer_is_deterministic_and_matches_canonical_export(self):
        rerendered = renderer.render_qr_scanning(self.app)
        self.assertEqual(
            json.dumps(self.app, indent=2, ensure_ascii=False),
            json.dumps(rerendered, indent=2, ensure_ascii=False),
        )

    def test_all_six_pages_have_synchronized_qr_widgets_queries_and_collection(self):
        actions = {a['id']: a for a in self.app['actionList']}
        collections = {c['id']: c for c in self.app['actionCollectionList']}
        for page_name, spec in renderer.PAGE_SPECS.items():
            for state in STATES:
                w = self.page_widgets(page_name, state)
                self.assertEqual(w['scnQrScan']['type'], 'CODE_SCANNER_WIDGET')
                self.assertEqual(w['scnQrScan']['scannerLayout'], 'CLICK_TO_SCAN')
                self.assertIn('QrScanContext.onCodeDetected', w['scnQrScan']['onCodeDetected'])
                self.assertIn('QrScanContext.lookupManual()', w['inpQrCode']['onSubmit'])
                self.assertIn('QrScanContext.lookupManual()', w['btnQrLookup']['onClick'])
                self.assertIn('QrScanContext.clearContext()', w['btnQrClear']['onClick'])
                self.assertIn('!QrScanContext.isActive()', w['btnQrClear']['isDisabled'])
                self.assertIn('QrScanContext.statusText()', w['txtQrContext']['text'])

            for qname in ('qQrResolveRecord', 'qQrCandidates'):
                aid = f'{page_name}_{qname}'
                self.assertIn(aid, actions)
                for astate in ('unpublishedAction', 'publishedAction'):
                    defn = actions[aid][astate]
                    self.assertEqual(defn['runBehaviour'], 'MANUAL')
                    self.assertEqual(defn['datasource']['name'], 'mushroomprocess-postgres')
                    self.assertEqual(defn['actionConfiguration']['pluginSpecifiedTemplates'], [{'value': True}])
                body = actions[aid]['publishedAction']['actionConfiguration']['body']
                self.assertIn('LIMIT', body)
                self.assertIn('WHERE', body)
                self.assertLess(body.index('WHERE'), body.index('LIMIT'))

            cid = f'{page_name}_QrScanContext'
            self.assertIn(cid, collections)
            self.assertEqual(
                collections[cid]['unpublishedCollection']['body'],
                collections[cid]['publishedCollection']['body'],
            )
            self.assertIn(f"qr_context.{spec['interface_key']}", collections[cid]['publishedCollection']['body'])

    def test_inoculate_source_query_projects_canonical_strain_id(self):
        act = next(a for a in self.app['actionList'] if a['id'] == 'Lab - Inoculate_qSourceLotsSearch')
        for state in ('unpublishedAction', 'publishedAction'):
            body = act[state]['actionConfiguration']['body']
            self.assertIn('strain_id', body)
            self.assertIn('location_id', body)
            self.assertEqual(act[state]['runBehaviour'], 'AUTOMATIC')

    def test_no_widget_overlap_on_any_qr_enabled_page(self):
        for page_name in PAGES:
            for state in STATES:
                root = self.pages[page_name][state]['layouts'][0]['dsl']
                children = [
                    w for w in root['children']
                    if w.get('type') != 'MODAL_WIDGET' and w.get('widgetName') != 'navMainNavigation'
                ]
                for i, a in enumerate(children):
                    for b in children[i + 1:]:
                        apart = (
                            a['bottomRow'] <= b['topRow']
                            or b['bottomRow'] <= a['topRow']
                            or a['rightColumn'] <= b['leftColumn']
                            or b['rightColumn'] <= a['leftColumn']
                        )
                        self.assertTrue(
                            apart,
                            f"{page_name}/{state}: {a['widgetName']} ({a['topRow']}..{a['bottomRow']},{a['leftColumn']}..{a['rightColumn']}) "
                            f"overlaps {b['widgetName']} ({b['topRow']}..{b['bottomRow']},{b['leftColumn']}..{b['rightColumn']})",
                        )

    def test_qr_collections_have_no_cycles_async_bindings_or_confusing_negations(self):
        for page_name in PAGES:
            col = next(c for c in self.app['actionCollectionList'] if c['id'] == f'{page_name}_QrScanContext')
            source = col['publishedCollection']['body']
            self.assertEqual(graph_model.confusing_negations(source), [], page_name)
            asynchronous = graph_model.async_methods(source)
            self.assertIn('processScan', asynchronous)
            for state in STATES:
                graph, _, _ = graph_model.build_graph(self.app, page_name, 'QrScanContext', state)
                self.assertIsNone(graph_model.find_cycle(graph), f'Cycle on {page_name}/{state}')
                for node, deps in graph.items():
                    if node.startswith('QrScanContext.') or node.endswith('.*') or '.' not in node:
                        continue
                    reached, todo = set(), list(deps)
                    while todo:
                        current = todo.pop()
                        if current not in reached:
                            reached.add(current)
                            if current.startswith('QrScanContext.'):
                                todo.extend(graph.get(current, ()))
                    called = {r.split('.', 1)[1] for r in reached if r.startswith('QrScanContext.')}
                    self.assertFalse(called & asynchronous, f'{page_name}/{state} {node}: {sorted(called & asynchronous)}')

    def test_qr_widget_triggers_never_bound_as_data(self):
        for page_name in PAGES:
            for state in STATES:
                w = self.page_widgets(page_name, state)
                for qname in renderer.QR_WIDGETS:
                    widget = w[qname]
                    bound = {e['key'] for e in widget.get('dynamicBindingPathList', [])}
                    triggers = {e['key'] for e in widget.get('dynamicTriggerPathList', [])}
                    handlers = {k for k in bound if k.split('.')[-1] in renderer.TRIGGERS}
                    self.assertEqual(handlers - triggers, set(), (page_name, state, qname))

    def test_every_qr_reference_resolves(self):
        for page_name in PAGES:
            actions = {
                a['unpublishedAction']['name']
                for a in self.app['actionList']
                if a['unpublishedAction'].get('pageId') == page_name
            }
            col = next(c for c in self.app['actionCollectionList'] if c['id'] == f'{page_name}_QrScanContext')
            source = col['publishedCollection']['body']
            for state in STATES:
                names = set(self.page_widgets(page_name, state)) | actions | {'QrScanContext'}
                for ref in set(re.findall(r'\b((?:q|sel|inp|chk|txt|tbl|btn|scn|dp|modal)[A-Z]\w*)\b', source)):
                    self.assertIn(ref, names, f'{page_name} QrScanContext references missing {ref}')


if __name__ == '__main__':
    unittest.main()
