#!/usr/bin/env python3
"""Every upgrade check, at every point of the upgrade path (RootedOps #361).

Replays the history into a disposable database and, after each step from the
released 064 schema to the target, asserts that each check reports `applied`
for every migration already run, `pending` for the next one, and never `applied`
for a later one (the installer evaluates checks in dependency order). Then the current
base install must report everything applied. PG* variables must select an
isolated server; the mp_state_matrix database is dropped and recreated.
"""
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[3]
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / 'scripts'))
import migration_manifest as manifest  # noqa: E402

DATABASE = 'mp_state_matrix'
SCHEMA = ROOT / 'schema/pgsql'


def psql(*args):
    return subprocess.run(['psql', '-X', '-q', '-v', 'ON_ERROR_STOP=1', '-d', DATABASE, *args],
                          check=True, capture_output=True, text=True).stdout


def fresh():
    subprocess.run(['dropdb', '--if-exists', DATABASE], check=True, capture_output=True)
    subprocess.run(['createdb', DATABASE], check=True)


def state(name):
    try:
        return psql('-At', '-f', str(SCHEMA / name)).strip()
    except subprocess.CalledProcessError:
        return 'error'


# The view columns a long-lived installation was found to lack (operator report, RootedOps #361).
ORDERS = ('external_order_id external_skus payment_processor payment_reconciliation_status processor_match_confidence '
          'processor_payment_amount processor_payment_id processor_payment_status processor_payment_time provider site_key')
CATALOG = ('external_category external_image external_price external_product_id external_sku external_stock '
           'external_variation_id is_primary_public_listing provider public_url site_key sync_enabled upc')
CANCELLED = 'cancellation_reason cancelled_at cancelled_by'
FROZEN = {'v_ecommerce': CATALOG, 'vc_ecommerce': CATALOG, 'v_ecommerce_orders': ORDERS, 'vc_ecommerce_orders': ORDERS,
          'v_lots': 'material_state material_weight_g process_stage solvent_proof solvent_type solvent_volume_ml '
                    'source_product_id', 'v_sterilization_runs': CANCELLED, 'vc_sterilization_runs': CANCELLED}


def freeze_views():
    """Give each view the older, shorter column list; its table keeps every column."""
    for view, omitted in FROZEN.items():
        kept = psql('-At', '-c', f"""SELECT string_agg(quote_ident(attname), ',' ORDER BY attnum) FROM pg_attribute
            WHERE attrelid = 'public.{view}'::regclass AND attnum > 0 AND NOT attisdropped
              AND attname <> ALL (string_to_array('{omitted}', ' '))""").strip()
        psql('-c', f'ALTER VIEW public.{view} RENAME TO full_{view}',
             '-c', f'CREATE VIEW public.{view} AS SELECT {kept} FROM public.full_{view}')


def main():
    data = manifest.load(ROOT)
    checked = manifest.runnable_entries(data)
    replay = [e for e in data['entries'] if e['kind'] in ('bootstrap', 'migration', 'operation')]
    failures, done, points = [], set(), 0
    fresh()
    baseline = next(i for i, e in enumerate(replay) if e['id'] == checked[0]['id']) - 1
    for index, entry in enumerate(replay):
        # Auxiliary operations are grants; they need their roles and are applied by the installer.
        if entry['kind'] != 'operation':
            psql('-f', str(ROOT / entry['path']))
            done.add(entry['id'])
        if index < baseline:
            if index == baseline - 1:
                early = state('operations/release_checks/1.4.0.sql')
                if early == 'applied':
                    failures.append(f'release check accepts the schema before 064: {early}')
            continue
        if entry['kind'] == 'operation':
            continue
        points += 1
        if state('operations/release_checks/1.4.0.sql') != 'applied':
            failures.append(f'after {entry["id"]}: released source check is not applied')
        following = True
        for target in checked:
            if target['kind'] == 'operation':
                continue
            got = state(f'operations/upgrade_checks/{target["id"]}.sql')
            if target['id'] in done:
                want = got == 'applied'
            elif following:
                want, following = got == 'pending', False
            else:
                want = got != 'applied'
            if not want:
                failures.append(f'after {entry["id"]}: {target["id"]} reports {got}')
    # A long-lived installation: shorter views over complete tables, before and during the upgrade.
    fresh()
    for index, entry in enumerate(replay):
        if entry['kind'] == 'operation':
            continue
        psql('-f', str(ROOT / entry['path']))
        if index == baseline:
            freeze_views()
        if index >= baseline and state('operations/release_checks/1.4.0.sql') != 'applied':
            failures.append(f'frozen views, after {entry["id"]}: released source check is not applied')
    for target in checked:
        if target['kind'] != 'operation' and state(f'operations/upgrade_checks/{target["id"]}.sql') != 'applied':
            failures.append(f'frozen views: {target["id"]} is not applied after the upgrade')
    # The allowance covers only a column its table still has.
    for label, change in (('a column no table backs', 'ALTER VIEW public.v_lots RENAME COLUMN __primary TO moved'),
                          ('a missing table column', 'ALTER TABLE public.ecommerce RENAME COLUMN upc TO upc_moved')):
        psql('-c', change)
        if state('operations/release_checks/1.4.0.sql') != 'unknown':
            failures.append(f'release check accepts {label}')
        psql('-c', change.replace('__primary TO moved', 'moved TO __primary').replace('upc TO upc_moved', 'upc_moved TO upc'))
    # An advanced installation that lost release objects is refused, and each one is named.
    released = (SCHEMA / 'operations/release_checks/1.4.0.sql').read_text()
    psql('-c', 'ALTER TABLE public.lots RENAME COLUMN notes TO notes_moved',
         '-c', 'DROP FUNCTION public.mp_strip_outer_quotes(text) CASCADE')
    named = subprocess.run(['psql', '-X', '-q', '-At', '-v', 'ON_ERROR_STOP=1', '-d', DATABASE],
                           input=manifest.gaps_query(released), check=True, capture_output=True, text=True).stdout
    if state('operations/release_checks/1.4.0.sql') != 'unknown':
        failures.append('release check accepts a database with missing release objects')
    for line in ('column public.lots.notes', 'function public.mp_strip_outer_quotes(text)'):
        if line not in named.splitlines():
            failures.append(f'gap list omits {line}: {named[:500]}')
    fresh()
    for name in manifest.plan(data, 'rebuild'):
        psql('-f', str(ROOT / name))
    for target in checked:
        if target['kind'] != 'operation':
            got = state(f'operations/upgrade_checks/{target["id"]}.sql')
            if got != 'applied':
                failures.append(f'current base: {target["id"]} reports {got}')
    subprocess.run(['dropdb', DATABASE], check=True)
    for line in failures:
        print(f'STATE_MATRIX_ERROR: {line}', file=sys.stderr)
    if not failures:
        print(f'STATE_MATRIX_OK: {points} upgrade points, {len(checked)} entries')
    return 1 if failures else 0


if __name__ == '__main__':
    sys.exit(main())
