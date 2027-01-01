#!/usr/bin/env python3
"""Upgrade a populated database without 115 and 116, interrupt it, back it up, restore it and roll it back.

Creates and drops its own databases through the libpq environment (PGHOST/PGUSER/PGPASSWORD of a disposable
cluster whose role may create databases). Refuses anything but the disposable databases it names itself.
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[3]
SCHEMA = ROOT / 'schema/pgsql'
NEW = ('115_product_families', '116_lc_package_to_order', '117_mapping_stabilization',
       '119_inventory_transitions', '125_material_transformations')
SOURCE, RESTORED = 'mp_upgrade_source', 'mp_upgrade_restored'
# Columns that existed before the upgrade, compared row for row.
PRESERVED = ('ecommerce', 'mp_commerce_orders', 'mp_commerce_reservations', 'mp_catalog_mappings', 'products',
             'lots', 'sterilization_runs', 'mp_catalog_requests', 'mp_catalog_publication_requests')
FEATURE = ('mp_product_families', 'mp_product_family_variations', 'mp_lc_specs', 'mp_lc_spec_history',
           'mp_lc_allocations', 'mp_lc_preparations', 'mp_material_transformations',
           'mp_material_transformation_inputs', 'mp_material_transformation_outputs')


def run(command, database, text=None, check=True):
    result = subprocess.run(command, env={**os.environ, 'PGDATABASE': database,
                                          'PGOPTIONS': '-c client_min_messages=warning'},
                            input=text, capture_output=True, text=True)
    if check and result.returncode:
        raise AssertionError(f'{" ".join(command[:3])} failed: {result.stderr[-1500:]}')
    return result


def psql(database, statement=None, *, file=None, text=None, check=True):
    command = ['psql', '-X', '-q', '-At', '-v', 'ON_ERROR_STOP=1']
    command += ['-f', str(file)] if file else ['-f', '-']
    return run(command, database, text=None if file else (text or statement), check=check)


def one(database, statement):
    return psql(database, statement).stdout.strip()


def client(name):
    """The client tool of the server's major version: a newer dump may not load into an older server."""
    major = int(one('postgres', 'SHOW server_version_num')) // 10000
    local = Path(f'/usr/lib/postgresql/{major}/bin/{name}')
    tool = str(local) if local.is_file() else name
    version = run([tool, '--version'], 'postgres').stdout
    if f' {major}.' not in version:
        raise AssertionError(f'{name} {major} is required; found {version.strip()}')
    return tool


def plan():
    out = run([sys.executable, str(ROOT / 'scripts/migration_manifest.py'), 'plan', 'replay'], 'postgres').stdout
    return [ROOT / line for line in out.split()]


def rows(database, table, columns=None):
    """Every row as JSON text, restricted to ``columns`` so added columns do not count as changes."""
    keep = columns or json.loads(one(database, "SELECT json_agg(column_name ORDER BY column_name) FROM "
                                     f"information_schema.columns WHERE table_schema='public' AND table_name='{table}'"))
    fields = ', '.join(f'"{name}"' for name in keep)
    return keep, one(database, f"SELECT coalesce(json_agg(t ORDER BY t::text), '[]') FROM "
                               f"(SELECT row_to_json(x)::text AS t FROM (SELECT {fields} FROM public.{table}) x) y")


def fingerprint(database, shape=None, tables=PRESERVED):
    result, columns = {}, {}
    for table in tables:
        columns[table], result[table] = rows(database, table, (shape or {}).get(table))
    result['availability'] = one(database, "SELECT coalesce(json_agg(i ORDER BY i.ecommerce_id), '[]') "
                                           'FROM public.mp_commerce_inventory() i')
    return result, columns


def state(database, migration):
    return one(database, (SCHEMA / f'operations/upgrade_checks/{migration}.sql').read_text())


def ingest(database, order, sku, quantity, status='processing', revision=1):
    return one(database, f"""SELECT public.mp_commerce_ingest(jsonb_build_object('schema_version','1',
      'provider','woocommerce','site_key','danks.store','external_order_id','{order}',
      'event_id','{order}-{revision}','revision',{revision},'status','{status}','currency','USD','total','30.00',
      'refunds','[]'::jsonb,'lines',jsonb_build_array(jsonb_build_object('line_id','1','quantity',{quantity},
      'ecommerce_id',(SELECT nocopk FROM public.ecommerce WHERE external_sku='{sku}'),
      'erp_item_code','{sku}'))))""")


