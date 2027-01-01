#!/usr/bin/env python3
"""Upgrade a populated published 1.4.0 database with the real installer (RootedOps #361).

Needs a disposable PostgreSQL cluster reachable both through libpq (PGHOST/PGUSER/
PGPASSWORD) and as the docker container MP_ACCEPT_CONTAINER, plus the v1.4.0 tag.
Creates and drops only databases prefixed mp_accept_.
"""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[3]
CONTAINER = os.environ['MP_ACCEPT_CONTAINER']
USER = os.environ.get('MP_ACCEPT_USER', os.environ.get('PGUSER', 'postgres'))
SOURCE = os.environ.get('MP_ACCEPT_SOURCE', '1.4.0')
DATABASES = ('mp_accept_up', 'mp_accept_empty', 'mp_accept_clean', 'mp_accept_restored',
             'mp_accept_normal')
LOSE_AT = 'MP_ACCEPT_LOSE_AT'

# Stands in front of docker: ends the backend just before the chosen file commits.
SHIM = """#!/usr/bin/env python3
import os, subprocess, sys
args = sys.argv[1:]
marker = os.environ.get('MP_ACCEPT_LOSE_AT')
# The advisory-lock session (psql -X -qAt) stays open, so its input is never buffered.
if not marker or '-i' not in args or '-X -qAt' in ' '.join(args):
    os.execv(REAL, [REAL, *args])
body = sys.stdin.buffer.read()
if not body.startswith(open(marker, 'rb').read()):
    sys.exit(subprocess.run([REAL, *args], input=body).returncode)
head, commit, tail = body.rpartition(b'\\nCOMMIT;')
assert commit, 'interrupted file must be one transaction'
sys.exit(subprocess.run([REAL, *args], input=head + b'\\nSELECT pg_terminate_backend(pg_backend_pid());' + commit + tail).returncode)
"""


def run(*command, check=True, **kwargs):
    result = subprocess.run([str(c) for c in command], capture_output=True, text=True, **kwargs)
    if check and result.returncode:
        raise AssertionError(f'{command[0]} failed: {(result.stderr or result.stdout)[-2000:]}')
    return result


def psql(database, sql=None, file=None, check=True):
    command = ['psql', '-X', '-q', '-At', '-v', 'ON_ERROR_STOP=1', '-d', database]
    command += ['-f', file] if file else ['-f', '-']
    return run(*command, check=check, **({} if file else {'input': sql})).stdout.strip()


def check(label, condition, detail=''):
    if not condition:
        raise AssertionError(f'{label} {detail}')
    print('ok -', label, flush=True)


def provision(database):
    """Restricted shipping and catalog roles: the operator step between apply and verify."""
    for name in ('066_shipping_provision', '073_pickup_provision', '074_catalog_provision',
                 '089_shipping_tracking_grants'):
        psql(database, file=ROOT / f'schema/pgsql/operations/{name}.sql')


def portable(sql):
    """A newer pg_dump/pg_restore client emits a setting an older server rejects."""
    return '\n'.join(line for line in sql.splitlines() if not line.startswith('SET transaction_timeout')) + '\n'


def create(name):
    run('dropdb', '--if-exists', name)
    run('createdb', name)


def published(database):
    """Exactly the files a 1.4.0 installation ran, read from the published tag."""
    registry = json.loads((ROOT / 'schema/pgsql/migrations.json').read_text())
    entries = {e['path']: e for e in registry['entries']}
    create(database)
    with tempfile.TemporaryDirectory() as temporary:
        archive = Path(temporary) / 'released.tar'
        run('git', '-C', ROOT, 'archive', '-o', archive, f'v{SOURCE}', 'schema/pgsql')
        shutil.unpack_archive(archive, temporary)
        for line in run(sys.executable, ROOT / 'scripts/migration_manifest.py', 'plan', 'replay').stdout.split():
            entry = entries[line]
            release = entry.get('release')
            if entry['kind'] != 'bootstrap' and (release is None or release > SOURCE):
                continue
            psql(database, file=Path(temporary) / entry['origin_path'])


