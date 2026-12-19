"""Contract tests for the Heat Treatment pages in the canonical Appsmith export (#148)."""
import json
from pathlib import Path
import re
import sys
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
import render_heat_treatment as renderer
sys.path.insert(0, str(ROOT / 'scripts/tests'))
import appsmith_graph as graph_model

PAGES = ('Sterilizer – In', 'Sterilizer – Out')
STATES = ('unpublishedPage', 'publishedPage')


def widgets(root):
    yield root
    for child in root.get('children', []):
        yield from widgets(child)


class HeatTreatmentAppsmithTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = json.loads((ROOT / 'appsmith/MushroomProcess.json').read_text())
        cls.pages = {p['unpublishedPage']['name']: p for p in cls.app['pageList']}

    def page_widgets(self, name, state='publishedPage'):
        return {w['widgetName']: w for w in widgets(self.pages[name][state]['layouts'][0]['dsl'])}

    def test_renderer_is_deterministic_and_matches_canonical_export(self):
        rerendered = renderer.render_heat_treatment(self.app)
        self.assertEqual(json.dumps(self.app, indent=2, ensure_ascii=False),
                         json.dumps(rerendered, indent=2, ensure_ascii=False))

    def test_stable_identities_and_navigation_kept(self):
        for name, slug in zip(PAGES, ('sterilizer-in', 'sterilizer-out')):
            for state in STATES:
                self.assertEqual(self.pages[name][state]['name'], name)
                self.assertEqual(self.pages[name][state]['slug'], slug)
        manifest = json.loads((ROOT / 'appsmith/navigation/navigation_manifest.json').read_text())
        pages = json.dumps(manifest, ensure_ascii=False)
        self.assertIn('"page": "Sterilizer – In"', pages)
        self.assertIn('"page": "Sterilizer – Out"', pages)
        collections = {c['id'] for c in self.app['actionCollectionList']}
        self.assertTrue({'Sterilizer – In_SterilizerIn', 'Sterilizer – Out_SterilizerOut'} <= collections)

    def test_visible_titles_say_heat_treatment(self):
        self.assertIn('Heat Treatment – In', self.page_widgets(PAGES[0])['txtTitle']['text'])
        self.assertEqual(self.page_widgets(PAGES[1])['txtTitle']['text'], 'Heat Treatment – Out')

    def test_collections_match_canonical_sources(self):
        for collection, source in (('Sterilizer – In_SterilizerIn', 'heat_treatment_in.js'),
                                   ('Sterilizer – Out_SterilizerOut', 'heat_treatment_out.js')):
            entry = next(c for c in self.app['actionCollectionList'] if c['id'] == collection)
            text = (ROOT / 'appsmith' / source).read_text()
            for state in ('unpublishedCollection', 'publishedCollection'):
                self.assertEqual(entry[state]['body'], text)

    def test_writes_use_guarded_rpcs_with_prepared_payloads(self):
        expected = {
            'Sterilizer – In_qCreateRun': 'public.mp_heat_treatment_start_run(CAST({{ this.params.payload }} AS jsonb)',
            'Sterilizer – In_qHeatTreatmentDefault': 'public.mp_heat_treatment_resolve(',
            'Sterilizer – Out_qCompleteRunMP': 'public.mp_heat_treatment_complete_run(CAST({{ this.params.payload }} AS jsonb)',
            'Sterilizer – Out_qTreatmentCorrection': 'public.mp_lot_treatment_correction(CAST({{ this.params.payload }} AS jsonb)',
        }
        actions = {a['id']: a for a in self.app['actionList']}
        for identity, rpc in expected.items():
            for state in ('unpublishedAction', 'publishedAction'):
                definition = actions[identity][state]
                body = definition['actionConfiguration']['body']
                self.assertIn(rpc, body)
                self.assertEqual(definition['actionConfiguration']['pluginSpecifiedTemplates'], [{'value': True}])
                self.assertEqual(definition['datasource']['name'], 'mushroomprocess-postgres')
                self.assertNotIn('mp_sterilizer_start_run', body)
                self.assertNotIn("'Sterilize'", body)
        correction = actions['Sterilizer – Out_qTreatmentCorrection']['publishedAction']['actionConfiguration']['body']
        self.assertIn('appsmith.user.email', correction)
        self.assertNotIn('appsmith.user.name', correction, 'correction authorization uses the signed-in email only')

    def test_open_runs_still_load_with_page_and_show_treatment(self):
        action = next(a for a in self.app['actionList'] if a['id'] == 'Sterilizer – Out_qOpenRuns')
        self.assertEqual(action['publishedAction']['runBehaviour'], 'AUTOMATIC')
        body = action['publishedAction']['actionConfiguration']['body']
        for column in ('sr.process_type', 'sr.treatment_default', 'sr.treatment_override_reason'):
            self.assertIn(column, body)
        table = self.page_widgets(PAGES[1])['tblOpenRuns']
        self.assertEqual(table['primaryColumns']['process_type']['label'], 'Treatment')
        self.assertFalse(table['primaryColumns']['nocopk']['isVisible'])

    def test_items_exclude_untreated_materials(self):
        action = next(a for a in self.app['actionList'] if a['id'] == 'Sterilizer – In_qItems')
        body = action['publishedAction']['actionConfiguration']['body']
        self.assertIn("heat_treatment_default IS DISTINCT FROM 'None'", body)

    def test_override_controls_bound(self):
        w = self.page_widgets(PAGES[0])
        self.assertEqual(w['selProcessType']['defaultOptionValue'], '')
        self.assertIn('SterilizerIn.defaultText()', w['txtTreatmentDefault']['text'])
        self.assertIn('SterilizerIn.isOverride()', w['inpOverrideReason']['isVisible'])
        self.assertIn('SterilizerIn.isOverride()', w['chkConfirmOverride']['isVisible'])
        self.assertIn('!SterilizerIn.canCreateRun()', w['btnCreateRun']['isDisabled'])
        self.assertIn('SterilizerIn.onRecipeChanged()', w['selPlannedRecipe']['onOptionChange'])

    def test_treatment_explanation_never_overlaps_form_controls(self):
        # #148: the explanation sat on top of the Start Time label and input.
        for state in STATES:
            form = self.page_widgets(PAGES[0], state)['SterilizeForm']
            children = form['children'][0]['children']
            for i, a in enumerate(children):
                for b in children[i + 1:]:
                    apart = (a['bottomRow'] <= b['topRow'] or b['bottomRow'] <= a['topRow']
                             or a['rightColumn'] <= b['leftColumn'] or b['rightColumn'] <= a['leftColumn'])
                    self.assertTrue(apart, f"{state}: {a['widgetName']} overlaps {b['widgetName']}")
            w = {c['widgetName']: c for c in children}
            info = w['txtTreatmentDefault']
            # Its own full-width row below Recipe / Start Time, fixed height with
            # scrolling, so longer resolved text cannot grow over neighbours at
            # narrow widths (mobile positions match the desktop grid).
            self.assertGreaterEqual(info['topRow'], w['dpStartTime']['bottomRow'])
            self.assertGreaterEqual(info['topRow'], w['selPlannedRecipe']['bottomRow'])
            self.assertEqual((info['leftColumn'], info['rightColumn']), (0, 64))
            self.assertEqual(info['dynamicHeight'], 'FIXED')
            self.assertEqual(info['overflow'], 'SCROLL')
            self.assertEqual((info['mobileTopRow'], info['mobileLeftColumn'], info['mobileRightColumn']),
                             (info['topRow'], 0, 64))
            self.assertLessEqual(info['bottomRow'], w['txtTargetTempDesc']['topRow'])
            self.assertLessEqual(max(c['bottomRow'] for c in children) - 2,
                                 form['bottomRow'] - form['topRow'])

    def test_correction_modal_requires_preview_and_confirmation(self):
        w = self.page_widgets(PAGES[1])
        self.assertEqual(w['modalTreatmentCorrection']['type'], 'MODAL_WIDGET')
        self.assertIn('SterilizerOut.openCorrection()', w['btnOpenTreatmentCorrection']['onClick'])
        self.assertIn('!SterilizerOut.canApplyCorrection()', w['btnApplyCorrection']['isDisabled'])
        self.assertIn('SterilizerOut.applyCorrection()', w['btnApplyCorrection']['onClick'])
        self.assertIn('SterilizerOut.correctionRows()', w['tblCorrectionPreview']['tableData'])
        self.assertEqual(w['inpCorrectionLots']['inputType'], 'MULTI_LINE_TEXT')

    def test_every_widget_and_query_reference_resolves(self):
        actions = {a['unpublishedAction']['name'] for a in self.app['actionList']
                   if a['unpublishedAction']['pageId'] in PAGES}
        for name in PAGES:
            for state in STATES:
                names = set(self.page_widgets(name, state)) | actions | {'SterilizerIn', 'SterilizerOut'}
                collection = 'heat_treatment_in.js' if name.endswith('In') else 'heat_treatment_out.js'
                source = (ROOT / 'appsmith' / collection).read_text()
                for ref in set(re.findall(r'\b((?:q|sel|inp|chk|txt|tbl|btn|dp|modal)[A-Z]\w*)\b', source)):
                    self.assertIn(ref, names, f'{collection} references missing {ref} on {name}')
                for w in self.page_widgets(name, state).values():
                    for entry in w.get('dynamicBindingPathList', []) + w.get('dynamicTriggerPathList', []):
                        value = w.get(entry['key'])
                        if isinstance(value, str):
                            for ref in re.findall(r'\b((?:q|sel|inp|chk|txt|tbl|btn|dp|modal)[A-Z]\w*)\b', value):
                                self.assertIn(ref, names, f'{w["widgetName"]}.{entry["key"]} references {ref}')

    def test_refresh_lists_and_create_run_share_one_row(self):
        for state in STATES:
            w = self.page_widgets('Sterilizer – In', state)
            refresh, create = w['btnRefreshIn'], w['btnCreateRun']
            self.assertEqual((refresh['topRow'], refresh['bottomRow']), (create['topRow'], create['bottomRow']))
            self.assertEqual((refresh['mobileTopRow'], refresh['mobileBottomRow']),
                             (create['mobileTopRow'], create['mobileBottomRow']))
            self.assertLessEqual(refresh['rightColumn'], create['leftColumn'])
            for name in ('inpOverrideReason', 'chkConfirmOverride', 'txtTreatmentDefault', 'txtErrIn'):
                self.assertLessEqual(w[name]['bottomRow'], refresh['topRow'], name)
            self.assertEqual(refresh['parentId'], create['parentId'])

    def test_event_handlers_are_never_data_bindings(self):
        # A handler registered only as a data binding is evaluated: "Found a
        # Promise() during evaluation. Data fields cannot execute asynchronous code."
        for name in PAGES:
            for state in STATES:
                for widget in self.page_widgets(name, state).values():
                    bound = {e['key'] for e in widget.get('dynamicBindingPathList', [])}
                    triggers = {e['key'] for e in widget.get('dynamicTriggerPathList', [])}
                    handlers = {k for k in bound if k.split('.')[-1] in renderer.TRIGGERS}
                    self.assertEqual(handlers - triggers, set(), (name, widget['widgetName']))
        for state in STATES:
            refresh = self.page_widgets('Sterilizer – In', state)['btnRefreshIn']
            self.assertIn({'key': 'onClick'}, refresh['dynamicTriggerPathList'])
            self.assertIn('SterilizerIn.refresh()', refresh['onClick'])

    def test_data_bindings_never_call_async_functions_and_no_cycles(self):
        for name, collection, source in (('Sterilizer – In', 'SterilizerIn', 'heat_treatment_in.js'),
                                         ('Sterilizer – Out', 'SterilizerOut', 'heat_treatment_out.js')):
            asynchronous = graph_model.async_methods((ROOT / 'appsmith' / source).read_text())
            self.assertIn('refresh', asynchronous) if collection == 'SterilizerIn' else None
            for state in STATES:
                graph, _, _ = graph_model.build_graph(self.app, name, collection, state)
                self.assertIsNone(graph_model.find_cycle(graph))
                for node, deps in graph.items():
                    if node.startswith(collection + '.') or node.endswith('.*') or '.' not in node:
                        continue
                    reached, todo = set(), list(deps)
                    while todo:
                        current = todo.pop()
                        if current not in reached:
                            reached.add(current)
                            if current.startswith(collection + '.'):
                                todo.extend(graph.get(current, ()))
                    called = {r.split('.', 1)[1] for r in reached if r.startswith(collection + '.')}
                    self.assertFalse(called & asynchronous, f'{name} {node}: {sorted(called & asynchronous)}')

    def test_recipe_selector_keys_match_source_shape(self):
        # Appsmith validates optionValue against the keys of the current source
        # rows. The mapped source always has label/value; while no item is chosen
        # the manual qRecipes query has no rows, so Appsmith shows "Value key
        # should be present in the source data" until rows load. That editor
        # notice is expected for an empty select and does not affect behaviour.
        for state in STATES:
            recipe = self.page_widgets('Sterilizer – In', state)['selPlannedRecipe']
            self.assertEqual((recipe['optionLabel'], recipe['optionValue']), ('label', 'value'))
            self.assertIn('(qRecipes.data || [])', recipe['sourceData'])
            self.assertIn('label: o.option_label', recipe['sourceData'])
            self.assertIn('value: o.option_value', recipe['sourceData'])
            self.assertIn({'key': 'onOptionChange'}, recipe['dynamicTriggerPathList'])

    def test_heat_treatment_js_has_no_confusing_negation(self):
        for source in ('heat_treatment_in.js', 'heat_treatment_out.js'):
            self.assertEqual(graph_model.confusing_negations((ROOT / 'appsmith' / source).read_text()), [], source)

    def test_widget_ids_unique_per_page(self):
        for name in PAGES:
            for state in STATES:
                ids = [w['widgetId'] for w in widgets(self.pages[name][state]['layouts'][0]['dsl'])]
                self.assertEqual(len(ids), len(set(ids)))


if __name__ == '__main__':
    unittest.main()
