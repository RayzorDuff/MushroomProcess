#!/usr/bin/env python3
"""Validate the PostgreSQL migration registry and print deterministic plans (#186, RootedOps #361).

`schema/pgsql/migrations.json` is the single ordered registry of every numbered
schema file. The list order is the execution order. Each entry has a kind:

  bootstrap  initial v1.1.0 schema history; never run by an upgrade
  migration  forward change belonging to one release transition
  operation  reviewed auxiliary upgrade under operations/
  loader     historical data loader; never installed or upgraded
  backfill   historical one-off backfill; never installed or upgraded

Layout: `base/` is the complete current schema for empty databases;
`migrations/` holds only the transition from the published release to the
target; earlier transitions live in `migrations/archive/v<destination>/`.

Standard library only. Subcommands:

  check [--base REF]         validate files, hashes, order, layout and
                             companions; with --base also refuse changes to
                             entries already on REF and collisions with them
  plan rebuild               current base files for an empty database
  plan replay                complete history, for CI drift checks only
  plan deploy --from X       entries of every transition after release X
  plan tests                 isolated regressions of runnable transitions
  plan hops --from X         one "from|to|count" line per transition
  plan source-check --from X evidence query for an installed release, if any
  next-id                    propose the next unallocated migration number
  rotate --next VERSION      operator-triggered: archive the active batch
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
ACTIVE = SCHEMA + '/migrations'
ARCHIVE = ACTIVE + '/archive'
BOOTSTRAP = SCHEMA + '/history/bootstrap'
KINDS = ('bootstrap', 'migration', 'operation', 'loader', 'backfill')
ORDERED = ('bootstrap', 'migration', 'operation')
DEPLOYABLE = ('migration', 'operation')
ID = re.compile(r'^([0-9]{3})_[a-z0-9]+(?:_[a-z0-9]+)*$')
VERSION = re.compile(r'^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$')
# Migrations numbered above this one must carry their own isolated regression.
TEST_REQUIRED_AFTER = '086'


class Invalid(Exception):
    pass


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def prefix(entry_id):
    return entry_id[:3]


def version_key(version):
    if not isinstance(version, str) or not VERSION.match(version):
        raise Invalid(f'Invalid release version {version!r}')
    return tuple(int(part) for part in version.split('.'))


def load(root, text=None):
    data = json.loads(text if text is not None else (root / MANIFEST).read_text())
    if data.get('format') not in (1, 2) or not isinstance(data.get('entries'), list):
        raise Invalid('Unsupported migration registry format')
    return data


def expected_path(data, entry):
    name = entry['id'] + '.sql'
    if entry['kind'] == 'operation':
        return f'{SCHEMA}/operations/{name}'
    if entry['kind'] != 'migration':
        return f'{BOOTSTRAP}/{name}'
    if entry.get('release') == data.get('target_release'):
        return f'{ACTIVE}/{name}'
    return f"{ARCHIVE}/v{entry.get('release')}/{name}"


def releases_by_version(data):
    return {item['version']: item for item in data['releases']}


def runnable_entries(data):
    releases = releases_by_version(data)
    return [e for e in data['entries']
            if e['kind'] in DEPLOYABLE and releases[e['release']].get('runnable')]


def transition_record(data, release):
    return {'from': release['from'], 'to': release['version'], 'runnable': bool(release.get('runnable')),
            'migrations': [{'id': e['id'], 'sha256': e['sha256']} for e in data['entries']
                           if e.get('release') == release['version']]}


def validate_releases(root, data):
    errors = []
    releases = data.get('releases') or []
    previous = None
    for item in releases:
        version_key(item.get('version'))
        if item.get('from') != previous:
            errors.append(f'release {item["version"]}: transition must start from {previous}')
        if previous and version_key(item['version']) <= version_key(previous):
            errors.append(f'release {item["version"]}: releases must ascend')
        previous = item['version']
        if not item.get('runnable') and not item.get('note'):
            errors.append(f'release {item["version"]}: an unsupported transition requires a note')
        check = item.get('installed_check')
        if check and not (root / check).is_file():
            errors.append(f'release {item["version"]}: missing installed-state check {check}')
    if len(releases) < 2:
        return errors + ['releases must record the published and target releases']
    if releases[-1]['version'] != data.get('target_release') or releases[-2]['version'] != data.get('published_release'):
        errors.append('published_release and target_release must be the last two releases')
    unsupported = [i for i, item in enumerate(releases) if not item.get('runnable')]
    if unsupported != list(range(len(unsupported))):
        errors.append('runnable transitions must be contiguous up to the target release')
    return errors


def validate(root, data):
    if data['format'] != 2:
        return ['registry format 2 is required']
    errors = validate_releases(root, data)
    if errors:
        return errors
    releases = releases_by_version(data)
    entries = data['entries']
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
        if entry['kind'] in DEPLOYABLE and entry.get('release') not in releases:
            errors.append(f'{eid}: must name a recorded release transition')
            continue
        if entry.get('path') != expected_path(data, entry):
            errors.append(f'{eid}: path must be {expected_path(data, entry)}')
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

    ordered = [e for e in entries if e['kind'] in ORDERED]
    if [e['id'] for e in entries if e['kind'] not in ORDERED] != [e['id'] for e in entries][len(ordered):]:
        errors.append('loader and backfill entries must follow every ordered entry')
    for before, entry in zip([None] + ordered, ordered):
        if not before:
            continue
        if entry['kind'] == 'bootstrap' and before['kind'] != 'bootstrap':
            errors.append(f'{entry["id"]}: bootstrap entry after a forward change')
        if (prefix(entry['id']), entry['kind'] == 'operation', entry['id']) < (
                prefix(before['id']), before['kind'] == 'operation', before['id']):
            errors.append(f'{entry["id"]}: ambiguous order after {before["id"]}')
        if before['kind'] in DEPLOYABLE and version_key(entry['release']) < version_key(before['release']):
            errors.append(f'{entry["id"]}: release transition precedes {before["id"]}')

    runnable = {e['id'] for e in runnable_entries(data)}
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
        if entry['id'] in runnable and not check.is_file():
            errors.append(f'{entry["id"]}: missing upgrade check {check.relative_to(root)}')
        if entry['kind'] == 'migration' and prefix(entry['id']) > TEST_REQUIRED_AFTER and not test.is_file():
            errors.append(f'{entry["id"]}: missing isolated regression {test.relative_to(root)}')

    registered = {e['path'] for e in entries}
    found = list((root / SCHEMA).glob('*.sql'))
    for folder in (ACTIVE, BOOTSTRAP):
        found += (root / folder).rglob('*.sql')
    for path in sorted(found):
        if path.relative_to(root).as_posix() not in registered:
            errors.append(f'{path.relative_to(root)}: unregistered numbered schema file')
    for check in sorted((root / CHECKS).glob('*.sql')):
        if check.stem not in runnable:
            errors.append(f'{check.relative_to(root)}: upgrade check without a deployable entry')
    for release in data['releases'][1:-1]:
        record = root / ARCHIVE / f"v{release['version']}" / 'transition.json'
        if not record.is_file() or json.loads(record.read_text()) != transition_record(data, release):
            errors.append(f'{record.relative_to(root)}: archived transition record differs from the registry')
    known = {f"v{r['version']}" for r in data['releases'][1:-1]}
    if (root / ARCHIVE).is_dir():
        for folder in sorted((root / ARCHIVE).iterdir()):
            if folder.name not in known:
                errors.append(f'{folder.relative_to(root)}: archive directory without a published release')
    for name in data.get('base', []):
        if not (root / name).is_file() or not name.startswith(SCHEMA + '/base/'):
            errors.append(f'{name}: missing current base file')
    if not data.get('base'):
        errors.append('the current base schema must be listed')
    return errors


def compare_base(base, head):
    """Refuse edits to entries already on the base branch and colliding allocations."""
    errors = []
    base_entries = base['entries']
    head_entries = head['entries']
    head_by_id = {e['id']: e for e in head_entries}
    # Format 1 called every pre-086 file `baseline`; those keep their order too.
    base_ordered = [e['id'] for e in base_entries if e['kind'] in (*ORDERED, 'baseline')]
    head_ordered = [e['id'] for e in head_entries if e['kind'] in ORDERED]
    if head_ordered[:len(base_ordered)] != base_ordered:
        errors.append('entries already on the base branch must keep their order; append new migrations')
    # The one-time format 1 -> 2 transition relocates files; bytes must not change.
    same_format = base.get('format') == head.get('format')
    for old in base_entries:
        new = head_by_id.get(old['id'])
        if new is None:
            errors.append(f'{old["id"]}: entry on the base branch was removed')
            continue
        if same_format:
            for key in ('kind', 'requires', 'release'):
                if new.get(key) != old.get(key):
                    errors.append(f'{old["id"]}: {key} changed from the base branch')
        if old.get('released') and not new.get('released'):
            errors.append(f'{old["id"]}: a released entry cannot become unreleased')
        if new['sha256'] != old['sha256'] and old['sha256'] not in new.get('superseded_sha256', []):
            errors.append(f'{old["id"]}: file changed from the base branch; add a new migration instead')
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


def hops(data, source):
    """Transitions to execute, in order, to move an installed `source` release to the target."""
    version_key(source)
    versions = [item['version'] for item in data['releases']]
    if version_key(source) >= version_key(data['target_release']):
        raise Invalid(f'Release {source} is not older than target {data["target_release"]}; '
                      'downgrades are refused and a current database is only verified')
    if source not in versions:
        raise Invalid(f'Release {source} is not a recorded published release')
    pending = data['releases'][versions.index(source) + 1:]
    for item in pending:
        if not item.get('runnable'):
            raise Invalid(f'Unsupported source release {source}: transition {item["from"]} -> '
                          f'{item["version"]} cannot run. {item["note"]}')
    return pending


def plan(data, which, source=None):
    entries = data['entries']
    if which == 'rebuild':
        return list(data['base'])
    if which == 'replay':
        return [e['path'] for e in entries if e['kind'] in ('bootstrap', 'migration')]
    if which == 'tests':
        return [f"{TESTS}/{e['id']}.sql" for e in runnable_entries(data)
                if e['kind'] == 'migration' and prefix(e['id']) > TEST_REQUIRED_AFTER]
    source = source or data['published_release']
    pending = hops(data, source)
    if which == 'hops':
        return [f"{item['from']}|{item['version']}|"
                f"{sum(e.get('release') == item['version'] for e in entries)}" for item in pending]
    if which == 'source-check':
        check = releases_by_version(data)[pending[0]['from']].get('installed_check') \
            or pending[0].get('installed_check')
        if check:
            return [check[len(SCHEMA) + 1:]]
        return [f"operations/upgrade_checks/{e['id']}.sql" for e in runnable_entries(data)
                if e['release'] == source]
    wanted = {item['version'] for item in pending}
    return [f"{e['id']}|{e['path'][len(SCHEMA) + 1:]}|{e['kind']}|{','.join(e.get('requires', []))}"
            for e in entries if e['kind'] in DEPLOYABLE and e['release'] in wanted]


GAPS_MARK = '), missing AS ('


def gaps_query(check_sql):
    """A release check's own object lists, turned into a list of what is absent.

    Empty when the check is not of that shape; the check itself stays the verdict.
    """
    if GAPS_MARK not in check_sql:
        return ''
    return check_sql[:check_sql.index(GAPS_MARK)] + """)