POPULATE = """
INSERT INTO public.locations(name,active,type) VALUES ('UP-STORE',true,'Storage');
INSERT INTO public.strains(strain_id,species_strain,active) VALUES ('UP-OYSTER','Synthetic Oyster',true);
INSERT INTO public.items(item_id,name,category,active) VALUES ('UP-BAG','Synthetic bag','fruiting_block',true);
INSERT INTO public.products(product_id,item_id,strain_id,storage_location_id,use_by,net_weight_oz)
  SELECT 'UP-PRODUCT-'||n, i.nocopk, s.nocopk, l.nocopk, CURRENT_DATE+30, 80
  FROM generate_series(1,3) n, public.items i, public.strains s, public.locations l
  WHERE i.item_id='UP-BAG' AND s.strain_id='UP-OYSTER' AND l.name='UP-STORE';
"""
PRESERVED = ('locations', 'strains', 'items', 'products')


def columns(database, table):
    return psql(database, f"""SELECT string_agg(quote_ident(column_name), ',' ORDER BY ordinal_position)
      FROM information_schema.columns WHERE table_schema='public' AND table_name='{table}'
      AND column_name NOT IN ('updated_at','nc_updated_at');""")


def rows(database, shape):
    return {t: psql(database, f'SELECT to_jsonb(r)::text FROM (SELECT {shape[t]} FROM public.{t}) r ORDER BY 1;')
            for t in PRESERVED}


def normalized_schema(database):
    """One dump and reload first, so both sides carry PostgreSQL's canonical text."""
    create('mp_accept_normal')
    psql('mp_accept_normal', 'DROP SCHEMA public CASCADE;')
    dumped = run('pg_dump', '--schema-only', '--schema=public', '-d', database).stdout
    psql('mp_accept_normal', portable(dumped))
    text = run('pg_dump', '--schema-only', '--schema=public', '-d', 'mp_accept_normal').stdout
    return sorted(line.rstrip(',') for line in text.splitlines()
                  if line and not line.startswith(('\\', '--')))


class Installer:
    def __init__(self, repo, bindir, backup):
        self.repo, self.backup = repo, backup
        self.env = {**os.environ, 'MP_DOCKER_DIRECT': '1', 'PATH': f"{bindir}:{os.environ['PATH']}"}

    def __call__(self, database, *extra, source=SOURCE, evidence=True, lose_at=None, ok=True):
        command = ['bash', self.repo / 'scripts/deploy_latest_migrations.sh', '--container', CONTAINER,
                   '--database', database, '--user', USER, '--reviewed-direct-login', 'off', '--from', source]
        if evidence:
            command += ['--backup-evidence', self.backup, '--maintenance-reference', 'ci-isolated']
        env = {**self.env, **({LOSE_AT: str(lose_at)} if lose_at else {})}
        result = run(*command, *extra, env=env, check=False)
        if (result.returncode == 0) is not ok:
            raise AssertionError(f'installer exit {result.returncode}: {(result.stderr + result.stdout)[-2500:]}')
        return result.stdout + result.stderr


