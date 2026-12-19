#!/usr/bin/env python3
"""Validate the PostgreSQL migration registry and print deterministic plans (#186).

`schema/pgsql/migrations.json` is the single ordered registry of every numbered
schema file. The list order is the execution order. Each entry has a kind:

  baseline   clean-rebuild only; installed before the deployment baseline
  migration  reviewed forward upgrade (root file, upgrade check and test)
  operation  reviewed auxiliary upgrade under operations/ (upgrade check)
  loader     historical data loader; never rebuilt or deployed
  backfill   historical one-off backfill; never rebuilt or deployed

Standard library only. Subcommands:

  check [--base REF]       validate files, hashes, order, dependencies and
                           companions; with --base also refuse changes to
                           entries already on REF and collisions with them
  plan deploy|rebuild|tests
  next-id                  propose the next unallocated migration number
"""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = 'schema/pgsql/migrations.json'
SCHEMA = 'schema/pgsql'
CHECKS = 'schema/pgsql/operations/upgrade_checks'
TESTS = 'schema/pgsql/tests'
KINDS = ('baseline', 'migration', 'operation', 'loader', 'backfill')
ORDERED = ('baseline', 'migration', 'operation')
DEPLOYABLE = ('migration', 'operation')
ID = re.compile(r'^([0-9]{3})_[a-z0-9]+(?:_[a-z0-9]+)*$')


class Invalid(Exception):
    pass


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def prefix(entry_id):
    return entry_id[:3]


def load(root, text=None):
    data = json.loads(text if text is not None else (root / MANIFEST).read_text())
    if data.get('format') != 1 or not isinstance(data.get('entries'), list):
        raise Invalid('Unsupported migration registry format')
    return data


def expected_path(entry):
    folder = SCHEMA + '/operations' if entry['kind'] == 'operation' else SCHEMA
    return f"{folder}/{entry['id']}.sql"


