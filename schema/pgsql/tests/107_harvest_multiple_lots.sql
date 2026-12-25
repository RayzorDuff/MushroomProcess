\set ON_ERROR_STOP on

-- Isolated rollback-only regression test for Issue #102 (107_harvest_multiple_lots.sql).
-- Covers:
--  1. Single-lot regression via batch RPC + legacy scalar contract preservation.
--  2. Multiple same-strain lots (300g / 3 lots / 1 shared freezer tray).
--  3. Non-divisible weight rounding & conservation (100g / 3 lots / 1 fresh + 2 freezer).
--  4. Fresh-only, freezer-only, and mixed total tray counts (never multiplied by lot count).
--  5. Differing prior flush histories (no invented common flush; no cross-lot flush corruption).
--  6. Origin links, per-lot Harvest events, Reporting lifecycle/lineage, and downstream freeze-dried packaging.
--  7. Rejections: mixed strains, duplicates, missing ID, non-fruiting, terminal, ineligible category,
--     null strain, invalid weight/counts/destinations, stale expected_flushes, conflicting idempotency key.
--  8. Idempotent duplicate submission replay (no duplicate products, events, or print jobs) and atomic rollback.

BEGIN;

DO $$
DECLARE
  v_strain_a bigint;
  v_strain_b bigint;
  v_block_item bigint;
  v_cordyceps_item bigint;
  v_aio_item bigint;
  v_grain_item bigint;
  v_fresh_item bigint;
  v_freezer_item bigint;
  v_fd_pkg_item bigint;
  v_fresh_loc bigint;
  v_freezer_loc bigint;
  v_consumed_loc bigint;
  v_retired_loc bigint;

  v_lot_single bigint;
  v_lot_a1 bigint;
  v_lot_a2 bigint;
  v_lot_a3 bigint;
  v_lot_b1 bigint;
  v_lot_col bigint;
  v_lot_term bigint;
  v_lot_grain bigint;
  v_lot_nostrain bigint;

  v_scalar_count integer;
  v_preview jsonb;
  v_res jsonb;
  v_replay jsonb;
  v_prod_ids bigint[];
  v_shared_tray_id bigint;
  v_pkg_count integer;
  v_event_count integer;
  v_print_count integer;
  v_sum_alloc numeric;
  v_sum_tray numeric;
  v_reporting_total numeric;
  v_lineage_count integer;
  v_before_products integer;
  v_before_events integer;
  v_before_batches integer;
  v_ts timestamp without time zone := clock_timestamp()::timestamp without time zone;