def main():
    registry = json.loads((ROOT / 'schema/pgsql/migrations.json').read_text())
    target = registry['target_release']
    with tempfile.TemporaryDirectory() as temporary:
        work = Path(temporary)
        (work / 'bin').mkdir()
        shim = work / 'bin/docker'
        shim.write_text(SHIM.replace('REAL', repr(shutil.which('docker'))))
        shim.chmod(0o755)
        backup = work / 'before.dump'
        install = Installer(ROOT, work / 'bin', backup)

        published('mp_accept_up')
        psql('mp_accept_up', POPULATE)
        shape = {t: columns('mp_accept_up', t) for t in PRESERVED}
        before = rows('mp_accept_up', shape)
        run('pg_dump', '-Fc', '-f', backup, '-d', 'mp_accept_up')

        schema_before = normalized_schema('mp_accept_up')
        plan = install('mp_accept_up', '--dry-run')
        check('plan is read-only', 'PLAN_OK' in plan and normalized_schema('mp_accept_up') == schema_before)
        check('apply without backup evidence is refused',
              'backup-evidence' in install('mp_accept_up', evidence=False, ok=False))
        check('an older unsupported source is refused', 'nsupported' in install('mp_accept_up', source='1.2.0', ok=False))
        check('the target as source (downgrade or equal) is refused',
              bool(install('mp_accept_up', source=target, ok=False)))
        check('verify fails while migrations are pending', 'VERIFY FAILED' in install('mp_accept_up', '--verify', ok=False))

        deploy = run(sys.executable, ROOT / 'scripts/migration_manifest.py', 'plan', 'deploy', '--from', SOURCE).stdout
        files = [ROOT / 'schema/pgsql' / line.split('|')[1] for line in deploy.split()]
        transactional = [f for f in files if '\nCOMMIT;' in f.read_text()]
        for lost in (transactional[0], transactional[len(transactional) // 2], transactional[-1]):
            output = install('mp_accept_up', lose_at=lost, ok=False)
            check(f'connection lost in {lost.stem} stops the run', f'APPLYING: {lost.relative_to(ROOT / "schema/pgsql").as_posix()}' in output)
            state = psql('mp_accept_up', file=ROOT / f'schema/pgsql/operations/upgrade_checks/{lost.stem}.sql')
            check(f'{lost.stem} is still pending', state == 'pending', state)
        check('resume completes', 'DEPLOY_LATEST_MIGRATIONS_OK' in install('mp_accept_up', '--skip-verify'))
        provision('mp_accept_up')
        rerun = install('mp_accept_up')
        check('rerun is a no-op and verifies the roles', ' applied=0 ' in rerun and 'ROLE_VERIFICATION_OK' in rerun,
              '\n'.join(line for line in rerun.splitlines() if 'APPL' in line)[-600:])
        check('verify passes', 'VERIFY_OK' in install('mp_accept_up', '--verify'))

        after = rows('mp_accept_up', shape)
        for table in PRESERVED:
            missing = set(before[table].splitlines()) - set(after[table].splitlines())
            check(f'{table} rows are preserved', before[table] and not missing, str(sorted(missing)[:2]))

        create('mp_accept_clean')
        for line in run(sys.executable, ROOT / 'scripts/migration_manifest.py', 'plan', 'rebuild').stdout.split():
            psql('mp_accept_clean', file=ROOT / line)
        provision('mp_accept_clean')
        upgraded, fresh = normalized_schema('mp_accept_up'), normalized_schema('mp_accept_clean')
        check('upgraded schema and grants equal a clean install', upgraded == fresh,
              str((sorted(set(upgraded) - set(fresh))[:5], sorted(set(fresh) - set(upgraded))[:5])))

        published('mp_accept_empty')
        install('mp_accept_empty', '--skip-verify')
        counts = ("SELECT string_agg(format('%s=%s', relname, (xpath('/row/c/text()', query_to_xml(format("
                  "'SELECT count(*) AS c FROM public.%I', relname), false, true, '')))[1]), ',' ORDER BY relname) "
                  "FROM pg_class WHERE relnamespace='public'::regnamespace AND relkind='r';")
        upgraded, clean = psql('mp_accept_empty', counts).split(','), psql('mp_accept_clean', counts).split(',')
        check('reference data row counts equal a clean install', upgraded == clean,
              str((sorted(set(upgraded) - set(clean)), sorted(set(clean) - set(upgraded)))))

        create('mp_accept_restored')
        psql('mp_accept_restored', portable(run('pg_restore', '-f', '-', backup).stdout))
        check('the backup restores the pre-upgrade data', rows('mp_accept_restored', shape) == before)

        base = ROOT / 'schema/pgsql/base/001_schema.sql'
        refused = run('psql', '-X', '-v', 'ON_ERROR_STOP=1', '-d', 'mp_accept_restored', '-f', base, check=False)
        check('the current base refuses a populated database',
              refused.returncode != 0 and rows('mp_accept_restored', shape) == before)

        # A hypothetical next release: the finished batch is archived and runs from there.
        rotated = work / 'rotated'
        run('git', 'clone', '-q', ROOT, rotated)
        run('git', '-C', rotated, 'tag', '-f', f'v{target}')  # Publish the whole batch, in this clone only.
        run(sys.executable, rotated / 'scripts/migration_manifest.py', '--root', rotated, 'rotate', '--next', '1.9.0')
        run('git', '-C', rotated, 'add', '-A')
        run('git', '-C', rotated, '-c', 'user.name=ci', '-c', 'user.email=ci@localhost', 'commit', '-qm', 'rotate')
        later = Installer(rotated, work / 'bin', backup)
        check('an empty active batch is a verified no-op',
              ' applied=0 ' in later('mp_accept_up', source=target))
        older = later('mp_accept_restored', '--skip-verify')
        check('an older install runs the archived batch', 'migrations/archive/v' in older
              and 'DEPLOY_LATEST_MIGRATIONS_OK' in older)
        provision('mp_accept_restored')
        check('archived execution reaches the same schema', normalized_schema('mp_accept_restored') == fresh)
    for name in DATABASES:
        run('dropdb', '--if-exists', name)
    print(f'RELEASE_UPGRADE_ACCEPTANCE_OK: {SOURCE} -> {target}')


if __name__ == '__main__':
    main()
