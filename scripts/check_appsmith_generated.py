#!/usr/bin/env python3
"""Fail when appsmith/MushroomProcess.json differs from what its renderers produce.

Every page that is generated from source (``appsmith/*.js`` plus a renderer) is
listed in ``RENDERERS``. The check runs each renderer against the committed export
and then chains all of them, output to input, so both a stale page and a renderer
that would undo another renderer's page are reported. A pull request that changes
page source must therefore commit the complete regenerated export.

  python3 scripts/check_appsmith_generated.py           # check (CI)
  python3 scripts/check_appsmith_generated.py --write   # regenerate the export in place

Renderers retired from the current export are listed in ``RETIRED`` with the
reason, so a new renderer cannot be left out by accident.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import difflib
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
EXPORT = ROOT / 'appsmith/MushroomProcess.json'
RENDERERS = (
    'scripts/render_shipping_appsmith.py',
    'scripts/render_shipment_operations.py',
    'scripts/render_woo_fulfillment_page.py',
    'scripts/render_woo_admission_decisions.py',
    'scripts/render_heat_treatment.py',
    'scripts/render_catalog_mapping.py',
    'scripts/render_harvest_page.py',
    'scripts/render_reconciliation_page.py',
    'scripts/render_qr_scanning.py',
    'scripts/render_admin_settings.py',
    'scripts/render_lc_preparation.py',
    'scripts/render_packing_slips.py',
)
RETIRED = {
    # Its Fulfillment_FulfillmentUI collection was replaced by the Product Fulfillment
    # page (render_woo_fulfillment_page.py); kept only for scripts/prepare_cash_woo.py.
    'scripts/render_fulfillment_ui.py': 'superseded by render_woo_fulfillment_page.py',
}


def run(renderer, source, output):
    result = subprocess.run([sys.executable, str(ROOT / renderer), '--source', str(source), '--output', str(output)],
                            capture_output=True, text=True, cwd=ROOT)
    if result.returncode != 0:
        raise RuntimeError(f'{renderer} failed: {(result.stderr or result.stdout).strip()[-400:]}')


def page_summary(expected, actual):
    """Names of pages, actions and collections that differ (short, reviewable)."""
    try:
        old, new = json.loads(expected), json.loads(actual)
    except ValueError:
        return []
    changed = []
    for key in ('pageList', 'actionList', 'actionCollectionList'):
        before = {item.get('id') or item.get('unpublishedPage', {}).get('name'): item for item in old.get(key, [])}
        after = {item.get('id') or item.get('unpublishedPage', {}).get('name'): item for item in new.get(key, [])}
        for name in sorted(set(before) | set(after), key=str):
            if before.get(name) != after.get(name):
                changed.append(f'{key}: {name}')
    return changed[:40]


def unregistered():
    known = set(RENDERERS) | set(RETIRED)
    return sorted(str(p.relative_to(ROOT)) for p in (ROOT / 'scripts').glob('render_*.py')
                  if str(p.relative_to(ROOT)) not in known)


def check(write=False):
    problems = [f'{name} is neither in RENDERERS nor RETIRED' for name in unregistered()]
    committed = EXPORT.read_text()
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        chained = tmp / 'chain-0.json'
        shutil.copyfile(EXPORT, chained)
        if not write:  # Each renderer on its own; independent of each other, so side by side.
            singles = [tmp / f'single-{index}.json' for index in range(len(RENDERERS))]
            with ThreadPoolExecutor(max_workers=3) as pool:
                list(pool.map(run, RENDERERS, [EXPORT] * len(RENDERERS), singles))
            for renderer, single in zip(RENDERERS, singles):
                if single.read_text() != committed:
                    detail = page_summary(committed, single.read_text())
                    problems.append(f'{renderer} changes the committed export'
                                    + (': ' + '; '.join(detail) if detail else ''))
        for index, renderer in enumerate(RENDERERS, 1):
            following = tmp / f'chain-{index}.json'
            run(renderer, chained, following)
            chained = following
        final = chained.read_text()
        if write:
            if final != committed:
                EXPORT.write_text(final)
            # A second pass must be a fixed point.
            return check(write=False) if final != committed else problems
        if final != committed and not problems:
            diff = ''.join(list(difflib.unified_diff(committed.splitlines(True), final.splitlines(True),
                                                     'committed', 'rendered', n=1))[:40])
            problems.append('chained renderers change the committed export:\n' + diff)
    return problems


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--write', action='store_true', help='Regenerate appsmith/MushroomProcess.json in place')
    args = parser.parse_args(argv)
    problems = check(write=args.write)
    if problems:
        print('Generated Appsmith export is stale. Run: python3 scripts/check_appsmith_generated.py --write')
        for problem in problems:
            print(' - ' + problem)
        return 1
    print(f'appsmith/MushroomProcess.json matches all {len(RENDERERS)} renderers')
    return 0


if __name__ == '__main__':
    sys.exit(main())
