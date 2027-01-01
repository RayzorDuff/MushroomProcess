-- 121_lifecycle_forecasting.sql
-- Issue #90: the deterministic historical cohort layer behind anticipated
-- colonization and first-flush forecasts.
--
-- Read-only and additive. This file adds the observation, ancestry and
-- prediction layer and its administrator policy only. It deliberately does
-- not persist a forecast on a lot, change mp_lots_inoculate_multiple or
-- mp_lots_spawn_to_bulk, or alter the label contract: those steps change the
-- lot model and the print pipeline and are staged separately so this layer can
-- be reviewed against history on its own.
--
-- Design boundaries:
--   * Only completed observations contribute. A lot that never reached the
--     ending milestone contributes nothing; a contamination is not silently
--     converted into a colonization duration.
--   * Eligibility follows the #208 contract in
--     v_reporting_lot_timestamp_provenance: a duration whose endpoint is
--     unknown after a state correction is excluded, with its reason, while
--     other valid durations of the same lot stay eligible.
--   * Only explicit lineage is traversed. Nothing is matched on a coincidental
--     strain name, vendor or date.
--   * The forecast statistic is the median, and confidence is a documented
--     deterministic function of match specificity, sample support and
--     historical consistency. Model coefficients stay in versioned SQL under
--     the name historical_cohort_v1; only operational policy is a setting.
--   * An insufficient or indefensible cohort returns an explicit unknown, not
--     a zero-confidence number.

BEGIN;
SET LOCAL lock_timeout = '10s';
SELECT pg_advisory_xact_lock(520121);

DO $prerequisites$
BEGIN
  IF to_regclass('public.v_reporting_lot_lifecycle') IS NULL
     OR to_regclass('public.v_reporting_lot_timestamp_provenance') IS NULL
     OR to_regclass('public.lot_recipe_components') IS NULL
     OR to_regprocedure('public.mp_setting_register(text,text,text,text,text,jsonb,jsonb,numeric,numeric,jsonb,boolean,boolean,integer,text,text)') IS NULL
     OR to_regprocedure('public.mp_setting_get_integer(text,integer)') IS NULL
     OR to_regprocedure('public.mp_setting_get_boolean(text,boolean)') IS NULL THEN
    RAISE EXCEPTION '121_lifecycle_forecasting requires migrations 036, 108 and 110';
  END IF;
  IF to_regclass('public.v_forecasting_lot_observations') IS NOT NULL THEN
    RAISE EXCEPTION '121_lifecycle_forecasting is already installed';
  END IF;
END
$prerequisites$;

