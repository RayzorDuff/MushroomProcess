"""Collision-safe migration registry validation (#186). Synthetic repositories only."""
import contextlib
import hashlib
import io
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
        folder = {'operation': 'schema/pgsql/operations', 'migration': mm.ACTIVE}.get(kind, mm.BOOTSTRAP)
        path = f'{folder}/{name}.sql'
        self.put(path, f'-- {name}\n')
        entry = {'id': name, 'kind': kind, 'path': path, 'released': released,
                 'sha256': hashlib.sha256((self.root / path).read_bytes()).hexdigest()}
        if kind in ('migration', 'operation'):
            entry['release'] = '1.5.0'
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
        self.put('schema/pgsql/base/001_schema.sql', '-- current base\n')
        self.put('schema/pgsql/operations/release_checks/1.4.0.sql', "SELECT 'applied';\n")
        data = {'format': 2, 'published_release': '1.4.0', 'target_release': '1.5.0',
                'base': ['schema/pgsql/base/001_schema.sql'], 'reserved_prefixes': ['087'],
                'releases': [{'version': '1.4.0', 'from': None, 'runnable': False, 'note': 'fixture start',
                              'installed_check': 'schema/pgsql/operations/release_checks/1.4.0.sql'},
                             {'version': '1.5.0', 'from': '1.4.0', 'runnable': True}],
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

    def publish(self, version):
        """Commit everything and tag it, as a published release."""
        if not (self.root / '.git').exists():
            self.git('init', '-q', '-b', 'main')
        self.git('add', '-A')
        self.git('commit', '-qm', f'release {version}')
        self.git('tag', f'v{version}')

    def baseline(self):
        self.register('001_tables', 'bootstrap')
        self.register('051_first', 'bootstrap')
        self.register('051_second', 'bootstrap')
        self.exceptions.append({'prefix': '051', 'ids': ['051_first', '051_second'], 'reason': 'legacy pair'})
        self.register('086_base', 'bootstrap')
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
            '088_upgrade|migrations/088_upgrade.sql|migration|086_base',
            '089_root|migrations/089_root.sql|migration|088_upgrade',
            '089_grants|operations/089_grants.sql|operation|089_root',
            '094_latest|migrations/094_latest.sql|migration|086_base'])
        self.assertEqual(mm.plan(data, 'deploy'), mm.plan(json.loads(json.dumps(data)), 'deploy'))
        self.assertEqual(mm.plan(data, 'rebuild'), ['schema/pgsql/base/001_schema.sql'])
        replay = mm.plan(data, 'replay')
        self.assertNotIn('schema/pgsql/history/bootstrap/100_load.sql', replay)
        self.assertNotIn('schema/pgsql/operations/089_grants.sql', replay)
        self.assertEqual(replay[:3], [f'schema/pgsql/history/bootstrap/{n}.sql'
                                      for n in ('001_tables', '051_first', '051_second')])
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
        self.repo.put('schema/pgsql/migrations/094_latest.sql', '-- edited after release\n')
        self.assertError('released migration changed')
        entry = next(e for e in self.repo.entries if e['id'] == '094_latest')
        old = entry['sha256']
        entry['sha256'] = hashlib.sha256(b'-- edited after release\n').hexdigest()
        entry['superseded_sha256'] = [old]
        self.assertError('requires revision_note')
        entry['revision_note'] = 'reviewed revision recognized by its upgrade check'
        self.assertEqual(self.repo.errors(), [])