def listing(database, name, item, strain, sku, woo):
    psql(database, f"""SELECT public.mp_catalog_operator(jsonb_build_object('action','create_draft','operator','up',
      'reason','Synthetic','name','{name}','status','','provider','woocommerce','site_key','danks.store',
      'item_id',(SELECT nocopk FROM public.items WHERE item_id='{item}'),
      'strain_id',(SELECT nocopk FROM public.strains WHERE strain_id='{strain}'),
      'external_sku','{sku}','external_product_id','{woo}','erp_item_code','{sku}','source_key','src:{sku}'));
      UPDATE public.ecommerce SET sync_enabled=true WHERE external_sku='{sku}';""")


def populate(database):
    """A store as it is before the upgrade: a simple product with stock, a live order and a cancelled one."""
    psql(database, """INSERT INTO public.locations(name,active,type) VALUES ('UP-STORE',true,'Storage');
      INSERT INTO public.locations(name,active,type) SELECT 'Shipped',true,'Terminal' WHERE NOT EXISTS
        (SELECT 1 FROM public.locations WHERE active AND regexp_replace(lower(name),'[^a-z0-9]','','g')='shipped');
      INSERT INTO public.strains(strain_id,species_strain,active) VALUES ('UP-OYSTER','Synthetic Oyster',true);
      INSERT INTO public.items(item_id,name,category,active) VALUES ('UP-BAG','Synthetic bag','fruiting_block',true),
        ('UP-SYRINGE','Synthetic syringe','lc_syringe',true), ('UP-FLASK','Synthetic flask','lc_flask',true);
      INSERT INTO public.products(product_id,item_id,strain_id,storage_location_id,use_by,net_weight_oz)
        SELECT 'UP-PRODUCT-'||n, i.nocopk, s.nocopk, l.nocopk, CURRENT_DATE+30, 80
        FROM generate_series(1,3) n, public.items i, public.strains s, public.locations l
        WHERE i.item_id='UP-BAG' AND s.strain_id='UP-OYSTER' AND l.name='UP-STORE';
      INSERT INTO public.items(item_id,name,category,active,heat_treatment_default) VALUES
        ('UP-CASING','Synthetic casing','casing',true,NULL), ('UP-COIR','Synthetic coir bag','substrate',true,NULL),
        ('UP-WOOD','Synthetic hardwood bag','substrate',true,NULL), ('UP-PEAT','Peat casing','casing',true,'Sterilize');
      INSERT INTO public.recipes(recipe_id,name,category,active) VALUES ('UP-REC-PEAT','Synthetic peat mix','substrate',true);
      INSERT INTO public.sterilization_runs(planned_item_id,planned_count,planned_unit_size,process_type,start_time,end_time)
        SELECT nocopk,1,5,'Sterilize','2026-07-01 08:00','2026-07-01 10:00' FROM public.items WHERE item_id='UP-CASING';
      INSERT INTO public.lots(lot_id,item_id,item_category_mat,status,process_type_mat,location_id,qty,steri_run_id)
        SELECT 'LOT-UP-CASING', i.nocopk, 'casing', 'Sterilized', 'Sterilize', l.nocopk, 1, r.nocopk
        FROM public.items i JOIN public.sterilization_runs r ON r.planned_item_id=i.nocopk, public.locations l
        WHERE i.item_id='UP-CASING' AND l.name='UP-STORE';
      INSERT INTO public.locations(name,active,type) SELECT n,true,'Storage' FROM unnest(ARRAY['Products Storage','Consumed']) n
        WHERE NOT EXISTS (SELECT 1 FROM public.locations WHERE name=n);
      INSERT INTO public.products(product_id,item_category_mat,net_weight_g,tray_state,strain_id,storage_location_id,origin_lot_ids_json)
        SELECT 'UP-TRAY','freezer_tray',50,'freezer_tray',s.nocopk,l.nocopk,'[]' FROM public.strains s, public.locations l
        WHERE s.strain_id='UP-OYSTER' AND l.name='Products Storage';
      SELECT public.mp_products_start_extraction_batch((SELECT nocopk FROM public.products WHERE product_id='UP-TRAY'),
        50,'Placeholder liquid',200,'up');""")
    listing(database, 'Simple bag', 'UP-BAG', 'UP-OYSTER', 'UP-SIMPLE', '7001')
    assert ingest(database, '5001', 'UP-SIMPLE', 1) == 'applied'
    assert ingest(database, '5002', 'UP-SIMPLE', 1) == 'applied'
    assert ingest(database, '5002', 'UP-SIMPLE', 1, 'cancelled', 2) == 'applied'