-- ---------------------------------------------------------------------------
-- 1. Operational policy (#91 registry). Model coefficients are not settings.
-- ---------------------------------------------------------------------------
-- Migration 108 already registered these five keys as prospective for this
-- issue. Re-registering them keeps their key, type and bounds and any value an
-- administrator has chosen, and marks them implemented now that this layer
-- reads them.
SELECT public.mp_setting_register(
  p_setting_key         => 'forecasting.enabled',
  p_setting_group       => 'Forecasting',
  p_display_name        => 'Enable lifecycle forecasting',
  p_description         => 'Whether MushroomProcess calculates anticipated colonization and first-flush forecasts. When off, forecasts are reported as unknown and nothing else changes.',
  p_value_type          => 'boolean',
  p_default_value_json  => 'true'::jsonb,
  p_allowed_values      => NULL,
  p_min_value           => NULL,
  p_max_value           => NULL,
  p_validation_schema   => NULL,
  p_admin_editable      => true,
  p_restart_required    => false,
  p_sort_order          => 10,
  p_implementation_status => 'implemented',
  p_registered_by       => 'migration 121_lifecycle_forecasting'
);

SELECT public.mp_setting_register(
  p_setting_key         => 'forecasting.colonization_min_observations',
  p_setting_group       => 'Forecasting',
  p_display_name        => 'Colonization minimum observations',
  p_description         => 'Completed comparable colonization observations required before an anticipated colonization result is published.',
  p_value_type          => 'integer',
  p_default_value_json  => '1'::jsonb,
  p_allowed_values      => NULL,
  p_min_value           => 1,
  p_max_value           => 1000,
  p_validation_schema   => NULL,
  p_admin_editable      => true,
  p_restart_required    => false,
  p_sort_order          => 20,
  p_implementation_status => 'implemented',
  p_registered_by       => 'migration 121_lifecycle_forecasting'
);

SELECT public.mp_setting_register(
  p_setting_key         => 'forecasting.first_flush_min_observations',
  p_setting_group       => 'Forecasting',
  p_display_name        => 'First flush minimum observations',
  p_description         => 'Completed Fruiting Start to first Harvest observations required before a first-flush forecast is published.',
  p_value_type          => 'integer',
  p_default_value_json  => '1'::jsonb,
  p_allowed_values      => NULL,
  p_min_value           => 1,
  p_max_value           => 1000,
  p_validation_schema   => NULL,
  p_admin_editable      => true,
  p_restart_required    => false,
  p_sort_order          => 30,
  p_implementation_status => 'implemented',
  p_registered_by       => 'migration 121_lifecycle_forecasting'
);

SELECT public.mp_setting_register(
  p_setting_key         => 'forecasting.minimum_confidence_to_display',
  p_setting_group       => 'Forecasting',
  p_display_name        => 'Minimum confidence to display (%)',
  p_description         => 'A calculated forecast below this confidence is reported as unknown instead. 0 publishes every defensible forecast.',
  p_value_type          => 'integer',
  p_default_value_json  => '0'::jsonb,
  p_allowed_values      => NULL,
  p_min_value           => 0,
  p_max_value           => 100,
  p_validation_schema   => NULL,
  p_admin_editable      => true,
  p_restart_required    => false,
  p_sort_order          => 40,
  p_implementation_status => 'implemented',
  p_registered_by       => 'migration 121_lifecycle_forecasting'
);

SELECT public.mp_setting_register(
  p_setting_key         => 'forecasting.history_window_days',
  p_setting_group       => 'Forecasting',
  p_display_name        => 'Forecasting history window (days)',
  p_description         => 'How much history a forecast may use, counted back from the workflow time to the observation beginning milestone. 0 uses all qualifying history.',
  p_value_type          => 'integer',
  p_default_value_json  => '0'::jsonb,
  p_allowed_values      => NULL,
  p_min_value           => 0,
  p_max_value           => 3650,
  p_validation_schema   => NULL,
  p_admin_editable      => true,
  p_restart_required    => false,
  p_sort_order          => 50,
  p_implementation_status => 'implemented',
  p_registered_by       => 'migration 121_lifecycle_forecasting'
);

-- ---------------------------------------------------------------------------
-- 2. Bounded explicit ancestry
-- ---------------------------------------------------------------------------
-- The Reporting lineage view is deliberately adjacent. Forecasting needs to
-- know whether two runs descend from the same explicit culture, so this walks
-- the inoculation chain (explicit source lot and explicit grain input) with a
-- depth bound and a visited path, and nothing else. A shared strain, vendor or
-- date never creates an ancestor.
CREATE VIEW public.v_forecasting_lot_ancestry AS
WITH RECURSIVE edges AS (
  SELECT l.nocopk AS lot_nocopk, l.source_lot_id AS ancestor_nocopk
  FROM public.lots l
  WHERE l.source_lot_id IS NOT NULL AND l.source_lot_id <> l.nocopk
  UNION ALL
  SELECT j.lots_id, j.lots1_id
  FROM public._m2m_lots_lots_grain_inputs j
  WHERE j.lots1_id <> j.lots_id
),
walk AS (
  SELECT e.lot_nocopk, e.ancestor_nocopk, 1 AS depth,
         ARRAY[e.lot_nocopk, e.ancestor_nocopk] AS path
  FROM edges e
  UNION ALL
  SELECT w.lot_nocopk, e.ancestor_nocopk, w.depth + 1,
         w.path || e.ancestor_nocopk
  FROM walk w
  JOIN edges e ON e.lot_nocopk = w.ancestor_nocopk
  WHERE w.depth < 8
    AND NOT (e.ancestor_nocopk = ANY(w.path))
)
SELECT lot_nocopk, ancestor_nocopk, min(depth) AS depth
FROM walk
GROUP BY lot_nocopk, ancestor_nocopk;

COMMENT ON VIEW public.v_forecasting_lot_ancestry IS
  'Issue #90: bounded cycle-safe explicit inoculation ancestry (source lot and grain input only), to a depth of 8. Never infers an ancestor from a shared strain, vendor or date.';

-- ---------------------------------------------------------------------------
-- 3. Cultivation identity of one lot
-- ---------------------------------------------------------------------------
-- The dimensions a forecast matches on, for every lot, whether or not the lot
-- has a completed observation yet. A mixed-strain or mixed-recipe output keeps
-- its explicit input sets and does not masquerade as an exact single match.
CREATE VIEW public.v_forecasting_lot_identity AS
SELECT
  l.lot_nocopk,
  l.lot_id,
  l.strain_nocopk,
  l.species_strain,
  l.item_nocopk,
  l.item_name,
  l.item_category,
  l.recipe_nocopk,
  -- Exact component equivalence prefers the recorded component rows. A lot
  -- with no component history falls back to its materialized recipe, and the
  -- two signature kinds never compare equal.
  COALESCE(
    (SELECT 'components:' || string_agg(DISTINCT c.item_id::text, ',' ORDER BY c.item_id::text)
     FROM public.lot_recipe_components c
     WHERE c.lot_id = l.lot_nocopk AND c.item_id IS NOT NULL),
    CASE WHEN l.recipe_nocopk IS NOT NULL THEN 'recipe:' || l.recipe_nocopk::text END
  ) AS component_signature,
  src.nocopk AS source_lot_nocopk,
  src.item_id AS source_item_nocopk,
  COALESCE(NULLIF(src.item_category_mat, ''), src_item.category) AS source_item_category,
  NULLIF(btrim(COALESCE(raw.vendor_name_mat, raw.vendor_name, '')), '') AS vendor_name,
  NULLIF(btrim(COALESCE(raw.vendor_batch, '')), '') AS vendor_batch,
  COALESCE((
    SELECT array_agg(DISTINCT gl.item_id) FILTER (WHERE gl.item_id IS NOT NULL)
    FROM public._m2m_lots_lots_grain_inputs j
    JOIN public.lots gl ON gl.nocopk = j.lots1_id
    WHERE j.lots_id = l.lot_nocopk AND j.lots1_id <> j.lots_id
  ), '{}'::bigint[]) AS grain_item_nocopks,
  COALESCE((
    SELECT array_agg(DISTINCT gl.strain_id) FILTER (WHERE gl.strain_id IS NOT NULL)
    FROM public._m2m_lots_lots_grain_inputs j
    JOIN public.lots gl ON gl.nocopk = j.lots1_id
    WHERE j.lots_id = l.lot_nocopk AND j.lots1_id <> j.lots_id
  ), '{}'::bigint[]) AS grain_strain_nocopks,
  COALESCE((
    SELECT array_agg(DISTINCT sl.item_id) FILTER (WHERE sl.item_id IS NOT NULL)
    FROM public._m2m_lots_lots_substrate_inputs j
    JOIN public.lots sl ON sl.nocopk = j.lots1_id
    WHERE j.lots_id = l.lot_nocopk AND j.lots1_id <> j.lots_id
  ), '{}'::bigint[]) AS substrate_item_nocopks,
  COALESCE((
    SELECT array_agg(DISTINCT a.ancestor_nocopk ORDER BY a.ancestor_nocopk)
    FROM public.v_forecasting_lot_ancestry a
    WHERE a.lot_nocopk = l.lot_nocopk
  ), '{}'::bigint[]) AS ancestor_nocopks,
  l.inoculated_at,
  l.spawned_at,
  l.fruiting_start_at
FROM public.v_reporting_lot_lifecycle l
JOIN public.lots raw ON raw.nocopk = l.lot_nocopk
LEFT JOIN public.lots src ON src.nocopk = raw.source_lot_id AND src.nocopk <> raw.nocopk
LEFT JOIN public.items src_item ON src_item.nocopk = src.item_id;

COMMENT ON VIEW public.v_forecasting_lot_identity IS
  'Issue #90: the cultivation dimensions a forecast matches on for one lot: strain, target medium and recipe/component signature, explicit source medium and vendor, explicit grain and substrate inputs, and explicit ancestry.';

-- ---------------------------------------------------------------------------
-- 4. Completed, reliable historical observations
-- ---------------------------------------------------------------------------
CREATE VIEW public.v_forecasting_lot_observations AS
SELECT
  i.*,
  o.duration_kind,
  o.duration_days,
  o.started_at
FROM public.v_forecasting_lot_identity i
JOIN public.v_reporting_lot_timestamp_provenance p ON p.lot_nocopk = i.lot_nocopk
CROSS JOIN LATERAL (
  VALUES
    ('inoculation_to_colonization', p.days_inoculation_to_fully_colonized, p.inoculated_at,
     p.inoculation_to_colonization_reliable),
    ('spawn_to_colonization', p.days_spawn_to_fully_colonized, p.spawned_at,
     p.spawn_to_colonization_reliable),
    ('fruiting_to_first_harvest', p.days_fruiting_to_first_harvest, p.fruiting_start_at,
     p.fruiting_to_first_harvest_reliable)
) AS o(duration_kind, duration_days, started_at, reliable)
WHERE o.reliable IS TRUE
  AND o.duration_days IS NOT NULL
  AND o.duration_days >= 0
  AND o.started_at IS NOT NULL;

COMMENT ON VIEW public.v_forecasting_lot_observations IS
  'Issue #90: one row per completed, reliable cultivation duration observation, with the cultivation identity it was produced under. Incomplete, failed, negative and #208 unreliable durations are absent; other valid durations of the same lot remain.';

-- ---------------------------------------------------------------------------
-- 5. Deterministic cohort statistic and confidence (historical_cohort_v1)
-- ---------------------------------------------------------------------------
-- Specificity weight of one match tier. The tiers are cumulative: a tier that
-- adds a relevant match is always worth at least as much as the tier without
-- it, so a stronger match can never lower confidence.
CREATE FUNCTION public.mp_forecast_tier_weight(p_tier text)
RETURNS integer
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path = pg_catalog, pg_temp
AS $$
  SELECT CASE p_tier
    WHEN 'strain+medium' THEN 45
    WHEN 'strain+medium+components' THEN 55
    WHEN 'strain+medium+components+source_medium' THEN 63
    WHEN 'strain+medium+components+source_medium+vendor' THEN 70
    WHEN 'strain+medium+components+source_medium+vendor+ancestor' THEN 80
    WHEN 'strain+medium+components+source_medium+vendor+ancestor+source_lot' THEN 85
    ELSE 0
  END;
$$;

COMMENT ON FUNCTION public.mp_forecast_tier_weight(text) IS
  'Issue #90 historical_cohort_v1: specificity weight of a cumulative cohort match tier. Versioned model code, deliberately not an administrator setting.';

-- Sample support and historical consistency, from a cohort of durations.
-- Support rises with the sample size and saturates; the consistency penalty
-- comes from the robust inter-quartile spread relative to the median, so one
-- extreme observation cannot dominate. Neither term can make a larger, equally
-- consistent cohort score lower.
CREATE FUNCTION public.mp_forecast_cohort_statistic(p_days numeric[])
RETURNS jsonb
LANGUAGE plpgsql
IMMUTABLE
PARALLEL SAFE
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_n integer := COALESCE(array_length(p_days, 1), 0);
  v_median numeric;
  v_p25 numeric;
  v_p75 numeric;
  v_iqr numeric;
  v_relative numeric;
  v_support integer;
  v_penalty integer;
BEGIN
  IF v_n = 0 THEN
    RETURN jsonb_build_object('sample_count', 0);
  END IF;

  SELECT
    percentile_cont(0.5) WITHIN GROUP (ORDER BY d),
    percentile_cont(0.25) WITHIN GROUP (ORDER BY d),
    percentile_cont(0.75) WITHIN GROUP (ORDER BY d)
  INTO v_median, v_p25, v_p75
  FROM unnest(p_days) AS d;

  v_iqr := v_p75 - v_p25;
  -- Relative spread against the median, with a floor so a near-zero median
  -- cannot produce an unbounded ratio.
  v_relative := v_iqr / greatest(v_median, 1.0);
  v_support := least(15, round(15.0 * ln(1 + v_n) / ln(1 + 8.0))::integer);
  v_penalty := least(25, round(25.0 * least(1.0, v_relative))::integer);

  RETURN jsonb_build_object(
    'sample_count', v_n,
    'median_days', round(v_median, 3),
    'p25_days', round(v_p25, 3),
    'p75_days', round(v_p75, 3),
    'iqr_days', round(v_iqr, 3),
    'relative_dispersion', round(v_relative, 4),
    'support_points', v_support,
    'dispersion_penalty', v_penalty
  );
END;
$$;

COMMENT ON FUNCTION public.mp_forecast_cohort_statistic(numeric[]) IS
  'Issue #90 historical_cohort_v1: median, quartiles, saturating sample support and robust dispersion penalty of one cohort of durations.';

-- ---------------------------------------------------------------------------
-- 6. The prediction
-- ---------------------------------------------------------------------------
-- One entry point for all three forecasts. p_duration_kind selects the
-- observation; p_lot_nocopk is the lot the forecast is for, which must already
-- carry its lineage, strain, item, recipe and workflow timestamp.
CREATE FUNCTION public.mp_forecast_duration(
  p_lot_nocopk bigint,
  p_duration_kind text,
  p_as_of timestamp without time zone DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, public, pg_temp
AS $function$
DECLARE
  v_kind text := lower(btrim(COALESCE(p_duration_kind, '')));
  v_enabled boolean := public.mp_setting_get_boolean('forecasting.enabled', true);
  v_min_obs integer;
  v_min_conf integer := public.mp_setting_get_integer('forecasting.minimum_confidence_to_display', 0);
  v_window integer := public.mp_setting_get_integer('forecasting.history_window_days', 0);
  v_target record;
  v_as_of timestamp without time zone;
  v_window_from timestamp without time zone;
  v_tier text;
  v_tiers text[] := ARRAY[
    'strain+medium+components+source_medium+vendor+ancestor+source_lot',
    'strain+medium+components+source_medium+vendor+ancestor',
    'strain+medium+components+source_medium+vendor',
    'strain+medium+components+source_medium',
    'strain+medium+components',
    'strain+medium'
  ];
  v_days numeric[];
  v_stat jsonb;
  v_chosen_tier text;
  v_chosen_days numeric[];
  v_chosen_stat jsonb;
  v_confidence integer;
  v_excluded bigint;
  v_settings jsonb;
  v_reasons text[] := '{}'::text[];
  v_result jsonb;
BEGIN
  IF v_kind NOT IN ('inoculation_to_colonization', 'spawn_to_colonization', 'fruiting_to_first_harvest') THEN
    RAISE EXCEPTION 'Unsupported forecast duration %', COALESCE(NULLIF(v_kind, ''), '(blank)')
      USING ERRCODE = '22023';
  END IF;

  v_min_obs := CASE WHEN v_kind = 'fruiting_to_first_harvest'
                    THEN public.mp_setting_get_integer('forecasting.first_flush_min_observations', 1)
                    ELSE public.mp_setting_get_integer('forecasting.colonization_min_observations', 1) END;

  v_settings := jsonb_build_object(
    'enabled', v_enabled,
    'min_observations', v_min_obs,
    'minimum_confidence_to_display', v_min_conf,
    'history_window_days', v_window
  );

  SELECT * INTO v_target FROM public.v_forecasting_lot_identity WHERE lot_nocopk = p_lot_nocopk;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Lot % does not exist', p_lot_nocopk USING ERRCODE = '22023';
  END IF;

  v_as_of := COALESCE(
    p_as_of,
    CASE v_kind
      WHEN 'inoculation_to_colonization' THEN v_target.inoculated_at
      WHEN 'spawn_to_colonization' THEN v_target.spawned_at
      ELSE v_target.spawned_at
    END,
    localtimestamp);
  v_window_from := CASE WHEN v_window > 0 THEN v_as_of - make_interval(days => v_window) END;

  IF NOT v_enabled THEN
    RETURN jsonb_build_object(
      'model', 'historical_cohort_v1', 'duration_kind', v_kind, 'lot_nocopk', p_lot_nocopk,
      'status', 'disabled', 'predicted_days', NULL, 'anticipated_date', NULL, 'confidence', NULL,
      'sample_count', 0, 'match_tier', NULL, 'reasons', to_jsonb(ARRAY['forecasting_disabled']),
      'settings', v_settings, 'as_of', v_as_of);
  END IF;

  -- Strain is part of every tier. A mixed-strain output has no single strain
  -- and therefore no defensible base cohort.
  IF v_target.strain_nocopk IS NULL THEN
    v_reasons := v_reasons || 'no_single_target_strain'::text;
  END IF;
  IF v_target.item_nocopk IS NULL THEN
    v_reasons := v_reasons || 'no_target_medium'::text;
  END IF;

  IF array_length(v_reasons, 1) IS NULL THEN
    FOREACH v_tier IN ARRAY v_tiers LOOP
      -- Each tier adds one requirement. A dimension the target does not have
      -- cannot match, so that tier is simply empty and the next one is tried.
      SELECT array_agg(o.duration_days ORDER BY o.duration_days, o.lot_nocopk) INTO v_days
      FROM public.v_forecasting_lot_observations o
      WHERE o.duration_kind = v_kind
        AND o.lot_nocopk <> p_lot_nocopk
        AND o.strain_nocopk IS NOT DISTINCT FROM v_target.strain_nocopk
        AND o.item_nocopk IS NOT DISTINCT FROM v_target.item_nocopk
        AND (v_window_from IS NULL OR o.started_at >= v_window_from)
        AND o.started_at <= v_as_of
        AND (v_tier NOT LIKE '%components%'
             OR (v_target.component_signature IS NOT NULL
                 AND o.component_signature IS NOT DISTINCT FROM v_target.component_signature))
        AND (v_tier NOT LIKE '%source_medium%'
             OR (v_target.source_item_nocopk IS NOT NULL
                 AND o.source_item_nocopk IS NOT DISTINCT FROM v_target.source_item_nocopk))
        AND (v_tier NOT LIKE '%vendor%'
             OR (v_target.vendor_name IS NOT NULL
                 AND lower(o.vendor_name) IS NOT DISTINCT FROM lower(v_target.vendor_name)))
        AND (v_tier NOT LIKE '%ancestor%'
             OR (v_target.ancestor_nocopks <> '{}'::bigint[]
                 AND o.ancestor_nocopks && v_target.ancestor_nocopks))
        AND (v_tier NOT LIKE '%source_lot%'
             OR (v_target.source_lot_nocopk IS NOT NULL
                 AND o.source_lot_nocopk IS NOT DISTINCT FROM v_target.source_lot_nocopk))
        -- Spawn forecasts compare the explicit grain and substrate inputs, not
        -- only the resulting block Item.
        AND (v_kind = 'inoculation_to_colonization'
             OR (o.grain_item_nocopks @> v_target.grain_item_nocopks
                 AND o.grain_item_nocopks <@ v_target.grain_item_nocopks
                 AND o.substrate_item_nocopks @> v_target.substrate_item_nocopks
                 AND o.substrate_item_nocopks <@ v_target.substrate_item_nocopks));

      IF COALESCE(array_length(v_days, 1), 0) >= v_min_obs THEN
        v_chosen_tier := v_tier;
        v_chosen_days := v_days;
        EXIT;
      END IF;
    END LOOP;
  END IF;

  IF v_chosen_tier IS NULL THEN
    IF array_length(v_reasons, 1) IS NULL THEN
      v_reasons := v_reasons || 'insufficient_comparable_history'::text;
    END IF;
    RETURN jsonb_build_object(
      'model', 'historical_cohort_v1', 'duration_kind', v_kind, 'lot_nocopk', p_lot_nocopk,
      'status', 'unknown', 'predicted_days', NULL, 'anticipated_date', NULL, 'confidence', NULL,
      'sample_count', 0, 'match_tier', NULL, 'reasons', to_jsonb(v_reasons),
      'settings', v_settings, 'as_of', v_as_of);
  END IF;

  v_chosen_stat := public.mp_forecast_cohort_statistic(v_chosen_days);
  v_confidence := greatest(0, least(100,
      public.mp_forecast_tier_weight(v_chosen_tier)
    + (v_chosen_stat ->> 'support_points')::integer
    - (v_chosen_stat ->> 'dispersion_penalty')::integer));

  -- How many otherwise comparable lots a #208 state correction took out of the
  -- cohort, so the forecast can explain its own support.
  SELECT count(*) INTO v_excluded
  FROM public.v_forecasting_lot_identity i
  JOIN public.v_reporting_lot_timestamp_provenance p ON p.lot_nocopk = i.lot_nocopk
  WHERE i.lot_nocopk <> p_lot_nocopk
    AND i.strain_nocopk IS NOT DISTINCT FROM v_target.strain_nocopk
    AND i.item_nocopk IS NOT DISTINCT FROM v_target.item_nocopk
    -- Only lots a state correction took out of the cohort, never lots that
    -- simply never reached the milestone.
    AND CASE v_kind
          WHEN 'inoculation_to_colonization' THEN p.inoculation_to_colonization_exclusion_reason
          WHEN 'spawn_to_colonization' THEN p.spawn_to_colonization_exclusion_reason
          ELSE p.fruiting_to_first_harvest_exclusion_reason
        END LIKE '%unknown_after_state_correction';

  v_result := jsonb_build_object(
    'model', 'historical_cohort_v1',
    'duration_kind', v_kind,
    'lot_nocopk', p_lot_nocopk,
    'status', 'forecast',
    'predicted_days', (v_chosen_stat ->> 'median_days')::numeric,
    'confidence', v_confidence,
    'match_tier', v_chosen_tier,
    'tier_weight', public.mp_forecast_tier_weight(v_chosen_tier),
    'excluded_unreliable_count', v_excluded,
    'settings', v_settings,
    'as_of', v_as_of,
    'reasons', '[]'::jsonb
  ) || v_chosen_stat;

  -- The anticipated milestone date exists only for the colonization forecasts;
  -- first flush stays a duration measured from an actual Fruiting Start.
  IF v_kind <> 'fruiting_to_first_harvest' THEN
    v_result := v_result || jsonb_build_object(
      'anticipated_date', (v_as_of + make_interval(days => floor((v_chosen_stat ->> 'median_days')::numeric)::integer,
                                                   secs => ((v_chosen_stat ->> 'median_days')::numeric - floor((v_chosen_stat ->> 'median_days')::numeric)) * 86400))::date);
  ELSE
    v_result := v_result || jsonb_build_object('anticipated_date', NULL);
  END IF;

  IF v_confidence < v_min_conf THEN
    v_result := v_result || jsonb_build_object(
      'status', 'unknown',
      'predicted_days', NULL,
      'anticipated_date', NULL,
      'confidence', NULL,
      'calculated_confidence', v_confidence,
      'reasons', to_jsonb(ARRAY['below_minimum_confidence']));
  END IF;

  RETURN v_result;
END;
$function$;

COMMENT ON FUNCTION public.mp_forecast_duration(bigint, text, timestamp without time zone) IS
  'Issue #90 historical_cohort_v1: deterministic median forecast of one cultivation duration for one lot, with explainable confidence, match tier, sample support, dispersion and the settings it used. Returns an explicit unknown when the evidence is insufficient. Reads only.';

CREATE FUNCTION public.mp_predict_colonization(
  p_lot_nocopk bigint,
  p_basis text DEFAULT 'inoculation',
  p_as_of timestamp without time zone DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_basis text := lower(btrim(COALESCE(p_basis, 'inoculation')));
BEGIN
  IF v_basis NOT IN ('inoculation', 'spawn') THEN
    RAISE EXCEPTION 'Colonization forecast basis must be inoculation or spawn, not %', v_basis
      USING ERRCODE = '22023';
  END IF;
  RETURN public.mp_forecast_duration(
    p_lot_nocopk,
    CASE v_basis WHEN 'inoculation' THEN 'inoculation_to_colonization' ELSE 'spawn_to_colonization' END,
    p_as_of);
END;
$$;

COMMENT ON FUNCTION public.mp_predict_colonization(bigint, text, timestamp without time zone) IS
  'Issue #90: anticipated Fully Colonized forecast for one lot, from its inoculation or its Spawn to Bulk.';

CREATE FUNCTION public.mp_predict_first_flush(
  p_lot_nocopk bigint,
  p_as_of timestamp without time zone DEFAULT NULL
)
RETURNS jsonb
LANGUAGE sql
STABLE
SET search_path = pg_catalog, public, pg_temp
AS $$
  SELECT public.mp_forecast_duration(p_lot_nocopk, 'fruiting_to_first_harvest', p_as_of);
$$;

COMMENT ON FUNCTION public.mp_predict_first_flush(bigint, timestamp without time zone) IS
  'Issue #90: expected days from an actual Fruiting Start to the first Harvest for one fruiting block. A duration, never an absolute date.';

COMMIT;