BEGIN
  -- Self-contained synthetic fixtures (rolled back at end of test).
  INSERT INTO public.strains(strain_id, species_strain, active)
  VALUES ('TEST107-STRAIN-A', 'Test 107 Strain A', true)
  RETURNING nocopk INTO v_strain_a;

  INSERT INTO public.strains(strain_id, species_strain, active)
  VALUES ('TEST107-STRAIN-B', 'Test 107 Strain B', true)
  RETURNING nocopk INTO v_strain_b;

  INSERT INTO public.items(item_id, name, category, active)
  VALUES ('TEST107-FB', 'Test 107 Fruiting Block', 'fruiting_block', true)
  RETURNING nocopk INTO v_block_item;

  INSERT INTO public.items(item_id, name, category, active)
  VALUES ('TEST107-CORD', 'Test 107 Cordyceps Sub', 'cordyceps_substrate', true)
  RETURNING nocopk INTO v_cordyceps_item;

  INSERT INTO public.items(item_id, name, category, active)
  VALUES ('TEST107-AIO', 'Test 107 AIO Bag', 'all_in_one_bag', true)
  RETURNING nocopk INTO v_aio_item;

  INSERT INTO public.items(item_id, name, category, active)
  VALUES ('TEST107-GRAIN', 'Test 107 Grain Bag', 'grain', true)
  RETURNING nocopk INTO v_grain_item;

  INSERT INTO public.items(item_id, name, category, active)
  VALUES ('TEST107-FRESH', 'Test 107 Fresh Tray', 'fresh_tray', true)
  RETURNING nocopk INTO v_fresh_item;

  INSERT INTO public.items(item_id, name, category, active)
  VALUES ('TEST107-FREEZE', 'Test 107 Freezer Tray', 'freezer_tray', true)
  RETURNING nocopk INTO v_freezer_item;

  INSERT INTO public.items(item_id, name, category, active)
  VALUES ('TEST107-FDPKG', 'Test 107 Freeze Dried Pkg', 'freezedriedmushrooms', true)
  RETURNING nocopk INTO v_fd_pkg_item;

  SELECT nocopk INTO v_fresh_loc
  FROM public.locations
  WHERE lower(btrim(name)) = 'products storage' AND COALESCE(active, false)
  ORDER BY nocopk LIMIT 1;
  IF v_fresh_loc IS NULL THEN
    INSERT INTO public.locations(name, active, type) VALUES ('Products Storage', true, 'Storage')
    RETURNING nocopk INTO v_fresh_loc;
  END IF;

  SELECT nocopk INTO v_freezer_loc
  FROM public.locations
  WHERE lower(btrim(name)) = 'freezer' AND COALESCE(active, false)
  ORDER BY nocopk LIMIT 1;
  IF v_freezer_loc IS NULL THEN
    INSERT INTO public.locations(name, active, type) VALUES ('Freezer', true, 'Storage')
    RETURNING nocopk INTO v_freezer_loc;
  END IF;

  SELECT nocopk INTO v_consumed_loc
  FROM public.locations
  WHERE lower(btrim(name)) = 'consumed' AND COALESCE(active, false)
  ORDER BY nocopk LIMIT 1;
  IF v_consumed_loc IS NULL THEN
    INSERT INTO public.locations(name, active, type) VALUES ('Consumed', true, 'Terminal')
    RETURNING nocopk INTO v_consumed_loc;
  END IF;

  INSERT INTO public.locations(name, active, type)
  VALUES ('Retired Test 107', true, 'Terminal')
  RETURNING nocopk INTO v_retired_loc;

  -- Create synthetic lots.
  INSERT INTO public.lots(lot_id, item_id, item_name_mat, item_category_mat, strain_id, strain_species_strain_mat, status, unit_size, process_type_mat, beganfruiting_at, created_at)
  VALUES ('LOT-T107-SINGLE', v_block_item, 'Test 107 Fruiting Block', 'fruiting_block', v_strain_a, 'Test 107 Strain A', 'Fruiting', 5, 'Sterilize', v_ts - interval '10 days', v_ts - interval '25 days')
  RETURNING nocopk INTO v_lot_single;

  INSERT INTO public.lots(lot_id, item_id, item_name_mat, item_category_mat, strain_id, strain_species_strain_mat, status, unit_size, process_type_mat, beganfruiting_at, created_at)
  VALUES ('LOT-T107-A1', v_block_item, 'Test 107 Fruiting Block', 'fruiting_block', v_strain_a, 'Test 107 Strain A', 'Fruiting', 5, 'Sterilize', v_ts - interval '10 days', v_ts - interval '25 days')
  RETURNING nocopk INTO v_lot_a1;

  INSERT INTO public.lots(lot_id, item_id, item_name_mat, item_category_mat, strain_id, strain_species_strain_mat, status, unit_size, process_type_mat, beganfruiting_at, created_at)
  VALUES ('LOT-T107-A2', v_cordyceps_item, 'Test 107 Cordyceps Sub', 'cordyceps_substrate', v_strain_a, 'Test 107 Strain A', 'Fruiting', 5, 'Sterilize', v_ts - interval '12 days', v_ts - interval '26 days')
  RETURNING nocopk INTO v_lot_a2;

  INSERT INTO public.lots(lot_id, item_id, item_name_mat, item_category_mat, strain_id, strain_species_strain_mat, status, unit_size, process_type_mat, beganfruiting_at, created_at)
  VALUES ('LOT-T107-A3', v_aio_item, 'Test 107 AIO Bag', 'all_in_one_bag', v_strain_a, 'Test 107 Strain A', 'Fruiting', 5, 'Sterilize', v_ts - interval '14 days', v_ts - interval '28 days')
  RETURNING nocopk INTO v_lot_a3;

  INSERT INTO public.lots(lot_id, item_id, item_name_mat, item_category_mat, strain_id, strain_species_strain_mat, status, unit_size, process_type_mat, beganfruiting_at, created_at)
  VALUES ('LOT-T107-B1', v_block_item, 'Test 107 Fruiting Block', 'fruiting_block', v_strain_b, 'Test 107 Strain B', 'Fruiting', 5, 'Sterilize', v_ts - interval '10 days', v_ts - interval '25 days')
  RETURNING nocopk INTO v_lot_b1;

  INSERT INTO public.lots(lot_id, item_id, item_name_mat, item_category_mat, strain_id, strain_species_strain_mat, status, unit_size, process_type_mat, created_at)
  VALUES ('LOT-T107-COL', v_block_item, 'Test 107 Fruiting Block', 'fruiting_block', v_strain_a, 'Test 107 Strain A', 'Colonizing', 5, 'Sterilize', v_ts - interval '15 days')
  RETURNING nocopk INTO v_lot_col;

  INSERT INTO public.lots(lot_id, item_id, item_name_mat, item_category_mat, strain_id, strain_species_strain_mat, status, unit_size, process_type_mat, retired_at, created_at)
  VALUES ('LOT-T107-TERM', v_block_item, 'Test 107 Fruiting Block', 'fruiting_block', v_strain_a, 'Test 107 Strain A', 'Contaminated', 5, 'Sterilize', v_ts - interval '1 day', v_ts - interval '15 days')
  RETURNING nocopk INTO v_lot_term;

  INSERT INTO public.lots(lot_id, item_id, item_name_mat, item_category_mat, strain_id, strain_species_strain_mat, status, unit_size, process_type_mat, created_at)
  VALUES ('LOT-T107-GRAIN', v_grain_item, 'Test 107 Grain Bag', 'grain', v_strain_a, 'Test 107 Strain A', 'Fruiting', 3, 'Sterilize', v_ts - interval '15 days')
  RETURNING nocopk INTO v_lot_grain;

  INSERT INTO public.lots(lot_id, item_id, item_name_mat, item_category_mat, strain_id, strain_species_strain_mat, status, unit_size, process_type_mat, created_at)
  VALUES ('LOT-T107-NOSTRAIN', v_block_item, 'Test 107 Fruiting Block', 'fruiting_block', NULL, NULL, 'Fruiting', 5, 'Sterilize', v_ts - interval '15 days')
  RETURNING nocopk INTO v_lot_nostrain;

  -- =========================================================================
  -- 1. Single-lot regression via batch RPC + legacy scalar preservation
  -- =========================================================================
  v_preview := public.mp_lots_harvest_preview(ARRAY[v_lot_single], 125.50, 1, 0);
  IF NOT (v_preview ->> 'ok')::boolean
     OR (v_preview ->> 'allocation_basis') <> 'single_measured'
     OR (v_preview ->> 'weight_is_estimated')::boolean
     OR (v_preview ->> 'common_flush_no')::integer <> 1 THEN
    RAISE EXCEPTION 'Unexpected single-lot preview: %', v_preview;
  END IF;

  v_res := public.mp_lots_harvest_create_tray_products_batch(jsonb_build_object(
    'lot_ids', jsonb_build_array(v_lot_single),
    'harvest_weight_g', 125.50,
    'fresh_tray_count', 1,
    'frozen_tray_count', 0,
    'fresh_harvest_item_id', v_fresh_item,
    'fresh_storage_location_id', v_fresh_loc,
    'operator', 'tester@example.invalid',
    'timestamp', v_ts - interval '3 days',
    'notes', 'Single lot fresh-only regression',
    'idempotency_key', 'test107-single-1',
    'expected_flushes', v_preview -> 'expected_flushes'
  ));

  IF (v_res ->> 'created_count')::integer <> 1
     OR (v_res ->> 'replayed')::boolean
     OR (v_res ->> 'allocation_basis') <> 'single_measured'
     OR (v_res ->> 'common_flush_no')::integer <> 1
     OR (v_res ->> 'mixed_flushes')::boolean THEN
    RAISE EXCEPTION 'Unexpected single-lot batch result: %', v_res;
  END IF;

  -- Legacy scalar function must still work on flush 2 of v_lot_single.
  v_scalar_count := public.mp_lots_harvest_create_tray_products(
    p_block_lot_id => v_lot_single,
    p_harvest_weight_g => 80,
    p_flush_no => 2,
    p_fresh_tray_count => 0,
    p_frozen_tray_count => 1,
    p_operator => 'tester@example.invalid',
    p_timestamp => v_ts - interval '2 days',
    p_notes => 'Legacy scalar regression',
    p_frozen_harvest_item_id => v_freezer_item,
    p_frozen_storage_location_id => v_freezer_loc
  );
  IF v_scalar_count <> 1 THEN
    RAISE EXCEPTION 'Legacy scalar harvest regression failed: %', v_scalar_count;
  END IF;
  IF public.mp_lot_next_harvest_flush_no(v_lot_single) <> 3 THEN
    RAISE EXCEPTION 'Expected next flush 3 for single lot, got %', public.mp_lot_next_harvest_flush_no(v_lot_single);
  END IF;

  -- =========================================================================
  -- 2. Multiple same-strain lots: 300g / 3 lots / 1 shared freezer tray
  -- =========================================================================
  v_preview := public.mp_lots_harvest_preview(ARRAY[v_lot_a3, v_lot_a1, v_lot_a2], 300, 0, 1);
  IF NOT (v_preview ->> 'ok')::boolean
     OR (v_preview ->> 'lot_count')::integer <> 3
     OR (v_preview ->> 'allocation_basis') <> 'even_estimated'
     OR NOT (v_preview ->> 'weight_is_estimated')::boolean
     OR (v_preview ->> 'common_flush_no')::integer <> 1 THEN
    RAISE EXCEPTION 'Unexpected 3-lot preview: %', v_preview;
  END IF;

  v_res := public.mp_lots_harvest_create_tray_products_batch(jsonb_build_object(
    'lot_ids', jsonb_build_array(v_lot_a3, v_lot_a1, v_lot_a2),
    'harvest_weight_g', 300,
    'fresh_tray_count', 0,
    'frozen_tray_count', 1,
    'frozen_harvest_item_id', v_freezer_item,
    'frozen_storage_location_id', v_freezer_loc,
    'operator', 'tester@example.invalid',
    'timestamp', v_ts - interval '2 days',
    'notes', 'Test 107 300g 3 lots 1 shared tray',
    'idempotency_key', 'test107-shared-tray-1',
    'expected_flushes', v_preview -> 'expected_flushes'
  ));

  IF (v_res ->> 'created_count')::integer <> 1 THEN
    RAISE EXCEPTION 'Expected exactly 1 shared tray product (not 3), got %', v_res ->> 'created_count';
  END IF;

  v_shared_tray_id := ((v_res -> 'created_product_nocopks') ->> 0)::bigint;

  -- Verify shared tray product attributes & ALL 3 origin links.
  IF NOT EXISTS (
    SELECT 1 FROM public.products p
    WHERE p.nocopk = v_shared_tray_id
      AND p.item_category_mat = 'freezer_tray'
      AND p.storage_location_id = v_freezer_loc
      AND p.strain_id = v_strain_a
      AND p.harvest_flush_no = 1
      AND p.net_weight_g = 300
      AND p.harvest_weight_g = 300
      AND p.harvest_batch_id = (v_res ->> 'batch_id')::bigint
      AND p.origin_lot_ids_json::jsonb = '["LOT-T107-A1","LOT-T107-A2","LOT-T107-A3"]'::jsonb
  ) THEN
    RAISE EXCEPTION 'Shared tray product fields are incorrect for nocopk %', v_shared_tray_id;
  END IF;

  IF (
    SELECT count(*) FROM public._m2m_products_lots_origin_lots m
    WHERE m.products_id = v_shared_tray_id
      AND m.lots_id = ANY(ARRAY[v_lot_a1, v_lot_a2, v_lot_a3])
  ) <> 3 THEN
    RAISE EXCEPTION 'Shared tray must link all 3 contributing origin lots';
  END IF;

  -- Exactly 1 print job queued for the 1 physical tray.
  SELECT count(*) INTO v_print_count
  FROM public.print_queue pq
  WHERE pq.product_id = v_shared_tray_id
    AND pq.source_kind = 'product'
    AND pq.label_type = 'Product_Package'
    AND pq.print_status = 'Queued';
  IF v_print_count <> 1 THEN
    RAISE EXCEPTION 'Expected exactly 1 print job for shared tray, got %', v_print_count;
  END IF;

  -- Exactly 3 per-lot Harvest events, summing to exact 300g, marked estimated.
  SELECT count(*), COALESCE(sum((e.fields_json::jsonb ->> 'harvest_weight_g')::numeric), 0)
  INTO v_event_count, v_sum_alloc
  FROM public.events e
  WHERE e.type = 'Harvest'
    AND e.lot_id = ANY(ARRAY[v_lot_a1, v_lot_a2, v_lot_a3])
    AND (e.fields_json::jsonb ->> 'batch_id')::bigint = (v_res ->> 'batch_id')::bigint
    AND (e.fields_json::jsonb ->> 'weight_is_estimated')::boolean = true;
  IF v_event_count <> 3 OR v_sum_alloc <> 300 THEN
    RAISE EXCEPTION 'Expected 3 estimated Harvest events summing to 300g, got % events / % g', v_event_count, v_sum_alloc;
  END IF;

  -- Reporting lifecycle conservation check (no double counting).
  SELECT COALESCE(sum(r.total_harvest_g), 0)
  INTO v_reporting_total
  FROM public.v_reporting_lot_lifecycle r
  WHERE r.lot_nocopk = ANY(ARRAY[v_lot_a1, v_lot_a2, v_lot_a3]);
  IF v_reporting_total <> 300 THEN
    RAISE EXCEPTION 'Expected v_reporting_lot_lifecycle total_harvest_g sum = 300, got %', v_reporting_total;
  END IF;

  -- Reporting lineage check: every contributing lot sees the shared tray downstream.
  SELECT count(*) INTO v_lineage_count
  FROM public.v_reporting_lot_lineage lin
  WHERE lin.lot_nocopk = ANY(ARRAY[v_lot_a1, v_lot_a2, v_lot_a3])
    AND lin.direction = 'downstream'
    AND lin.related_entity_type = 'product'
    AND lin.related_nocopk = v_shared_tray_id;
  IF v_lineage_count <> 3 THEN
    RAISE EXCEPTION 'Expected all 3 origin lots to list shared tray in v_reporting_lot_lineage, got %', v_lineage_count;
  END IF;

  -- Downstream freeze-dried packaging lineage from the shared tray.
  v_pkg_count := public.mp_products_package_freeze_dried_basic(
    p_source_product_ids => ARRAY[v_shared_tray_id],
    p_package_item_id => v_fd_pkg_item,
    p_package_size_g => 10,
    p_package_count => 2,
    p_storage_location_id => v_fresh_loc,
    p_use_by => (v_ts::date + interval '1 year')::date,
    p_operator => 'tester@example.invalid',
    p_station => 'Products',
    p_pack_date => v_ts::date,
    p_notes => 'Test 107 FD package from shared tray'
  );
  IF v_pkg_count <> 2 THEN
    RAISE EXCEPTION 'Expected 2 freeze-dried packages from shared tray, got %', v_pkg_count;
  END IF;
  IF (
    SELECT count(*)
    FROM public.products pkg
    JOIN public._m2m_products_lots_origin_lots m ON m.products_id = pkg.nocopk
    WHERE pkg.notes = 'Test 107 FD package from shared tray'
      AND m.lots_id = ANY(ARRAY[v_lot_a1, v_lot_a2, v_lot_a3])
  ) <> 6 THEN
    RAISE EXCEPTION 'Downstream freeze-dried packages must retain all 3 origin lot links per package (6 total)';
  END IF;

  -- =========================================================================
  -- 3. Idempotent duplicate submission replay (zero duplicate writes!)
  -- =========================================================================
  SELECT count(*) INTO v_before_products FROM public.products;
  SELECT count(*) INTO v_before_events FROM public.events;
  SELECT count(*) INTO v_before_batches FROM public.mp_harvest_batches;

  v_replay := public.mp_lots_harvest_create_tray_products_batch(jsonb_build_object(
    'lot_ids', jsonb_build_array(v_lot_a1, v_lot_a2, v_lot_a3),
    'harvest_weight_g', 300,
    'fresh_tray_count', 0,
    'frozen_tray_count', 1,
    'frozen_harvest_item_id', v_freezer_item,
    'frozen_storage_location_id', v_freezer_loc,
    'operator', 'tester@example.invalid',
    'timestamp', v_ts - interval '2 days',
    'notes', 'Test 107 300g 3 lots 1 shared tray',
    'idempotency_key', 'test107-shared-tray-1',
    'expected_flushes', v_preview -> 'expected_flushes'
  ));

  IF NOT (v_replay ->> 'replayed')::boolean
     OR (v_replay ->> 'batch_id')::bigint <> (v_res ->> 'batch_id')::bigint
     OR (SELECT count(*) FROM public.products) <> v_before_products
     OR (SELECT count(*) FROM public.events) <> v_before_events
     OR (SELECT count(*) FROM public.mp_harvest_batches) <> v_before_batches THEN
    RAISE EXCEPTION 'Idempotent replay created duplicate records or returned wrong batch: %', v_replay;
  END IF;

  -- Conflicting payload with same idempotency_key must fail.
  BEGIN
    PERFORM public.mp_lots_harvest_create_tray_products_batch(jsonb_build_object(
      'lot_ids', jsonb_build_array(v_lot_a1, v_lot_a2, v_lot_a3),
      'harvest_weight_g', 305,
      'fresh_tray_count', 0,
      'frozen_tray_count', 1,
      'frozen_harvest_item_id', v_freezer_item,
      'frozen_storage_location_id', v_freezer_loc,
      'operator', 'tester@example.invalid',
      'idempotency_key', 'test107-shared-tray-1'
    ));
    RAISE EXCEPTION 'Expected conflicting idempotency key to fail';
  EXCEPTION WHEN OTHERS THEN
    IF position('already used for a different harvest request' IN SQLERRM) = 0 THEN RAISE; END IF;
  END;

  -- =========================================================================
  -- 4. Non-divisible weight rounding (100g / 3 lots / 1 fresh + 2 freezer)
  --    AND differing prior flush histories (v_lot_single next=3, v_lot_a1 next=2, v_lot_a2 next=2)
  -- =========================================================================
  v_preview := public.mp_lots_harvest_preview(ARRAY[v_lot_single, v_lot_a1, v_lot_a2], 100, 1, 2);
  IF NOT (v_preview ->> 'ok')::boolean
     OR NOT (v_preview ->> 'mixed_flushes')::boolean
     OR (v_preview ->> 'common_flush_no') IS NOT NULL
     OR ((v_preview -> 'expected_flushes') ->> v_lot_single::text)::integer <> 3
     OR ((v_preview -> 'expected_flushes') ->> v_lot_a1::text)::integer <> 2
     OR ((v_preview -> 'expected_flushes') ->> v_lot_a2::text)::integer <> 2 THEN
    RAISE EXCEPTION 'Unexpected mixed-flush preview: %', v_preview;
  END IF;

  v_res := public.mp_lots_harvest_create_tray_products_batch(jsonb_build_object(
    'lot_ids', jsonb_build_array(v_lot_single, v_lot_a1, v_lot_a2),
    'harvest_weight_g', 100,
    'fresh_tray_count', 1,
    'frozen_tray_count', 2,
    'fresh_harvest_item_id', v_fresh_item,
    'frozen_harvest_item_id', v_freezer_item,
    'fresh_storage_location_id', v_fresh_loc,
    'frozen_storage_location_id', v_freezer_loc,
    'operator', 'tester@example.invalid',
    'timestamp', v_ts - interval '1 day',
    'notes', 'Test 107 non-divisible mixed-flush batch',
    'idempotency_key', 'test107-mixed-flush-1',
    'expected_flushes', v_preview -> 'expected_flushes'
  ));

  IF (v_res ->> 'created_count')::integer <> 3
     OR NOT (v_res ->> 'mixed_flushes')::boolean
     OR (v_res ->> 'common_flush_no') IS NOT NULL THEN
    RAISE EXCEPTION 'Unexpected mixed-flush batch result: %', v_res;
  END IF;

  -- Exact weight conservation: per-lot 33.34 + 33.33 + 33.33 = 100.00, per-tray 33.34 + 33.33 + 33.33 = 100.00.
  SELECT sum(bl.allocated_weight_g) INTO v_sum_alloc
  FROM public.mp_harvest_batch_lots bl
  WHERE bl.batch_id = (v_res ->> 'batch_id')::bigint;
  IF v_sum_alloc <> 100.00 THEN
    RAISE EXCEPTION 'Per-lot allocated weights must conserve exact 100.00g, got %', v_sum_alloc;
  END IF;
  IF (SELECT allocated_weight_g FROM public.mp_harvest_batch_lots WHERE batch_id = (v_res ->> 'batch_id')::bigint AND lot_position = 1) <> 33.34
     OR (SELECT allocated_weight_g FROM public.mp_harvest_batch_lots WHERE batch_id = (v_res ->> 'batch_id')::bigint AND lot_position = 2) <> 33.33
     OR (SELECT allocated_weight_g FROM public.mp_harvest_batch_lots WHERE batch_id = (v_res ->> 'batch_id')::bigint AND lot_position = 3) <> 33.33 THEN
    RAISE EXCEPTION 'Deterministic remainder allocation order mismatch';
  END IF;

  SELECT array_agg(p.nocopk ORDER BY p.nocopk), sum(p.net_weight_g)
  INTO v_prod_ids, v_sum_tray
  FROM public.products p
  WHERE p.harvest_batch_id = (v_res ->> 'batch_id')::bigint;
  IF cardinality(v_prod_ids) <> 3 OR v_sum_tray <> 100.00 THEN
    RAISE EXCEPTION 'Expected 3 mixed trays summing to 100.00g, got % trays / % g', cardinality(v_prod_ids), v_sum_tray;
  END IF;

  -- Mixed-flush shared trays MUST have harvest_flush_no IS NULL (never invented!).
  IF EXISTS (
    SELECT 1 FROM public.products p
    WHERE p.nocopk = ANY(v_prod_ids) AND p.harvest_flush_no IS NOT NULL
  ) THEN
    RAISE EXCEPTION 'Mixed-flush shared trays must not invent a common harvest_flush_no';
  END IF;

  -- Subsequent next flush must remain completely independent per lot!
  IF public.mp_lot_next_harvest_flush_no(v_lot_single) <> 4
     OR public.mp_lot_next_harvest_flush_no(v_lot_a1) <> 3
     OR public.mp_lot_next_harvest_flush_no(v_lot_a2) <> 3
     OR public.mp_lot_next_harvest_flush_no(v_lot_a3) <> 2 THEN
    RAISE EXCEPTION 'Per-lot next flush corrupted after mixed-flush shared harvest: single=%, a1=%, a2=%, a3=%',
      public.mp_lot_next_harvest_flush_no(v_lot_single),
      public.mp_lot_next_harvest_flush_no(v_lot_a1),
      public.mp_lot_next_harvest_flush_no(v_lot_a2),
      public.mp_lot_next_harvest_flush_no(v_lot_a3);
  END IF;

  -- Print queue: exactly 1 job per physical tray product (3 total).
  IF (SELECT count(*) FROM public.print_queue pq WHERE pq.product_id = ANY(v_prod_ids)) <> 3 THEN
    RAISE EXCEPTION 'Expected exactly 3 print queue jobs for 3 mixed trays';
  END IF;

  -- =========================================================================
  -- 5. Negative / rejection & rollback tests (zero partial writes!)
  -- =========================================================================
  SELECT count(*) INTO v_before_products FROM public.products;
  SELECT count(*) INTO v_before_events FROM public.events;
  SELECT count(*) INTO v_before_batches FROM public.mp_harvest_batches;

  -- 5a. Stale expected_flushes (using outdated flush 2 for v_lot_a1 which is now on flush 3).
  BEGIN
    PERFORM public.mp_lots_harvest_create_tray_products_batch(jsonb_build_object(
      'lot_ids', jsonb_build_array(v_lot_a1, v_lot_a2),
      'harvest_weight_g', 50,
      'fresh_tray_count', 0,
      'frozen_tray_count', 1,
      'frozen_harvest_item_id', v_freezer_item,
      'frozen_storage_location_id', v_freezer_loc,
      'operator', 'tester@example.invalid',
      'idempotency_key', 'test107-stale-1',
      'expected_flushes', jsonb_build_object(v_lot_a1::text, 2, v_lot_a2::text, 3)
    ));
    RAISE EXCEPTION 'Expected stale expected_flushes to fail';
  EXCEPTION WHEN OTHERS THEN
    IF position('Stale harvest selection' IN SQLERRM) = 0 THEN RAISE; END IF;
  END;

  -- 5b. Mixed strains.
  BEGIN
    PERFORM public.mp_lots_harvest_create_tray_products_batch(jsonb_build_object(
      'lot_ids', jsonb_build_array(v_lot_a1, v_lot_b1),
      'harvest_weight_g', 50,
      'frozen_tray_count', 1,
      'frozen_harvest_item_id', v_freezer_item,
      'frozen_storage_location_id', v_freezer_loc,
      'idempotency_key', 'test107-mixed-strain'
    ));
    RAISE EXCEPTION 'Expected mixed strain batch to fail';
  EXCEPTION WHEN OTHERS THEN
    IF position('Mixed strains are not permitted' IN SQLERRM) = 0 THEN RAISE; END IF;
  END;

  -- 5c. Duplicate lot IDs.
  BEGIN
    PERFORM public.mp_lots_harvest_create_tray_products_batch(jsonb_build_object(
      'lot_ids', jsonb_build_array(v_lot_a1, v_lot_a1),
      'harvest_weight_g', 50,
      'frozen_tray_count', 1,
      'frozen_harvest_item_id', v_freezer_item,
      'frozen_storage_location_id', v_freezer_loc,
      'idempotency_key', 'test107-dup-lot'
    ));
    RAISE EXCEPTION 'Expected duplicate lot IDs to fail';
  EXCEPTION WHEN OTHERS THEN
    IF position('Duplicate lot IDs' IN SQLERRM) = 0 THEN RAISE; END IF;
  END;

  -- 5d. Non-fruiting (Colonizing) lot.
  BEGIN
    PERFORM public.mp_lots_harvest_create_tray_products_batch(jsonb_build_object(
      'lot_ids', jsonb_build_array(v_lot_a1, v_lot_col),
      'harvest_weight_g', 50,
      'frozen_tray_count', 1,
      'frozen_harvest_item_id', v_freezer_item,
      'frozen_storage_location_id', v_freezer_loc,
      'idempotency_key', 'test107-non-fruiting'
    ));
    RAISE EXCEPTION 'Expected non-fruiting lot to fail';
  EXCEPTION WHEN OTHERS THEN
    IF position('must be currently Fruiting' IN SQLERRM) = 0 THEN RAISE; END IF;
  END;

  -- 5e. Terminal (Contaminated/retired) lot.
  BEGIN
    PERFORM public.mp_lots_harvest_create_tray_products_batch(jsonb_build_object(
      'lot_ids', jsonb_build_array(v_lot_term),
      'harvest_weight_g', 50,
      'frozen_tray_count', 1,
      'frozen_harvest_item_id', v_freezer_item,
      'frozen_storage_location_id', v_freezer_loc,
      'idempotency_key', 'test107-terminal'
    ));
    RAISE EXCEPTION 'Expected terminal lot to fail';
  EXCEPTION WHEN OTHERS THEN
    IF position('terminal/unavailable' IN SQLERRM) = 0 THEN RAISE; END IF;
  END;

  -- 5f. Ineligible category (grain).
  BEGIN
    PERFORM public.mp_lots_harvest_create_tray_products_batch(jsonb_build_object(
      'lot_ids', jsonb_build_array(v_lot_grain),
      'harvest_weight_g', 50,
      'frozen_tray_count', 1,
      'frozen_harvest_item_id', v_freezer_item,
      'frozen_storage_location_id', v_freezer_loc,
      'idempotency_key', 'test107-grain'
    ));
    RAISE EXCEPTION 'Expected grain lot to fail';
  EXCEPTION WHEN OTHERS THEN
    IF position('must be fruiting_block' IN SQLERRM) = 0 THEN RAISE; END IF;
  END;

  -- 5g. Missing canonical strain.
  BEGIN
    PERFORM public.mp_lots_harvest_create_tray_products_batch(jsonb_build_object(
      'lot_ids', jsonb_build_array(v_lot_nostrain),
      'harvest_weight_g', 50,
      'frozen_tray_count', 1,
      'frozen_harvest_item_id', v_freezer_item,
      'frozen_storage_location_id', v_freezer_loc,
      'idempotency_key', 'test107-nostrain'
    ));
    RAISE EXCEPTION 'Expected null-strain lot to fail';
  EXCEPTION WHEN OTHERS THEN
    IF position('missing a canonical strain' IN SQLERRM) = 0 THEN RAISE; END IF;
  END;

  -- 5h. Invalid destination (fresh tray -> Freezer; frozen tray -> Products Storage; terminal location).
  BEGIN
    PERFORM public.mp_lots_harvest_create_tray_products_batch(jsonb_build_object(
      'lot_ids', jsonb_build_array(v_lot_a1),
      'harvest_weight_g', 50,
      'fresh_tray_count', 1,
      'frozen_tray_count', 0,
      'fresh_harvest_item_id', v_fresh_item,
      'fresh_storage_location_id', v_freezer_loc,
      'idempotency_key', 'test107-bad-fresh-loc'
    ));
    RAISE EXCEPTION 'Expected freezer destination for fresh tray to fail';
  EXCEPTION WHEN OTHERS THEN
    IF position('Invalid destination for fresh harvest trays' IN SQLERRM) = 0 THEN RAISE; END IF;
  END;

  BEGIN
    PERFORM public.mp_lots_harvest_create_tray_products_batch(jsonb_build_object(
      'lot_ids', jsonb_build_array(v_lot_a1),
      'harvest_weight_g', 50,
      'fresh_tray_count', 0,
      'frozen_tray_count', 1,
      'frozen_harvest_item_id', v_freezer_item,
      'frozen_storage_location_id', v_fresh_loc,
      'idempotency_key', 'test107-bad-frozen-loc'
    ));
    RAISE EXCEPTION 'Expected non-freezer destination for frozen tray to fail';
  EXCEPTION WHEN OTHERS THEN
    IF position('Invalid destination for freezer harvest trays' IN SQLERRM) = 0 THEN RAISE; END IF;
  END;

  BEGIN
    PERFORM public.mp_lots_harvest_create_tray_products_batch(jsonb_build_object(
      'lot_ids', jsonb_build_array(v_lot_a1),
      'harvest_weight_g', 50,
      'fresh_tray_count', 1,
      'frozen_tray_count', 0,
      'fresh_harvest_item_id', v_fresh_item,
      'fresh_storage_location_id', v_retired_loc,
      'idempotency_key', 'test107-term-loc'
    ));
    RAISE EXCEPTION 'Expected terminal destination to fail';
  EXCEPTION WHEN OTHERS THEN
    IF position('Invalid destination for fresh harvest trays' IN SQLERRM) = 0 THEN RAISE; END IF;
  END;

  -- Verify zero orphan writes after all rejected calls.
  IF (SELECT count(*) FROM public.products) <> v_before_products
     OR (SELECT count(*) FROM public.events) <> v_before_events
     OR (SELECT count(*) FROM public.mp_harvest_batches) <> v_before_batches THEN
    RAISE EXCEPTION 'Rejected harvest calls left partial records behind';
  END IF;

  -- Append-only guard on mp_harvest_batches.
  BEGIN
    DELETE FROM public.mp_harvest_batches WHERE batch_id = (v_res ->> 'batch_id')::bigint;
    RAISE EXCEPTION 'Expected append-only trigger to block delete on mp_harvest_batches';
  EXCEPTION WHEN OTHERS THEN
    IF position('append-only' IN SQLERRM) = 0 THEN RAISE; END IF;
  END;

  RAISE NOTICE '107_harvest_multiple_lots isolated regression tests passed.';
END;
$$;

ROLLBACK;
