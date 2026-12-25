"""Concurrent harvest batch tests for Issue #102 (disposable commerce_test only).

Verifies:
1. Two concurrent submissions with the same idempotency_key serialize safely:
   one commits (replayed=false), one replays (replayed=true), with exactly one
   set of tray products, per-lot events, and print queue jobs.
2. Two concurrent submissions with different idempotency keys and opposite lot
   ordering ([A, B] vs [B, A]) using the same previewed expected_flushes never
   deadlock: one succeeds and the other is cleanly rejected as stale.
"""
import json
import os
import subprocess
from concurrent.futures import ThreadPoolExecutor

if os.environ.get('PGDATABASE') != 'commerce_test':
    raise SystemExit('Disposable commerce_test only')


def psql(sql):
    proc = subprocess.run(
        ['psql', '-XAt', '-v', 'ON_ERROR_STOP=1', '-c', sql],
        text=True,
        capture_output=True,
    )
    return proc


setup_sql = """
DO $$
DECLARE
  v_strain bigint;
  v_item bigint;
  v_freezer_item bigint;
  v_freezer_loc bigint;
  v_l1 bigint;
  v_l2 bigint;
BEGIN
  INSERT INTO public.strains(strain_id, species_strain, active)
  VALUES ('CI-CONC107-STRAIN', 'CI Concurrent 107 Strain', true)
  ON CONFLICT (strain_id) DO UPDATE SET active = true
  RETURNING nocopk INTO v_strain;

  INSERT INTO public.items(item_id, name, category, active)
  VALUES ('CI-CONC107-FB', 'CI Concurrent 107 Block', 'fruiting_block', true)
  ON CONFLICT (item_id) DO UPDATE SET active = true
  RETURNING nocopk INTO v_item;

  SELECT nocopk INTO v_freezer_item FROM public.items WHERE category = 'freezer_tray' AND COALESCE(active, true) ORDER BY nocopk LIMIT 1;
  IF v_freezer_item IS NULL THEN
    INSERT INTO public.items(item_id, name, category, active) VALUES ('CI-CONC107-FREEZE', 'CI Concurrent 107 Freezer Tray', 'freezer_tray', true)
    RETURNING nocopk INTO v_freezer_item;
  END IF;

  SELECT nocopk INTO v_freezer_loc FROM public.locations WHERE lower(btrim(name)) = 'freezer' AND COALESCE(active, false) ORDER BY nocopk LIMIT 1;
  IF v_freezer_loc IS NULL THEN
    INSERT INTO public.locations(name, active, type) VALUES ('Freezer', true, 'Storage')
    RETURNING nocopk INTO v_freezer_loc;
  END IF;

  INSERT INTO public.lots(lot_id, item_id, item_name_mat, item_category_mat, strain_id, strain_species_strain_mat, status, unit_size, process_type_mat, beganfruiting_at, created_at)
  VALUES ('LOT-CONC107-1', v_item, 'CI Concurrent 107 Block', 'fruiting_block', v_strain, 'CI Concurrent 107 Strain', 'Fruiting', 5, 'Sterilize', now() - interval '5 days', now() - interval '20 days')
  RETURNING nocopk INTO v_l1;

  INSERT INTO public.lots(lot_id, item_id, item_name_mat, item_category_mat, strain_id, strain_species_strain_mat, status, unit_size, process_type_mat, beganfruiting_at, created_at)
  VALUES ('LOT-CONC107-2', v_item, 'CI Concurrent 107 Block', 'fruiting_block', v_strain, 'CI Concurrent 107 Strain', 'Fruiting', 5, 'Sterilize', now() - interval '5 days', now() - interval '20 days')
  RETURNING nocopk INTO v_l2;

  RAISE NOTICE 'CONC107:%:%:%:%', v_l1, v_l2, v_freezer_item, v_freezer_loc;
END $$;
"""
res = psql(setup_sql)
assert res.returncode == 0, res.stderr
marker = [line for line in res.stderr.splitlines() if 'CONC107:' in line][-1]
_, l1_s, l2_s, freezer_item_s, freezer_loc_s = marker.split('CONC107:')[1].split(':') if False else ('',) + tuple(marker.split('CONC107:')[1].split(':'))
l1, l2, freezer_item, freezer_loc = int(l1_s), int(l2_s), int(freezer_item_s), int(freezer_loc_s)


