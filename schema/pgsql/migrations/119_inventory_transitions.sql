-- Guarded inventory transitions and defaults (#82, #76, #148, #210).
--   * mp_products_retire(jsonb): retire, spoil, expire, contaminate or compost any
--     Product, not only trays, in one guarded transaction (#82).
--   * mp_lots_modify_with_casing(...): optional casing source lot for Apply Casing.
--     mp_lots_modify keeps its signature and behavior and delegates (#76).
--   * Casing without a configured default falls back to Pasteurize, and unset
--     coir/peat substrate defaults are filled with an audited change (#148).
--   * Creating a location policy can require that none exists yet (#210).
-- No lot, run, product or existing default is rewritten.
BEGIN;
SET LOCAL lock_timeout = '10s';
SELECT pg_advisory_xact_lock(520052);

DO $prerequisites$
BEGIN
  IF to_regprocedure('public.mp_heat_treatment_resolve(bigint,bigint,numeric,text)') IS NULL
     OR to_regclass('public.mp_heat_treatment_default_changes') IS NULL
     OR to_regprocedure('public.mp_reconciliation_location_state_admin_action(jsonb)') IS NULL
     OR to_regprocedure('public.mp_lifecycle_correction_is_authorized(text,text,boolean)') IS NULL
     OR to_regprocedure('public.mp_lots_modify(bigint[],text[],text,text,timestamp without time zone,text)') IS NULL
     OR to_regprocedure('public.mp_product_set_storage_location(bigint,bigint)') IS NULL
     OR to_regclass('public.mp_fulfillment_allocations') IS NULL
     OR to_regclass('public.mp_lc_preparations') IS NULL THEN
    RAISE EXCEPTION '119_inventory_transitions requires 060, 095, 110 and 116';
  END IF;
  IF to_regprocedure('public.mp_products_retire(jsonb)') IS NOT NULL THEN
    RAISE EXCEPTION '119_inventory_transitions is already installed';
  END IF;
END
$prerequisites$;

-- ---------------------------------------------------------------------------
-- 1. Product retirement for every category (#82)
-- ---------------------------------------------------------------------------
-- Why a Product cannot be retired; NULL when it can.
CREATE OR REPLACE FUNCTION public.mp_product_retire_issue(p_product_id bigint)
RETURNS text LANGUAGE sql STABLE SET search_path = pg_catalog, public, pg_temp AS $$
  SELECT CASE
    WHEN p.nocopk IS NULL THEN 'not found'
    WHEN public.mp_lifecycle_is_terminal_location(loc.name) THEN 'already in ' || loc.name
    WHEN EXISTS (SELECT 1 FROM regexp_split_to_table(COALESCE(p.tray_state, ''), '[,;|]+') s(state)
                 WHERE public.mp_lifecycle_is_terminal_status(s.state)
                    OR public.mp_lifecycle_normalize_token(s.state) = 'emptytray') THEN 'already ' || p.tray_state
    WHEN EXISTS (SELECT 1 FROM public.mp_commerce_shipped_units x WHERE x.kind = 'product' AND x.unit_id = p.nocopk)
      THEN 'already shipped'
    WHEN EXISTS (SELECT 1 FROM public.mp_commerce_inventory_assignments x WHERE x.kind = 'product' AND x.unit_id = p.nocopk)
      OR EXISTS (SELECT 1 FROM public.mp_commerce_picks x WHERE x.product_id = p.nocopk)
      OR EXISTS (SELECT 1 FROM public.mp_fulfillment_allocations x WHERE x.product_id = p.nocopk AND x.dispatched_at IS NULL)
      OR EXISTS (SELECT 1 FROM public.mp_lc_preparations x WHERE x.product_id = p.nocopk AND x.released_at IS NULL)
      THEN 'held for an order; release it there first'
  END
  FROM (SELECT p_product_id AS id) q
  LEFT JOIN public.products p ON p.nocopk = q.id
  LEFT JOIN public.locations loc ON loc.nocopk = p.storage_location_id;
$$;

CREATE OR REPLACE FUNCTION public.mp_products_retire(p jsonb)
RETURNS jsonb LANGUAGE plpgsql SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  v_ids bigint[];
  v_reason text := lower(btrim(COALESCE(p->>'reason', '')));
  v_operator text := public.mp_normalize_operator_identity(p->>'operator');
  v_station text := COALESCE(NULLIF(btrim(COALESCE(p->>'station', '')), ''), 'Products');
  v_notes text := NULLIF(btrim(COALESCE(p->>'notes', '')), '');
  v_ts timestamp without time zone := clock_timestamp()::timestamp without time zone;
  v_event_type text;
  v_names text[];
  v_location record;
  v_refused text;
  v_row record;
  v_event_id bigint;
  v_tray_state text;
  v_done jsonb := '[]'::jsonb;
BEGIN
  IF jsonb_typeof(p->'product_ids') IS DISTINCT FROM 'array' OR jsonb_array_length(p->'product_ids') = 0 THEN
    RAISE EXCEPTION 'Select at least one product';
  END IF;
  SELECT array_agg(DISTINCT value::bigint) INTO v_ids FROM jsonb_array_elements_text(p->'product_ids');
  IF cardinality(v_ids) > 500 THEN
    RAISE EXCEPTION 'Retire at most 500 products at once';
  END IF;

  SELECT r.event_type, r.names INTO v_event_type, v_names FROM (VALUES
    ('retired',      'ProductRetired',      ARRAY['retired', 'consumed']),
    ('spoiled',      'ProductSpoiled',      ARRAY['expired']),
    ('expired',      'ProductExpired',      ARRAY['expired']),
    ('contaminated', 'ProductContaminated', ARRAY['compost']),
    ('compost',      'ProductComposted',    ARRAY['compost'])) r(reason, event_type, names)
  WHERE r.reason = v_reason;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Reason must be retired, spoiled, expired, contaminated, or compost';
  END IF;

  -- The routine operator gate that reconciliation uses: a concrete identity
  -- whose personnel record, when present, is active and may log in.
  IF NOT public.mp_lifecycle_correction_is_authorized(v_operator, 'inventory_reconciliation', false) THEN
    RAISE EXCEPTION 'Operator % is not authorized to retire products', COALESCE(NULLIF(v_operator, ''), '(blank)');
  END IF;

  SELECT l.nocopk, l.name INTO v_location FROM public.locations l
  WHERE lower(btrim(l.name)) = ANY(v_names)
  ORDER BY COALESCE(l.active, false) DESC, array_position(v_names, lower(btrim(l.name))), l.nocopk
  LIMIT 1;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Target location not found: %', array_to_string(v_names, ' or ');
  END IF;

  -- Order picking and assignment take the same lock, so stock cannot be
  -- reserved between the checks and the movement.
  PERFORM pg_advisory_xact_lock(520052);
  PERFORM 1 FROM public.products x WHERE x.nocopk = ANY(v_ids) ORDER BY x.nocopk FOR UPDATE;

  SELECT string_agg(COALESCE(x.product_id, i.id::text) || ' (' || i.issue || ')', ', ' ORDER BY i.id) INTO v_refused
  FROM (SELECT id, public.mp_product_retire_issue(id) AS issue FROM unnest(v_ids) u(id)) i
  LEFT JOIN public.products x ON x.nocopk = i.id
  WHERE i.issue IS NOT NULL;
  IF v_refused IS NOT NULL THEN
    RAISE EXCEPTION 'No product was changed. Cannot retire: %', v_refused;
  END IF;

  FOR v_row IN
    SELECT x.nocopk, x.product_id, x.item_category_mat, x.tray_state, x.storage_location_id, l.name AS location_name
    FROM public.products x LEFT JOIN public.locations l ON l.nocopk = x.storage_location_id
    WHERE x.nocopk = ANY(v_ids) ORDER BY x.nocopk
  LOOP
    -- tray_state describes trays only. Its readers know 'compost', not 'contaminated'.
    v_tray_state := CASE WHEN v_row.item_category_mat IN ('fresh_tray', 'freezer_tray')
      THEN CASE v_reason WHEN 'contaminated' THEN 'compost' ELSE v_reason END ELSE v_row.tray_state END;
    PERFORM public.mp_product_set_storage_location(v_row.nocopk, v_location.nocopk);
    UPDATE public.products x
    SET tray_state = v_tray_state,
        nc_updated_at = now(),
        notes = CASE WHEN v_notes IS NULL THEN x.notes
                     WHEN COALESCE(x.notes, '') = '' THEN v_notes
                     ELSE x.notes || E'\n' || v_notes END
    WHERE x.nocopk = v_row.nocopk;

    v_event_id := public.mp_events_insert(
      p_lot_id => NULL::bigint,
      p_product_id => v_row.nocopk,
      p_type => v_event_type,
      p_timestamp => v_ts,
      p_operator => v_operator,
      p_station => v_station,
      p_fields_json => jsonb_build_object(
        'action', 'Retire Product',
        'workflow', 'mp_products_retire',
        'product_id', v_row.nocopk,
        'product_code', v_row.product_id,
        'item_category', v_row.item_category_mat,
        'reason', v_reason,
        'previous_tray_state', v_row.tray_state,
        'new_tray_state', v_tray_state,
        'previous_storage_location_id', v_row.storage_location_id,
        'previous_storage_location', v_row.location_name,
        'new_storage_location_id', v_location.nocopk,
        'new_storage_location', v_location.name,
        'operator', v_operator,
        'notes', v_notes));
    PERFORM public.mp_events_link_product(v_event_id, v_row.nocopk);
    v_done := v_done || jsonb_build_object('nocopk', v_row.nocopk, 'product_id', v_row.product_id, 'event_id', v_event_id);
  END LOOP;

  RETURN jsonb_build_object('retired_count', jsonb_array_length(v_done), 'reason', v_reason,
                            'storage_location', v_location.name, 'products', v_done);
END;
$$;
COMMENT ON FUNCTION public.mp_products_retire(jsonb) IS
  'Retires Products of any category (#82). All or nothing; refuses terminal, shipped and order-held Products. Origin lineage is kept.';

-- ---------------------------------------------------------------------------
-- 2. Optional casing source lot (#76)
-- ---------------------------------------------------------------------------
-- Why a lot cannot be recorded as a casing source; NULL when it can. Recording
-- a source is provenance: one lot may serve many blocks, and no quantity is
-- deducted, because the amount taken is not measured.
CREATE OR REPLACE FUNCTION public.mp_casing_source_issue(p_lot_id bigint)
RETURNS text LANGUAGE sql STABLE SET search_path = pg_catalog, public, pg_temp AS $$
  SELECT CASE
    WHEN l.nocopk IS NULL THEN 'lot not found'
    WHEN lower(COALESCE(NULLIF(btrim(l.item_category_mat), ''), i.category, '')) <> 'casing' THEN 'it is not a casing lot'
    WHEN l.retired_at IS NOT NULL OR public.mp_lifecycle_is_terminal_location(loc.name) THEN 'it is retired or consumed'
    WHEN public.mp_lifecycle_normalize_token(l.status) NOT IN ('sterilized', 'pasteurized', 'sealed')
      THEN 'its status is ' || COALESCE(NULLIF(btrim(l.status), ''), '(blank)')
    WHEN EXISTS (SELECT 1 FROM public.mp_commerce_shipped_lots x WHERE x.lot_id = l.nocopk) THEN 'it was shipped'
    WHEN EXISTS (SELECT 1 FROM public.mp_commerce_inventory_assignments x WHERE x.kind = 'lot' AND x.unit_id = l.nocopk)
      OR EXISTS (SELECT 1 FROM public.mp_commerce_lot_picks x WHERE x.lot_id = l.nocopk) THEN 'it is held for an order'
  END
  FROM (SELECT p_lot_id AS id) q
  LEFT JOIN public.lots l ON l.nocopk = q.id
  LEFT JOIN public.items i ON i.nocopk = l.item_id
  LEFT JOIN public.locations loc ON loc.nocopk = l.location_id;
$$;

CREATE OR REPLACE FUNCTION public.mp_lots_modify_with_casing(p_lot_ids bigint[], p_actions text[], p_operator text, p_station text DEFAULT 'Dark Room'::text, p_timestamp timestamp without time zone DEFAULT NULL::timestamp without time zone, p_note text DEFAULT NULL::text, p_casing_lot_id bigint DEFAULT NULL::bigint) RETURNS integer
    LANGUAGE plpgsql
    AS $$
DECLARE
  v_lot_id bigint;
  v_event_id bigint;
  v_action text;
  v_event_type text;
  v_station text;
  v_ts timestamp without time zone;
  v_fields jsonb;
  v_counter integer := 0;
  v_item_category text;
  v_lot_display_id text;
  v_previous_casing_lot_id bigint;
  v_casing_code text;
  v_casing_item_id bigint;
  v_issue text;
BEGIN
  IF p_lot_ids IS NULL OR array_length(p_lot_ids, 1) IS NULL THEN
    RETURN 0;
  END IF;

  IF p_casing_lot_id IS NOT NULL THEN
    IF NOT EXISTS (SELECT 1 FROM unnest(COALESCE(p_actions, ARRAY[]::text[])) a WHERE btrim(a) = 'ApplyCasing') THEN
      RAISE EXCEPTION 'A casing source lot can be recorded only with Apply Casing';
    END IF;
    -- Same lock as order picking, so the source cannot be reserved meanwhile.
    PERFORM pg_advisory_xact_lock(520052);
    PERFORM 1 FROM public.lots l
    WHERE l.nocopk = ANY(p_lot_ids) OR l.nocopk = p_casing_lot_id
    ORDER BY l.nocopk FOR UPDATE;
    v_issue := public.mp_casing_source_issue(p_casing_lot_id);
    IF v_issue IS NOT NULL THEN
      RAISE EXCEPTION 'Casing source lot % cannot be used: %',
        COALESCE((SELECT l.lot_id FROM public.lots l WHERE l.nocopk = p_casing_lot_id), p_casing_lot_id::text), v_issue;
    END IF;
    SELECT l.lot_id, l.item_id INTO v_casing_code, v_casing_item_id FROM public.lots l WHERE l.nocopk = p_casing_lot_id;
  END IF;

  v_ts := COALESCE(p_timestamp, now())::timestamp without time zone;
  v_station := COALESCE(NULLIF(btrim(p_station), ''), 'Dark Room');

  FOREACH v_lot_id IN ARRAY p_lot_ids LOOP
    SELECT
      lower(COALESCE(NULLIF(btrim(l.item_category_mat), ''), NULLIF(btrim(i.category), ''), '')),
      COALESCE(NULLIF(btrim(l.lot_id), ''), v_lot_id::text),
      l.casing_lot_id
    INTO v_item_category, v_lot_display_id, v_previous_casing_lot_id
    FROM public.lots l
    LEFT JOIN public.items i ON i.nocopk = l.item_id
    WHERE l.nocopk = v_lot_id;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Lot not found: %', v_lot_id;
    END IF;

    -- log one event per selected action
    FOREACH v_action IN ARRAY COALESCE(p_actions, ARRAY[]::text[]) LOOP
      v_action := NULLIF(btrim(v_action), '');
      IF v_action IS NULL THEN
        CONTINUE;
      END IF;

      v_event_type := CASE v_action
        WHEN 'ApplyCasing' THEN 'CasingApplied'
        WHEN 'ApplyDiatomaceousEarth' THEN 'DiatomaceousEarthApplied'
        WHEN 'ApplyNematodes' THEN 'NematodesApplied'
        WHEN 'ApplyBeneficialTrichoderma' THEN 'BeneficialTrichodermaApplied'
        WHEN 'ModifyFAE' THEN 'FAEModified'
        ELSE v_action
      END;

      v_fields := jsonb_build_object(
        'action', v_action,
        'note', p_note
      );

      IF v_action = 'ApplyCasing' THEN
        IF v_item_category NOT IN ('fruiting_block', 'all_in_one_bag') THEN
          RAISE EXCEPTION 'ApplyCasing requires fruiting_block or all_in_one_bag; lot % has category %',
            v_lot_display_id,
            COALESCE(NULLIF(v_item_category, ''), '(blank)');
        END IF;

        v_fields := v_fields || jsonb_build_object(
          'casing_lot_id', p_casing_lot_id,
          'casing_item_id', v_casing_item_id
        );
        IF p_casing_lot_id IS NOT NULL THEN
          v_fields := v_fields || jsonb_build_object(
            'casing_lot_code', v_casing_code,
            'previous_casing_lot_id', v_previous_casing_lot_id
          );
        END IF;
      END IF;

      BEGIN
        v_event_id := public.mp_events_insert_and_link_lot(
          v_lot_id::bigint,
          v_event_type::text,
          v_ts::timestamp,
          p_operator::text,
          v_station::text,
          v_fields::jsonb
        );
      EXCEPTION WHEN undefined_function THEN NULL;
      END;

      IF v_action = 'ApplyCasing' THEN
        UPDATE public.lots
        SET
          casing_applied_at = v_ts,
          -- An application without a source keeps the lineage already recorded.
          casing_lot_id = COALESCE(p_casing_lot_id, casing_lot_id),
          casing_notes = CASE
            WHEN p_note IS NULL OR btrim(p_note) = '' THEN casing_notes
            WHEN casing_notes IS NULL OR casing_notes = '' THEN p_note
            ELSE casing_notes || E'\n' || p_note
          END
        WHERE nocopk = v_lot_id;
      END IF;

    END LOOP;

    IF p_note IS NOT NULL AND btrim(p_note) <> '' THEN
      UPDATE public.lots
      SET notes = CASE
        WHEN notes IS NULL OR notes = '' THEN p_note
        ELSE notes || E'\n' || p_note
      END
      WHERE nocopk = v_lot_id;
    END IF;

    v_counter := v_counter + 1;
  END LOOP;

  RETURN v_counter;
END;
$$;

CREATE OR REPLACE FUNCTION public.mp_lots_modify(p_lot_ids bigint[], p_actions text[], p_operator text, p_station text DEFAULT 'Dark Room'::text, p_timestamp timestamp without time zone DEFAULT NULL::timestamp without time zone, p_note text DEFAULT NULL::text) RETURNS integer
    LANGUAGE sql
    AS $$
  SELECT public.mp_lots_modify_with_casing(p_lot_ids, p_actions, p_operator, p_station, p_timestamp, p_note, NULL::bigint);
$$;

-- ---------------------------------------------------------------------------
-- 3. Heat-treatment defaults (#148)
-- ---------------------------------------------------------------------------
-- Only the last-resort fallback for casing changes, from Sterilize to Pasteurize.
-- Overrides, recipe defaults and item defaults keep their precedence.
CREATE OR REPLACE FUNCTION public.mp_heat_treatment_resolve(p_item_id bigint, p_recipe_id bigint, p_unit_size numeric, p_component_set text) RETURNS jsonb
    LANGUAGE plpgsql STABLE
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_item record;
  v_recipe_default text;
  v_components jsonb := '[]'::jsonb;
  v_distinct text[];
  v_treatment text;
  v_source text;
  v_mixed boolean := false;
  v_set text := NULLIF(btrim(COALESCE(p_component_set, '')), '');
BEGIN
  SELECT i.nocopk, i.item_id, i.category, i.heat_treatment_default,
         lower(btrim(COALESCE(i.component_mode, 'single_recipe'))) AS component_mode
  INTO v_item FROM public.items i WHERE i.nocopk = p_item_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Planned item not found: %', p_item_id;
  END IF;

  IF v_item.component_mode = 'multi_recipe' THEN
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
             'recipe_id', r.recipe_id, 'recipe_name', r.name,
             'component_role', irc.component_role, 'treatment', r.heat_treatment_default)
             ORDER BY COALESCE(irc.sort_order, 0), irc.nocopk), '[]'::jsonb),
           array_agg(DISTINCT r.heat_treatment_default) FILTER (WHERE r.heat_treatment_default IS NOT NULL)
    INTO v_components, v_distinct
    FROM public.item_recipe_components irc
    JOIN public.recipes r ON r.nocopk = irc.recipe_id
    WHERE COALESCE(irc.active, false) AND irc.item_id = p_item_id
      AND (irc.unit_size_lb IS NULL OR p_unit_size IS NULL OR abs(irc.unit_size_lb - p_unit_size) < 0.000001)
      AND ((v_set IS NULL AND NULLIF(btrim(irc.component_set), '') IS NULL)
           OR (v_set IS NOT NULL AND (NULLIF(btrim(irc.component_set), '') IS NULL OR btrim(irc.component_set) = v_set)));
    IF COALESCE(cardinality(v_distinct), 0) = 1 THEN
      v_recipe_default := v_distinct[1];
      v_source := 'component_recipes';
    ELSIF COALESCE(cardinality(v_distinct), 0) > 1 THEN
      v_mixed := true;
    END IF;
  ELSIF p_recipe_id IS NOT NULL THEN
    SELECT r.heat_treatment_default INTO v_recipe_default FROM public.recipes r WHERE r.nocopk = p_recipe_id;
    v_source := 'recipe';
  END IF;

  IF v_recipe_default IS NOT NULL THEN
    v_treatment := v_recipe_default;
  ELSIF v_item.heat_treatment_default IS NOT NULL THEN
    v_treatment := v_item.heat_treatment_default;
    v_source := 'item';
  ELSIF v_mixed THEN
    v_treatment := NULL;
    v_source := 'unresolved_mixed';
  ELSIF v_item.category = 'casing' THEN
    v_treatment := 'Pasteurize';
    v_source := 'fallback';
  ELSIF v_item.category IN ('substrate', 'cordyceps_substrate', 'grain',
                            'all_in_one_bag', 'agar_flask', 'lc_flask') THEN
    v_treatment := 'Sterilize';
    v_source := 'fallback';
  ELSE
    v_treatment := 'None';
    v_source := 'not_applicable';
  END IF;

  RETURN jsonb_build_object(
    'treatment', v_treatment,
    'source', v_source,
    'mixed', v_mixed,
    'requires_override', v_treatment IS NULL OR v_treatment = 'None',
    'item_default', v_item.heat_treatment_default,
    'recipe_default', CASE WHEN v_item.component_mode = 'multi_recipe' THEN NULL ELSE v_recipe_default END,
    'components', v_components);
END;
$$;

-- Fill values that are still unset. Migration 095 missed substrate Items named
-- for coir and both kinds of record named for peat, and could not see records
-- created after it ran. Configured values are never changed.
WITH seeded AS (
  UPDATE public.recipes r SET heat_treatment_default = 'Pasteurize'
  WHERE r.heat_treatment_default IS NULL
    AND (r.category = 'casing' OR (r.category = 'substrate'
      AND (r.recipe_id ILIKE 'REC-SUB-CVG%' OR r.name ILIKE 'CVG%' OR r.name ~* '\m(coco|coir|peat)\M')))
  RETURNING r.nocopk, r.recipe_id
)
INSERT INTO public.mp_heat_treatment_default_changes
  (entity, entity_nocopk, entity_code, previous_treatment, treatment, operator, reason)
SELECT 'recipe', nocopk, recipe_id, NULL, 'Pasteurize', 'migration 119', 'Unset coir, peat or casing default (#148)' FROM seeded;

WITH seeded AS (
  UPDATE public.items i SET heat_treatment_default = 'Pasteurize'
  WHERE i.heat_treatment_default IS NULL
    AND (i.category = 'casing' OR (i.category = 'substrate'
      AND (i.item_id ILIKE 'SUB-CVG%' OR i.name ~* '\m(cvg|coco|coir|peat)\M')))
  RETURNING i.nocopk, i.item_id
)
INSERT INTO public.mp_heat_treatment_default_changes
  (entity, entity_nocopk, entity_code, previous_treatment, treatment, operator, reason)
SELECT 'item', nocopk, item_id, NULL, 'Pasteurize', 'migration 119', 'Unset coir, peat or casing default (#148)' FROM seeded;

-- ---------------------------------------------------------------------------
-- 4. Location policy creation guard (#210)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.mp_reconciliation_location_state_admin_action(p jsonb) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'pg_temp'
    AS $$
DECLARE
  v_action text := lower(btrim(COALESCE(p->>'action', '')));
  v_location_id bigint;
  v_expected_version bigint;
  v_existing public.mp_reconciliation_location_state_policies%ROWTYPE;
BEGIN
  IF p IS NULL OR jsonb_typeof(p) <> 'object' THEN
    RAISE EXCEPTION 'Location policy action payload must be a JSON object';
  END IF;
  IF NULLIF(btrim(COALESCE(p->>'location_id', '')), '') IS NULL THEN
    RAISE EXCEPTION 'location_id is required';
  END IF;
  v_location_id := (p->>'location_id')::bigint;

  IF p ? 'expected_version' AND NULLIF(btrim(COALESCE(p->>'expected_version', '')), '') IS NOT NULL THEN
    v_expected_version := (p->>'expected_version')::bigint;
  END IF;

  -- expected_version 0 means "no mapping exists yet". The location row lock
  -- conflicts with the share lock taken by mp_reconciliation_location_state_set,
  -- so two administrators cannot both create (and one silently overwrite).
  IF v_action = 'upsert' AND v_expected_version = 0 THEN
    PERFORM 1 FROM public.locations l WHERE l.nocopk = v_location_id FOR NO KEY UPDATE;
    IF EXISTS (SELECT 1 FROM public.mp_reconciliation_location_state_policies x WHERE x.location_id = v_location_id) THEN
      RAISE EXCEPTION 'Location policy for location_id % was created concurrently; refresh before saving', v_location_id;
    END IF;
    v_expected_version := NULL;
  END IF;

  IF v_action = 'upsert' THEN
    RETURN public.mp_reconciliation_location_state_set(
      p_location_id => v_location_id,
      p_expected_status => p->>'expected_status',
      p_enabled => COALESCE((p->>'enabled')::boolean, true),
      p_operator => p->>'operator',
      p_reason => p->>'reason',
      p_expected_version => v_expected_version,
      p_notes => p->>'notes'
    );
  ELSIF v_action IN ('enable', 'disable') THEN
    SELECT * INTO v_existing
    FROM public.mp_reconciliation_location_state_policies
    WHERE location_id = v_location_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'No reconciliation policy exists for location_id %', v_location_id;
    END IF;
    RETURN public.mp_reconciliation_location_state_set(
      p_location_id => v_location_id,
      p_expected_status => COALESCE(NULLIF(btrim(COALESCE(p->>'expected_status', '')), ''), v_existing.expected_status),
      p_enabled => (v_action = 'enable'),
      p_operator => p->>'operator',
      p_reason => p->>'reason',
      p_expected_version => v_expected_version,
      p_notes => p->>'notes'
    );
  ELSIF v_action = 'delete' THEN
    RETURN public.mp_reconciliation_location_state_delete(
      p_location_id => v_location_id,
      p_operator => p->>'operator',
      p_reason => p->>'reason',
      p_expected_version => v_expected_version
    );
  ELSE
    RAISE EXCEPTION 'Unsupported location policy action "%". Use upsert, enable, disable, or delete.',
      COALESCE(NULLIF(v_action, ''), '(blank)');
  END IF;
END;
$$;

COMMIT;