class ReleaseTransitions(unittest.TestCase):
    """Release hops, archive rotation and provenance."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.repo = Repo(tmp.name)
        self.repo.baseline()
        self.repo.write()
        self.repo.publish('1.5.0')

    def load(self):
        return mm.load(self.repo.root)

    def test_rotation_then_sequential_hops(self):
        before = {e['id']: (e['sha256'], e['path']) for e in self.load()['entries']}
        self.assertEqual(mm.main(['--root', str(self.repo.root), 'rotate', '--next', '1.6.0']), 0)
        data = self.load()
        self.assertEqual(mm.validate(self.repo.root, data), [])
        self.assertEqual((data['published_release'], data['target_release']), ('1.5.0', '1.6.0'))
        for entry in data['entries']:
            self.assertEqual(entry['sha256'], before[entry['id']][0])
            if entry['kind'] == 'migration':
                self.assertEqual(entry['path'], f"schema/pgsql/migrations/archive/v1.5.0/{entry['id']}.sql")
        self.assertFalse(list((self.repo.root / mm.ACTIVE).glob('*.sql')))
        # The new batch is empty: an explicit no-op transition, while older sources run the archive.
        self.assertEqual(mm.plan(data, 'deploy', '1.5.0'), [])
        self.assertEqual(mm.plan(data, 'hops', '1.4.0'), ['1.4.0|1.5.0|4', '1.5.0|1.6.0|0'])
        # A later migration runs after the archived hop.
        entry = self.repo.register('095_next', 'migration', ['094_latest'])
        entry['release'] = '1.6.0'
        data['entries'].insert(-2, entry)
        self.assertEqual(mm.validate(self.repo.root, data), [])
        self.assertEqual([line.split('|')[0] for line in mm.plan(data, 'deploy', '1.4.0')],
                         ['088_upgrade', '089_root', '089_grants', '094_latest', '095_next'])
        self.assertEqual([line.split('|')[0] for line in mm.plan(data, 'deploy')], ['095_next'])

    def test_rotation_refuses_older_release_and_existing_archive(self):
        self.assertEqual(mm.main(['--root', str(self.repo.root), 'rotate', '--next', '1.5.0']), 1)
        (self.repo.root / mm.ARCHIVE / 'v1.5.0').mkdir(parents=True)
        self.assertEqual(mm.main(['--root', str(self.repo.root), 'rotate', '--next', '1.6.0']), 1)

    def rotate(self, following='1.6.0'):
        return mm.main(['--root', str(self.repo.root), 'rotate', '--next', following])

    def merged_after_tag(self, name='095_late', released=True):
        self.repo.register(name, 'migration', ['094_latest'], released=released)
        self.repo.write()
        self.repo.git('add', '-A')
        self.repo.git('commit', '-qm', name)

    def test_rotation_needs_the_published_tag(self):
        self.repo.git('tag', '-d', 'v1.5.0')
        before = (self.repo.root / mm.MANIFEST).read_text()
        self.assertEqual(self.rotate(), 1)
        self.assertEqual((self.repo.root / mm.MANIFEST).read_text(), before)
        self.assertFalse((self.repo.root / mm.ARCHIVE).exists())

    def test_entry_merged_after_the_tag_moves_to_the_next_transition(self):
        self.merged_after_tag()
        self.assertEqual(self.rotate(), 0)
        data = self.load()
        self.assertEqual(mm.validate(self.repo.root, data), [])
        record = json.loads((self.repo.root / mm.ARCHIVE / 'v1.5.0/transition.json').read_text())
        self.assertNotIn('095_late', [m['id'] for m in record['migrations']])
        # An installation of the published release still receives it.
        self.assertEqual(mm.plan(data, 'deploy', '1.5.0'),
                         ['095_late|migrations/095_late.sql|migration|094_latest'])
        self.assertEqual(mm.plan(data, 'hops', '1.4.0'), ['1.4.0|1.5.0|4', '1.5.0|1.6.0|1'])
        # The pull request that rotates passes the base comparison ...
        self.assertEqual(mm.main(['--root', str(self.repo.root), 'check', '--base', 'main']), 0)
        # ... but a published entry may not be moved the same way.
        base = mm.load(self.repo.root, self.repo.git('show', 'main:' + mm.MANIFEST))
        moved = json.loads(json.dumps(data))
        next(e for e in moved['entries'] if e['id'] == '094_latest')['release'] = '1.6.0'
        self.assertTrue(any('094_latest: release changed' in e
                            for e in mm.compare_base(base, moved, frozenset({'095_late'}))))

    def test_rotation_refuses_sql_that_differs_from_the_tag(self):
        entry = next(e for e in self.repo.entries if e['id'] == '094_latest')
        self.repo.put(entry['path'], '-- edited after publication\n')
        entry['sha256'] = hashlib.sha256((self.repo.root / entry['path']).read_bytes()).hexdigest()
        self.repo.write()
        self.assertEqual(mm.validate(self.repo.root, self.load()), [])
        self.assertEqual(self.rotate(), 1)
        self.assertFalse((self.repo.root / mm.ARCHIVE).exists())

    def test_rotation_refuses_an_unpublished_entry_before_a_published_one(self):
        self.repo.register('093_late', 'migration', ['086_base'])
        late = next(e for e in self.repo.entries if e['id'] == '093_late')
        self.repo.entries.remove(late)
        self.repo.entries.insert([e['id'] for e in self.repo.entries].index('094_latest'), late)
        self.repo.write()
        self.assertEqual(mm.validate(self.repo.root, self.load()), [])
        self.assertEqual(self.rotate(), 1)

    def test_new_entry_cannot_join_a_published_transition(self):
        self.assertEqual(self.rotate(), 0)
        base = self.load()
        head = json.loads(json.dumps(base))
        entry = self.repo.register('095_next', 'migration', ['094_latest'])  # Written before the rotation.
        head['entries'].insert(-2, entry)
        self.assertTrue(any('095_next: a new migration must join the active transition to 1.6.0' in e
                            for e in mm.compare_base(base, head)))
        entry['release'] = '1.6.0'
        self.assertEqual(mm.compare_base(base, head), [])

    def test_open_batch_of_a_published_release_is_noticed(self):
        self.merged_after_tag()
        shown = io.StringIO()
        with contextlib.redirect_stdout(shown):
            self.assertEqual(mm.main(['--root', str(self.repo.root), 'check']), 0)
        self.assertIn('1.5.0 is already published but its batch is still open', shown.getvalue())
        self.assertIn('Entries not in the tag: 095_late', shown.getvalue())

    def test_tampered_or_misplaced_archive_is_refused(self):
        mm.main(['--root', str(self.repo.root), 'rotate', '--next', '1.6.0'])
        record = self.repo.root / mm.ARCHIVE / 'v1.5.0/transition.json'
        record.write_text(record.read_text().replace('089_root', '089_other'))
        errors = mm.validate(self.repo.root, self.load())
        self.assertTrue(any('archived transition record differs' in e for e in errors), errors)

    def test_unsupported_newer_and_current_sources_are_refused(self):
        data = self.load()
        for source, message in (('1.5.0', 'downgrades are refused'), ('2.0.0', 'downgrades are refused'),
                                ('1.3.0', 'not a recorded published release'), ('main', 'Invalid release version')):
            with self.assertRaisesRegex(mm.Invalid, message):
                mm.plan(data, 'deploy', source)

    def test_repository_support_floor_and_empty_hop(self):
        data = mm.load(ROOT)
        self.assertEqual(mm.plan(data, 'hops', '1.3.0')[0], '1.3.0|1.4.0|0')
        self.assertEqual(mm.plan(data, 'deploy', '1.3.0'), mm.plan(data, 'deploy', '1.4.0'))
        for source in ('1.1.0', '1.2.0'):
            with self.assertRaisesRegex(mm.Invalid, 'Unsupported source release'):
                mm.plan(data, 'deploy', source)

    def test_relocated_released_bytes_match_published_tags(self):
        data = mm.load(ROOT)
        tagged = subprocess.run(['git', '-C', str(ROOT), 'rev-parse', '-q', '--verify', 'v1.4.0^{commit}'],
                                capture_output=True)
        if tagged.returncode:
            self.skipTest('published tags are not available in this checkout')
        listed = subprocess.run(['git', '-C', str(ROOT), 'ls-tree', '--name-only', 'v1.4.0', 'schema/pgsql/'],
                                capture_output=True, text=True, check=True).stdout.split()
        released = {name for name in listed if name.endswith('.sql')}
        self.assertEqual(released, {e['origin_path'] for e in data['entries'] if e.get('origin_path') in released})
        for entry in data['entries']:
            if entry.get('origin_path') in released:
                original = subprocess.run(['git', '-C', str(ROOT), 'show', f"v1.4.0:{entry['origin_path']}"],
                                          capture_output=True, check=True).stdout
                self.assertEqual((ROOT / entry['path']).read_bytes(), original, entry['id'])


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
        self.repo.git('checkout', '-q', 'main', '--', 'schema/pgsql/migrations/095_heat_treatment.sql',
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
        lower['entries'].insert(4, {'id': '090_late', 'kind': 'migration', 'path': 'schema/pgsql/migrations/090_late.sql', 'release': '1.5.0',
                                    'sha256': '0' * 64, 'requires': ['086_base']})
        self.assertTrue(any('sorts before base migration' in e for e in mm.compare_base(base, lower)))

    def run_main(self, *arguments):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            status = mm.main(['--root', str(self.repo.root), *arguments])
        return status, out.getvalue(), err.getvalue()

    def survey(self):
        return self.run_main('survey', '--base', 'main', '--refs', 'refs/heads')

    def test_survey_reports_open_branches_that_claim_one_number(self):
        self.branch('worker-a', '095_heat_treatment')
        self.branch('worker-b', '095_other_feature')
        self.branch('worker-c', '096_third')
        status, out, err = self.survey()
        self.assertEqual(status, 1)
        self.assertIn('number 095 is claimed by different migrations: 095_heat_treatment on refs/heads/worker-a; '
                      '095_other_feature on refs/heads/worker-b', err)
        self.assertNotIn('096', err)
        self.assertEqual(self.survey(), (status, out, err))  # Same refs, same report.
        # The allocation that only looks at the base would repeat the number again.
        self.repo.git('checkout', '-q', 'main')
        self.assertEqual(self.run_main('next-id')[1], '095\n')
        self.assertEqual(self.run_main('next-id', '--base', 'main', '--refs', 'refs/heads')[1], '097\n')

    def test_survey_accepts_stacked_and_ignores_merged_branches(self):
        self.branch('parent', '095_parent')
        self.repo.git('checkout', '-q', '-b', 'child')
        self.assertEqual(self.survey()[0], 0)  # Same commit on both.
        self.repo.put('note', 'child only')
        self.repo.git('add', '-A')
        self.repo.git('commit', '-qm', 'child')
        status, out, _ = self.survey()
        self.assertEqual(status, 0)
        self.assertIn('refs/heads/child refs/heads/parent', out)
        self.repo.git('checkout', '-q', 'main')
        self.repo.git('merge', '-q', '--ff-only', 'parent')
        self.repo.git('branch', '-q', '-D', 'child')
        self.assertIn('MIGRATION_SURVEY_OK: 0 unmerged migrations', self.survey()[1])

    def test_survey_sees_a_number_merged_after_the_branch_was_cut(self):
        self.branch('worker-a', '095_heat_treatment')
        self.branch('worker-b', '095_other_feature')
        self.repo.git('checkout', '-q', 'main')
        self.repo.git('merge', '-q', '--ff-only', 'worker-a')
        status, _, err = self.survey()
        self.assertEqual(status, 1)
        self.assertIn('number 095 is already allocated on the base branch: 095_other_feature', err)

    def test_unreadable_branch_registry_is_unknown_not_free(self):
        self.repo.git('checkout', '-q', '-b', 'broken', 'main')
        self.repo.put(mm.MANIFEST, '{"format": 2,')
        self.repo.git('add', '-A')
        self.repo.git('commit', '-qm', 'broken')
        self.repo.git('checkout', '-q', 'main')
        status, _, err = self.survey()
        self.assertEqual(status, 1)
        self.assertIn('unreadable registry, its claims are unknown: refs/heads/broken', err)
        self.assertEqual(self.run_main('next-id', '--base', 'main', '--refs', 'refs/heads')[0], 1)

    def test_base_without_registry_is_a_notice(self):
        self.repo.git('checkout', '-q', '--orphan', 'pre-registry')
        self.repo.git('rm', '-q', '--cached', mm.MANIFEST)
        self.repo.git('commit', '-qm', 'pre-registry')
        self.repo.git('checkout', '-q', '-f', 'main')
        self.assertEqual(self.check('pre-registry'), 0)
        self.assertEqual(self.check('no-such-ref'), 1)


if __name__ == '__main__':
    unittest.main()
