"""Exercise registry-driven discovery and failure behavior without a live database."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / 'deploy_latest_migrations.sh'
VALIDATOR = Path(__file__).resolve().parents[1] / 'migration_manifest.py'


class MigrationDiscovery(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.put('scripts/deploy_latest_migrations.sh', SCRIPT.read_text())
        self.put('scripts/migration_manifest.py', VALIDATOR.read_text())
        self.entries = []
        self.register('001_tables', 'baseline', text='never execute')
        self.register('086_baseline', 'baseline', text='never execute')
        self.put('schema/pgsql/operations/999_manual.sql', 'never execute')  # unregistered operator script
        self.add('088_first', ['086_baseline'])
        self.add('089_second', ['088_first'])
        self.register('089_grants', 'operation', ['089_second'], text='apply 089_grants')
        self.put('schema/pgsql/operations/upgrade_checks/089_grants.sql', 'probe 089_grants;')
        self.add('093_future', ['086_baseline'])  # deliberately not in the original release
        self.register('100_load', 'loader', text='never execute')
        self.register('124_backfill', 'backfill', text='never execute')
        self.write_registry()
        self.git('init', '-q')
        self.commit()
        self.put('bin/docker', """#!/usr/bin/env python3
import os, pathlib, re, sys
root = pathlib.Path(os.environ['FAKE_ROOT'])
args = sys.argv[1:]
if args[0] == 'inspect':
    print('true')
elif '-Atc' in args:
    print('true')
else:
    sql = sys.stdin.read()
    if 'BEGIN READ ONLY;' in sql:
        name = re.search(r'probe (\\w+)', sql).group(1)
        print('unknown' if os.environ.get('UNKNOWN') == name else
              'applied' if (root / name).exists() else 'pending')
    else:
        name = re.fullmatch(r'apply (\\w+)', sql).group(1)
        with (root / 'writes').open('a') as stream:
            stream.write(name + '\\n')
        (root / name).touch()
