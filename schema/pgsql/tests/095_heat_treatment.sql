-- Isolated PostgreSQL regression test for 095_heat_treatment.sql (#148).
-- Synthetic identities only; every change is rolled back.
\set ON_ERROR_STOP on
BEGIN;

DO $$
DECLARE
  loc bigint;
  it_cvg bigint; it_grain bigint; it_hw bigint; it_peat bigint; it_aio bigint; it_none bigint; it_plain bigint;
  rc_cvg bigint; rc_grain bigint; rc_mm bigint; rc_peat bigint; rc_plain bigint;
  res jsonb; run jsonb; done jsonb; prev jsonb; applied jsonb;
  run_id bigint; run_id2 bigint;
  lot_codes text[]; lot_pks bigint[];
  n int; fp text; txt text; rec record;
  mapping_before text; mapping_after text;
  base jsonb := jsonb_build_object('planned_count', 2, 'planned_unit_size', 5,
                                   'start_time', '2026-07-01 08:00', 'operator', 'ht-test@example.invalid');
  failed boolean;
BEGIN
  INSERT INTO public.locations(name, active, type) VALUES ('HT Test Storage', true, 'Storage') RETURNING nocopk INTO loc;
  INSERT INTO public.recipes(recipe_id, name, category, active) VALUES
    ('HT-REC-CVG', 'CVG test recipe', 'substrate', true),
    ('HT-REC-GRAIN', 'Grain test recipe', 'grain', true),
    ('HT-REC-MM', 'Masters Mix test recipe', 'substrate', true),
    ('HT-REC-PEAT', 'Peat casing test recipe', 'casing', true),
    ('HT-REC-PLAIN', 'Unconfigured test recipe', 'substrate', true);
  SELECT nocopk INTO rc_cvg FROM public.recipes WHERE recipe_id = 'HT-REC-CVG';
  SELECT nocopk INTO rc_grain FROM public.recipes WHERE recipe_id = 'HT-REC-GRAIN';
  SELECT nocopk INTO rc_mm FROM public.recipes WHERE recipe_id = 'HT-REC-MM';
  SELECT nocopk INTO rc_peat FROM public.recipes WHERE recipe_id = 'HT-REC-PEAT';
  SELECT nocopk INTO rc_plain FROM public.recipes WHERE recipe_id = 'HT-REC-PLAIN';
  INSERT INTO public.items(item_id, name, category, active, component_mode) VALUES
    ('HT-CVG', 'HT CVG bag', 'substrate', true, 'single_recipe'),
    ('HT-GRAIN', 'HT grain bag', 'grain', true, 'single_recipe'),
    ('HT-HW', 'HT hardwood bag', 'substrate', true, 'single_recipe'),
    ('HT-PEAT', 'HT peat casing', 'casing', true, 'single_recipe'),
    ('HT-AIO', 'HT all in one', 'all_in_one_bag', true, 'multi_recipe'),
    ('HT-NONE', 'HT untreated material', 'substrate', true, 'single_recipe'),
    ('HT-PLAIN', 'HT unconfigured bag', 'substrate', true, 'single_recipe');
  SELECT nocopk INTO it_cvg FROM public.items WHERE item_id = 'HT-CVG';
  SELECT nocopk INTO it_grain FROM public.items WHERE item_id = 'HT-GRAIN';
  SELECT nocopk INTO it_hw FROM public.items WHERE item_id = 'HT-HW';
  SELECT nocopk INTO it_peat FROM public.items WHERE item_id = 'HT-PEAT';
  SELECT nocopk INTO it_aio FROM public.items WHERE item_id = 'HT-AIO';
  SELECT nocopk INTO it_none FROM public.items WHERE item_id = 'HT-NONE';
  SELECT nocopk INTO it_plain FROM public.items WHERE item_id = 'HT-PLAIN';
  INSERT INTO public.item_recipe_components(item_id, recipe_id, active, component_role, sort_order) VALUES
    (it_cvg, rc_cvg, true, 'substrate', 1), (it_grain, rc_grain, true, 'grain', 1),
    (it_hw, rc_mm, true, 'substrate', 1), (it_hw, rc_cvg, true, 'substrate', 2),
    (it_peat, rc_peat, true, 'casing', 1), (it_none, rc_plain, true, 'substrate', 1),
    (it_plain, rc_plain, true, 'substrate', 1);
  INSERT INTO public.item_recipe_components(item_id, recipe_id, active, component_role, unit_size_lb,
                                            component_set, default_percent, sort_order) VALUES
    (it_aio, rc_grain, true, 'grain', 5, 'A', 50, 1), (it_aio, rc_cvg, true, 'substrate', 5, 'A', 50, 2);

  -- Configuration through the audited, stale-protected entry point.
  PERFORM public.mp_heat_treatment_set_default(jsonb_build_object('kind', 'recipe', 'code', 'HT-REC-CVG',
    'treatment', 'Pasteurize', 'expected_current', NULL, 'operator', 'Admin@Example.invalid', 'reason', 'test'));
  PERFORM public.mp_heat_treatment_set_default(jsonb_build_object('kind', 'recipe', 'code', 'HT-REC-GRAIN',
    'treatment', 'Sterilize', 'expected_current', NULL, 'operator', 'admin@example.invalid', 'reason', 'test'));
  PERFORM public.mp_heat_treatment_set_default(jsonb_build_object('kind', 'recipe', 'code', 'HT-REC-MM',
    'treatment', 'sterilized', 'expected_current', NULL, 'operator', 'admin@example.invalid', 'reason', 'test'));
  PERFORM public.mp_heat_treatment_set_default(jsonb_build_object('kind', 'recipe', 'code', 'HT-REC-PEAT',
    'treatment', 'Pasteurize', 'expected_current', NULL, 'operator', 'admin@example.invalid', 'reason', 'test'));
  PERFORM public.mp_heat_treatment_set_default(jsonb_build_object('kind', 'item', 'code', 'HT-NONE',
    'treatment', 'None', 'expected_current', NULL, 'operator', 'admin@example.invalid', 'reason', 'test'));
  PERFORM public.mp_heat_treatment_set_default(jsonb_build_object('kind', 'item', 'code', 'HT-HW',
    'treatment', 'Sterilize', 'expected_current', NULL, 'operator', 'admin@example.invalid', 'reason', 'test'));
  IF (SELECT count(*) FROM public.mp_heat_treatment_default_changes WHERE entity_code LIKE 'HT-%'
      AND operator = 'admin@example.invalid') <> 6 THEN
    RAISE EXCEPTION 'Default changes were not audited';
  END IF;
  BEGIN
    PERFORM public.mp_heat_treatment_set_default(jsonb_build_object('kind', 'recipe', 'code', 'HT-REC-CVG',
      'treatment', 'Sterilize', 'expected_current', NULL, 'operator', 'admin@example.invalid', 'reason', 'stale'));
    RAISE EXCEPTION 'Stale default change was accepted';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'Stale default%' THEN RAISE; END IF;
  END;

  -- Precedence: recipe > item > fallback; mixed components; None.
  res := public.mp_heat_treatment_resolve(it_cvg, rc_cvg, 5, NULL);
  IF res->>'treatment' <> 'Pasteurize' OR res->>'source' <> 'recipe' THEN RAISE EXCEPTION 'CVG: %', res; END IF;
  res := public.mp_heat_treatment_resolve(it_peat, rc_peat, 5, NULL);
  IF res->>'treatment' <> 'Pasteurize' THEN RAISE EXCEPTION 'Peat casing: %', res; END IF;
  res := public.mp_heat_treatment_resolve(it_grain, rc_grain, 5, NULL);
  IF res->>'treatment' <> 'Sterilize' THEN RAISE EXCEPTION 'Grain: %', res; END IF;
  res := public.mp_heat_treatment_resolve(it_hw, rc_cvg, 5, NULL);  -- recipe beats item
  IF res->>'treatment' <> 'Pasteurize' OR res->>'source' <> 'recipe' THEN RAISE EXCEPTION 'Recipe precedence: %', res; END IF;
  res := public.mp_heat_treatment_resolve(it_plain, rc_plain, 5, NULL);
  IF res->>'treatment' <> 'Sterilize' OR res->>'source' <> 'fallback' THEN RAISE EXCEPTION 'Fallback: %', res; END IF;
  res := public.mp_heat_treatment_resolve(it_none, rc_plain, 5, NULL);
  IF res->>'treatment' <> 'None' OR NOT (res->>'requires_override')::boolean THEN RAISE EXCEPTION 'None: %', res; END IF;
  res := public.mp_heat_treatment_resolve(it_aio, NULL, 5, 'A');
  IF NOT (res->>'mixed')::boolean OR res->>'treatment' IS NOT NULL OR res->>'source' <> 'unresolved_mixed' THEN
    RAISE EXCEPTION 'Mixed components must stay unresolved: %', res;
  END IF;

  -- Homogeneous default run: Pasteurize CVG, no override.
  run := public.mp_heat_treatment_start_run(base || jsonb_build_object('planned_item_id', it_cvg,
    'planned_recipe_id', rc_cvg, 'treatment', 'Pasteurize', 'expected_default', 'Pasteurize', 'request_key', 'ht-1'));
  run_id := (run->>'run_id')::bigint;
  SELECT * INTO rec FROM public.sterilization_runs WHERE nocopk = run_id;
  IF rec.process_type <> 'Pasteurize' OR rec.treatment_default <> 'Pasteurize' OR rec.treatment_default_source <> 'recipe'
     OR rec.treatment_override_reason IS NOT NULL OR rec.target_temp_c <> 74 OR rec.pressure_mode <> 'Open'
     OR rec.treatment_confirmed_by <> 'ht-test@example.invalid' OR rec.treatment_confirmed_at IS NULL THEN
    RAISE EXCEPTION 'Run provenance incorrect: %', row_to_json(rec);
  END IF;
  -- Duplicate submission returns the same run.
  res := public.mp_heat_treatment_start_run(base || jsonb_build_object('planned_item_id', it_cvg,
    'planned_recipe_id', rc_cvg, 'treatment', 'Pasteurize', 'expected_default', 'Pasteurize', 'request_key', 'ht-1'));
  IF (res->>'run_id')::bigint <> run_id OR NOT (res->>'duplicate')::boolean THEN RAISE EXCEPTION 'Duplicate start: %', res; END IF;
  IF (SELECT count(*) FROM public.sterilization_runs WHERE treatment_request_key = 'ht-1') <> 1 THEN
    RAISE EXCEPTION 'Duplicate run created';
  END IF;

  -- Override without reason or confirmation is refused, including the legacy signature.
  failed := false;
  BEGIN
    PERFORM public.mp_heat_treatment_start_run(base || jsonb_build_object('planned_item_id', it_cvg,
      'planned_recipe_id', rc_cvg, 'treatment', 'Sterilize'));
  EXCEPTION WHEN raise_exception THEN failed := SQLERRM LIKE '%override reason%';
  END;
  IF NOT failed THEN RAISE EXCEPTION 'Override without reason was accepted'; END IF;
  failed := false;
  BEGIN
    PERFORM public.mp_heat_treatment_start_run(base || jsonb_build_object('planned_item_id', it_cvg,
      'planned_recipe_id', rc_cvg, 'treatment', 'Sterilize', 'override_reason', 'Lab trial batch'));
  EXCEPTION WHEN raise_exception THEN failed := SQLERRM LIKE 'Confirm the%';
  END;
  IF NOT failed THEN RAISE EXCEPTION 'Unconfirmed override was accepted'; END IF;
  failed := false;
  BEGIN
    PERFORM public.mp_sterilizer_start_run(it_cvg, rc_cvg, 2, 5, 'sterilize', '2026-07-01 08:00', 'legacy');
  EXCEPTION WHEN raise_exception THEN failed := SQLERRM LIKE '%differs from the configured treatment Pasteurize%';
  END;
  IF NOT failed THEN RAISE EXCEPTION 'Legacy caller silently sterilized CVG'; END IF;
  -- Legacy caller matching the configured treatment still works.
  run_id2 := public.mp_sterilizer_start_run(it_grain, rc_grain, 1, 5, ' StErIlIzE ', '2026-07-01 08:00', 'legacy');
  IF (SELECT process_type FROM public.sterilization_runs WHERE nocopk = run_id2) <> 'Sterilize' THEN
    RAISE EXCEPTION 'Legacy grain run not normalized';
  END IF;

  -- Stale configuration and missing operator are refused.
  failed := false;
  BEGIN
    PERFORM public.mp_heat_treatment_start_run(base || jsonb_build_object('planned_item_id', it_grain,
      'planned_recipe_id', rc_grain, 'treatment', 'Sterilize', 'expected_default', 'Pasteurize'));
  EXCEPTION WHEN raise_exception THEN failed := SQLERRM LIKE 'Configured treatment changed%';
  END;
  IF NOT failed THEN RAISE EXCEPTION 'Stale configured default accepted'; END IF;
  failed := false;
  BEGIN
    PERFORM public.mp_heat_treatment_start_run((base - 'operator') || jsonb_build_object('planned_item_id', it_grain,
      'planned_recipe_id', rc_grain, 'treatment', 'Sterilize'));
  EXCEPTION WHEN raise_exception THEN failed := SQLERRM LIKE '%Operator is required%';
  END;
  IF NOT failed THEN RAISE EXCEPTION 'Run without operator accepted'; END IF;

  -- Mixed and None materials require an explicit, reasoned choice.
  failed := false;
  BEGIN
    PERFORM public.mp_heat_treatment_start_run(base || jsonb_build_object('planned_item_id', it_aio,
      'planned_component_set', 'A', 'treatment', 'Sterilize'));
  EXCEPTION WHEN raise_exception THEN failed := SQLERRM LIKE '%configured treatment unresolved%';
  END;
  IF NOT failed THEN RAISE EXCEPTION 'Mixed selection silently resolved'; END IF;
  run := public.mp_heat_treatment_start_run(base || jsonb_build_object('planned_item_id', it_aio,
    'planned_component_set', 'A', 'treatment', 'Sterilize', 'override_reason', 'Whole bag must be sterilized',
    'confirm_override', true));
  IF NOT (run->>'override')::boolean OR run->>'treatment_default_source' <> 'unresolved_mixed' THEN
    RAISE EXCEPTION 'Mixed resolution not recorded: %', run;
  END IF;
  failed := false;
  BEGIN
    PERFORM public.mp_heat_treatment_start_run(base || jsonb_build_object('planned_item_id', it_none,
      'planned_recipe_id', rc_plain, 'treatment', 'Sterilize'));
  EXCEPTION WHEN raise_exception THEN failed := SQLERRM LIKE '%configured treatment None%';
  END;
  IF NOT failed THEN RAISE EXCEPTION 'Untreated material forced into a run'; END IF;

  -- Explicit override: CVG sterilized with reason is recorded.
  run := public.mp_heat_treatment_start_run(base || jsonb_build_object('planned_item_id', it_cvg,
    'planned_recipe_id', rc_cvg, 'treatment', 'Sterilize', 'override_reason', 'Contamination trial',
    'confirm_override', true));
  IF (SELECT treatment_override_reason FROM public.sterilization_runs WHERE nocopk = (run->>'run_id')::bigint)
     <> 'Contamination trial' THEN
    RAISE EXCEPTION 'Override reason not recorded';
  END IF;

  -- Completion: stale treatment refused; partial success creates only good lots.
  failed := false;
  BEGIN
    PERFORM public.mp_heat_treatment_complete_run(jsonb_build_object('run_id', run_id, 'expected_treatment', 'Sterilize',
      'good_count', 2, 'destroyed_count', 0, 'operator', 'ht-test@example.invalid', 'location_id', loc));
  EXCEPTION WHEN raise_exception THEN failed := SQLERRM LIKE '%records Pasteurize treatment%';
  END;
  IF NOT failed THEN RAISE EXCEPTION 'Stale completion accepted'; END IF;
  done := public.mp_heat_treatment_complete_run(jsonb_build_object('run_id', run_id, 'expected_treatment', 'Pasteurize',
    'good_count', 1, 'destroyed_count', 1, 'operator', 'ht-test@example.invalid', 'location_id', loc));
  IF (done->>'lots_created')::int <> 1 OR done->>'status' <> 'Pasteurized' THEN RAISE EXCEPTION 'Completion: %', done; END IF;
  IF (SELECT count(*) FROM public.lots WHERE steri_run_id = run_id AND status = 'Pasteurized'
      AND process_type_mat = 'Pasteurize') <> 1 THEN
    RAISE EXCEPTION 'Completed lots do not carry Pasteurized status';
  END IF;
  -- Duplicate completion is refused through both signatures.
  failed := false;
  BEGIN
    PERFORM public.mp_heat_treatment_complete_run(jsonb_build_object('run_id', run_id, 'expected_treatment', 'Pasteurize',
      'good_count', 0, 'destroyed_count', 2, 'operator', 'ht-test@example.invalid', 'location_id', loc));
  EXCEPTION WHEN raise_exception THEN failed := SQLERRM LIKE '%already completed%';
  END;
  IF NOT failed THEN RAISE EXCEPTION 'Duplicate completion accepted'; END IF;
  failed := false;
  BEGIN
    PERFORM public.mp_sterilizer_complete_run(run_id2, 0, 1, 'legacy', '2026-07-01 10:00', loc);
    PERFORM public.mp_sterilizer_complete_run(run_id2, 0, 1, 'legacy', '2026-07-01 11:00', loc);
  EXCEPTION WHEN raise_exception THEN failed := SQLERRM LIKE '%already completed%';
  END;
  IF NOT failed THEN RAISE EXCEPTION 'Legacy re-completion of a failed run accepted'; END IF;
  -- A fully failed run (all destroyed) creates no treated lots.
  IF EXISTS (SELECT 1 FROM public.lots WHERE steri_run_id = run_id2) THEN RAISE EXCEPTION 'Failed run created lots'; END IF;
  -- Cancelled runs never complete or create lots.
  run := public.mp_heat_treatment_start_run(base || jsonb_build_object('planned_item_id', it_grain,
    'planned_recipe_id', rc_grain, 'treatment', 'Sterilize'));
  PERFORM public.mp_sterilizer_cancel_run((run->>'run_id')::bigint, 'ht-test@example.invalid', 'Power failure');
  failed := false;
  BEGIN
    PERFORM public.mp_heat_treatment_complete_run(jsonb_build_object('run_id', run->>'run_id', 'expected_treatment',
      'Sterilize', 'good_count', 2, 'destroyed_count', 0, 'operator', 'ht-test@example.invalid', 'location_id', loc));
  EXCEPTION WHEN raise_exception THEN failed := SQLERRM LIKE '%cancelled%';
  END;
  IF NOT failed OR EXISTS (SELECT 1 FROM public.lots WHERE steri_run_id = (run->>'run_id')::bigint) THEN
    RAISE EXCEPTION 'Cancelled run completed';
  END IF;
  -- Recorded treatment and provenance are immutable.
  failed := false;
  BEGIN
    UPDATE public.sterilization_runs SET process_type = 'Sterilize' WHERE nocopk = run_id;
  EXCEPTION WHEN raise_exception THEN failed := true;
  END;
  IF NOT failed THEN RAISE EXCEPTION 'Recorded treatment changed'; END IF;
  failed := false;
  BEGIN
    UPDATE public.sterilization_runs SET treatment_override_reason = 'rewritten' WHERE nocopk = run_id;
  EXCEPTION WHEN raise_exception THEN failed := true;
  END;
  IF NOT failed THEN RAISE EXCEPTION 'Provenance changed'; END IF;

  -- One correctly sterilized grain lot that corrections must not affect.
  run := public.mp_heat_treatment_start_run(base || jsonb_build_object('planned_item_id', it_grain,
    'planned_recipe_id', rc_grain, 'planned_count', 1, 'treatment', 'Sterilize'));
  PERFORM public.mp_heat_treatment_complete_run(jsonb_build_object('run_id', run->>'run_id', 'expected_treatment',
    'Sterilize', 'good_count', 1, 'destroyed_count', 0, 'operator', 'ht-test@example.invalid', 'location_id', loc));

  -- Historical correction fixtures: six 2.5 lb and five 5 lb CVG lots recorded as Sterilized.
  run := public.mp_heat_treatment_start_run(base || jsonb_build_object('planned_item_id', it_cvg,
    'planned_recipe_id', rc_cvg, 'planned_count', 6, 'planned_unit_size', 2.5, 'treatment', 'Sterilize',
    'override_reason', 'Historical mis-recorded fixture', 'confirm_override', true));
  PERFORM public.mp_heat_treatment_complete_run(jsonb_build_object('run_id', run->>'run_id', 'expected_treatment',
    'Sterilize', 'good_count', 6, 'destroyed_count', 0, 'operator', 'ht-test@example.invalid', 'location_id', loc));
  run := public.mp_heat_treatment_start_run(base || jsonb_build_object('planned_item_id', it_cvg,
    'planned_recipe_id', rc_cvg, 'planned_count', 5, 'planned_unit_size', 5, 'treatment', 'Sterilize',
    'override_reason', 'Historical mis-recorded fixture', 'confirm_override', true));
  PERFORM public.mp_heat_treatment_complete_run(jsonb_build_object('run_id', run->>'run_id', 'expected_treatment',
    'Sterilize', 'good_count', 5, 'destroyed_count', 0, 'operator', 'ht-test@example.invalid', 'location_id', loc));
  SELECT array_agg(lot_id ORDER BY nocopk), array_agg(nocopk ORDER BY nocopk) INTO lot_codes, lot_pks
  FROM public.lots WHERE item_id = it_cvg AND status = 'Sterilized';
  IF cardinality(lot_codes) <> 11 THEN RAISE EXCEPTION 'Expected 11 correction fixtures, got %', cardinality(lot_codes); END IF;

  -- Pool membership before correction: sterilized, not pasteurized.
  SELECT count(*) INTO n FROM jsonb_array_elements(public.mp_catalog_spec_units(it_cvg, NULL, 'Pasteurized', 'lb', 5)) u
  WHERE u->>'kind' = 'lot' AND (u->>'eligible')::boolean;
  IF n <> 1 THEN RAISE EXCEPTION 'Expected one pasteurized 5 lb lot before correction, got %', n; END IF;
  SELECT count(*) INTO n FROM jsonb_array_elements(public.mp_catalog_spec_units(it_cvg, NULL, 'Sterilized', 'lb', 5)) u
  WHERE u->>'kind' = 'lot' AND (u->>'eligible')::boolean;
  IF n <> 5 THEN RAISE EXCEPTION 'Expected five sterilized 5 lb lots before correction, got %', n; END IF;
  SELECT md5(string_agg(row_to_json(m)::text, '|' ORDER BY m.ecommerce_id)) INTO mapping_before
  FROM public.mp_catalog_mappings m;

  -- Preview is read-only and reports every lot.
  prev := public.mp_lot_treatment_correction(jsonb_build_object('action', 'preview', 'lot_ids', to_jsonb(lot_codes),
    'expected_status', 'Sterilized', 'corrected_status', 'Pasteurized'));
  IF NOT (prev->>'eligible')::boolean OR jsonb_array_length(prev->'lots') <> 11
     OR prev->>'confirmation' <> 'CORRECT 11 LOTS TO PASTEURIZED' THEN
    RAISE EXCEPTION 'Preview: %', prev;
  END IF;
  IF EXISTS (SELECT 1 FROM public.lots WHERE nocopk = ANY(lot_pks) AND status <> 'Sterilized') THEN
    RAISE EXCEPTION 'Preview changed lots';
  END IF;

  -- Unauthorized operator, short reason, wrong confirmation, unexpected status are refused.
  failed := false;
  BEGIN
    PERFORM public.mp_lot_treatment_correction(jsonb_build_object('action', 'apply', 'lot_ids', to_jsonb(lot_codes),
      'expected_status', 'Sterilized', 'corrected_status', 'Pasteurized', 'operator', 'ht-test@example.invalid',
      'reason', 'CVG bags were pasteurized, not sterilized', 'confirm', true, 'confirmation', prev->>'confirmation',
      'state_fingerprint', prev->>'state_fingerprint', 'idempotency_key', 'corr-1'));
  EXCEPTION WHEN raise_exception THEN failed := SQLERRM LIKE '%not an authorized%';
  END;
  IF NOT failed THEN RAISE EXCEPTION 'Unauthorized correction accepted'; END IF;
  INSERT INTO public.mp_lot_treatment_correction_reviewers(operator, granted_by) VALUES ('reviewer@example.invalid', 'test');
  failed := false;
  BEGIN
    PERFORM public.mp_lot_treatment_correction(jsonb_build_object('action', 'apply', 'lot_ids', to_jsonb(lot_codes),
      'expected_status', 'Sterilized', 'corrected_status', 'Pasteurized', 'operator', 'Reviewer@Example.invalid',
      'reason', 'CVG bags were pasteurized, not sterilized', 'confirm', true, 'confirmation', 'CORRECT 11 LOTS',
      'state_fingerprint', prev->>'state_fingerprint', 'idempotency_key', 'corr-1'));
  EXCEPTION WHEN raise_exception THEN failed := SQLERRM LIKE 'Type the confirmation%';
  END;
  IF NOT failed THEN RAISE EXCEPTION 'Wrong confirmation accepted'; END IF;
  failed := false;
  BEGIN
    PERFORM public.mp_lot_treatment_correction(jsonb_build_object('action', 'preview', 'lot_ids', to_jsonb(lot_codes),
      'expected_status', 'Sterilized', 'corrected_status', 'Fully Colonized'));
  EXCEPTION WHEN raise_exception THEN failed := true;
  END;
  IF NOT failed THEN RAISE EXCEPTION 'Unsupported corrected status accepted'; END IF;

  -- Stale state: a lot changed after preview.
  UPDATE public.lots SET notes = 'touched after preview' WHERE nocopk = lot_pks[1];
  failed := false;
  BEGIN
    PERFORM public.mp_lot_treatment_correction(jsonb_build_object('action', 'apply', 'lot_ids', to_jsonb(lot_codes),
      'expected_status', 'Sterilized', 'corrected_status', 'Pasteurized', 'operator', 'reviewer@example.invalid',
      'reason', 'CVG bags were pasteurized, not sterilized', 'confirm', true, 'confirmation', prev->>'confirmation',
      'state_fingerprint', prev->>'state_fingerprint', 'idempotency_key', 'corr-1'));
  EXCEPTION WHEN raise_exception THEN failed := SQLERRM LIKE 'Lot state changed%';
  END;
  IF NOT failed THEN RAISE EXCEPTION 'Stale correction accepted'; END IF;

  -- Reserved, dispatched or consumed lots make the whole batch ineligible.
  UPDATE public.lots SET inoculated_at = now() WHERE nocopk = lot_pks[2];
  prev := public.mp_lot_treatment_correction(jsonb_build_object('action', 'preview', 'lot_ids', to_jsonb(lot_codes || lot_codes[3]),
    'expected_status', 'Sterilized', 'corrected_status', 'Pasteurized'));
  IF (prev->>'eligible')::boolean
     OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(prev->'lots') e WHERE e->>'reason' = 'already inoculated, spawned or cased')
     OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(prev->'lots') e WHERE e->>'reason' = 'listed more than once') THEN
    RAISE EXCEPTION 'Consumed/duplicate lots not reported: %', prev;
  END IF;
  failed := false;
  BEGIN
    PERFORM public.mp_lot_treatment_correction(jsonb_build_object('action', 'apply', 'lot_ids', to_jsonb(lot_codes),
      'expected_status', 'Sterilized', 'corrected_status', 'Pasteurized', 'operator', 'reviewer@example.invalid',
      'reason', 'CVG bags were pasteurized, not sterilized', 'confirm', true, 'confirmation', 'CORRECT 11 LOTS TO PASTEURIZED',
      'state_fingerprint', prev->>'state_fingerprint', 'idempotency_key', 'corr-1'));
  EXCEPTION WHEN raise_exception THEN failed := SQLERRM LIKE 'Correction refused%';
  END;
  IF NOT failed OR EXISTS (SELECT 1 FROM public.lots WHERE nocopk = ANY(lot_pks) AND status <> 'Sterilized') THEN
    RAISE EXCEPTION 'Batch with an ineligible lot was partially applied';
  END IF;
  UPDATE public.lots SET inoculated_at = NULL WHERE nocopk = lot_pks[2];

  -- Individual correction of one lot.
  prev := public.mp_lot_treatment_correction(jsonb_build_object('action', 'preview', 'lot_ids', jsonb_build_array(lot_codes[1]),
    'expected_status', 'Sterilized', 'corrected_status', 'Pasteurized'));
  applied := public.mp_lot_treatment_correction(jsonb_build_object('action', 'apply', 'lot_ids', jsonb_build_array(lot_codes[1]),
    'expected_status', 'Sterilized', 'corrected_status', 'Pasteurized', 'operator', 'reviewer@example.invalid',
    'reason', 'Single CVG bag was pasteurized', 'confirm', true, 'confirmation', prev->>'confirmation',
    'state_fingerprint', prev->>'state_fingerprint', 'idempotency_key', 'corr-single'));
  IF NOT (applied->>'applied')::boolean OR (applied->>'lots_corrected')::int <> 1 THEN RAISE EXCEPTION 'Single: %', applied; END IF;

  -- Reviewed batch of the remaining ten.
  prev := public.mp_lot_treatment_correction(jsonb_build_object('action', 'preview', 'lot_ids', to_jsonb(lot_codes[2:11]),
    'expected_status', 'Sterilized', 'corrected_status', 'Pasteurized'));
  SELECT md5(string_agg(row_to_json(x)::text, '|' ORDER BY x.nocopk)) INTO txt FROM (
    SELECT nocopk, lot_id, qty, unit_size, item_id, recipe_id, strain_id, location_id, steri_run_id, created_at, sterilized_at
    FROM public.lots WHERE nocopk = ANY(lot_pks)) x;
  applied := public.mp_lot_treatment_correction(jsonb_build_object('action', 'apply', 'lot_ids', to_jsonb(lot_codes[2:11]),
    'expected_status', 'Sterilized', 'corrected_status', 'Pasteurized', 'operator', 'reviewer@example.invalid',
    'reason', 'CVG bags were pasteurized, not sterilized', 'confirm', true, 'confirmation', prev->>'confirmation',
    'state_fingerprint', prev->>'state_fingerprint', 'idempotency_key', 'corr-batch'));
  IF (applied->>'lots_corrected')::int <> 10 THEN RAISE EXCEPTION 'Batch: %', applied; END IF;
  -- Duplicate submission is a no-op; a reused key for different content is refused.
  res := public.mp_lot_treatment_correction(jsonb_build_object('action', 'apply', 'lot_ids', to_jsonb(lot_codes[2:11]),
    'expected_status', 'Sterilized', 'corrected_status', 'Pasteurized', 'operator', 'reviewer@example.invalid',
    'reason', 'CVG bags were pasteurized, not sterilized', 'confirm', true, 'confirmation', prev->>'confirmation',
    'state_fingerprint', prev->>'state_fingerprint', 'idempotency_key', 'corr-batch'));
  IF NOT (res->>'duplicate')::boolean THEN RAISE EXCEPTION 'Duplicate correction reapplied: %', res; END IF;
  failed := false;
  BEGIN
    PERFORM public.mp_lot_treatment_correction(jsonb_build_object('action', 'apply', 'lot_ids', to_jsonb(lot_codes[2:3]),
      'expected_status', 'Pasteurized', 'corrected_status', 'Sterilized', 'operator', 'reviewer@example.invalid',
      'reason', 'Reused key for other content', 'confirm', true, 'confirmation', 'CORRECT 2 LOTS TO STERILIZED',
      'state_fingerprint', 'x', 'idempotency_key', 'corr-batch'));
  EXCEPTION WHEN raise_exception THEN failed := SQLERRM LIKE '%already used%';
  END;
  IF NOT failed THEN RAISE EXCEPTION 'Reused correction key accepted'; END IF;

  -- Identity, quantities, recipes, sizes and relations preserved; status corrected.
  SELECT md5(string_agg(row_to_json(x)::text, '|' ORDER BY x.nocopk)) INTO fp FROM (
    SELECT nocopk, lot_id, qty, unit_size, item_id, recipe_id, strain_id, location_id, steri_run_id, created_at, sterilized_at
    FROM public.lots WHERE nocopk = ANY(lot_pks)) x;
  IF fp <> txt THEN RAISE EXCEPTION 'Correction changed lot identity or quantities'; END IF;
  IF EXISTS (SELECT 1 FROM public.lots WHERE nocopk = ANY(lot_pks)
             AND (status <> 'Pasteurized' OR process_type_mat <> 'Pasteurize')) THEN
    RAISE EXCEPTION 'Corrected status not applied';
  END IF;
  -- Audit history: correction rows, lot events and provenance view; runs untouched.
  IF (SELECT count(*) FROM public.mp_lot_treatment_correction_lots WHERE lot_nocopk = ANY(lot_pks)) <> 11
     OR (SELECT count(*) FROM public.events WHERE lot_id = ANY(lot_pks) AND type = 'HeatTreatmentCorrected') <> 11
     OR (SELECT count(*) FROM public.events WHERE lot_id = ANY(lot_pks) AND type = 'Sterilized') <> 11 THEN
    RAISE EXCEPTION 'Correction history incomplete';
  END IF;
  IF EXISTS (SELECT 1 FROM public.mp_heat_treatment_lot_provenance WHERE lot_nocopk = ANY(lot_pks)
             AND (run_treatment <> 'Sterilize' OR status_before_last_correction <> 'Sterilized'
                  OR last_corrected_by <> 'reviewer@example.invalid' OR run_state <> 'completed')) THEN
    RAISE EXCEPTION 'Provenance view incorrect';
  END IF;
  failed := false;
  BEGIN
    DELETE FROM public.mp_lot_treatment_correction_lots WHERE lot_nocopk = lot_pks[1];
  EXCEPTION WHEN raise_exception THEN failed := true;
  END;
  IF NOT failed THEN RAISE EXCEPTION 'Correction history deletable'; END IF;

  -- Inventory: corrected lots join the pasteurized pool once and leave the sterilized pool.
  SELECT count(*) INTO n FROM jsonb_array_elements(public.mp_catalog_spec_units(it_cvg, NULL, 'Pasteurized', 'lb', 5)) u
  WHERE u->>'kind' = 'lot' AND (u->>'eligible')::boolean;
  IF n <> 6 THEN RAISE EXCEPTION 'Expected six pasteurized 5 lb lots after correction, got %', n; END IF;
  SELECT count(*) INTO n FROM jsonb_array_elements(public.mp_catalog_spec_units(it_cvg, NULL, 'Sterilized', 'lb', 5)) u
  WHERE u->>'kind' = 'lot' AND (u->>'eligible')::boolean;
  IF n <> 0 THEN RAISE EXCEPTION 'Corrected lots still counted as sterilized: %', n; END IF;
  SELECT count(*) INTO n FROM jsonb_array_elements(public.mp_catalog_spec_units(it_cvg, NULL, 'Pasteurized', 'lb', 2.5)) u
  WHERE u->>'kind' = 'lot' AND (u->>'eligible')::boolean;
  IF n <> 6 THEN RAISE EXCEPTION 'Expected six pasteurized 2.5 lb lots after correction, got %', n; END IF;
  -- Pasteurized lots never count as sterilized; sterilized grain is unaffected.
  SELECT count(*) INTO n FROM jsonb_array_elements(public.mp_catalog_spec_units(it_cvg, NULL, 'Sterilized', 'lb', 5)) u
  WHERE u->>'kind' = 'lot' AND u->>'status' = 'Pasteurized' AND u->>'exclusion_reason' <> 'wrong_lot_stage';
  IF n <> 0 THEN RAISE EXCEPTION 'Pasteurized lots counted in the sterilized pool: %', n; END IF;
  SELECT count(*) INTO n FROM jsonb_array_elements(public.mp_catalog_spec_units(it_grain, NULL, 'Sterilized', 'lb', 5)) u
  WHERE u->>'kind' = 'lot' AND (u->>'eligible')::boolean;
  SELECT count(*) - n INTO n FROM public.lots WHERE item_id = it_grain AND status = 'Sterilized'
    AND use_by >= CURRENT_DATE AND unit_size = 5 AND location_id = loc;
  IF n <> 0 OR NOT EXISTS (SELECT 1 FROM public.lots WHERE item_id = it_grain AND status = 'Sterilized') THEN RAISE EXCEPTION 'Sterilized grain no longer counted as sterilized'; END IF;
  -- No mapping, Woo or catalog request side effects.
  SELECT md5(string_agg(row_to_json(m)::text, '|' ORDER BY m.ecommerce_id)) INTO mapping_after
  FROM public.mp_catalog_mappings m;
  IF mapping_after IS DISTINCT FROM mapping_before THEN RAISE EXCEPTION 'Correction changed catalog mappings'; END IF;
  IF EXISTS (SELECT 1 FROM public.mp_catalog_requests WHERE created_at >= now()) THEN
    RAISE EXCEPTION 'Correction created catalog requests';
  END IF;

  -- Reserved, assigned and dispatched lots are refused with a reason. Commerce
  -- parent rows are out of scope here, so their foreign keys are bypassed in
  -- this rolled-back transaction only.
  SET LOCAL session_replication_role = replica;
  INSERT INTO public.mp_commerce_lot_picks(lot_id, provider, site_key, reference, line_id)
    VALUES (lot_pks[1], 'woo', 'test', 'PKG-HT', '1');
  INSERT INTO public.mp_commerce_inventory_assignments(provider, site_key, external_order_id, line_id, reference, kind,
    unit_id, product_code, operator, delivery_method)
    VALUES ('woo', 'test', 'HT-1', '1', 'MOVE-HT-1', 'lot', lot_pks[2], lot_codes[2], 'test', 'pickup');
  INSERT INTO public.mp_commerce_shipped_lots(lot_id, provider, site_key, external_order_id, line_id, movement_reference)
    VALUES (lot_pks[3], 'woo', 'test', 'HT-2', '1', 'MOVE-HT-2');
  SET LOCAL session_replication_role = origin;
  prev := public.mp_lot_treatment_correction(jsonb_build_object('action', 'preview', 'lot_ids', to_jsonb(lot_codes[1:3]),
    'expected_status', 'Pasteurized', 'corrected_status', 'Sterilized'));
  IF (prev->>'eligible')::boolean
     OR (SELECT array_agg(e->>'reason' ORDER BY e->>'lot_code') FROM jsonb_array_elements(prev->'lots') e)
        IS DISTINCT FROM (SELECT array_agg(r ORDER BY c) FROM unnest(lot_codes[1:3],
          ARRAY['reserved for an order', 'assigned to an order', 'dispatched']) AS t(c, r)) THEN
    RAISE EXCEPTION 'Reserved/assigned/dispatched lots not refused: %', prev;
  END IF;

  -- Inactive reviewers are refused.
  INSERT INTO public.mp_lot_treatment_correction_reviewers(operator, granted_by, active) VALUES ('inactive@example.invalid', 'test', false);
  prev := public.mp_lot_treatment_correction(jsonb_build_object('action', 'preview', 'lot_ids', jsonb_build_array(lot_codes[4]),
    'expected_status', 'Pasteurized', 'corrected_status', 'Sterilized'));
  failed := false;
  BEGIN
    PERFORM public.mp_lot_treatment_correction(jsonb_build_object('action', 'apply', 'lot_ids', jsonb_build_array(lot_codes[4]),
      'expected_status', 'Pasteurized', 'corrected_status', 'Sterilized', 'operator', 'inactive@example.invalid',
      'reason', 'Inactive reviewer attempt', 'confirm', true, 'confirmation', prev->>'confirmation',
      'state_fingerprint', prev->>'state_fingerprint', 'idempotency_key', 'corr-inactive'));
  EXCEPTION WHEN raise_exception THEN failed := SQLERRM LIKE '%not an authorized%';
  END;
  IF NOT failed THEN RAISE EXCEPTION 'Inactive reviewer accepted'; END IF;
END
$$;

ROLLBACK;
\echo '095_heat_treatment regression passed'
