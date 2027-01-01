\set ON_ERROR_STOP on

-- Isolated rollback-only regression for Issue #90 (121_lifecycle_forecasting.sql).
-- Synthetic lawful gourmet cultivation fixtures only; every row is rolled back.
-- Covers:
--  1. No comparable history -> explicit unknown, never a zero-confidence number.
--  2. Strain and target medium -> a forecast from the median, not the mean.
--  3. Larger consistent support raises confidence; spread lowers it.
--  4. Component signature, source medium, vendor, ancestry and exact source lot
--     each raise the match tier and never lower confidence.
--  5. Unrelated strain and incompatible target medium are excluded.
--  6. Mixed-strain output has no defensible base cohort.
--  7. Mixed component history does not masquerade as an exact recipe match.
--  8. All three durations: inoculation, spawn and fruiting to first harvest.
--  9. Incomplete, contaminated and negative observations never contribute.
-- 10. A #208 unknown-transition correction excludes only its own duration and
--     is reported as excluded support.
-- 11. Policy: disabled, minimum observations, minimum confidence, history window.
-- 12. Confidence stays within 0-100, provenance is inspectable, and the layer
--     writes nothing.

BEGIN;

CREATE FUNCTION pg_temp.colonized(
  p_lot bigint,
  p_inoculated timestamp without time zone,
  p_days numeric
) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  UPDATE public.lots SET inoculated_at = p_inoculated WHERE nocopk = p_lot;
  INSERT INTO public.events(event_id, lot_id, type, "timestamp", operator, station)
  VALUES ('EVT-T121-' || p_lot::text || '-FC', p_lot, 'FullyColonized',
          p_inoculated + make_interval(secs => (p_days * 86400)::double precision), 'test121', 'Lab');
END $$;

CREATE FUNCTION pg_temp.spawn_colonized(
  p_lot bigint,
  p_spawned timestamp without time zone,
  p_days numeric
) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  UPDATE public.lots SET spawned_at = p_spawned WHERE nocopk = p_lot;
  INSERT INTO public.events(event_id, lot_id, type, "timestamp", operator, station)
  VALUES ('EVT-T121-' || p_lot::text || '-SFC', p_lot, 'FullyColonized',
          p_spawned + make_interval(secs => (p_days * 86400)::double precision), 'test121', 'Lab');
END $$;

CREATE FUNCTION pg_temp.flushed(
  p_lot bigint,
  p_fruiting timestamp without time zone,
  p_days numeric
) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  UPDATE public.lots SET beganfruiting_at = p_fruiting WHERE nocopk = p_lot;
  INSERT INTO public.events(event_id, lot_id, type, "timestamp", operator, station)
  VALUES ('EVT-T121-' || p_lot::text || '-HV', p_lot, 'Harvest',
          p_fruiting + make_interval(secs => (p_days * 86400)::double precision), 'test121', 'Harvest');
END $$;

DO $$
DECLARE
  v_strain bigint;
  v_strain_b bigint;
  v_item_grain bigint;
  v_item_grain_alt bigint;
  v_item_block bigint;
  v_item_sub bigint;
  v_item_lc bigint;
  v_loc bigint;
  v_recipe_a bigint;
  v_recipe_b bigint;

  v_lc_a bigint;
  v_lc_b bigint;
  v_target_inoc bigint;
  v_target_block bigint;
  v_target_mixed bigint;
  v_grain_src bigint;
  v_sub_src bigint;
  v_lot bigint;
  v_corrected bigint;

  v_forecast jsonb;
  v_baseline jsonb;
  v_other jsonb;
  v_i integer;
  v_days numeric;
  v_lots_before bigint;
  v_events_before bigint;
  v_ts timestamp without time zone := timestamp '2026-01-05 08:00';
  v_now timestamp without time zone := timestamp '2026-06-01 08:00';