def use_features(database):
    """A family with a simple listing as a variation, a culture specification and a held order."""
    listing(database, 'Culture', 'UP-SYRINGE', 'UP-OYSTER', 'UP-CULTURE', '')  # not yet in the store
    psql(database, """SELECT public.mp_setting_grant_admin('up', 'synthetic-test');
      SELECT public.mp_product_family(jsonb_build_object('action','save','operator','up',
        'family_key','up-culture','title','Synthetic culture','site_key','danks.store',
        'catalog_visibility','hidden','attributes','[{"label":"Strain"}]'::jsonb,
        'short_description','x','full_description','y'));
      SELECT public.mp_product_family(jsonb_build_object('action','approve','operator','up','family_key','up-culture',
        'expected_revision',(SELECT revision::text FROM public.mp_product_families WHERE family_key='up-culture')));
      SELECT public.mp_product_family(jsonb_build_object('action','add_variation','operator','up',
        'family_key','up-culture','values','{}'::jsonb,
        'ecommerce_id',(SELECT nocopk::text FROM public.ecommerce WHERE external_sku='UP-CULTURE')));
      INSERT INTO public.lots(lot_id,item_id,strain_id,item_category_mat,status,location_id,remaining_volume_ml,
        total_volume_ml,use_by,qty,created_at)
        SELECT 'UP-FLASK-1', i.nocopk, s.nocopk, 'lc_flask','Fridge', l.nocopk, 55, 55, CURRENT_DATE+40, 1, now()
        FROM public.items i, public.strains s, public.locations l
        WHERE i.item_id='UP-FLASK' AND s.strain_id='UP-OYSTER' AND l.name='UP-STORE';
      SELECT public.mp_lc_admin(jsonb_build_object('action','save','operator','up',
        'ecommerce_id',(SELECT nocopk FROM public.ecommerce WHERE external_sku='UP-CULTURE'),
        'syringe_ml','10','loss_ml','0.5','residual_ml','2','reserve_ml','10','shelf_life_days','90',
        'flask_stages','["Fridge"]'::jsonb,'eligibility_category','gourmet',
        'eligibility_note','Synthetic culinary culture','eligibility_confirmed','true'));""")
    assert ingest(database, '5003', 'UP-CULTURE', 2) == 'applied'
    # A batch started before the upgrade continues in the ledger.
    psql(database, """SELECT public.mp_material_transform(jsonb_build_object('type','separation','operator','up',
      'idempotency_key','up-1','inputs',jsonb_build_array(jsonb_build_object('quantity',50,
      'lot_nocopk',(SELECT nocopk FROM public.lots WHERE item_category_mat='extraction_batch'))),
      'outputs','[{"class":"liquid_extract","quantity":180},{"class":"marc","quantity":60}]'::jsonb));""")


def check(label, condition):
    if not condition:
        raise AssertionError(label)
    print('ok -', label)


