-- 110_lifecycle_state_reconciliation.sql regression test (#208).
-- Runs inside a rolled-back transaction against an isolated synthetic database.
\set ON_ERROR_STOP on

BEGIN;

DO $test_110$
DECLARE
  v_admin text := 'recon.admin@example.test';
  v_operator text := 'recon.operator@example.test';
  v_inactive_op text := 'recon.inactive@example.test';
  v_strain_id bigint;
  v_fb_item_id bigint;
  v_grain_item_id bigint;
  v_lc_item_id bigint;
  v_tray_item_id bigint;
  v_dark_loc_id bigint;
  v_fruit_loc_id bigint;
  v_fridge_loc_id bigint;
  v_unmapped_loc_id bigint;
  v_fourth_loc_id bigint;
  v_freezer_loc_id bigint;
  v_missing_loc_id bigint;
  v_terminal_loc_id bigint;

  v_lot_col_fruit bigint;
  v_lot_fruit_dark bigint;
  v_lot_col_fridge bigint;
  v_lot_already_fruit bigint;
  v_lot_harvest_col bigint;
  v_lot_terminal bigint;
  v_lot_uninoc_grain bigint;
  v_lot_lc bigint;
  v_lot_with_verified_start bigint;
  v_lot_historical_integrity bigint;

  v_res jsonb;
  v_res2 jsonb;
  v_eval jsonb;
  v_pol jsonb;
  v_pol_ver bigint;
  v_err text;
  v_cnt integer;
  v_flush_no numeric;
  v_harvest_w numeric;
  v_began timestamp without time zone;
  v_loc_after bigint;
  v_status_after text;
  v_prov record;
  v_lifecycle record;
  v_harvest_res jsonb;
  v_recon_res record;
  v_event_count_before integer;
  v_event_count_after integer;
BEGIN
  -- -------------------------------------------------------------------------
  -- Setup synthetic isolated fixtures
  -- -------------------------------------------------------------------------
  INSERT INTO public.personnel_review_subjects (full_name, appsmith_email, appsmith_name, active, can_login)
  VALUES
    ('Recon Admin', v_admin, 'Recon Admin', true, true),
    ('Recon Operator', v_operator, 'Recon Operator', true, true),
    ('Recon Inactive', v_inactive_op, 'Recon Inactive', false, true)
  ON CONFLICT DO NOTHING;

  PERFORM public.mp_setting_grant_admin(v_admin, 'test-110', 'Synthetic admin for 110 tests');

  SELECT nocopk INTO v_strain_id FROM public.strains WHERE active ORDER BY nocopk LIMIT 1;
  IF v_strain_id IS NULL THEN
    INSERT INTO public.strains (strain_id, species_strain, active)
    VALUES ('TEST-110-ST', 'Test 110 Oyster', true)
    RETURNING nocopk INTO v_strain_id;
  END IF;

  SELECT nocopk INTO v_fb_item_id FROM public.items WHERE category = 'fruiting_block' ORDER BY nocopk LIMIT 1;
  IF v_fb_item_id IS NULL THEN
    INSERT INTO public.items (item_id, name, category, active)
    VALUES ('TEST-110-FB', 'Test 110 Fruiting Block', 'fruiting_block', true)
    RETURNING nocopk INTO v_fb_item_id;
  END IF;

  SELECT nocopk INTO v_grain_item_id FROM public.items WHERE category = 'grain' ORDER BY nocopk LIMIT 1;
  IF v_grain_item_id IS NULL THEN
    INSERT INTO public.items (item_id, name, category, active)
    VALUES ('TEST-110-GR', 'Test 110 Grain', 'grain', true)
    RETURNING nocopk INTO v_grain_item_id;
  END IF;

  SELECT nocopk INTO v_lc_item_id FROM public.items WHERE category = 'lc_flask' ORDER BY nocopk LIMIT 1;
  IF v_lc_item_id IS NULL THEN
    INSERT INTO public.items (item_id, name, category, active)
    VALUES ('TEST-110-LC', 'Test 110 LC Flask', 'lc_flask', true)
    RETURNING nocopk INTO v_lc_item_id;
  END IF;

  SELECT nocopk INTO v_tray_item_id FROM public.items WHERE category = 'freezer_tray' ORDER BY nocopk LIMIT 1;
  IF v_tray_item_id IS NULL THEN
    INSERT INTO public.items (item_id, name, category, active)
    VALUES ('TEST-110-TRAY', 'Test 110 Freezer Tray', 'freezer_tray', true)
    RETURNING nocopk INTO v_tray_item_id;
  END IF;

  -- Ensure Dark Room, Fruiting Chamber, Fridge, Missing or Lost, Freezer, Unmapped, Fourth, Terminal locations exist.
  SELECT nocopk INTO v_dark_loc_id FROM public.locations WHERE lower(btrim(name)) = 'dark room' ORDER BY nocopk LIMIT 1;
  IF v_dark_loc_id IS NULL THEN
    INSERT INTO public.locations (name, active, type) VALUES ('Dark Room', true, 'Production') RETURNING nocopk INTO v_dark_loc_id;
  END IF;

  SELECT nocopk INTO v_fruit_loc_id FROM public.locations WHERE lower(btrim(name)) = 'fruiting chamber' ORDER BY nocopk LIMIT 1;
  IF v_fruit_loc_id IS NULL THEN
    INSERT INTO public.locations (name, active, type) VALUES ('Fruiting Chamber', true, 'Production') RETURNING nocopk INTO v_fruit_loc_id;
  END IF;

  SELECT nocopk INTO v_fridge_loc_id FROM public.locations WHERE lower(btrim(name)) = 'fridge' ORDER BY nocopk LIMIT 1;
  IF v_fridge_loc_id IS NULL THEN
    INSERT INTO public.locations (name, active, type) VALUES ('Fridge', true, 'Storage') RETURNING nocopk INTO v_fridge_loc_id;
  END IF;

  SELECT nocopk INTO v_missing_loc_id FROM public.locations WHERE lower(btrim(name)) = 'missing or lost' ORDER BY nocopk LIMIT 1;
  IF v_missing_loc_id IS NULL THEN
    INSERT INTO public.locations (name, active, type) VALUES ('Missing or Lost', true, 'Exception') RETURNING nocopk INTO v_missing_loc_id;
  END IF;

  SELECT nocopk INTO v_freezer_loc_id FROM public.locations WHERE lower(btrim(name)) = 'freezer' ORDER BY nocopk LIMIT 1;
  IF v_freezer_loc_id IS NULL THEN
    INSERT INTO public.locations (name, active, type) VALUES ('Freezer', true, 'Storage') RETURNING nocopk INTO v_freezer_loc_id;
  END IF;

  SELECT nocopk INTO v_terminal_loc_id FROM public.locations WHERE lower(btrim(name)) = 'consumed' ORDER BY nocopk LIMIT 1;
  IF v_terminal_loc_id IS NULL THEN
    INSERT INTO public.locations (name, active, type) VALUES ('Consumed', true, 'Terminal') RETURNING nocopk INTO v_terminal_loc_id;
  END IF;

  INSERT INTO public.locations (name, active, type) VALUES ('Test 110 Unmapped Staging', true, 'Storage') RETURNING nocopk INTO v_unmapped_loc_id;
  INSERT INTO public.locations (name, active, type) VALUES ('Test 110 Fruiting Trailer', true, 'Production') RETURNING nocopk INTO v_fourth_loc_id;

  -- Re-run idempotent default seeder now that Fruiting Chamber exists too.
  PERFORM public.mp_reconciliation_location_state_seed_defaults('test-110-seed');

  -- -------------------------------------------------------------------------
  -- 1. Verify initial seeded mappings & idempotency / override preservation
  -- -------------------------------------------------------------------------
  v_pol := public.mp_reconciliation_location_state_get(v_dark_loc_id);
  IF v_pol ->> 'expected_status' <> 'Colonizing' OR COALESCE((v_pol ->> 'effective')::boolean, false) <> true THEN
    RAISE EXCEPTION 'Expected Dark Room -> Colonizing, got %', v_pol;
  END IF;

  v_pol := public.mp_reconciliation_location_state_get(v_fruit_loc_id);
  IF v_pol ->> 'expected_status' <> 'Fruiting' OR COALESCE((v_pol ->> 'effective')::boolean, false) <> true THEN
    RAISE EXCEPTION 'Expected Fruiting Chamber -> Fruiting, got %', v_pol;
  END IF;

  v_pol := public.mp_reconciliation_location_state_get(v_fridge_loc_id);
  IF v_pol ->> 'expected_status' <> 'Fridge' OR COALESCE((v_pol ->> 'effective')::boolean, false) <> true THEN
    RAISE EXCEPTION 'Expected Fridge -> Fridge, got %', v_pol;
  END IF;

  v_pol := public.mp_reconciliation_location_state_get(v_unmapped_loc_id);
  IF (v_pol ->> 'has_mapping')::boolean <> false OR (v_pol ->> 'expected_status') IS NOT NULL THEN
    RAISE EXCEPTION 'Unmapped location must have no expected_status, got %', v_pol;
  END IF;

  -- Verify #91 setting exists in canonical application_settings registry.
  IF NOT public.mp_setting_get_boolean('reconciliation.location_state_check_enabled', false) THEN
    RAISE EXCEPTION 'Expected reconciliation.location_state_check_enabled = true in application_settings';
  END IF;

  -- Unauthorized policy edit must be rejected.
  BEGIN
    PERFORM public.mp_reconciliation_location_state_set(v_fourth_loc_id, 'Fruiting', true, v_operator, 'unauth');
    RAISE EXCEPTION 'Expected unauthorized policy set to fail';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT ILIKE '%not authorized%' THEN
      RAISE EXCEPTION 'Unexpected unauthorized error: %', SQLERRM;
    END IF;
  END;

  -- Terminal location mapping must be rejected.
  BEGIN
    PERFORM public.mp_reconciliation_location_state_set(v_terminal_loc_id, 'Colonizing', true, v_admin, 'invalid terminal');
    RAISE EXCEPTION 'Expected terminal location mapping to fail';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT ILIKE '%terminal%' THEN
      RAISE EXCEPTION 'Unexpected terminal mapping error: %', SQLERRM;
    END IF;
  END;

  -- Invalid/terminal expected_status must be rejected.
  BEGIN
    PERFORM public.mp_reconciliation_location_state_set(v_fourth_loc_id, 'Retired', true, v_admin, 'invalid status');
    RAISE EXCEPTION 'Expected terminal expected_status to fail';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT ILIKE '%Invalid expected_status%' THEN
      RAISE EXCEPTION 'Unexpected invalid status error: %', SQLERRM;
    END IF;
  END;

  -- Fourth location configured via DB contract works without code changes.
  v_res := public.mp_reconciliation_location_state_admin_action(jsonb_build_object(
    'action', 'upsert',
    'location_id', v_fourth_loc_id,
    'expected_status', 'Fruiting',
    'enabled', true,
    'operator', v_admin,
    'reason', 'Add trailer fruiting room'
  ));
  IF (v_res ->> 'changed')::boolean <> true OR (v_res ->> 'version')::bigint <> 1 THEN
    RAISE EXCEPTION 'Expected fourth location policy creation, got %', v_res;
  END IF;

  -- Preserve administrator overrides across repeat seeding.
  v_res := public.mp_reconciliation_location_state_admin_action(jsonb_build_object(
    'action', 'disable',
    'location_id', v_fourth_loc_id,
    'operator', v_admin,
    'reason', 'Temporarily disable trailer check',
    'expected_version', 1
  ));
  IF (v_res ->> 'enabled')::boolean <> false OR (v_res ->> 'version')::bigint <> 2 THEN
    RAISE EXCEPTION 'Expected disable v2, got %', v_res;
  END IF;

  PERFORM public.mp_reconciliation_location_state_seed_defaults('test-110-reseed');
  v_pol := public.mp_reconciliation_location_state_get(v_fourth_loc_id);
  IF (v_pol ->> 'enabled')::boolean <> false OR (v_pol ->> 'expected_status') IS NOT NULL THEN
    RAISE EXCEPTION 'Disabled mapping must remain disabled after re-seed, got %', v_pol;
  END IF;

  -- Re-enable fourth location for reconciliation testing.
  PERFORM public.mp_reconciliation_location_state_admin_action(jsonb_build_object(
    'action', 'enable',
    'location_id', v_fourth_loc_id,
    'operator', v_admin,
    'reason', 'Re-enable trailer check',
    'expected_version', 2
  ));

  -- -------------------------------------------------------------------------
  -- 2. Create synthetic lots for reconciliation, harvest, and historical tests
  -- -------------------------------------------------------------------------
  INSERT INTO public.lots (lot_id, item_id, item_name_mat, item_category_mat, strain_id, strain_species_strain_mat, status, location_id, qty, created_at, inoculated_at, spawned_at)
  VALUES
    ('LOT-110-COL-FRUIT', v_fb_item_id, 'Test FB', 'fruiting_block', v_strain_id, 'Blue Oyster', 'Colonizing', v_dark_loc_id, 1, '2026-12-01 08:00:00', '2026-12-01 08:00:00', '2026-12-05 08:00:00')
  RETURNING nocopk INTO v_lot_col_fruit;

  INSERT INTO public.lots (lot_id, item_id, item_name_mat, item_category_mat, strain_id, strain_species_strain_mat, status, location_id, qty, created_at)
  VALUES
    ('LOT-110-FRT-DARK', v_fb_item_id, 'Test FB', 'fruiting_block', v_strain_id, 'Blue Oyster', 'Fruiting', v_fruit_loc_id, 1, '2026-12-01 08:00:00')
  RETURNING nocopk INTO v_lot_fruit_dark;

  INSERT INTO public.lots (lot_id, item_id, item_name_mat, item_category_mat, strain_id, strain_species_strain_mat, status, location_id, qty, created_at)
  VALUES
    ('LOT-110-COL-FRIDGE', v_grain_item_id, 'Test Grain', 'grain', v_strain_id, 'Blue Oyster', 'Colonizing', v_dark_loc_id, 1, '2026-12-01 08:00:00')
  RETURNING nocopk INTO v_lot_col_fridge;

  INSERT INTO public.lots (lot_id, item_id, item_name_mat, item_category_mat, strain_id, strain_species_strain_mat, status, location_id, qty, created_at, beganfruiting_at)
  VALUES
    ('LOT-110-OK-FRUIT', v_fb_item_id, 'Test FB', 'fruiting_block', v_strain_id, 'Blue Oyster', 'Fruiting', v_fruit_loc_id, 1, '2026-12-01 08:00:00', '2026-12-15 08:00:00')
  RETURNING nocopk INTO v_lot_already_fruit;

  INSERT INTO public.lots (lot_id, item_id, item_name_mat, item_category_mat, strain_id, strain_species_strain_mat, status, location_id, qty, created_at, inoculated_at, spawned_at)
  VALUES
    ('LOT-110-HARV-COL', v_fb_item_id, 'Test FB', 'fruiting_block', v_strain_id, 'Blue Oyster', 'Colonizing', v_dark_loc_id, 1, '2026-12-01 08:00:00', '2026-12-01 08:00:00', '2026-12-05 08:00:00')
  RETURNING nocopk INTO v_lot_harvest_col;

  INSERT INTO public.lots (lot_id, item_id, item_name_mat, item_category_mat, strain_id, strain_species_strain_mat, status, location_id, qty, created_at, retired_at)
  VALUES
    ('LOT-110-TERMINAL', v_fb_item_id, 'Test FB', 'fruiting_block', v_strain_id, 'Blue Oyster', 'Contaminated', v_fruit_loc_id, 1, '2026-12-01 08:00:00', '2026-12-10 08:00:00')
  RETURNING nocopk INTO v_lot_terminal;

  INSERT INTO public.lots (lot_id, item_id, item_name_mat, item_category_mat, strain_id, status, location_id, qty, created_at)
  VALUES
    ('LOT-110-UNINOC', v_grain_item_id, 'Test Grain', 'grain', NULL, 'Sterilized', v_dark_loc_id, 1, '2026-12-01 08:00:00')
  RETURNING nocopk INTO v_lot_uninoc_grain;

  INSERT INTO public.lots (lot_id, item_id, item_name_mat, item_category_mat, strain_id, strain_species_strain_mat, status, location_id, qty, created_at)
  VALUES
    ('LOT-110-LC', v_lc_item_id, 'Test LC', 'lc_flask', v_strain_id, 'Blue Oyster', 'Colonizing', v_dark_loc_id, 1, '2026-12-01 08:00:00')
  RETURNING nocopk INTO v_lot_lc;

  INSERT INTO public.lots (lot_id, item_id, item_name_mat, item_category_mat, strain_id, strain_species_strain_mat, status, location_id, qty, created_at, inoculated_at, spawned_at, beganfruiting_at)
  VALUES
    ('LOT-110-PRESERVE-TS', v_fb_item_id, 'Test FB', 'fruiting_block', v_strain_id, 'Blue Oyster', 'Colonizing', v_dark_loc_id, 1, '2026-12-01 08:00:00', '2026-12-01 08:00:00', '2026-12-05 08:00:00', '2026-12-15 10:00:00')
  RETURNING nocopk INTO v_lot_with_verified_start;

  -- Scenario from Section 7: inoculated Dec 1, spawned Dec 5, FullyColonized Dec 12,
  -- physically moved Dec 15 (unlogged), corrected Dec 22 (unknown actual fruiting start),
  -- first harvested Dec 29.
  INSERT INTO public.lots (lot_id, item_id, item_name_mat, item_category_mat, strain_id, strain_species_strain_mat, status, location_id, qty, created_at, inoculated_at, spawned_at)
  VALUES
    ('LOT-110-HIST-INT', v_fb_item_id, 'Test FB', 'fruiting_block', v_strain_id, 'Blue Oyster', 'Colonizing', v_fruit_loc_id, 1, '2026-12-01 08:00:00', '2026-12-01 08:00:00', '2026-12-05 08:00:00')
  RETURNING nocopk INTO v_lot_historical_integrity;

  PERFORM public.mp_events_insert_and_link_lot(
    v_lot_historical_integrity, 'FullyColonized', '2026-12-12 08:00:00'::timestamp,
    v_operator, 'Dark Room', jsonb_build_object('action', 'FullyColonized')
  );

  -- -------------------------------------------------------------------------
  -- 3. Inventory reconciliation discrepancy detection & correction
  -- -------------------------------------------------------------------------
  -- 3a. Colonizing lot in Fruiting Chamber -> prompts for Fruiting
  v_eval := public.mp_lot_evaluate_state_discrepancy(v_lot_col_fruit, 'inventory_reconciliation', v_fruit_loc_id);
  IF (v_eval ->> 'has_discrepancy')::boolean <> true
     OR (v_eval ->> 'eligible_for_correction')::boolean <> true
     OR (v_eval ->> 'expected_status') <> 'Fruiting' THEN
    RAISE EXCEPTION 'Expected Fruiting discrepancy for colonizing lot in Fruiting Chamber, got %', v_eval;
  END IF;

  -- Confirm via shared correction operation (with idempotency key)
  v_pol_ver := (v_eval ->> 'policy_version')::bigint;
  v_res := public.mp_lot_correct_lifecycle_state(jsonb_build_object(
    'lot_nocopk', v_lot_col_fruit,
    'expected_current_status', 'Colonizing',
    'target_status', 'Fruiting',
    'correction_source', 'inventory_reconciliation',
    'operator', v_operator,
    'location_id', v_fruit_loc_id,
    'expected_policy_version', v_pol_ver,
    'reconciliation_session_id', 'recon-sess-110',
    'idempotency_key', 'idem-110-fruit-1',
    'reason', 'Found physically fruiting in Fruiting Chamber'
  ));
  IF (v_res ->> 'applied')::boolean <> true
     OR (v_res ->> 'corrected_status') <> 'Fruiting'
     OR (v_res ->> 'actual_transition_time_known')::boolean <> false
     OR (v_res ->> 'actual_transition_at') IS NOT NULL
     OR (v_res ->> 'beganfruiting_at') IS NOT NULL THEN
    RAISE EXCEPTION 'Unexpected Fruiting correction result: %', v_res;
  END IF;

  -- Confirm location was NOT mutated early by state correction (reconciliation finalize owns location move).
  SELECT status, location_id, beganfruiting_at INTO v_status_after, v_loc_after, v_began
  FROM public.lots WHERE nocopk = v_lot_col_fruit;
  IF v_status_after <> 'Fruiting' OR v_loc_after <> v_dark_loc_id OR v_began IS NOT NULL THEN
    RAISE EXCEPTION 'Expected status=Fruiting, location unchanged (%), beganfruiting_at=NULL; got %, %, %',
      v_dark_loc_id, v_status_after, v_loc_after, v_began;
  END IF;

  -- Repeated confirmation with same idempotency key replays safely with ZERO duplicate events!
  SELECT count(*) INTO v_event_count_before FROM public.events WHERE lot_id = v_lot_col_fruit;
  v_res2 := public.mp_lot_correct_lifecycle_state(jsonb_build_object(
    'lot_nocopk', v_lot_col_fruit,
    'expected_current_status', 'Colonizing',
    'target_status', 'Fruiting',
    'correction_source', 'inventory_reconciliation',
    'operator', v_operator,
    'location_id', v_fruit_loc_id,
    'expected_policy_version', v_pol_ver,
    'reconciliation_session_id', 'recon-sess-110',
    'idempotency_key', 'idem-110-fruit-1',
    'reason', 'Found physically fruiting in Fruiting Chamber'
  ));
  SELECT count(*) INTO v_event_count_after FROM public.events WHERE lot_id = v_lot_col_fruit;
  IF (v_res2 ->> 'replayed')::boolean <> true OR v_event_count_before <> v_event_count_after THEN
    RAISE EXCEPTION 'Idempotent replay must not duplicate events: % (before %, after %)', v_res2, v_event_count_before, v_event_count_after;
  END IF;

  -- Stale selection with new key after status already changed must be rejected!
  BEGIN
    PERFORM public.mp_lot_correct_lifecycle_state(jsonb_build_object(
      'lot_nocopk', v_lot_col_fruit,
      'expected_current_status', 'Colonizing',
      'target_status', 'Fruiting',
      'correction_source', 'inventory_reconciliation',
      'operator', v_operator,
      'location_id', v_fruit_loc_id,
      'expected_policy_version', v_pol_ver,
      'idempotency_key', 'idem-110-stale-new-key'
    ));
    RAISE EXCEPTION 'Expected stale expected_current_status to fail';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT ILIKE '%changed concurrently%' THEN
      RAISE EXCEPTION 'Unexpected stale state error: %', SQLERRM;
    END IF;
  END;

  -- 3b. Compatible non-colonizing lot in Dark Room -> prompts for Colonizing & corrects
  v_eval := public.mp_lot_evaluate_state_discrepancy(v_lot_fruit_dark, 'inventory_reconciliation', v_dark_loc_id);
  IF (v_eval ->> 'eligible_for_correction')::boolean <> true OR (v_eval ->> 'expected_status') <> 'Colonizing' THEN
    RAISE EXCEPTION 'Expected Dark Room Colonizing discrepancy, got %', v_eval;
  END IF;
  v_res := public.mp_lot_correct_lifecycle_state(jsonb_build_object(
    'lot_nocopk', v_lot_fruit_dark,
    'expected_current_status', 'Fruiting',
    'target_status', 'Colonizing',
    'correction_source', 'inventory_reconciliation',
    'operator', v_operator,
    'location_id', v_dark_loc_id,
    'expected_policy_version', (v_eval ->> 'policy_version')::bigint,
    'idempotency_key', 'idem-110-dark-1'
  ));
  IF (v_res ->> 'corrected_status') <> 'Colonizing' THEN
    RAISE EXCEPTION 'Expected Dark Room correction to Colonizing, got %', v_res;
  END IF;

  -- 3c. Refrigerator mismatch -> prompts for canonical 'Fridge' state & corrects
  v_eval := public.mp_lot_evaluate_state_discrepancy(v_lot_col_fridge, 'inventory_reconciliation', v_fridge_loc_id);
  IF (v_eval ->> 'eligible_for_correction')::boolean <> true OR (v_eval ->> 'expected_status') <> 'Fridge' THEN
    RAISE EXCEPTION 'Expected Fridge discrepancy, got %', v_eval;
  END IF;
  v_res := public.mp_lot_correct_lifecycle_state(jsonb_build_object(
    'lot_nocopk', v_lot_col_fridge,
    'expected_current_status', 'Colonizing',
    'target_status', 'Fridge',
    'correction_source', 'inventory_reconciliation',
    'operator', v_operator,
    'location_id', v_fridge_loc_id,
    'expected_policy_version', (v_eval ->> 'policy_version')::bigint,
    'idempotency_key', 'idem-110-fridge-1'
  ));
  IF (v_res ->> 'corrected_status') <> 'Fridge' THEN
    RAISE EXCEPTION 'Expected Fridge correction, got %', v_res;
  END IF;

  -- 3d. Correctly classified lot -> NO prompt
  v_eval := public.mp_lot_evaluate_state_discrepancy(v_lot_already_fruit, 'inventory_reconciliation', v_fruit_loc_id);
  IF (v_eval ->> 'has_discrepancy')::boolean <> false THEN
    RAISE EXCEPTION 'Correctly classified Fruiting lot must produce no discrepancy, got %', v_eval;
  END IF;

  -- 3e. Unmapped location -> NO prompt
  v_eval := public.mp_lot_evaluate_state_discrepancy(v_lot_harvest_col, 'inventory_reconciliation', v_unmapped_loc_id);
  IF (v_eval ->> 'has_discrepancy')::boolean <> false THEN
    RAISE EXCEPTION 'Unmapped location must produce no discrepancy, got %', v_eval;
  END IF;

  -- 3f. Fourth configured location -> prompts for Fruiting; then disabling stops prompt & rejects stale confirm!
  v_eval := public.mp_lot_evaluate_state_discrepancy(v_lot_harvest_col, 'inventory_reconciliation', v_fourth_loc_id);
  IF (v_eval ->> 'eligible_for_correction')::boolean <> true OR (v_eval ->> 'expected_status') <> 'Fruiting' THEN
    RAISE EXCEPTION 'Fourth configured location must prompt for Fruiting, got %', v_eval;
  END IF;
  v_pol_ver := (v_eval ->> 'policy_version')::bigint;

  -- Admin disables the fourth location mid-session!
  PERFORM public.mp_reconciliation_location_state_admin_action(jsonb_build_object(
    'action', 'disable',
    'location_id', v_fourth_loc_id,
    'operator', v_admin,
    'reason', 'Mid-session disable test',
    'expected_version', v_pol_ver
  ));

  -- Subsequent evaluation produces NO prompt.
  v_eval := public.mp_lot_evaluate_state_discrepancy(v_lot_harvest_col, 'inventory_reconciliation', v_fourth_loc_id);
  IF (v_eval ->> 'has_discrepancy')::boolean <> false THEN
    RAISE EXCEPTION 'Disabled mapping must not prompt, got %', v_eval;
  END IF;

  -- Stale confirmation from before mid-session disable is rejected safely!
  BEGIN
    PERFORM public.mp_lot_correct_lifecycle_state(jsonb_build_object(
      'lot_nocopk', v_lot_harvest_col,
      'expected_current_status', 'Colonizing',
      'target_status', 'Fruiting',
      'correction_source', 'inventory_reconciliation',
      'operator', v_operator,
      'location_id', v_fourth_loc_id,
      'expected_policy_version', v_pol_ver,
      'idempotency_key', 'idem-110-mid-session-disabled'
    ));
    RAISE EXCEPTION 'Expected confirmation against mid-session disabled mapping to fail';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT ILIKE '%disabled%' THEN
      RAISE EXCEPTION 'Unexpected mid-session disable error: %', SQLERRM;
    END IF;
  END;

  -- 3g. Incompatible & terminal lots cannot be blindly corrected
  v_eval := public.mp_lot_evaluate_state_discrepancy(v_lot_terminal, 'inventory_reconciliation', v_fruit_loc_id);
  IF (v_eval ->> 'eligible_for_correction')::boolean <> false OR (v_eval ->> 'blocked')::boolean <> true THEN
    RAISE EXCEPTION 'Terminal lot must be blocked from state correction, got %', v_eval;
  END IF;

  BEGIN
    PERFORM public.mp_lot_correct_lifecycle_state(jsonb_build_object(
      'lot_nocopk', v_lot_terminal,
      'expected_current_status', 'Contaminated',
      'target_status', 'Fruiting',
      'correction_source', 'inventory_reconciliation',
      'operator', v_operator,
      'location_id', v_fruit_loc_id
    ));
    RAISE EXCEPTION 'Expected terminal lot reactivation to fail';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT ILIKE '%terminal%' THEN
      RAISE EXCEPTION 'Unexpected terminal rejection error: %', SQLERRM;
    END IF;
  END;

  -- Uninoculated grain in Dark Room and LC flask in Fruiting Chamber are incompatible!
  v_eval := public.mp_lot_evaluate_state_discrepancy(v_lot_uninoc_grain, 'inventory_reconciliation', v_dark_loc_id);
  IF (v_eval ->> 'eligible_for_correction')::boolean <> false OR (v_eval ->> 'incompatible')::boolean <> true THEN
    RAISE EXCEPTION 'Uninoculated grain must be incompatible with Colonizing, got %', v_eval;
  END IF;

  v_eval := public.mp_lot_evaluate_state_discrepancy(v_lot_lc, 'inventory_reconciliation', v_fruit_loc_id);
  IF (v_eval ->> 'eligible_for_correction')::boolean <> false OR (v_eval ->> 'incompatible')::boolean <> true THEN
    RAISE EXCEPTION 'LC flask must be incompatible with Fruiting, got %', v_eval;
  END IF;

  -- 3h. Reconciliation finalization works cleanly after correction without duplicating counts!
  SELECT * INTO v_recon_res
  FROM public.mp_reconcile_lots_location(
    p_location_id => v_fruit_loc_id,
    p_expected_lot_ids => ARRAY[v_lot_already_fruit]::bigint[],
    p_found_lot_ids => ARRAY[v_lot_already_fruit, v_lot_col_fruit]::bigint[],
    p_operator => v_operator
  );
  IF v_recon_res.found_count <> 2 OR v_recon_res.moved_in_count <> 1 OR v_recon_res.already_correct_count <> 1 THEN
    RAISE EXCEPTION 'Reconciliation counts distorted after state correction: %', to_jsonb(v_recon_res);
  END IF;

  -- -------------------------------------------------------------------------
  -- 4. Harvest selection integration (independent of reconciliation settings!)
  -- -------------------------------------------------------------------------
  -- Disable global reconciliation location-state check to prove Harvest works independently!
  PERFORM public.mp_setting_set('reconciliation.location_state_check_enabled', 'false'::jsonb, v_admin, 'Verify harvest independence');

  -- Already-fruiting lot -> no prompt
  v_eval := public.mp_lot_evaluate_state_discrepancy(v_lot_already_fruit, 'harvest_selection', NULL);
  IF (v_eval ->> 'has_discrepancy')::boolean <> false THEN
    RAISE EXCEPTION 'Already-fruiting lot must produce no harvest prompt, got %', v_eval;
  END IF;

  -- Terminal lot -> rejected, no prompt
  v_eval := public.mp_lot_evaluate_state_discrepancy(v_lot_terminal, 'harvest_selection', NULL);
  IF (v_eval ->> 'eligible_for_correction')::boolean <> false OR (v_eval ->> 'blocked')::boolean <> true THEN
    RAISE EXCEPTION 'Terminal lot must be blocked in harvest evaluation, got %', v_eval;
  END IF;

  -- Compatible Colonizing block -> prompts for Fruiting even with reconciliation checks disabled!
  v_eval := public.mp_lot_evaluate_state_discrepancy(v_lot_harvest_col, 'harvest_selection', NULL);
  IF (v_eval ->> 'has_discrepancy')::boolean <> true
     OR (v_eval ->> 'eligible_for_correction')::boolean <> true
     OR (v_eval ->> 'expected_status') <> 'Fruiting' THEN
    RAISE EXCEPTION 'Compatible Colonizing lot must prompt in harvest, got %', v_eval;
  END IF;

  -- Confirm harvest correction via shared RPC
  v_res := public.mp_lot_correct_lifecycle_state(jsonb_build_object(
    'lot_nocopk', v_lot_harvest_col,
    'expected_current_status', 'Colonizing',
    'target_status', 'Fruiting',
    'correction_source', 'harvest_selection',
    'operator', v_operator,
    'idempotency_key', 'idem-110-harvest-1',
    'reason', 'Selected for harvest while recorded as Colonizing'
  ));
  IF (v_res ->> 'applied')::boolean <> true
     OR (v_res ->> 'corrected_status') <> 'Fruiting'
     OR (v_res ->> 'actual_transition_time_known')::boolean <> false THEN
    RAISE EXCEPTION 'Harvest state correction failed: %', v_res;
  END IF;

  -- Verify correction alone created NO harvest event, NO product, NO yield, NO location move!
  SELECT location_id, beganfruiting_at, flush_no, harvest_weight_g INTO v_loc_after, v_began, v_flush_no, v_harvest_w
  FROM public.lots WHERE nocopk = v_lot_harvest_col;
  IF v_loc_after <> v_dark_loc_id OR v_began IS NOT NULL OR v_flush_no IS NOT NULL OR v_harvest_w IS NOT NULL THEN
    RAISE EXCEPTION 'Harvest correction must not move location, fabricate beganfruiting_at, or set flush_no/harvest_weight_g';
  END IF;
  IF EXISTS (SELECT 1 FROM public.events WHERE lot_id = v_lot_harvest_col AND lower(type) IN ('harvest', 'fruitingstart', 'fullycolonized', 'move')) THEN
    RAISE EXCEPTION 'Harvest correction fabricated disallowed milestone/harvest/move event';
  END IF;
  IF EXISTS (SELECT 1 FROM public._m2m_products_lots_origin_lots WHERE lots_id = v_lot_harvest_col) THEN
    RAISE EXCEPTION 'Harvest correction alone must not create any Product';
  END IF;

  -- Now normal harvest batch submission succeeds for the corrected lot!
  v_harvest_res := public.mp_lots_harvest_create_tray_products_batch(jsonb_build_object(
    'lot_ids', jsonb_build_array(v_lot_harvest_col),
    'harvest_weight_g', 250,
    'fresh_tray_count', 0,
    'frozen_tray_count', 1,
    'frozen_storage_location_id', v_freezer_loc_id,
    'operator', v_operator,
    'idempotency_key', 'hb-110-after-corr-1'
  ));
  IF (v_harvest_res ->> 'created_count')::integer <> 1 THEN
    RAISE EXCEPTION 'Expected normal harvest submission to succeed after correction, got %', v_harvest_res;
  END IF;

  -- Re-enable reconciliation setting.
  PERFORM public.mp_setting_set('reconciliation.location_state_check_enabled', 'true'::jsonb, v_admin, 'Restore setting');

  -- -------------------------------------------------------------------------
  -- 5. Historical lifecycle data integrity & timestamp provenance (Section 7)
  -- -------------------------------------------------------------------------
  -- 5a. Independently established beganfruiting_at is preserved intact!
  v_res := public.mp_lot_correct_lifecycle_state(jsonb_build_object(
    'lot_nocopk', v_lot_with_verified_start,
    'expected_current_status', 'Colonizing',
    'target_status', 'Fruiting',
    'correction_source', 'harvest_selection',
    'operator', v_operator,
    'idempotency_key', 'idem-110-preserve-ts'
  ));
  SELECT beganfruiting_at INTO v_began FROM public.lots WHERE nocopk = v_lot_with_verified_start;
  IF v_began IS DISTINCT FROM '2026-12-15 10:00:00'::timestamp THEN
    RAISE EXCEPTION 'Independently established beganfruiting_at was altered: %', v_began;
  END IF;

  -- 5b. Dec 1 inoc -> Dec 5 spawn -> Dec 12 FullyColonized -> Dec 22 unknown correction -> Dec 29 harvest
  PERFORM public.mp_lot_correct_lifecycle_state(jsonb_build_object(
    'lot_nocopk', v_lot_historical_integrity,
    'expected_current_status', 'Colonizing',
    'target_status', 'Fruiting',
    'correction_source', 'inventory_reconciliation',
    'operator', v_operator,
    'location_id', v_fruit_loc_id,
    'idempotency_key', 'idem-110-hist-int'
  ));

  -- Simulate first harvest on Dec 29.
  UPDATE public.lots
  SET firstharvested_at = '2026-12-29 08:00:00'::timestamp,
      lastharvested_at = '2026-12-29 08:00:00'::timestamp,
      flush_no = 1,
      harvest_weight_g = 310
  WHERE nocopk = v_lot_historical_integrity;

  PERFORM public.mp_events_insert_and_link_lot(
    v_lot_historical_integrity, 'Harvest', '2026-12-29 08:00:00'::timestamp,
    v_operator, 'Harvest', jsonb_build_object('flush_no', 1, 'harvest_weight_g', 310)
  );

  SELECT * INTO v_lifecycle FROM public.v_reporting_lot_lifecycle WHERE lot_nocopk = v_lot_historical_integrity;
  IF v_lifecycle.fruiting_start_at IS NOT NULL
     OR v_lifecycle.days_spawn_to_fruiting IS NOT NULL
     OR v_lifecycle.days_in_fruiting IS NOT NULL THEN
    RAISE EXCEPTION 'Correction timestamp leaked into v_reporting_lot_lifecycle fruiting durations: %', to_jsonb(v_lifecycle);
  END IF;
  IF NOT ('lifecycle_state_corrected_unknown_fruiting_start' = ANY(v_lifecycle.quality_flags)) THEN
    RAISE EXCEPTION 'Expected unknown fruiting start quality flag, got %', v_lifecycle.quality_flags;
  END IF;

  SELECT * INTO v_prov FROM public.v_reporting_lot_timestamp_provenance WHERE lot_nocopk = v_lot_historical_integrity;
  -- Fruiting-dependent durations MUST be excluded as unreliable!
  IF v_prov.fruiting_start_time_provenance <> 'unknown_after_correction'
     OR v_prov.days_fruiting_to_first_harvest IS NOT NULL
     OR v_prov.fruiting_to_first_harvest_reliable <> false
     OR v_prov.spawn_to_fruiting_reliable <> false
     OR public.mp_lot_milestone_is_reliable_for_forecast(v_lot_historical_integrity, 'fruiting_to_first_harvest') <> false THEN
    RAISE EXCEPTION 'Unknown fruiting start must exclude fruiting-dependent forecast durations: %', to_jsonb(v_prov);
  END IF;

  -- Unrelated valid colonization and yield measurements on the SAME lot MUST remain available!
  IF v_prov.inoculation_to_colonization_reliable <> true
     OR v_prov.days_inoculation_to_fully_colonized <> 11.000
     OR v_prov.spawn_to_colonization_reliable <> true
     OR v_prov.days_spawn_to_fully_colonized <> 7.000
     OR v_prov.yield_measurements_available <> true
     OR v_prov.total_harvest_g <> 310
     OR public.mp_lot_milestone_is_reliable_for_forecast(v_lot_historical_integrity, 'spawn_to_colonization') <> true THEN
    RAISE EXCEPTION 'Valid unrelated colonization and yield measurements must stay available: %', to_jsonb(v_prov);
  END IF;

  -- -------------------------------------------------------------------------
  -- 6. Authorization rejections & append-only audit immutability
  -- -------------------------------------------------------------------------
  -- Blank / system / deactivated operator rejected
  BEGIN
    PERFORM public.mp_lot_correct_lifecycle_state(jsonb_build_object(
      'lot_nocopk', v_lot_already_fruit,
      'expected_current_status', 'Fruiting',
      'target_status', 'Colonizing',
      'correction_source', 'inventory_reconciliation',
      'operator', 'system',
      'location_id', v_dark_loc_id
    ));
    RAISE EXCEPTION 'Expected generic system operator to be rejected';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT ILIKE '%not authorized%' THEN
      RAISE EXCEPTION 'Unexpected system operator error: %', SQLERRM;
    END IF;
  END;

  BEGIN
    PERFORM public.mp_lot_correct_lifecycle_state(jsonb_build_object(
      'lot_nocopk', v_lot_already_fruit,
      'expected_current_status', 'Fruiting',
      'target_status', 'Colonizing',
      'correction_source', 'inventory_reconciliation',
      'operator', v_inactive_op,
      'location_id', v_dark_loc_id
    ));
    RAISE EXCEPTION 'Expected deactivated operator to be rejected';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT ILIKE '%not authorized%' THEN
      RAISE EXCEPTION 'Unexpected inactive operator error: %', SQLERRM;
    END IF;
  END;

  -- Non-admin cannot supply verified historical actual_transition_at override
  BEGIN
    PERFORM public.mp_lot_correct_lifecycle_state(jsonb_build_object(
      'lot_nocopk', v_lot_already_fruit,
      'expected_current_status', 'Fruiting',
      'target_status', 'Colonizing',
      'correction_source', 'inventory_reconciliation',
      'operator', v_operator,
      'location_id', v_dark_loc_id,
      'actual_transition_at', '2026-12-16 08:00:00',
      'actual_transition_time_known', true,
      'reason', 'Attempted unprivileged historical date override'
    ));
    RAISE EXCEPTION 'Expected non-admin verified timestamp override to be rejected';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT ILIKE '%not authorized%' THEN
      RAISE EXCEPTION 'Unexpected unprivileged override error: %', SQLERRM;
    END IF;
  END;

  -- Append-only audit triggers refuse UPDATE/DELETE on correction & policy history tables
  BEGIN
    DELETE FROM public.mp_lot_lifecycle_state_corrections;
    RAISE EXCEPTION 'Expected DELETE on mp_lot_lifecycle_state_corrections to fail';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT ILIKE '%append-only%' THEN
      RAISE EXCEPTION 'Unexpected append-only error: %', SQLERRM;
    END IF;
  END;

  BEGIN
    DELETE FROM public.mp_reconciliation_location_state_policy_history;
    RAISE EXCEPTION 'Expected DELETE on mp_reconciliation_location_state_policy_history to fail';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT ILIKE '%append-only%' THEN
      RAISE EXCEPTION 'Unexpected policy history append-only error: %', SQLERRM;
    END IF;
  END;

  -- Verify PUBLIC cannot execute restricted correction/policy RPCs.
  IF has_function_privilege('public', 'public.mp_lot_correct_lifecycle_state(jsonb)', 'EXECUTE') THEN
    RAISE EXCEPTION 'PUBLIC must not have EXECUTE on mp_lot_correct_lifecycle_state';
  END IF;
  IF has_function_privilege('public', 'public.mp_reconciliation_location_state_set(bigint,text,boolean,text,text,bigint,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'PUBLIC must not have EXECUTE on mp_reconciliation_location_state_set';
  END IF;

  RAISE NOTICE '110_lifecycle_state_reconciliation.sql core suite passed.';
END
$test_110$;

-- ---------------------------------------------------------------------------
-- 7. Restricted non-owner PostgreSQL role isolation test (mirrors
--    schema/pgsql/ops/lifecycle_state_reconciliation_role_grants.sql)
-- ---------------------------------------------------------------------------
DO $test_110_role_setup$
DECLARE
  v_strain_id bigint;
  v_fb_item_id bigint;
  v_fruit_loc_id bigint;
  v_lot_id bigint;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'mp_recon_test_unpriv') THEN
    CREATE ROLE mp_recon_test_unpriv NOLOGIN NOINHERIT;
  END IF;

  GRANT USAGE ON SCHEMA public TO mp_recon_test_unpriv;
  PERFORM public.mp_setting_grant_admin('recon.role.admin@example.test', 'test-110-role', 'Role isolation test');

  INSERT INTO public.personnel_review_subjects (full_name, appsmith_email, appsmith_name, active, can_login)
  VALUES
    ('Recon Role Admin', 'recon.role.admin@example.test', 'Recon Role Admin', true, true),
    ('Recon Role Op', 'recon.role.op@example.test', 'Recon Role Op', true, true)
  ON CONFLICT DO NOTHING;

  -- Before explicit grants, unprivileged role has zero table or restricted RPC access via PUBLIC.
  IF has_table_privilege('mp_recon_test_unpriv', 'public.mp_reconciliation_location_state_policies', 'SELECT')
     OR has_table_privilege('mp_recon_test_unpriv', 'public.mp_reconciliation_location_state_policy_history', 'SELECT')
     OR has_table_privilege('mp_recon_test_unpriv', 'public.mp_lot_lifecycle_state_corrections', 'SELECT') THEN
    RAISE EXCEPTION 'Unprivileged role must not inherit direct table privileges on 110 tables';
  END IF;

  IF has_function_privilege('mp_recon_test_unpriv', 'public.mp_lot_correct_lifecycle_state(jsonb)', 'EXECUTE')
     OR has_function_privilege('mp_recon_test_unpriv', 'public.mp_lot_evaluate_state_discrepancy(bigint,text,bigint)', 'EXECUTE')
     OR has_function_privilege('mp_recon_test_unpriv', 'public.mp_reconciliation_location_state_get(bigint)', 'EXECUTE')
     OR has_function_privilege('mp_recon_test_unpriv', 'public.mp_reconciliation_location_state_seed_defaults(text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'Unprivileged role must not inherit EXECUTE on 110 SECURITY DEFINER RPCs via PUBLIC';
  END IF;

  -- Create a synthetic lot and location for restricted-role execution checks.
  SELECT nocopk INTO v_strain_id FROM public.strains WHERE active ORDER BY nocopk LIMIT 1;
  IF v_strain_id IS NULL THEN
    INSERT INTO public.strains (strain_id, species_strain, active)
    VALUES ('TEST-110-ROLE-ST', 'Test 110 Role Strain', true)
    RETURNING nocopk INTO v_strain_id;
  END IF;

  SELECT nocopk INTO v_fb_item_id FROM public.items WHERE category = 'fruiting_block' ORDER BY nocopk LIMIT 1;
  IF v_fb_item_id IS NULL THEN
    INSERT INTO public.items (item_id, name, category, active)
    VALUES ('TEST-110-ROLE-FB', 'Test 110 Role FB', 'fruiting_block', true)
    RETURNING nocopk INTO v_fb_item_id;
  END IF;

  INSERT INTO public.locations (name, active, type)
  VALUES ('Test 110 Role Fruiting Room', true, 'Production')
  RETURNING nocopk INTO v_fruit_loc_id;

  PERFORM public.mp_reconciliation_location_state_set(
    v_fruit_loc_id, 'Fruiting', true, 'recon.role.admin@example.test', 'Role test policy'
  );

  INSERT INTO public.lots (
    lot_id, item_id, item_name_mat, item_category_mat,
    strain_id, strain_species_strain_mat, status, location_id, qty
  ) VALUES (
    'LOT-110-ROLE-TEST', v_fb_item_id, 'Role Test FB', 'fruiting_block',
    v_strain_id, 'Blue Oyster', 'Colonizing', v_fruit_loc_id, 1
  ) RETURNING nocopk INTO v_lot_id;

  PERFORM set_config('mp.test_110_role_loc_id', v_fruit_loc_id::text, true);
  PERFORM set_config('mp.test_110_role_lot_id', v_lot_id::text, true);

  -- Apply the exact least-privilege grants from schema/pgsql/ops/lifecycle_state_reconciliation_role_grants.sql.
  GRANT SELECT ON TABLE public.v_reporting_lot_timestamp_provenance TO mp_recon_test_unpriv;
  GRANT EXECUTE ON FUNCTION
    public.mp_lifecycle_correction_is_authorized(text, text, boolean),
    public.mp_reconciliation_location_state_get(bigint),
    public.mp_reconciliation_location_state_list(boolean, boolean),
    public.mp_reconciliation_location_state_set(bigint, text, boolean, text, text, bigint, text),
    public.mp_reconciliation_location_state_delete(bigint, text, text, bigint),
    public.mp_reconciliation_location_state_history(bigint, integer),
    public.mp_reconciliation_location_state_admin_action(jsonb),
    public.mp_lot_evaluate_state_discrepancy(bigint, text, bigint),
    public.mp_lot_correct_lifecycle_state(jsonb),
    public.mp_lot_milestone_is_reliable_for_forecast(bigint, text)
  TO mp_recon_test_unpriv;
END
$test_110_role_setup$;

SET LOCAL ROLE mp_recon_test_unpriv;
DO $test_110_as_unpriv$
DECLARE
  v_loc_id bigint := current_setting('mp.test_110_role_loc_id')::bigint;
  v_lot_id bigint := current_setting('mp.test_110_role_lot_id')::bigint;
  v_pol jsonb;
  v_eval jsonb;
  v_res jsonb;
  v_cnt bigint;
  v_blocked boolean;
BEGIN
  -- Least-privilege read/eval/correction APIs work without direct table privileges.
  v_pol := public.mp_reconciliation_location_state_get(v_loc_id);
  IF v_pol ->> 'expected_status' <> 'Fruiting' THEN
    RAISE EXCEPTION 'Unprivileged role policy read failed: %', v_pol;
  END IF;

  v_eval := public.mp_lot_evaluate_state_discrepancy(v_lot_id, 'inventory_reconciliation', v_loc_id);
  IF COALESCE((v_eval ->> 'eligible_for_correction')::boolean, false) <> true THEN
    RAISE EXCEPTION 'Unprivileged role discrepancy eval failed: %', v_eval;
  END IF;

  v_res := public.mp_lot_correct_lifecycle_state(jsonb_build_object(
    'lot_nocopk', v_lot_id,
    'expected_current_status', 'Colonizing',
    'target_status', 'Fruiting',
    'correction_source', 'inventory_reconciliation',
    'operator', 'recon.role.op@example.test',
    'location_id', v_loc_id,
    'expected_policy_version', (v_eval ->> 'policy_version')::bigint,
    'idempotency_key', 'idem-110-role-unpriv-1'
  ));
  IF COALESCE((v_res ->> 'applied')::boolean, false) <> true THEN
    RAISE EXCEPTION 'Unprivileged role correction RPC failed: %', v_res;
  END IF;

  -- Provenance view and forecast helper are readable by the restricted app role.
  SELECT count(*) INTO v_cnt FROM public.v_reporting_lot_timestamp_provenance WHERE lot_nocopk = v_lot_id;
  IF v_cnt <> 1 THEN
    RAISE EXCEPTION 'Unprivileged role provenance view query failed (count=%)', v_cnt;
  END IF;
  IF public.mp_lot_milestone_is_reliable_for_forecast(v_lot_id, 'fruiting_to_first_harvest') <> false THEN
    RAISE EXCEPTION 'Expected unknown fruiting start to be unreliable via unprivileged role';
  END IF;

  -- Direct table reads/writes on policy and correction tables must be denied.
  v_blocked := false;
  BEGIN
    PERFORM 1 FROM public.mp_lot_lifecycle_state_corrections LIMIT 1;
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := true;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'Unprivileged role must not directly read mp_lot_lifecycle_state_corrections';
  END IF;

  v_blocked := false;
  BEGIN
    INSERT INTO public.mp_reconciliation_location_state_policies (location_id, expected_status)
    VALUES (v_loc_id, 'Colonizing');
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := true;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'Unprivileged role must not directly write mp_reconciliation_location_state_policies';
  END IF;

  -- Owner-only seeder must be denied.
  v_blocked := false;
  BEGIN
    PERFORM public.mp_reconciliation_location_state_seed_defaults('unpriv-attempt');
  EXCEPTION WHEN insufficient_privilege THEN
    v_blocked := true;
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'Unprivileged role must not execute mp_reconciliation_location_state_seed_defaults';
  END IF;

  -- Policy write through RPC still enforces settings.write permission.
  BEGIN
    PERFORM public.mp_reconciliation_location_state_set(v_loc_id, 'Colonizing', true, 'recon.role.op@example.test', 'denied');
    RAISE EXCEPTION 'Non-admin operator must not modify location policy via RPC';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT ILIKE '%not authorized%' THEN
      RAISE EXCEPTION 'Unexpected non-admin RPC policy error: %', SQLERRM;
    END IF;
  END;

  v_res := public.mp_reconciliation_location_state_set(v_loc_id, 'Colonizing', true, 'recon.role.admin@example.test', 'allowed');
  IF COALESCE((v_res ->> 'changed')::boolean, false) <> true THEN
    RAISE EXCEPTION 'Authorized admin operator policy update via restricted role failed: %', v_res;
  END IF;

  RAISE NOTICE '110_lifecycle_state_reconciliation.sql restricted-role suite passed.';
END
$test_110_as_unpriv$;
RESET ROLE;

ROLLBACK;