BEGIN
  SELECT count(*) INTO v_lots_before FROM public.lots;
  SELECT count(*) INTO v_events_before FROM public.events;

  INSERT INTO public.strains(strain_id, species_strain, active)
  VALUES ('TEST121-A', 'Test 121 gourmet strain A', true) RETURNING nocopk INTO v_strain;
  INSERT INTO public.strains(strain_id, species_strain, active)
  VALUES ('TEST121-B', 'Test 121 gourmet strain B', true) RETURNING nocopk INTO v_strain_b;

  INSERT INTO public.items(item_id, name, category, active) VALUES
   ('TEST121-GRAIN', 'Test 121 grain', 'grain', true) RETURNING nocopk INTO v_item_grain;
  INSERT INTO public.items(item_id, name, category, active) VALUES
   ('TEST121-GRAIN2', 'Test 121 other grain', 'grain', true) RETURNING nocopk INTO v_item_grain_alt;
  INSERT INTO public.items(item_id, name, category, active) VALUES
   ('TEST121-BLOCK', 'Test 121 fruiting block', 'fruiting_block', true) RETURNING nocopk INTO v_item_block;
  INSERT INTO public.items(item_id, name, category, active) VALUES
   ('TEST121-SUB', 'Test 121 substrate', 'substrate', true) RETURNING nocopk INTO v_item_sub;
  INSERT INTO public.items(item_id, name, category, active) VALUES
   ('TEST121-LC', 'Test 121 LC syringe', 'lc_syringe', true) RETURNING nocopk INTO v_item_lc;

  INSERT INTO public.recipes(recipe_id, name, category, active)
  VALUES ('TEST121-REC-A', 'Test 121 recipe A', 'grain', true) RETURNING nocopk INTO v_recipe_a;
  INSERT INTO public.recipes(recipe_id, name, category, active)
  VALUES ('TEST121-REC-B', 'Test 121 recipe B', 'grain', true) RETURNING nocopk INTO v_recipe_b;

  INSERT INTO public.locations(name, active, type)
  VALUES ('Test 121 room', true, 'Production') RETURNING nocopk INTO v_loc;

  INSERT INTO public.lots(lot_id, item_id, strain_id, status, location_id, item_category_mat, created_at, vendor_name)
  VALUES ('LOT-T121-LCA', v_item_lc, v_strain, 'Stored', v_loc, 'lc_syringe', v_ts, 'Synthetic Vendor A')
  RETURNING nocopk INTO v_lc_a;
  INSERT INTO public.lots(lot_id, item_id, strain_id, status, location_id, item_category_mat, created_at, vendor_name)
  VALUES ('LOT-T121-LCB', v_item_lc, v_strain, 'Stored', v_loc, 'lc_syringe', v_ts, 'Synthetic Vendor B')
  RETURNING nocopk INTO v_lc_b;

  -- The lot every colonization forecast below is made for: strain A grain,
  -- inoculated from culture A, recipe A, no colonization recorded yet.
  INSERT INTO public.lots(lot_id, item_id, strain_id, recipe_id, status, location_id, item_category_mat,
                          created_at, source_lot_id, inoculated_at, vendor_name)
  VALUES ('LOT-T121-TGT1', v_item_grain, v_strain, v_recipe_a, 'Colonizing', v_loc, 'grain',
          v_now, v_lc_a, v_now, 'Synthetic Vendor A')
  RETURNING nocopk INTO v_target_inoc;

  -- 1. No comparable history yet -------------------------------------------
  v_forecast := public.mp_predict_colonization(v_target_inoc, 'inoculation');
  IF v_forecast ->> 'status' <> 'unknown'
     OR v_forecast -> 'predicted_days' <> 'null'::jsonb
     OR v_forecast -> 'confidence' <> 'null'::jsonb THEN
    RAISE EXCEPTION 'An empty cohort did not return an explicit unknown: %', v_forecast;
  END IF;
  IF NOT (v_forecast -> 'reasons') @> '["insufficient_comparable_history"]'::jsonb THEN
    RAISE EXCEPTION 'The unknown forecast did not explain itself: %', v_forecast;
  END IF;

  -- History: three consistent runs and one extreme outlier, all strain A on
  -- the same grain Item, from culture A, recipe A.
  FOR v_i IN 1..4 LOOP
    v_days := (ARRAY[12, 13, 14, 60])[v_i];
    INSERT INTO public.lots(lot_id, item_id, strain_id, recipe_id, status, location_id, item_category_mat,
                            created_at, source_lot_id, vendor_name)
    VALUES (format('LOT-T121-H%s', lpad(v_i::text, 2, '0')), v_item_grain, v_strain, v_recipe_a, 'Consumed',
            v_loc, 'grain', v_ts, v_lc_a, 'Synthetic Vendor A')
    RETURNING nocopk INTO v_lot;
    PERFORM pg_temp.colonized(v_lot, v_ts + (v_i || ' days')::interval, v_days);
  END LOOP;

  -- 2. Median, not mean ------------------------------------------------------
  v_forecast := public.mp_predict_colonization(v_target_inoc, 'inoculation');
  IF v_forecast ->> 'status' <> 'forecast' THEN
    RAISE EXCEPTION 'A comparable cohort produced no forecast: %', v_forecast;
  END IF;
  IF (v_forecast ->> 'predicted_days')::numeric <> 13.5 THEN
    RAISE EXCEPTION 'Expected the median 13.5 days, got % (the mean would be 24.75)',
      v_forecast ->> 'predicted_days';
  END IF;
  IF (v_forecast ->> 'sample_count')::integer <> 4 THEN
    RAISE EXCEPTION 'Expected four observations, got %', v_forecast ->> 'sample_count';
  END IF;
  IF (v_forecast ->> 'anticipated_date')::date <> (v_now + interval '13.5 days')::date THEN
    RAISE EXCEPTION 'Anticipated colonization date is not the workflow time plus the median: %',
      v_forecast ->> 'anticipated_date';
  END IF;
  IF (v_forecast ->> 'confidence')::integer < 0 OR (v_forecast ->> 'confidence')::integer > 100 THEN
    RAISE EXCEPTION 'Confidence left the 0-100 range: %', v_forecast ->> 'confidence';
  END IF;
  IF (v_forecast ->> 'model') <> 'historical_cohort_v1'
     OR (v_forecast -> 'settings') IS NULL
     OR (v_forecast ->> 'match_tier') IS NULL
     OR (v_forecast ->> 'median_days') IS NULL
     OR (v_forecast ->> 'iqr_days') IS NULL THEN
    RAISE EXCEPTION 'Forecast provenance is not inspectable: %', v_forecast;
  END IF;
  -- Exact source lot, ancestry, vendor, source medium and components all match
  -- here, so the most specific tier is the one used.
  IF v_forecast ->> 'match_tier' <> 'strain+medium+components+source_medium+vendor+ancestor+source_lot' THEN
    RAISE EXCEPTION 'Expected the most specific match tier, got %', v_forecast ->> 'match_tier';
  END IF;
  v_baseline := v_forecast;

  -- 3. Consistency and support ------------------------------------------------
  -- A second lot whose history is the three consistent runs only must score
  -- higher than the same cohort polluted by the outlier.
  INSERT INTO public.lots(lot_id, item_id, strain_id, recipe_id, status, location_id, item_category_mat,
                          created_at, source_lot_id, inoculated_at, vendor_name)
  VALUES ('LOT-T121-TGT2', v_item_grain_alt, v_strain, v_recipe_a, 'Colonizing', v_loc, 'grain',
          v_now, v_lc_a, v_now, 'Synthetic Vendor A')
  RETURNING nocopk INTO v_lot;
  FOR v_i IN 1..3 LOOP
    v_days := (ARRAY[12, 13, 14])[v_i];
    INSERT INTO public.lots(lot_id, item_id, strain_id, recipe_id, status, location_id, item_category_mat,
                            created_at, source_lot_id, vendor_name)
    VALUES (format('LOT-T121-C%s', lpad(v_i::text, 2, '0')), v_item_grain_alt, v_strain, v_recipe_a, 'Consumed',
            v_loc, 'grain', v_ts, v_lc_a, 'Synthetic Vendor A')
    RETURNING nocopk INTO v_corrected;
    PERFORM pg_temp.colonized(v_corrected, v_ts + (v_i || ' days')::interval, v_days);
  END LOOP;
  v_other := public.mp_predict_colonization(v_lot, 'inoculation');
  IF (v_other ->> 'confidence')::integer <= (v_baseline ->> 'confidence')::integer THEN
    RAISE EXCEPTION 'A tightly clustered cohort (%) did not outscore a dispersed one (%)',
      v_other ->> 'confidence', v_baseline ->> 'confidence';
  END IF;
  IF (v_other ->> 'dispersion_penalty')::integer >= (v_baseline ->> 'dispersion_penalty')::integer THEN
    RAISE EXCEPTION 'Dispersion penalty did not follow the spread';
  END IF;

  -- Adding more equally consistent observations must not lower confidence.
  v_baseline := v_other;
  FOR v_i IN 4..8 LOOP
    INSERT INTO public.lots(lot_id, item_id, strain_id, recipe_id, status, location_id, item_category_mat,
                            created_at, source_lot_id, vendor_name)
    VALUES (format('LOT-T121-C%s', lpad(v_i::text, 2, '0')), v_item_grain_alt, v_strain, v_recipe_a, 'Consumed',
            v_loc, 'grain', v_ts, v_lc_a, 'Synthetic Vendor A')
    RETURNING nocopk INTO v_corrected;
    PERFORM pg_temp.colonized(v_corrected, v_ts + (v_i || ' days')::interval, 13);
  END LOOP;
  v_other := public.mp_predict_colonization(v_lot, 'inoculation');
  IF (v_other ->> 'confidence')::integer < (v_baseline ->> 'confidence')::integer THEN
    RAISE EXCEPTION 'More consistent observations lowered confidence (% -> %)',
      v_baseline ->> 'confidence', v_other ->> 'confidence';
  END IF;
  IF (v_other ->> 'support_points')::integer < (v_baseline ->> 'support_points')::integer THEN
    RAISE EXCEPTION 'Sample support fell as the sample grew';
  END IF;

  -- 4. Weaker evidence falls back to a broader tier with less confidence -------
  -- A lot from the other culture shares the strain, medium, components and
  -- source medium, but neither the vendor, the ancestry nor the source lot.
  INSERT INTO public.lots(lot_id, item_id, strain_id, recipe_id, status, location_id, item_category_mat,
                          created_at, source_lot_id, inoculated_at, vendor_name)
  VALUES ('LOT-T121-TGT3', v_item_grain, v_strain, v_recipe_a, 'Colonizing', v_loc, 'grain',
          v_now, v_lc_b, v_now, 'Synthetic Vendor B')
  RETURNING nocopk INTO v_lot;
  v_other := public.mp_predict_colonization(v_lot, 'inoculation');
  IF v_other ->> 'status' <> 'forecast' THEN
    RAISE EXCEPTION 'A broader but valid cohort produced no forecast: %', v_other;
  END IF;
  IF v_other ->> 'match_tier' <> 'strain+medium+components+source_medium' THEN
    RAISE EXCEPTION 'Expected the source-medium tier, got %', v_other ->> 'match_tier';
  END IF;
  IF public.mp_forecast_tier_weight(v_other ->> 'match_tier')
     >= public.mp_forecast_tier_weight('strain+medium+components+source_medium+vendor+ancestor+source_lot') THEN
    RAISE EXCEPTION 'A weaker match tier was not worth less than a stronger one';
  END IF;

  -- 5. Unrelated strain and incompatible medium are excluded --------------------
  INSERT INTO public.lots(lot_id, item_id, strain_id, recipe_id, status, location_id, item_category_mat,
                          created_at, source_lot_id, vendor_name)
  VALUES ('LOT-T121-X1', v_item_grain, v_strain_b, v_recipe_a, 'Consumed', v_loc, 'grain', v_ts, v_lc_a, 'Synthetic Vendor A')
  RETURNING nocopk INTO v_lot;
  PERFORM pg_temp.colonized(v_lot, v_ts, 99);
  INSERT INTO public.lots(lot_id, item_id, strain_id, recipe_id, status, location_id, item_category_mat,
                          created_at, source_lot_id, vendor_name)
  VALUES ('LOT-T121-X2', v_item_block, v_strain, v_recipe_a, 'Consumed', v_loc, 'fruiting_block', v_ts, v_lc_a, 'Synthetic Vendor A')
  RETURNING nocopk INTO v_lot;
  PERFORM pg_temp.colonized(v_lot, v_ts, 99);

  v_forecast := public.mp_predict_colonization(v_target_inoc, 'inoculation');
  IF (v_forecast ->> 'predicted_days')::numeric <> 13.5 THEN
    RAISE EXCEPTION 'An unrelated strain or medium entered the cohort: %', v_forecast;
  END IF;

  -- 6. Incomplete, contaminated and negative observations never contribute -------
  INSERT INTO public.lots(lot_id, item_id, strain_id, recipe_id, status, location_id, item_category_mat,
                          created_at, source_lot_id, inoculated_at, vendor_name)
  VALUES ('LOT-T121-CONT', v_item_grain, v_strain, v_recipe_a, 'Contaminated', v_loc, 'grain', v_ts, v_lc_a,
          v_ts, 'Synthetic Vendor A')
  RETURNING nocopk INTO v_lot;
  INSERT INTO public.events(event_id, lot_id, type, "timestamp", operator, station)
  VALUES ('EVT-T121-CONT', v_lot, 'Contaminated', v_ts + interval '5 days', 'test121', 'Lab');

  INSERT INTO public.lots(lot_id, item_id, strain_id, recipe_id, status, location_id, item_category_mat,
                          created_at, source_lot_id, vendor_name)
  VALUES ('LOT-T121-NEG', v_item_grain, v_strain, v_recipe_a, 'Consumed', v_loc, 'grain', v_ts, v_lc_a, 'Synthetic Vendor A')
  RETURNING nocopk INTO v_lot;
  PERFORM pg_temp.colonized(v_lot, v_ts + interval '20 days', -6);

  IF EXISTS (
    SELECT 1 FROM public.v_forecasting_lot_observations o
    JOIN public.lots l ON l.nocopk = o.lot_nocopk
    WHERE l.lot_id IN ('LOT-T121-CONT', 'LOT-T121-NEG')
      AND o.duration_kind = 'inoculation_to_colonization'
  ) THEN
    RAISE EXCEPTION 'A contaminated or negative observation entered the observation interface';
  END IF;
  v_forecast := public.mp_predict_colonization(v_target_inoc, 'inoculation');
  IF (v_forecast ->> 'sample_count')::integer <> 4 THEN
    RAISE EXCEPTION 'The cohort changed size after incomplete history was added: %',
      v_forecast ->> 'sample_count';
  END IF;

  -- 7. Spawn colonization and first flush use the explicit inputs -----------------
  INSERT INTO public.lots(lot_id, item_id, strain_id, status, location_id, item_category_mat, created_at)
  VALUES ('LOT-T121-GSRC', v_item_grain, v_strain, 'Consumed', v_loc, 'grain', v_ts)
  RETURNING nocopk INTO v_grain_src;
  INSERT INTO public.lots(lot_id, item_id, strain_id, status, location_id, item_category_mat, created_at)
  VALUES ('LOT-T121-SSRC', v_item_sub, v_strain, 'Consumed', v_loc, 'substrate', v_ts)
  RETURNING nocopk INTO v_sub_src;

  FOR v_i IN 1..3 LOOP
    v_days := (ARRAY[9, 10, 11])[v_i];
    INSERT INTO public.lots(lot_id, item_id, strain_id, status, location_id, item_category_mat, created_at)
    VALUES (format('LOT-T121-B%s', lpad(v_i::text, 2, '0')), v_item_block, v_strain, 'Consumed', v_loc,
            'fruiting_block', v_ts)
    RETURNING nocopk INTO v_lot;
    INSERT INTO public._m2m_lots_lots_grain_inputs(lots_id, lots1_id) VALUES (v_lot, v_grain_src);
    INSERT INTO public._m2m_lots_lots_substrate_inputs(lots_id, lots1_id) VALUES (v_lot, v_sub_src);
    PERFORM pg_temp.spawn_colonized(v_lot, v_ts + (v_i || ' days')::interval, v_days);
    PERFORM pg_temp.flushed(v_lot, v_ts + ((v_i + 20) || ' days')::interval, 11 + v_i);
  END LOOP;

  INSERT INTO public.lots(lot_id, item_id, strain_id, status, location_id, item_category_mat, created_at, spawned_at)
  VALUES ('LOT-T121-TGTB', v_item_block, v_strain, 'Colonizing', v_loc, 'fruiting_block', v_now, v_now)
  RETURNING nocopk INTO v_target_block;
  INSERT INTO public._m2m_lots_lots_grain_inputs(lots_id, lots1_id) VALUES (v_target_block, v_grain_src);
  INSERT INTO public._m2m_lots_lots_substrate_inputs(lots_id, lots1_id) VALUES (v_target_block, v_sub_src);

  v_forecast := public.mp_predict_colonization(v_target_block, 'spawn');
  IF v_forecast ->> 'status' <> 'forecast' OR (v_forecast ->> 'predicted_days')::numeric <> 10 THEN
    RAISE EXCEPTION 'Spawn colonization forecast is wrong: %', v_forecast;
  END IF;
  v_forecast := public.mp_predict_first_flush(v_target_block);
  IF v_forecast ->> 'status' <> 'forecast' OR (v_forecast ->> 'predicted_days')::numeric <> 13 THEN
    RAISE EXCEPTION 'First-flush forecast is wrong: %', v_forecast;
  END IF;
  IF v_forecast -> 'anticipated_date' <> 'null'::jsonb THEN
    RAISE EXCEPTION 'First flush must stay a duration, not an absolute date: %', v_forecast;
  END IF;

  -- A block with a different explicit substrate set is not comparable.
  INSERT INTO public.lots(lot_id, item_id, strain_id, status, location_id, item_category_mat, created_at, spawned_at)
  VALUES ('LOT-T121-TGTB2', v_item_block, v_strain, 'Colonizing', v_loc, 'fruiting_block', v_now, v_now)
  RETURNING nocopk INTO v_lot;
  INSERT INTO public._m2m_lots_lots_grain_inputs(lots_id, lots1_id) VALUES (v_lot, v_grain_src);
  v_other := public.mp_predict_colonization(v_lot, 'spawn');
  IF v_other ->> 'status' <> 'unknown' THEN
    RAISE EXCEPTION 'A block with different explicit inputs reused an incomparable cohort: %', v_other;
  END IF;

  -- 8. Mixed strain has no defensible base cohort ---------------------------------
  INSERT INTO public.lots(lot_id, item_id, strain_id, status, location_id, item_category_mat, created_at, spawned_at)
  VALUES ('LOT-T121-MIX', v_item_block, NULL, 'Colonizing', v_loc, 'fruiting_block', v_now, v_now)
  RETURNING nocopk INTO v_target_mixed;
  INSERT INTO public._m2m_lots_lots_grain_inputs(lots_id, lots1_id) VALUES (v_target_mixed, v_grain_src);
  INSERT INTO public._m2m_lots_lots_substrate_inputs(lots_id, lots1_id) VALUES (v_target_mixed, v_sub_src);
  v_other := public.mp_predict_colonization(v_target_mixed, 'spawn');
  IF v_other ->> 'status' <> 'unknown'
     OR NOT (v_other -> 'reasons') @> '["no_single_target_strain"]'::jsonb THEN
    RAISE EXCEPTION 'A mixed-strain output produced a single-strain forecast: %', v_other;
  END IF;

  -- 9. Mixed component history is not an exact recipe match -------------------------
  -- The history above carries no component rows, so its signature is its recipe.
  -- A target assembled from explicit components cannot match that signature.
  INSERT INTO public.lots(lot_id, item_id, strain_id, recipe_id, status, location_id, item_category_mat,
                          created_at, source_lot_id, inoculated_at, vendor_name)
  VALUES ('LOT-T121-TGT4', v_item_grain, v_strain, v_recipe_a, 'Colonizing', v_loc, 'grain', v_now, v_lc_a,
          v_now, 'Synthetic Vendor A')
  RETURNING nocopk INTO v_lot;
  INSERT INTO public.lot_recipe_components(lot_recipe_component_id, lot_id, item_id, recipe_id, component_role)
  VALUES ('LRC-T121-1', v_lot, v_item_grain, v_recipe_a, 'substrate'),
         ('LRC-T121-2', v_lot, v_item_sub, v_recipe_b, 'supplement');
  v_other := public.mp_predict_colonization(v_lot, 'inoculation');
  IF v_other ->> 'status' <> 'forecast' THEN
    RAISE EXCEPTION 'A mixed-component lot lost every cohort: %', v_other;
  END IF;
  IF v_other ->> 'match_tier' LIKE '%components%' THEN
    RAISE EXCEPTION 'A mixed-component lot claimed an exact component match: %', v_other ->> 'match_tier';
  END IF;

  -- 10. A #208 unknown-transition correction excludes only its own duration --------
  INSERT INTO public.lots(lot_id, item_id, strain_id, status, location_id, item_category_mat, created_at)
  VALUES ('LOT-T121-CORR', v_item_block, v_strain, 'Colonizing', v_loc, 'fruiting_block', v_ts)
  RETURNING nocopk INTO v_corrected;
  INSERT INTO public._m2m_lots_lots_grain_inputs(lots_id, lots1_id) VALUES (v_corrected, v_grain_src);
  INSERT INTO public._m2m_lots_lots_substrate_inputs(lots_id, lots1_id) VALUES (v_corrected, v_sub_src);
  PERFORM pg_temp.spawn_colonized(v_corrected, v_ts, 10);

  -- The block was moved to fruiting without the move being recorded, so the
  -- actual Fruiting Start time is unknown even though a Harvest follows.
  PERFORM public.mp_lot_correct_lifecycle_state(jsonb_build_object(
    'lot_nocopk', v_corrected,
    'expected_current_status', 'Colonizing',
    'target_status', 'Fruiting',
    'correction_source', 'harvest_selection',
    'operator', 'forecast.tester@example.invalid',
    'idempotency_key', 'idem-121-corr-1',
    'reason', 'Found physically fruiting during harvest selection'
  ));
  INSERT INTO public.events(event_id, lot_id, type, "timestamp", operator, station)
  VALUES ('EVT-T121-CORR-HV', v_corrected, 'Harvest', v_ts + interval '38 days', 'test121', 'Harvest');

  IF EXISTS (
    SELECT 1 FROM public.v_forecasting_lot_observations
    WHERE lot_nocopk = v_corrected AND duration_kind = 'fruiting_to_first_harvest'
  ) THEN
    RAISE EXCEPTION 'A duration with an unknown corrected transition time stayed eligible';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.v_forecasting_lot_observations
    WHERE lot_nocopk = v_corrected AND duration_kind = 'spawn_to_colonization'
  ) THEN
    RAISE EXCEPTION 'A correction removed an unrelated valid duration of the same lot';
  END IF;
  v_forecast := public.mp_predict_first_flush(v_target_block);
  IF (v_forecast ->> 'excluded_unreliable_count')::bigint < 1 THEN
    RAISE EXCEPTION 'The forecast did not report the excluded unreliable observation: %', v_forecast;
  END IF;

  -- 11. Operational policy ----------------------------------------------------------
  PERFORM public.mp_setting_grant_admin('test121-admin@example.invalid', 'dba-test', 'Synthetic test grant');

  PERFORM public.mp_setting_set('forecasting.colonization_min_observations', '50'::jsonb,
                                'test121-admin@example.invalid', 'test 121');
  v_other := public.mp_predict_colonization(v_target_inoc, 'inoculation');
  IF v_other ->> 'status' <> 'unknown' THEN
    RAISE EXCEPTION 'The minimum observation threshold was ignored: %', v_other;
  END IF;
  PERFORM public.mp_setting_reset('forecasting.colonization_min_observations', 'test121-admin@example.invalid', 'test 121');

  PERFORM public.mp_setting_set('forecasting.minimum_confidence_to_display', '100'::jsonb,
                                'test121-admin@example.invalid', 'test 121');
  v_other := public.mp_predict_colonization(v_target_inoc, 'inoculation');
  IF v_other ->> 'status' <> 'unknown'
     OR v_other -> 'confidence' <> 'null'::jsonb
     OR (v_other ->> 'calculated_confidence')::integer IS NULL
     OR NOT (v_other -> 'reasons') @> '["below_minimum_confidence"]'::jsonb THEN
    RAISE EXCEPTION 'A weak forecast was published despite the confidence floor: %', v_other;
  END IF;
  PERFORM public.mp_setting_reset('forecasting.minimum_confidence_to_display', 'test121-admin@example.invalid', 'test 121');

  PERFORM public.mp_setting_set('forecasting.history_window_days', '7'::jsonb,
                                'test121-admin@example.invalid', 'test 121');
  v_other := public.mp_predict_colonization(v_target_inoc, 'inoculation');
  IF v_other ->> 'status' <> 'unknown' THEN
    RAISE EXCEPTION 'History older than the window was still used: %', v_other;
  END IF;
  PERFORM public.mp_setting_reset('forecasting.history_window_days', 'test121-admin@example.invalid', 'test 121');

  PERFORM public.mp_setting_set('forecasting.enabled', 'false'::jsonb,
                                'test121-admin@example.invalid', 'test 121');
  v_other := public.mp_predict_colonization(v_target_inoc, 'inoculation');
  IF v_other ->> 'status' <> 'disabled' OR v_other -> 'predicted_days' <> 'null'::jsonb THEN
    RAISE EXCEPTION 'Forecasting kept predicting while it was switched off: %', v_other;
  END IF;
  PERFORM public.mp_setting_reset('forecasting.enabled', 'test121-admin@example.invalid', 'test 121');

  v_forecast := public.mp_predict_colonization(v_target_inoc, 'inoculation');
  IF (v_forecast -> 'settings' ->> 'history_window_days') IS NULL
     OR (v_forecast -> 'settings' ->> 'min_observations') IS NULL THEN
    RAISE EXCEPTION 'The forecast did not snapshot the settings it used: %', v_forecast;
  END IF;

  -- 12. Argument validation ------------------------------------------------------------
  BEGIN
    PERFORM public.mp_forecast_duration(v_target_inoc, 'time_to_market');
    RAISE EXCEPTION 'An unsupported duration kind was accepted';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
  BEGIN
    PERFORM public.mp_predict_colonization(v_target_inoc, 'harvest');
    RAISE EXCEPTION 'An unsupported colonization basis was accepted';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
  BEGIN
    PERFORM public.mp_predict_colonization(-1, 'inoculation');
    RAISE EXCEPTION 'A missing lot was accepted';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;

  -- 13. The layer writes nothing -----------------------------------------------------
  SELECT count(*) INTO v_events_before FROM public.events;
  SELECT count(*) INTO v_lots_before FROM public.lots;
  PERFORM public.mp_predict_colonization(v_target_inoc, 'inoculation');
  PERFORM public.mp_predict_colonization(v_target_block, 'spawn');
  PERFORM public.mp_predict_first_flush(v_target_block);
  IF (SELECT count(*) FROM public.events) <> v_events_before
     OR (SELECT count(*) FROM public.lots) <> v_lots_before THEN
    RAISE EXCEPTION 'Forecasting wrote rows of its own';
  END IF;

  RAISE NOTICE 'Issue #90 forecasting regression passed';
END
$$;

ROLLBACK;