def main():
    migrations = plan()
    baseline = [path for path in migrations if path.stem not in NEW]
    # Later migrations (114 onwards) may already be installed, so the baseline is everything else.
    check('the manifest lists the new migrations', [p.stem for p in migrations if p.stem in NEW] == list(NEW))
    baseline = [path for path in migrations if path.stem not in NEW]
    for name in (SOURCE, RESTORED):
        run(['dropdb', '--if-exists', name], 'postgres')
    run(['createdb', SOURCE], 'postgres')
    try:
        for path in baseline:
            psql(SOURCE, file=path)
        psql(SOURCE, file=SCHEMA / 'operations/074_catalog_provision.sql')
        populate(SOURCE)
        before, shape = fingerprint(SOURCE)

        paths = {path.stem: path for path in migrations}
        for migration in NEW:
            sql = paths[migration].read_text()
            check(f'{migration} is pending', state(SOURCE, migration) == 'pending')
            head, commit, tail = sql.rpartition('\nCOMMIT;')
            check(f'{migration} is one transaction', commit and '\nCOMMIT;' not in head)
            # The connection is lost after every statement ran and before the commit.
            lost = psql(SOURCE, check=False,
                        text=head + '\nSELECT pg_terminate_backend(pg_backend_pid());' + commit + tail)
            check(f'{migration} interrupted', lost.returncode != 0)
            check(f'{migration} left nothing behind', state(SOURCE, migration) == 'pending'
                  and fingerprint(SOURCE, shape)[0] == before)
            psql(SOURCE, file=paths[migration])
            check(f'{migration} applied after the interruption', state(SOURCE, migration) == 'applied')
            check(f'{migration} kept existing mappings, orders and availability',
                  fingerprint(SOURCE, shape)[0] == before)
            again = psql(SOURCE, file=paths[migration], check=False)
            check(f'{migration} refuses a second run without changing anything', again.returncode != 0
                  and state(SOURCE, migration) == 'applied' and fingerprint(SOURCE, shape)[0] == before)

        check('119 filled only unset coir, peat and casing defaults, each with an audited change',
              one(SOURCE, """SELECT string_agg(code||'='||coalesce(d,'-'), ' ' ORDER BY code) FROM (
                SELECT item_id code, heat_treatment_default d FROM public.items WHERE item_id IN
                  ('UP-CASING','UP-COIR','UP-WOOD','UP-PEAT')
                UNION ALL SELECT recipe_id, heat_treatment_default FROM public.recipes) x""")
              == 'UP-CASING=Pasteurize UP-COIR=Pasteurize UP-PEAT=Sterilize UP-REC-PEAT=Pasteurize UP-WOOD=-'
              and one(SOURCE, """SELECT string_agg(entity_code, ' ' ORDER BY entity_code)
                FROM public.mp_heat_treatment_default_changes WHERE operator='migration 119'""")
              == 'UP-CASING UP-COIR UP-REC-PEAT')

        for operations in ('074_catalog_provision.sql', '074_catalog_verify_roles.sql'):
            psql(SOURCE, file=SCHEMA / 'operations' / operations)
        use_features(SOURCE)
        everything, full = fingerprint(SOURCE, tables=PRESERVED + FEATURE)
        held = one(SOURCE, 'SELECT sum(syringes) FROM public.mp_lc_allocations')
        check('the held order is recorded', held == '2')

        with tempfile.TemporaryDirectory() as directory:
            dump = str(Path(directory) / 'mp.dump')
            run([client('pg_dump'), '-Fc', '-f', dump], SOURCE)
            run(['createdb', RESTORED], 'postgres')
            run([client('pg_restore'), '--exit-on-error', '-d', RESTORED, dump], RESTORED)
        check('restore preserves old and new data and availability',
              fingerprint(RESTORED, full, PRESERVED + FEATURE)[0] == everything)
        check('restore preserves operator permissions', one(RESTORED, """SELECT bool_and(has_function_privilege(
          'mp_catalog_operator', f, 'EXECUTE')) FROM unnest(ARRAY['public.mp_product_family(jsonb)',
          'public.mp_lc_admin(jsonb)']) f""") == 't')
        check('restored triggers hold flasks for a new order', ingest(RESTORED, '5004', 'UP-CULTURE', 1) == 'applied'
              and one(RESTORED, 'SELECT sum(syringes) FROM public.mp_lc_allocations') == '3')
        check('restored material Lots agree with their ledger', one(RESTORED, """SELECT count(*) || ' ' || bool_and(balanced)
          FROM public.v_material_lots""") == '3 true')
        refused = psql(RESTORED, "UPDATE public.lots SET remaining_volume_ml=1 WHERE item_category_mat='liquid_extract'", check=False)
        check('restored triggers protect a material balance', 'only through a material transformation' in refused.stderr)
        check('restored database still recognises a repeated event',
              ingest(RESTORED, '5003', 'UP-CULTURE', 2) == 'duplicate')

        # Rollback boundaries: with commitments or storefront variations the rollback refuses.
        refused = psql(RESTORED, file=SCHEMA / 'rollback/116_lc_package_to_order.sql', check=False)
        check('116 rollback refuses while flasks are held', 'flask holds' in refused.stderr
              and state(RESTORED, NEW[1]) == 'applied')
        psql(RESTORED, """UPDATE public.ecommerce SET external_product_id='7002', external_variation_id='7003'
          WHERE external_sku='UP-CULTURE'""")
        psql(RESTORED, """DELETE FROM public.mp_lc_allocations""")
        psql(RESTORED, file=SCHEMA / 'rollback/116_lc_package_to_order.sql')
        check('116 rolls back once nothing is held', state(RESTORED, NEW[1]) == 'pending')
        refused = psql(RESTORED, file=SCHEMA / 'rollback/115_product_families.sql', check=False)
        check('115 rollback refuses with a storefront variation', 'Refusing to roll back 115' in refused.stderr
              and state(RESTORED, NEW[0]) == 'applied')
        check('simple product history survived', rows(RESTORED, 'mp_commerce_orders', shape['mp_commerce_orders'])[1]
              != '[]' and one(RESTORED, "SELECT count(*) FROM public.ecommerce WHERE external_sku='UP-SIMPLE'") == '1')
    finally:
        for name in (SOURCE, RESTORED):
            run(['dropdb', '--if-exists', '--force', name], 'postgres', check=False)
    print('UPGRADE_RECOVERY=ok')


if __name__ == '__main__':
    main()