def call_batch(payload):
    body = json.dumps(payload).replace("'", "''")
    return psql(f"SELECT public.mp_lots_harvest_create_tray_products_batch('{body}'::jsonb)::text;")


# 1. Concurrent duplicate submission with the exact same idempotency_key.
dup_payload = {
    'lot_ids': [l1, l2],
    'harvest_weight_g': 200,
    'fresh_tray_count': 0,
    'frozen_tray_count': 1,
    'frozen_harvest_item_id': freezer_item,
    'frozen_storage_location_id': freezer_loc,
    'operator': 'ci-concurrency@example.invalid',
    'notes': 'CI concurrency duplicate click test',
    'idempotency_key': 'ci-conc107-dup-key-1',
    'expected_flushes': {str(l1): 1, str(l2): 1},
}
with ThreadPoolExecutor(2) as pool:
    dup_procs = list(pool.map(call_batch, [dup_payload, dup_payload]))

for p in dup_procs:
    assert p.returncode == 0, p.stderr
dup_results = [json.loads(p.stdout.strip()) for p in dup_procs]
assert sorted(r['replayed'] for r in dup_results) == [False, True], dup_results
assert dup_results[0]['batch_id'] == dup_results[1]['batch_id'], dup_results
assert dup_results[0]['created_count'] == 1, dup_results

batch_id = dup_results[0]['batch_id']
cnt_proc = psql(
    f"SELECT count(*) FROM public.products WHERE harvest_batch_id = {batch_id};"
    f"SELECT count(*) FROM public.print_queue pq JOIN public.products p ON p.nocopk = pq.product_id WHERE p.harvest_batch_id = {batch_id};"
)
assert cnt_proc.returncode == 0, cnt_proc.stderr
assert cnt_proc.stdout.strip().splitlines() == ['1', '1'], cnt_proc.stdout

# 2. Concurrent competing submissions with opposite lot ordering ([l1, l2] vs [l2, l1])
#    sharing previewed flush 2. Exactly one must commit, one must fail as stale (no deadlock).
p_a = {
    'lot_ids': [l1, l2],
    'harvest_weight_g': 150,
    'fresh_tray_count': 0,
    'frozen_tray_count': 1,
    'frozen_harvest_item_id': freezer_item,
    'frozen_storage_location_id': freezer_loc,
    'operator': 'ci-concurrency-a@example.invalid',
    'idempotency_key': 'ci-conc107-race-a',
    'expected_flushes': {str(l1): 2, str(l2): 2},
}
p_b = {
    'lot_ids': [l2, l1],
    'harvest_weight_g': 150,
    'fresh_tray_count': 0,
    'frozen_tray_count': 1,
    'frozen_harvest_item_id': freezer_item,
    'frozen_storage_location_id': freezer_loc,
    'operator': 'ci-concurrency-b@example.invalid',
    'idempotency_key': 'ci-conc107-race-b',
    'expected_flushes': {str(l1): 2, str(l2): 2},
}
with ThreadPoolExecutor(2) as pool:
    race_procs = list(pool.map(call_batch, [p_a, p_b]))

succeeded = [p for p in race_procs if p.returncode == 0]
failed = [p for p in race_procs if p.returncode != 0]
assert len(succeeded) == 1 and len(failed) == 1, [(p.returncode, p.stderr) for p in race_procs]
assert 'Stale harvest selection' in failed[0].stderr, failed[0].stderr
assert 'deadlock' not in failed[0].stderr.lower(), failed[0].stderr

print('107 concurrent harvest batch tests passed: idempotent replay + stale-flush rejection without deadlock')
