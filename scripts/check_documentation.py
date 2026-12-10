#!/usr/bin/env python3
"""Check maintained documentation, exact original archives and deliberate contracts."""
import hashlib
import json
from pathlib import Path
import re
import subprocess
from urllib.parse import unquote

ROOT = Path(__file__).resolve().parents[1]
failures = []
links = snippets = 0
source_root = ROOT / 'docs/engineering/archive/source'
for retired in ('doc', 'appsmith/spec', *(f'releases/v1.2.{n}' for n in range(1, 10))):
    if (ROOT / retired).exists():
        failures.append('Retired directory reintroduced: ' + retired)
for path in ROOT.rglob('*'):
    if path.is_file() and '.git' not in path.parts and not path.is_relative_to(source_root):
        if re.search(r'(chatgpt[_-]?handoff|session[_-]handoff|ai[_-]handoff)', path.name, re.I):
            failures.append('Permanent AI session file: ' + str(path.relative_to(ROOT)))
paths = [p for p in ROOT.rglob('*.md') if '.git' not in p.parts and 'node_modules' not in p.parts
         and not p.is_relative_to(source_root) and not p.is_relative_to(ROOT / 'releases')]
paths += [ROOT / f'releases/v{(ROOT / "VERSION").read_text().strip()}/RELEASE_NOTES.md']
paths += [ROOT / 'releases/README.md', ROOT / 'releases/archive/1.2.x/README.md', ROOT / 'releases/v1.3.0/RELEASE_NOTES.md']
for path in paths:
    text = path.read_text()
    for target in re.findall(r'\]\(([^\s)]+)\)', text):
        if target.startswith(('https:', 'http:', 'mailto:')):
            continue
        links += 1
        destination = path.resolve() if target.startswith('#') else (path.parent / unquote(target.split('#', 1)[0])).resolve()
        if not destination.exists():
            failures.append(f'{path.relative_to(ROOT)}: missing {target}')
        elif '#' in target and destination.suffix == '.md':
            anchor = unquote(target.split('#', 1)[1])
            headings = re.findall(r'^#{1,6}\s+(.+)$', destination.read_text(), re.M)
            slugs = {re.sub(r'[^\w\- ]', '', h.replace('`', '').lower()).replace(' ', '-') for h in headings}
            if anchor not in slugs:
                failures.append(f'{path.relative_to(ROOT)}: missing anchor {target}')
    for shell in re.findall(r'```bash\n(.*?)\n```', text, re.S):
        snippets += 1
        result = subprocess.run(['bash', '-n'], input=shell, text=True, capture_output=True)
        if result.returncode:
            failures.append(f'{path.relative_to(ROOT)}: {result.stderr}')

def preserved(path, revision, original_path, expected):
    content = (ROOT / path).read_bytes()
    if hashlib.sha256(content).hexdigest() != expected:
        failures.append('Archive hash: ' + path)
    original = subprocess.check_output(['git', 'show', revision + ':' + original_path], cwd=ROOT)
    if content != original:
        failures.append('Original Git bytes: ' + path)

index = json.loads((ROOT / 'docs/engineering/archive/source-index.json').read_text())
for record in index['records']:
    preserved(record['archived_path'], record['source_commit'], record['original_path'], record['sha256'])
    if (ROOT / record['archived_path']).stat().st_size != record['bytes']:
        failures.append('Archive size: ' + record['original_path'])
archive = json.loads((ROOT / 'releases/archive/1.2.x/index.json').read_text())
assert {r['version'] for r in archive['records']} == {f'v1.2.{n}' for n in range(1, 10)}
assert len(archive['records']) == 9
for record in archive['records']:
    for name, sha in record['files'].items():
        preserved(record['archived_path'] + '/' + name, archive['accepted_tree'], record['original_path'] + '/' + name, sha)
rollback = archive['retained_rollback']
preserved(rollback['path'], rollback['source_revision'], rollback['original_path'], rollback['sha256'])
for contract in ('config/deployment/manifest.json', 'schema/pgsql/operations/deployment_readonly.sql'):
    if not (ROOT / contract).is_file():
        failures.append('Required machine contract: ' + contract)
# Verify live reference paths without pinning future runtime bytes to an old release.
app = json.loads((ROOT / 'appsmith/MushroomProcess.json').read_text())
assert app['pageList'] and app['actionList']
manifest = json.loads((ROOT / 'config/deployment/manifest.json').read_text())
for entry in manifest.get('migrations', []) + manifest.get('workflows', []) + manifest.get('erp_components', []) + ([manifest['artifact']] if 'artifact' in manifest else []):
    if not (ROOT / entry['path']).is_file():
        failures.append('Deployment input missing: ' + entry['path'])
if failures:
    raise SystemExit('\n'.join(failures))
print(f'{len(paths)} maintained documents, {links} links/anchors, {snippets} Bash snippets, '
      f'{len(index["records"])} exact original sources and 9 release archives including predecessor rollback checked; no example executed.')