def validate(root, data):
    errors = []
    entries = data['entries']
    ids = [e.get('id') for e in entries]
    position = {}
    for index, entry in enumerate(entries):
        eid = entry.get('id', '')
        if not ID.match(eid):
            errors.append(f'{eid!r}: identity must be NNN_lowercase_words')
            continue
        if eid in position:
            errors.append(f'{eid}: duplicate migration identity')
            continue
        position[eid] = index
        if entry.get('kind') not in KINDS:
            errors.append(f'{eid}: unknown kind {entry.get("kind")!r}')
            continue
        if entry.get('path') != expected_path(entry):
            errors.append(f'{eid}: path must be {expected_path(entry)}')
            continue
        path = root / entry['path']
        if not path.is_file() or path.is_symlink():
            errors.append(f'{eid}: registered file is missing')
            continue
        actual = sha256(path)
        if actual != entry.get('sha256'):
            if entry.get('released'):
                errors.append(f'{eid}: released migration changed (sha256 {actual}); add a new migration instead')
            else:
                errors.append(f'{eid}: sha256 differs from the registry; record the reviewed hash')
        if actual in entry.get('superseded_sha256', []):
            errors.append(f'{eid}: current hash is listed as superseded')
        if entry.get('superseded_sha256') and not entry.get('revision_note'):
            errors.append(f'{eid}: a superseded revision requires revision_note')

    if errors:
        return errors

    reserved = set(data.get('reserved_prefixes', []))
    exceptions = {}
    for item in data.get('legacy_exceptions', []):
        exceptions[item['prefix']] = set(item['ids'])
        if not item.get('reason'):
            errors.append(f'legacy exception {item["prefix"]} requires a reason')
    by_prefix = {}
    for entry in entries:
        by_prefix.setdefault(prefix(entry['id']), set()).add(entry['id'])
    for number, members in sorted(by_prefix.items()):
        if number in reserved:
            errors.append(f'{sorted(members)}: prefix {number} is reserved')
        if len(members) > 1 and exceptions.get(number) != members:
            errors.append(f'prefix {number} is shared by {sorted(members)}; allocate a unique number')
    for number, members in exceptions.items():
        if by_prefix.get(number) != members:
            errors.append(f'legacy exception {number} no longer matches the registered files')

    baseline = data.get('deployment_baseline')
    if baseline not in position or entries[position[baseline]]['kind'] != 'baseline':
        errors.append('deployment_baseline must name a registered baseline entry')
        return errors
    ordered = [e for e in entries if e['kind'] in ORDERED]
    if [e['id'] for e in entries if e['kind'] not in ORDERED] != ids[len(ordered):]:
        errors.append('loader and backfill entries must follow every ordered entry')
    seen_deployable = False
    for before, entry in zip([None] + ordered, ordered):
        if entry['kind'] == 'baseline' and seen_deployable:
            errors.append(f'{entry["id"]}: baseline entry after a deployable entry')
        seen_deployable |= entry['kind'] in DEPLOYABLE
        if entry['kind'] in DEPLOYABLE and position[entry['id']] <= position[baseline]:
            errors.append(f'{entry["id"]}: deployable entry precedes the deployment baseline')
        if before and (prefix(entry['id']), entry['kind'] == 'operation', entry['id']) < (
                prefix(before['id']), before['kind'] == 'operation', before['id']):
            errors.append(f'{entry["id"]}: ambiguous order after {before["id"]}')
    roots = [e['id'] + '.sql' for e in ordered if e['kind'] != 'operation']
    if roots != sorted(roots):
        errors.append('root migration order must equal filename order')

    for entry in entries:
        requires = entry.get('requires', [])
        if entry['kind'] in DEPLOYABLE and not requires:
            errors.append(f'{entry["id"]}: deployable entry must declare its requirements')
        for need in requires:
            if need not in position:
                errors.append(f'{entry["id"]}: unknown requirement {need}')
            elif position[need] >= position[entry['id']]:
                errors.append(f'{entry["id"]}: requirement {need} is not earlier')
            elif entries[position[need]]['kind'] not in ORDERED:
                errors.append(f'{entry["id"]}: requirement {need} is never installed')
        check = root / CHECKS / (entry['id'] + '.sql')
        test = root / TESTS / (entry['id'] + '.sql')
        if entry['kind'] in DEPLOYABLE and not check.is_file():
            errors.append(f'{entry["id"]}: missing upgrade check {check.relative_to(root)}')
        if entry['kind'] == 'migration' and not test.is_file():
            errors.append(f'{entry["id"]}: missing isolated regression {test.relative_to(root)}')

    registered = {e['path'] for e in entries}
    for path in sorted((root / SCHEMA).glob('[0-9][0-9][0-9]_*.sql')):
        if path.relative_to(root).as_posix() not in registered:
            errors.append(f'{path.relative_to(root)}: unregistered numbered schema file')
    deployable = {e['id'] for e in entries if e['kind'] in DEPLOYABLE}
    for check in sorted((root / CHECKS).glob('*.sql')):
        if check.stem not in deployable:
            errors.append(f'{check.relative_to(root)}: upgrade check without a deployable entry')
    return errors