""")
        (self.root/'bin/docker').chmod(0o755)

    def put(self, name, text):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def register(self, name, kind, requires=(), text=None):
        folder = 'schema/pgsql/operations' if kind == 'operation' else 'schema/pgsql'
        path = f'{folder}/{name}.sql'
        self.put(path, text if text is not None else f'apply {name}')
        entry = {'id': name, 'kind': kind, 'path': path, 'released': False,
                 'sha256': hashlib.sha256((self.root / path).read_bytes()).hexdigest()}
        if requires:
            entry['requires'] = list(requires)
        ordered = [e for e in self.entries if e['kind'] not in ('loader', 'backfill')]
        tail = [e for e in self.entries if e['kind'] in ('loader', 'backfill')]
        (tail if kind in ('loader', 'backfill') else ordered).append(entry)
        self.entries = ordered + tail

    def write_registry(self, **changes):
        data = {'format': 1, 'deployment_baseline': '086_baseline', 'reserved_prefixes': ['087'],
                'legacy_exceptions': [{'prefix': '089', 'ids': ['089_grants', '089_second'],
                                       'reason': 'fixture root and grants'}],
                'entries': self.entries}
        data.update(changes)
        self.put('schema/pgsql/migrations.json', json.dumps(data, indent=2))

    def add(self, name, requires):
        self.register(name, 'migration', requires)
        self.put(f'schema/pgsql/operations/upgrade_checks/{name}.sql', f'probe {name};')
        self.put(f'schema/pgsql/tests/{name}.sql', 'never execute test on deployment target')

    def git(self, *args):
        subprocess.run(['git', '-C', str(self.root), *args], check=True, capture_output=True)

    def commit(self):
        self.git('add', 'schema', 'scripts')
        self.git('-c', 'user.name=Test', '-c', 'user.email=test@example.invalid',
                 'commit', '-qm', 'reviewed fixture')

    def invoke(self, *args, **extra):
        env = dict(os.environ, MP_DOCKER_DIRECT='1', FAKE_ROOT=str(self.root),
                   PATH=str(self.root/'bin') + os.pathsep + os.environ['PATH'], **extra)
        return subprocess.run(['bash', str(self.root/'scripts/deploy_latest_migrations.sh'),
                               '--user', 'test', '--skip-verify', *args],
                              env=env, text=True, capture_output=True)

    def test_plan_discovers_future_and_excludes_historical(self):
        ans = self.invoke('--test-plan')
        self.assertEqual(ans.returncode, 0, ans.stderr)
        self.assertEqual(ans.stdout.splitlines(), [
            'schema/pgsql/tests/088_first.sql', 'schema/pgsql/tests/089_second.sql',
            'schema/pgsql/tests/093_future.sql'])
        self.assertFalse((self.root/'writes').exists())

    def test_dry_run_never_applies_then_normal_run_and_rerun(self):
        ans = self.invoke('--dry-run')
        self.assertEqual(ans.returncode, 0, ans.stderr)
        self.assertIn('PENDING (dry-run): 088_first.sql', ans.stdout)
        self.assertIn('DEFERRED_CHECK', ans.stdout)
        self.assertFalse((self.root/'writes').exists())
        ans = self.invoke()
        self.assertEqual(ans.returncode, 0, ans.stderr)
        expected = ['088_first', '089_second', '089_grants', '093_future']
        self.assertEqual((self.root/'writes').read_text().splitlines(), expected)
        ans = self.invoke()
        self.assertEqual(ans.returncode, 0, ans.stderr)
        self.assertIn('applied=0 already_applied=4', ans.stdout)
        self.assertEqual((self.root/'writes').read_text().splitlines(), expected)

    def test_unknown_stops(self):
        ans = self.invoke(UNKNOWN='088_first')
        self.assertNotEqual(ans.returncode, 0)
        self.assertIn('UNKNOWN MIGRATION STATE', ans.stderr)
        self.assertFalse((self.root/'writes').exists())

    def test_unregistered_migration_fails_before_database(self):
        self.put('schema/pgsql/094_unreviewed.sql', 'never execute')
        self.commit()
        ans = self.invoke()
        self.assertNotEqual(ans.returncode, 0)
        self.assertIn('unregistered numbered schema file', ans.stderr)
        self.assertFalse((self.root/'writes').exists())

    def test_missing_test_and_dirty_sql_fail(self):
        (self.root/'schema/pgsql/tests/093_future.sql').unlink()
        ans = self.invoke()
        self.assertNotEqual(ans.returncode, 0)
        self.assertIn('differ from HEAD', ans.stderr)
        self.assertFalse((self.root/'writes').exists())
        self.git('add', '-A', 'schema')
        self.git('-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', 'commit', '-qm', 'drop test')
        ans = self.invoke()
        self.assertNotEqual(ans.returncode, 0)
        self.assertIn('missing isolated regression', ans.stderr)
        self.assertFalse((self.root/'writes').exists())

    def test_registry_order_not_filename_order_is_executed(self):
        # The registry, not a directory listing, decides membership and order.
        ans = self.invoke()
        self.assertEqual(ans.returncode, 0, ans.stderr)
        self.assertNotIn('999_manual', (self.root/'writes').read_text())
        self.assertNotIn('100_load', (self.root/'writes').read_text())

    def test_applied_upgrade_with_pending_requirement_is_refused(self):
        (self.root/'089_second').touch()  # installed out of order: 088_first still pending
        ans = self.invoke()
        self.assertNotEqual(ans.returncode, 0)
        self.assertIn('CONFLICTING MIGRATION STATE: 089_second', ans.stderr)
        self.assertFalse((self.root/'writes').exists())
        ans = self.invoke('--dry-run')
        self.assertNotEqual(ans.returncode, 0)
        self.assertIn('CONFLICTING MIGRATION STATE', ans.stderr)


if __name__ == '__main__':
    unittest.main()
