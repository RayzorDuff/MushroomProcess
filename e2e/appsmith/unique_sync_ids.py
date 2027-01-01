#!/usr/bin/env python3
"""Qualification aid (#219): write a copy of an export in which no two objects share a gitSyncId.

Appsmith matches objects by gitSyncId when it pulls; objects sharing one can be lost. This never
edits the source export. Usage: unique_sync_ids.py SOURCE OUTPUT
"""
import json
from pathlib import Path
import sys
import uuid

source, output = Path(sys.argv[1]), Path(sys.argv[2])
if source.resolve() == output.resolve():
    raise SystemExit('Refusing to overwrite the source export')
export = json.loads(source.read_text())
seen, replaced = set(), []
for kind in ('pageList', 'actionList', 'actionCollectionList'):
    for item in export.get(kind, []):
        value = item.get('gitSyncId')
        if value and value in seen:
            item['gitSyncId'] = f'{value.split("_")[0]}_{uuid.uuid5(uuid.NAMESPACE_URL, str(item.get("id")))}'
            replaced.append(item.get('id'))
        seen.add(item.get('gitSyncId'))
output.write_text(json.dumps(export))
print(f'SHARED_SYNC_IDS_REPLACED={len(replaced)} {replaced}')
