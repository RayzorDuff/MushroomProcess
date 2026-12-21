"""The generated-export gate covers every renderer and reports stale pages."""
import importlib.util
from pathlib import Path
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('check_appsmith_generated', ROOT / 'scripts/check_appsmith_generated.py')
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)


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
