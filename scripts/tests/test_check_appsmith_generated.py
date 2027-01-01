"""The generated-export gate covers every renderer and reports stale pages."""
import copy
import importlib.util
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('check_appsmith_generated', ROOT / 'scripts/check_appsmith_generated.py')
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)

sys.path[:0] = [str(ROOT / 'scripts'), str(ROOT / 'e2e/appsmith')]
import appsmith_identities as identities  # noqa: E402
import reimport  # noqa: E402


class IdentityTests(unittest.TestCase):
    """Objects that share an identity can be lost when Appsmith updates an application."""

    def setUp(self):
        def action(page, name, sync):
            return {'id': f'{page}_{name}', 'gitSyncId': sync, 'unpublishedAction': {'pageId': page, 'name': name}}
        self.export = {
            'pageList': [{'gitSyncId': 'p1', 'unpublishedPage': {'name': 'Lots'}}],
            'actionList': [action('Lots', 'qOne', 'a1'), action('Lots', 'qTwo', 'a2')],
            'actionCollectionList': [{'id': 'c1', 'gitSyncId': 'c1', 'unpublishedCollection': {
                'pageId': 'Lots', 'name': 'JSObject', 'body': 'export default {}'}}],
            'datasourceList': [{'name': 'one', 'gitSyncId': 'd1'}, {'name': 'two', 'gitSyncId': 'd2'}]}

    def test_committed_export_has_only_the_recorded_shared_identities(self):
        self.assertEqual(identities.problems(json.loads(gate.EXPORT.read_text())), [])

    def test_new_shared_missing_and_repeated_identities_are_refused(self):
        self.assertEqual(identities.problems(self.export, {}), [])
        for change, expected in (
                (lambda e: e['actionList'][1].update(gitSyncId='a1'), 'share one gitSyncId: Lots/qOne, Lots/qTwo'),
                (lambda e: e['datasourceList'][1].update(gitSyncId='d1'), 'share one gitSyncId: one, two'),
                (lambda e: e['actionList'][1].pop('gitSyncId'), 'no gitSyncId: Lots/qTwo'),
                (lambda e: e['actionList'][1].update(id='Lots_qOne'), 'share export ID Lots_qOne'),
                (lambda e: e['actionList'][1]['unpublishedAction'].update(name='qOne'), 'objects are named Lots/qOne')):
            export = copy.deepcopy(self.export)
            change(export)
            errors = identities.problems(export, {})
            self.assertTrue(any(expected in e for e in errors), errors)

    def test_a_known_group_may_neither_grow_nor_linger(self):
        known = {'actionList': [{'Lots/qOne', 'Lots/qTwo'}]}
        self.assertTrue(any('remove from KNOWN_SHARED' in e for e in identities.problems(self.export, known)))
        for action in self.export['actionList']:
            action['gitSyncId'] = 'a1'
        self.assertEqual(identities.problems(self.export, known), [])
        self.export['actionList'].append({'id': 'x', 'gitSyncId': 'a1',
                                          'unpublishedAction': {'pageId': 'Lots', 'name': 'qThree'}})
        self.assertTrue(any('Lots/qOne, Lots/qThree, Lots/qTwo' in e for e in identities.problems(self.export, known)))


class RepeatImportTests(unittest.TestCase):
    """The comparison behind the browser job's repeated import; Appsmith itself runs only there."""

    def test_lost_added_and_changed_objects_are_named(self):
        before = {'actions': {'Lots/qOne': '1', 'Lots/qTwo': '2'}, 'access': {'outsider': False}}
        after = {'actions': {'Lots/qOne': '9', 'Lots/qNew': '3'}, 'access': {'outsider': True}}
        self.assertEqual(reimport.compare(before, before), {'actions': {}, 'access': {}})
        self.assertEqual(reimport.compare(before, after), {
            'actions': {'Lots/qNew': [None, '3'], 'Lots/qOne': ['1', '9'], 'Lots/qTwo': ['2', None]},
            'access': {'outsider': [False, True]}})

    def test_the_candidate_changes_exactly_the_named_objects(self):
        before = json.loads(gate.EXPORT.read_text())
        with tempfile.TemporaryDirectory() as tmp:
            path, intended = reimport.changed_copy(gate.EXPORT, tmp, 'Lots', 'qProductLocations')
            after = json.loads(path.read_text())
        self.assertIn('query Lots/qProductLocations', intended)
        self.assertEqual(len(intended), 2)
        for kind in ('actionList', 'actionCollectionList'):
            self.assertEqual(sum(a != b for a, b in zip(before[kind], after[kind])), 1, kind)
        self.assertEqual(before['pageList'], after['pageList'])

    def test_the_probe_accepts_only_a_plain_select(self):
        def plain(body):
            return bool(reimport.PLAIN_SELECT.match(body)) and not reimport.CALL.search(body)
        self.assertTrue(plain("SELECT name FROM public.items WHERE active = true;"))
        for body in ('SELECT public.mp_ship(1);', 'UPDATE public.items SET name = 1', 'SELECT 1; DELETE FROM public.items'):
            self.assertFalse(plain(body), body)


class GateTests(unittest.TestCase):
    def test_every_renderer_is_registered(self):
        self.assertEqual([], gate.unregistered())
        for name in list(gate.RENDERERS) + list(gate.RETIRED):
            self.assertTrue((ROOT / name).is_file(), name)

    def test_stale_export_is_reported_with_the_changed_page(self):
        text = gate.EXPORT.read_text()
        # A catalog page source line that appears in the export (as JSON-escaped text).
        lines = [line.strip() for line in (ROOT / 'appsmith/catalog_mapping.js').read_text().splitlines()]
        needle = next(line for line in lines if len(line) > 40 and '"' not in line and '\\' not in line
                      and text.count(line) >= 1)
        with tempfile.TemporaryDirectory() as tmp:
            stale = Path(tmp) / 'MushroomProcess.json'
            stale.write_text(text.replace(needle, needle + ' // stale'))
            with mock.patch.object(gate, 'EXPORT', stale):
                problems = gate.check()
        self.assertTrue(any('render_catalog_mapping.py' in p for p in problems), problems)

if __name__ == '__main__':
    unittest.main()
