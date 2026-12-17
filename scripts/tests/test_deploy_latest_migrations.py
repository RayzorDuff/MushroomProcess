"""Exercise discovery and failure behavior without a live database."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / 'deploy_latest_migrations.sh'


class MigrationDiscovery(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.put('scripts/deploy_latest_migrations.sh', SCRIPT.read_text())
        self.put('schema/pgsql/001_tables.sql', 'never execute')
        self.put('schema/pgsql/100_load.sql', 'never execute')
        self.put('schema/pgsql/124_operator_identity_backfill_and_review_integration.sql', 'never execute')
        self.put('schema/pgsql/operations/999_manual.sql', 'never execute')
        self.add('088_first')
        self.add('089_second')
        self.add('093_future')  # deliberately not in the original release
        self.put('schema/pgsql/operations/089_grants.sql', 'apply 089_grants')
        self.put('schema/pgsql/operations/upgrade_checks/089_grants.sql', 'probe 089_grants;')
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

    def add(self, name):
        self.put(f'schema/pgsql/{name}.sql', f'apply {name}')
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

    def test_missing_probe_fails_before_database(self):
        self.put('schema/pgsql/094_unreviewed.sql', 'never execute')
        self.commit()
        ans = self.invoke()
        self.assertNotEqual(ans.returncode, 0)
        self.assertIn('Missing or invalid required file', ans.stderr)
        self.assertFalse((self.root/'writes').exists())

    def test_missing_test_and_dirty_sql_fail(self):
        (self.root/'schema/pgsql/tests/093_future.sql').unlink()
        ans = self.invoke()
        self.assertNotEqual(ans.returncode, 0)
        self.assertIn('differ from HEAD', ans.stderr)
        self.assertFalse((self.root/'writes').exists())
        self.commit()
        ans = self.invoke()
        self.assertNotEqual(ans.returncode, 0)
        self.assertIn('Missing or invalid required file', ans.stderr)


if __name__ == '__main__':
    unittest.main()
