"""Collision-safe migration registry validation (#186). Synthetic repositories only."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
import migration_manifest as mm


class Repo:
    def __init__(self, path):
        self.root = Path(path)
        self.entries = []
        self.exceptions = []

    def put(self, name, text):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def register(self, name, kind, requires=(), *, companions=True, released=False):
        folder = 'schema/pgsql/operations' if kind == 'operation' else 'schema/pgsql'
        path = f'{folder}/{name}.sql'
        self.put(path, f'-- {name}\n')
        entry = {'id': name, 'kind': kind, 'path': path, 'released': released,
                 'sha256': hashlib.sha256((self.root / path).read_bytes()).hexdigest()}
        if requires:
            entry['requires'] = list(requires)
        if companions and kind in ('migration', 'operation'):
            self.put(f'schema/pgsql/operations/upgrade_checks/{name}.sql', 'SELECT 1;')
        if companions and kind == 'migration':
            self.put(f'schema/pgsql/tests/{name}.sql', 'SELECT 1;')
        ordered = [e for e in self.entries if e['kind'] not in ('loader', 'backfill')]
        tail = [e for e in self.entries if e['kind'] in ('loader', 'backfill')]
        (tail if kind in ('loader', 'backfill') else ordered).append(entry)
        self.entries = ordered + tail
        return entry

    def data(self, **changes):
        data = {'format': 1, 'deployment_baseline': '086_base', 'reserved_prefixes': ['087'],
                'legacy_exceptions': self.exceptions, 'entries': self.entries}
        data.update(changes)
        return data

    def write(self, **changes):
        self.put(mm.MANIFEST, json.dumps(self.data(**changes), indent=2))

    def errors(self, **changes):
        return mm.validate(self.root, self.data(**changes))

    def git(self, *args):
        return subprocess.run(['git', '-C', str(self.root), '-c', 'user.name=T', '-c', 'user.email=t@example.invalid',
                               *args], check=True, capture_output=True, text=True).stdout

    def baseline(self):
        self.register('001_tables', 'baseline')
        self.register('051_first', 'baseline')
        self.register('051_second', 'baseline')
        self.exceptions.append({'prefix': '051', 'ids': ['051_first', '051_second'], 'reason': 'legacy pair'})
        self.register('086_base', 'baseline')
        self.register('088_upgrade', 'migration', ['086_base'], released=True)
        self.register('089_root', 'migration', ['088_upgrade'], released=True)
        self.register('089_grants', 'operation', ['089_root'], released=True)
        self.exceptions.append({'prefix': '089', 'ids': ['089_grants', '089_root'], 'reason': 'root and grants'})
        self.register('094_latest', 'migration', ['086_base'], released=True)
        self.register('100_load', 'loader')
        self.register('124_backfill', 'backfill')


class RegistryValidation(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.repo = Repo(tmp.name)
        self.repo.baseline()

    def assertError(self, fragment, errors=None):
        errors = self.repo.errors() if errors is None else errors
        self.assertTrue(any(fragment in e for e in errors), errors)

    def test_repository_registry_is_valid(self):
        self.assertEqual(mm.validate(ROOT, mm.load(ROOT)), [])

    def test_valid_fixture_and_deterministic_plans(self):
        self.assertEqual(self.repo.errors(), [])
        data = self.repo.data()
        self.assertEqual(mm.plan(data, 'deploy'), [
            '088_upgrade|088_upgrade.sql|migration|086_base',
            '089_root|089_root.sql|migration|088_upgrade',
            '089_grants|operations/089_grants.sql|operation|089_root',
            '094_latest|094_latest.sql|migration|086_base'])
        self.assertEqual(mm.plan(data, 'deploy'), mm.plan(json.loads(json.dumps(data)), 'deploy'))
        rebuild = mm.plan(data, 'rebuild')
        self.assertNotIn('schema/pgsql/100_load.sql', rebuild)
        self.assertNotIn('schema/pgsql/operations/089_grants.sql', rebuild)
        self.assertEqual(rebuild[:3], ['schema/pgsql/001_tables.sql', 'schema/pgsql/051_first.sql',
                                       'schema/pgsql/051_second.sql'])
        self.assertEqual(mm.plan(data, 'tests'), ['schema/pgsql/tests/088_upgrade.sql',
                                                  'schema/pgsql/tests/089_root.sql',
                                                  'schema/pgsql/tests/094_latest.sql'])
        # Loaders and backfills hold their numbers; the next id is not "max filename + 1".
        self.assertEqual(mm.next_id(data), '095')

    def test_new_duplicate_prefix_and_reserved_number_are_refused(self):
        self.repo.register('094_other', 'migration', ['086_base'])
        self.assertError('prefix 094 is shared by')
        self.repo.entries.pop()
        self.repo.register('087_reserved', 'migration', ['086_base'])
        self.assertError('prefix 087 is reserved')

    def test_legacy_exception_must_match_exactly(self):
        self.repo.exceptions[0]['ids'] = ['051_first']
        self.assertError('prefix 051 is shared by')
        self.repo.exceptions[0].pop('reason')
        self.assertError('requires a reason')

    def test_nonmigration_numbered_files_are_classified(self):
        self.repo.put('schema/pgsql/095_stray.sql', '-- stray')
        self.assertError('unregistered numbered schema file')
        (self.repo.root / 'schema/pgsql/095_stray.sql').unlink()
        self.repo.put('schema/pgsql/operations/upgrade_checks/095_orphan.sql', 'SELECT 1;')
        self.assertError('upgrade check without a deployable entry')
        (self.repo.root / 'schema/pgsql/operations/upgrade_checks/095_orphan.sql').unlink()
        loader = next(e for e in self.repo.entries if e['id'] == '100_load')
        self.repo.entries.remove(loader)
        self.repo.entries.insert(1, loader)
        self.assertError('loader and backfill entries must follow')

    def test_missing_companions(self):
        self.repo.register('095_new', 'migration', ['094_latest'], companions=False)
        errors = self.repo.errors()
        self.assertError('missing upgrade check', errors)
        self.assertError('missing isolated regression', errors)

    def test_missing_invalid_and_forward_dependencies(self):
        self.repo.register('095_new', 'migration', ['094_missing'])
        self.assertError('unknown requirement 094_missing')
        self.repo.entries[-3]['requires'] = ['100_load']
        self.assertError('requirement 100_load')
        self.repo.entries[-3]['requires'] = []
        self.assertError('must declare its requirements')
        self.repo.entries[-3]['requires'] = ['095_new']
        self.assertError('is not earlier')

    def test_ambiguous_order_is_refused(self):
        entries = self.repo.entries
        a = next(i for i, e in enumerate(entries) if e['id'] == '089_root')
        b = next(i for i, e in enumerate(entries) if e['id'] == '089_grants')
        entries[a], entries[b] = entries[b], entries[a]
        self.assertError('ambiguous order')

    def test_released_file_change_and_superseded_revision(self):
        self.repo.put('schema/pgsql/094_latest.sql', '-- edited after release\n')
        self.assertError('released migration changed')
        entry = next(e for e in self.repo.entries if e['id'] == '094_latest')
        old = entry['sha256']
        entry['sha256'] = hashlib.sha256(b'-- edited after release\n').hexdigest()
        entry['superseded_sha256'] = [old]
        self.assertError('requires revision_note')
        entry['revision_note'] = 'reviewed revision recognized by its upgrade check'
        self.assertEqual(self.repo.errors(), [])


class ConcurrentBranches(unittest.TestCase):
    """Two workers allocate the same number on separate branches from one base."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.repo = Repo(tmp.name)
        self.repo.baseline()
        self.repo.write()
        self.repo.git('init', '-q', '-b', 'main')
        self.repo.git('add', '-A')
        self.repo.git('commit', '-qm', 'base through 094')

    def branch(self, name, migration):
        self.repo.git('checkout', '-q', '-b', name, 'main')
        snapshot = list(self.repo.entries)
        self.repo.register(migration, 'migration', ['094_latest'])
        self.repo.write()
        self.repo.git('add', '-A')
        self.repo.git('commit', '-qm', migration)
        self.repo.entries = snapshot

    def check(self, base):
        return mm.main(['--root', str(self.repo.root), 'check', '--base', base])

    def test_second_branch_with_same_number_must_renumber(self):
        self.branch('worker-a', '095_heat_treatment')
        self.branch('worker-b', '095_other_feature')
        # Each branch is valid against the original base.
        for name in ('worker-a', 'worker-b'):
            self.repo.git('checkout', '-q', name)
            self.assertEqual(self.check('main'), 0)
        # Worker A merges first.
        self.repo.git('checkout', '-q', 'main')
        self.repo.git('merge', '-q', '--ff-only', 'worker-a')
        # Worker B rebased onto main: its registry edit conflicts textually ...
        self.repo.git('checkout', '-q', 'worker-b')
        rebase = subprocess.run(['git', '-C', str(self.repo.root), 'rebase', '-q', 'main'], capture_output=True)
        self.assertNotEqual(rebase.returncode, 0)
        subprocess.run(['git', '-C', str(self.repo.root), 'rebase', '--abort'], check=True)
        # ... and even a careless union of both registries is refused against the new base.
        merged = json.loads(self.repo.git('show', 'main:' + mm.MANIFEST))
        mine = json.loads((self.repo.root / mm.MANIFEST).read_text())
        merged['entries'].insert(-2, mine['entries'][-3])
        self.repo.put(mm.MANIFEST, json.dumps(merged))
        self.repo.git('checkout', '-q', 'main', '--', 'schema/pgsql/095_heat_treatment.sql',
                      'schema/pgsql/operations/upgrade_checks/095_heat_treatment.sql',
                      'schema/pgsql/tests/095_heat_treatment.sql')
        errors = mm.validate(self.repo.root, merged)
        self.assertTrue(any('prefix 095 is shared' in e for e in errors), errors)
        base = mm.load(self.repo.root, self.repo.git('show', 'main:' + mm.MANIFEST))
        self.assertTrue(any('095 is already allocated on the base branch' in e
                            for e in mm.compare_base(base, merged)))

    def test_released_base_entries_cannot_change_or_move(self):
        self.repo.git('checkout', '-q', '-b', 'editor', 'main')
        data = json.loads((self.repo.root / mm.MANIFEST).read_text())
        base = mm.load(self.repo.root, self.repo.git('show', 'main:' + mm.MANIFEST))
        moved = json.loads(json.dumps(data))
        moved['entries'][5], moved['entries'][6] = moved['entries'][6], moved['entries'][5]
        self.assertTrue(any('keep their order' in e for e in mm.compare_base(base, moved)))
        edited = json.loads(json.dumps(data))
        edited['entries'][4]['sha256'] = '0' * 64
        self.assertTrue(any('file changed from the base branch' in e for e in mm.compare_base(base, edited)))
        lower = json.loads(json.dumps(data))
        lower['entries'].insert(4, {'id': '090_late', 'kind': 'migration', 'path': 'schema/pgsql/090_late.sql',
                                    'sha256': '0' * 64, 'requires': ['086_base']})
        self.assertTrue(any('sorts before base migration' in e for e in mm.compare_base(base, lower)))

    def test_base_without_registry_is_a_notice(self):
        self.repo.git('checkout', '-q', '--orphan', 'pre-registry')
        self.repo.git('rm', '-q', '--cached', mm.MANIFEST)
        self.repo.git('commit', '-qm', 'pre-registry')
        self.repo.git('checkout', '-q', '-f', 'main')
        self.assertEqual(self.check('pre-registry'), 0)
        self.assertEqual(self.check('no-such-ref'), 1)


if __name__ == '__main__':
    unittest.main()
