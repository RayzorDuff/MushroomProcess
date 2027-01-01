#!/usr/bin/env python3
"""Refuse an Appsmith export in which two objects share an identity (#219, #159).

Appsmith matches objects by `gitSyncId` when it pulls from Git or updates an existing application, so objects
sharing one can be lost or mixed up. Names and export IDs must be unique for the same reason.

  python3 scripts/appsmith_identities.py [EXPORT]

`KNOWN_SHARED` records the groups already present in the installed application's lineage. Correcting them
changes how the installed application is matched and is a separate reviewed change; nothing may join them.
"""
import json
from pathlib import Path
import sys

EXPORT = Path(__file__).resolve().parents[1] / 'appsmith/MushroomProcess.json'
KINDS = {'pageList': 'Page', 'actionList': 'Action', 'actionCollectionList': 'Collection', 'datasourceList': None}
KNOWN_SHARED = {
    'actionList': [{'Lots/qModifyLots', 'Lots/qMoveLots', 'Lots/qPackageLots', 'Lots/qRetireLots',
                    'Lots/qShakeLots', 'Sterilizer – In/qItems'}],
    'datasourceList': [{'mushroomprocess-commerce-admission', 'mushroomprocess-commerce-n8n'}],
}


def label(kind, item):
    side = item if KINDS[kind] is None else item[f'unpublished{KINDS[kind]}']
    name = side.get('fullyQualifiedName') or side['name'] if kind == 'actionList' else side['name']
    return f"{side['pageId']}/{name}" if side.get('pageId') else name


def groups(items, value):
    found = {}
    for name, item in items:
        found.setdefault(value(name, item), []).append(name)
    return found


def problems(export, known=KNOWN_SHARED):
    errors = []
    for kind in KINDS:
        items = [(label(kind, item), item) for item in export.get(kind, [])]
        errors += [f'{kind}: {len(names)} objects are named {name}'
                   for name, names in groups(items, lambda n, _: n).items() if len(names) > 1]
        errors += [f'{kind}: {", ".join(sorted(names))} share export ID {ident}'
                   for ident, names in groups(items, lambda _, i: i.get('id')).items() if ident and len(names) > 1]
        shared = []
        for sync, names in groups(items, lambda _, i: i.get('gitSyncId')).items():
            if not sync:
                errors.append(f'{kind}: no gitSyncId: {", ".join(sorted(names))}')
            elif len(names) > 1:
                shared.append(set(names))
        allowed = known.get(kind, [])
        errors += [f'{kind}: share one gitSyncId: {", ".join(sorted(names))}' for names in shared if names not in allowed]
        errors += [f'{kind}: no longer shared, remove from KNOWN_SHARED: {", ".join(sorted(names))}'
                   for names in allowed if names not in shared]
    return errors


def main(argv=None):
    arguments = sys.argv[1:] if argv is None else argv
    errors = problems(json.loads(Path(arguments[0] if arguments else EXPORT).read_text()))
    for error in errors:
        print(f'APPSMITH_IDENTITY_ERROR: {error}', file=sys.stderr)
    if not errors:
        print('APPSMITH_IDENTITIES_OK: '
              f'{sum(len(names) for group in KNOWN_SHARED.values() for names in group)} objects in known shared groups')
    return 1 if errors else 0


if __name__ == '__main__':
    sys.exit(main())