def compare_base(base, head):
    """Refuse edits to entries already on the base branch and colliding allocations."""
    errors = []
    base_entries = base['entries']
    head_entries = head['entries']
    head_by_id = {e['id']: e for e in head_entries}
    base_ordered = [e['id'] for e in base_entries if e['kind'] in ORDERED]
    head_ordered = [e['id'] for e in head_entries if e['kind'] in ORDERED]
    if head_ordered[:len(base_ordered)] != base_ordered:
        errors.append('entries already on the base branch must keep their order; append new migrations')
    for old in base_entries:
        new = head_by_id.get(old['id'])
        if new is None:
            errors.append(f'{old["id"]}: entry on the base branch was removed')
            continue
        for key in ('path', 'kind', 'requires'):
            if new.get(key) != old.get(key):
                errors.append(f'{old["id"]}: {key} changed from the base branch')
        if old.get('released') and not new.get('released'):
            errors.append(f'{old["id"]}: a released entry cannot become unreleased')
        if new['sha256'] != old['sha256'] and old['sha256'] not in new.get('superseded_sha256', []):
            errors.append(f'{old["id"]}: file changed from the base branch; add a new migration instead')
    if head.get('deployment_baseline') != base.get('deployment_baseline'):
        errors.append('deployment_baseline changed from the base branch')
    used = {prefix(e['id']) for e in base_entries} | set(base.get('reserved_prefixes', []))
    ceiling = max(prefix(e) for e in base_ordered)
    for entry in head_entries:
        if entry['id'] in {e['id'] for e in base_entries}:
            continue
        number = prefix(entry['id'])
        if number in used:
            errors.append(f'{entry["id"]}: number {number} is already allocated on the base branch; renumber')
        elif number <= ceiling:
            errors.append(f'{entry["id"]}: number {number} sorts before base migration {ceiling}; renumber')
    return errors


def plan(data, which):
    entries = data['entries']
    baseline_at = next(i for i, e in enumerate(entries) if e['id'] == data['deployment_baseline'])
    if which == 'deploy':
        return [f"{e['id']}|{e['path'][len(SCHEMA) + 1:]}|{e['kind']}|{','.join(e.get('requires', []))}"
                for i, e in enumerate(entries) if i > baseline_at and e['kind'] in DEPLOYABLE]
    if which == 'rebuild':
        return [e['path'] for e in entries if e['kind'] in ('baseline', 'migration')]
    return [f"{TESTS}/{e['id']}.sql" for i, e in enumerate(entries)
            if i > baseline_at and e['kind'] == 'migration']


def next_id(data):
    used = {prefix(e['id']) for e in data['entries']} | set(data.get('reserved_prefixes', []))
    number = int(max(prefix(e['id']) for e in data['entries'] if e['kind'] in ORDERED)) + 1
    while f'{number:03d}' in used:
        number += 1
    if number > 999:
        raise Invalid('Migration numbers exhausted')
    return f'{number:03d}'


def base_manifest(root, ref):
    shown = subprocess.run(['git', '-C', str(root), 'show', f'{ref}:{MANIFEST}'],
                           capture_output=True, text=True)
    if shown.returncode:
        known = subprocess.run(['git', '-C', str(root), 'rev-parse', '--verify', '-q', f'{ref}^{{commit}}'],
                               capture_output=True)
        if known.returncode:
            raise Invalid(f'Unknown base reference {ref}')
        return None
    return load(root, shown.stdout)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--root', type=Path, default=ROOT)
    sub = parser.add_subparsers(dest='command', required=True)
    check = sub.add_parser('check')
    check.add_argument('--base')
    which = sub.add_parser('plan')
    which.add_argument('which', choices=('deploy', 'rebuild', 'tests'))
    sub.add_parser('next-id')
    args = parser.parse_args(argv)
    try:
        data = load(args.root)
        errors = validate(args.root, data)
        if not errors and args.command == 'check' and args.base:
            base = base_manifest(args.root, args.base)
            if base is None:
                print(f'NOTICE: {args.base} has no migration registry; base comparison skipped')
            else:
                errors = compare_base(base, data)
    except (Invalid, OSError, ValueError, KeyError) as exc:
        errors = [str(exc)]
    if errors:
        for error in errors:
            print(f'MIGRATION_REGISTRY_ERROR: {error}', file=sys.stderr)
        return 1
    if args.command == 'check':
        deployable = len(plan(data, 'deploy'))
        print(f'MIGRATION_REGISTRY_OK: {len(data["entries"])} entries, {deployable} deployable after '
              f'{data["deployment_baseline"]}')
    elif args.command == 'plan':
        print('\n'.join(plan(data, args.which)))
    else:
        print(next_id(data))
    return 0


if __name__ == '__main__':
    sys.exit(main())