SELECT 'relation public.' || name FROM relations WHERE to_regclass('public.' || quote_ident(name)) IS NULL
UNION ALL SELECT 'column public.' || c.relation || '.' || c.name FROM columns c WHERE NOT EXISTS (SELECT FROM pg_attribute a
  WHERE a.attrelid = to_regclass('public.' || quote_ident(c.relation)) AND a.attname = c.name AND NOT a.attisdropped)
UNION ALL SELECT 'function ' || signature FROM functions WHERE to_regprocedure(signature) IS NULL
ORDER BY 1;
"""


def next_id(data):
    used = {prefix(e['id']) for e in data['entries']} | set(data.get('reserved_prefixes', []))
    number = int(max(prefix(e['id']) for e in data['entries'] if e['kind'] in ORDERED)) + 1
    while f'{number:03d}' in used:
        number += 1
    if number > 999:
        raise Invalid('Migration numbers exhausted')
    return f'{number:03d}'


def rotate(root, data, following):
    """Archive the active batch once its release is published and open the next one."""
    published = data['target_release']
    if version_key(following) <= version_key(published):
        raise Invalid(f'The next release must be newer than {published}')
    folder = root / ARCHIVE / f'v{published}'
    if folder.exists():
        raise Invalid(f'{folder.relative_to(root)} already exists; refusing to overwrite an archive')
    folder.mkdir(parents=True)
    release = releases_by_version(data)[published]
    for entry in data['entries']:
        if entry.get('release') != published:
            continue
        entry['released'] = True
        if entry['kind'] == 'migration':
            destination = f"{ARCHIVE}/v{published}/{entry['id']}.sql"
            (root / entry['path']).rename(root / destination)
            entry['path'] = destination
    (folder / 'transition.json').write_text(json.dumps(transition_record(data, release), indent=2) + '\n')
    data['releases'].append({'version': following, 'from': published, 'runnable': True})
    data['published_release'], data['target_release'] = published, following
    (root / MANIFEST).write_text(json.dumps(data, indent=2) + '\n')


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
    which.add_argument('which', choices=('deploy', 'rebuild', 'replay', 'tests', 'hops', 'source-check'))
    which.add_argument('--from', dest='source')
    sub.add_parser('next-id')
    sub.add_parser('explain', help='query listing what a release check finds missing').add_argument('check')
    turn = sub.add_parser('rotate')
    turn.add_argument('--next', dest='following', required=True)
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
    try:
        if args.command == 'check':
            print(f'MIGRATION_REGISTRY_OK: {len(data["entries"])} entries, {len(plan(data, "deploy"))} in '
                  f'{data["published_release"]} -> {data["target_release"]}')
        elif args.command == 'explain':
            print(gaps_query((args.root / SCHEMA / args.check).read_text()), end='')
        elif args.command == 'plan':
            lines = plan(data, args.which, args.source)
            if lines:
                print('\n'.join(lines))
        elif args.command == 'rotate':
            rotate(args.root, data, args.following)
            print(f'MIGRATION_ROTATION_OK: active batch now {data["published_release"]} -> {data["target_release"]}')
        else:
            print(next_id(data))
    except (Invalid, OSError) as exc:
        print(f'MIGRATION_REGISTRY_ERROR: {exc}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
