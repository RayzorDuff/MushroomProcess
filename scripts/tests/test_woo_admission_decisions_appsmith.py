"""Regression tests for Product Fulfillment guided admission decisions Appsmith export (#170)."""
import json
from pathlib import Path
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[2]


class WooAdmissionDecisionsAppsmithTests(unittest.TestCase):
    def test_renderer_is_idempotent_and_matches_canonical_export(self):
        import sys
        sys.path.insert(0, str(ROOT / "scripts"))
        import render_woo_admission_decisions as renderer

        canonical = json.loads((ROOT / "appsmith/MushroomProcess.json").read_text())
        rendered = renderer.render(canonical)
        self.assertEqual(rendered, canonical)

    def test_guided_decision_ui_and_provider_neutral_smoke_suites_pass(self):
        for script in (
            "appsmith/woo_fulfillment_smoke.js",
            "appsmith/fulfillment_provider_neutral_smoke.js",
            "appsmith/woo_admission_decisions_smoke.js",
        ):
            result = subprocess.run(
                ["node", str(ROOT / script)],
                cwd=ROOT,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(result.returncode, 0, f"{script} failed:\n{result.stdout}\n{result.stderr}")


if __name__ == "__main__":
    unittest.main()
