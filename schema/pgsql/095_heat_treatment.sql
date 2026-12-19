-- Configurable heat-treatment defaults, run provenance and reviewed historical
-- treatment correction (#148). Reuses items, recipes, sterilization_runs, lots
-- and events; no parallel lifecycle or inventory authority.
--
-- Precedence for the intended treatment of a planned run:
--   explicit operator override (with reason)
--   > recipe default (single recipe; or every configured component recipe agrees)
--   > item default (also resolves disagreeing component recipes)
--   > Sterilize fallback for heat-treatable categories.
-- A material configured 'None' needs no treatment and is not offered by the
-- Heat Treatment page; treating it anyway is an explicit override.
BEGIN;
SET LOCAL lock_timeout = '10s';
SELECT pg_advisory_xact_lock(520052);

DO $prerequisites$
BEGIN
  IF to_regprocedure('public.mp_sterilizer_start_run(bigint,bigint,numeric,numeric,text,timestamp without time zone,text,numeric,text,text,text)') IS NULL
     OR to_regprocedure('public.mp_sterilizer_complete_run(bigint,numeric,numeric,text,timestamp without time zone,bigint)') IS NULL
     OR to_regprocedure('public.mp_sterilizer_validate_component_plan(bigint,bigint,numeric,text)') IS NULL
     OR to_regprocedure('public.mp_events_insert(bigint,bigint,text,timestamp without time zone,text,text,jsonb)') IS NULL
     OR to_regprocedure('public.mp_events_insert_and_link_lot(bigint,text,timestamp without time zone,text,text,jsonb)') IS NULL
     OR to_regclass('public.mp_commerce_lot_picks') IS NULL
     OR to_regclass('public.mp_commerce_shipped_lots') IS NULL
     OR to_regclass('public.mp_commerce_inventory_assignments') IS NULL THEN
    RAISE EXCEPTION '095 requires the sterilizer (007), lot dispatch (057) and Woo assignment (064) schema';
  END IF;
END
$prerequisites$;

-- Configuration on the existing catalog entities.
ALTER TABLE public.items ADD COLUMN IF NOT EXISTS heat_treatment_default text;
ALTER TABLE public.recipes ADD COLUMN IF NOT EXISTS heat_treatment_default text;
DO $constraints$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'items_heat_treatment_default_check') THEN
    ALTER TABLE public.items ADD CONSTRAINT items_heat_treatment_default_check
      CHECK (heat_treatment_default IN ('Sterilize', 'Pasteurize', 'None'));
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'recipes_heat_treatment_default_check') THEN
    ALTER TABLE public.recipes ADD CONSTRAINT recipes_heat_treatment_default_check
      CHECK (heat_treatment_default IN ('Sterilize', 'Pasteurize', 'None'));
  END IF;
END
$constraints$;
COMMENT ON COLUMN public.items.heat_treatment_default IS
  'Configured heat treatment (Sterilize, Pasteurize or None). Change with mp_heat_treatment_set_default; NULL defers to the documented fallback.';
COMMENT ON COLUMN public.recipes.heat_treatment_default IS
  'Configured heat treatment (Sterilize, Pasteurize or None); overrides the item default. Change with mp_heat_treatment_set_default.';

-- Run provenance. process_type remains the actual treatment.
ALTER TABLE public.sterilization_runs
  ADD COLUMN IF NOT EXISTS treatment_default text,
  ADD COLUMN IF NOT EXISTS treatment_default_source text,
  ADD COLUMN IF NOT EXISTS treatment_override_reason text,
  ADD COLUMN IF NOT EXISTS treatment_confirmed_by text,
  ADD COLUMN IF NOT EXISTS treatment_confirmed_at timestamptz,
  ADD COLUMN IF NOT EXISTS treatment_request_key text;
CREATE UNIQUE INDEX IF NOT EXISTS uq_sterilization_runs_treatment_request_key
  ON public.sterilization_runs (treatment_request_key) WHERE treatment_request_key IS NOT NULL;
COMMENT ON COLUMN public.sterilization_runs.treatment_default IS
  'Intended treatment resolved at run creation (NULL for runs created before 095).';

CREATE TABLE IF NOT EXISTS public.mp_heat_treatment_default_changes (
  change_id bigserial PRIMARY KEY,
  entity text NOT NULL CHECK (entity IN ('item', 'recipe')),
  entity_nocopk bigint NOT NULL,
  entity_code text,
  previous_treatment text,
  treatment text,
  operator text NOT NULL,
  reason text NOT NULL,
  changed_at timestamptz NOT NULL DEFAULT now()
);

-- Reviewed correction of historical lot treatment status.
CREATE TABLE IF NOT EXISTS public.mp_lot_treatment_correction_reviewers (
  operator text PRIMARY KEY CHECK (operator = lower(btrim(operator)) AND operator <> ''),
  active boolean NOT NULL DEFAULT true,
  granted_by text NOT NULL,
  granted_at timestamptz NOT NULL DEFAULT now(),
  note text
);
COMMENT ON TABLE public.mp_lot_treatment_correction_reviewers IS
  'Operators allowed to apply historical treatment corrections. Maintained by the database owner; not editable from Appsmith.';

CREATE TABLE IF NOT EXISTS public.mp_lot_treatment_corrections (
  correction_id bigserial PRIMARY KEY,
  idempotency_key text NOT NULL UNIQUE,
  expected_status text NOT NULL,
  corrected_status text NOT NULL,
  lot_codes text[] NOT NULL,
  state_fingerprint text NOT NULL,
  operator text NOT NULL,
  reason text NOT NULL,
  confirmation text NOT NULL,
  applied_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE IF NOT EXISTS public.mp_lot_treatment_correction_lots (
  correction_id bigint NOT NULL REFERENCES public.mp_lot_treatment_corrections(correction_id),
  lot_nocopk bigint NOT NULL REFERENCES public.lots(nocopk),
  lot_code text NOT NULL,
  previous_status text NOT NULL,
  corrected_status text NOT NULL,
  previous_process_type text,
  corrected_process_type text NOT NULL,
  steri_run_nocopk bigint,
  event_id bigint,
  PRIMARY KEY (correction_id, lot_nocopk)
);
CREATE INDEX IF NOT EXISTS ix_mp_lot_treatment_correction_lots_lot
  ON public.mp_lot_treatment_correction_lots (lot_nocopk);

-- Corrections and default changes are append-only history.
CREATE OR REPLACE FUNCTION public.mp_heat_treatment_append_only()
RETURNS trigger LANGUAGE plpgsql SET search_path = pg_catalog, public, pg_temp AS $$
BEGIN
  RAISE EXCEPTION '% is append-only history', TG_TABLE_NAME;
END;
$$;
DROP TRIGGER IF EXISTS mp_heat_treatment_append_only ON public.mp_lot_treatment_corrections;
CREATE TRIGGER mp_heat_treatment_append_only BEFORE UPDATE OR DELETE ON public.mp_lot_treatment_corrections
  FOR EACH ROW EXECUTE FUNCTION public.mp_heat_treatment_append_only();
DROP TRIGGER IF EXISTS mp_heat_treatment_append_only ON public.mp_lot_treatment_correction_lots;
CREATE TRIGGER mp_heat_treatment_append_only BEFORE UPDATE OR DELETE ON public.mp_lot_treatment_correction_lots
  FOR EACH ROW EXECUTE FUNCTION public.mp_heat_treatment_append_only();
DROP TRIGGER IF EXISTS mp_heat_treatment_append_only ON public.mp_heat_treatment_default_changes;
CREATE TRIGGER mp_heat_treatment_append_only BEFORE UPDATE OR DELETE ON public.mp_heat_treatment_default_changes
  FOR EACH ROW EXECUTE FUNCTION public.mp_heat_treatment_append_only();

CREATE OR REPLACE FUNCTION public.mp_heat_treatment_normalize(p_value text)
RETURNS text LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
  SELECT CASE lower(btrim(COALESCE(p_value, '')))
    WHEN 'sterilize' THEN 'Sterilize' WHEN 'sterilized' THEN 'Sterilize'
    WHEN 'pasteurize' THEN 'Pasteurize' WHEN 'pasteurized' THEN 'Pasteurize'
    WHEN 'none' THEN 'None'
  END;
$$;

CREATE OR REPLACE FUNCTION public.mp_heat_treatment_resolve(
  p_item_id bigint, p_recipe_id bigint, p_unit_size numeric, p_component_set text)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path = pg_catalog, public, pg_temp AS $$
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
  ELSIF v_item.category IN ('casing', 'substrate', 'cordyceps_substrate', 'grain',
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

CREATE OR REPLACE FUNCTION public.mp_heat_treatment_set_default(p jsonb)
RETURNS jsonb LANGUAGE plpgsql SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  v_kind text := lower(btrim(COALESCE(p->>'kind', '')));
  v_code text := NULLIF(btrim(COALESCE(p->>'code', '')), '');
  v_treatment text := public.mp_heat_treatment_normalize(p->>'treatment');
  v_operator text := NULLIF(lower(btrim(COALESCE(p->>'operator', ''))), '');
  v_reason text := NULLIF(btrim(COALESCE(p->>'reason', '')), '');
  v_id bigint;
  v_previous text;
BEGIN
  IF v_kind NOT IN ('item', 'recipe') OR v_code IS NULL THEN
    RAISE EXCEPTION 'kind (item or recipe) and code are required';
  END IF;
  IF p ? 'treatment' AND p->>'treatment' IS NOT NULL AND v_treatment IS NULL THEN
    RAISE EXCEPTION 'treatment must be Sterilize, Pasteurize, None or null';
  END IF;
  IF v_operator IS NULL OR v_reason IS NULL THEN
    RAISE EXCEPTION 'operator and reason are required';
  END IF;
  IF NOT p ? 'expected_current' THEN
    RAISE EXCEPTION 'expected_current is required (null when unset)';
  END IF;
  IF v_kind = 'item' THEN
    SELECT nocopk, heat_treatment_default INTO v_id, v_previous FROM public.items WHERE item_id = v_code FOR UPDATE;
  ELSE
    SELECT nocopk, heat_treatment_default INTO v_id, v_previous FROM public.recipes WHERE recipe_id = v_code FOR UPDATE;
  END IF;
  IF v_id IS NULL THEN
    RAISE EXCEPTION '% % not found', v_kind, v_code;
  END IF;
  IF v_previous IS DISTINCT FROM public.mp_heat_treatment_normalize(p->>'expected_current') THEN
    RAISE EXCEPTION 'Stale default for % %: current is %', v_kind, v_code, COALESCE(v_previous, 'unset');
  END IF;
  IF v_previous IS NOT DISTINCT FROM v_treatment THEN
    RETURN jsonb_build_object('changed', false, 'treatment', v_treatment);
  END IF;
  IF v_kind = 'item' THEN
    UPDATE public.items SET heat_treatment_default = v_treatment WHERE nocopk = v_id;
  ELSE
    UPDATE public.recipes SET heat_treatment_default = v_treatment WHERE nocopk = v_id;
  END IF;
  INSERT INTO public.mp_heat_treatment_default_changes
    (entity, entity_nocopk, entity_code, previous_treatment, treatment, operator, reason)
  VALUES (v_kind, v_id, v_code, v_previous, v_treatment, v_operator, v_reason);
  RETURN jsonb_build_object('changed', true, 'previous', v_previous, 'treatment', v_treatment);
END;
$$;

-- Guarded run creation. Equivalent to the 007 start logic plus treatment
-- resolution, override review, provenance and an optional idempotency key.
CREATE OR REPLACE FUNCTION public.mp_heat_treatment_start_run(p jsonb)
RETURNS jsonb LANGUAGE plpgsql SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  v_item_id bigint := NULLIF(btrim(COALESCE(p->>'planned_item_id', '')), '')::bigint;
  v_recipe_id bigint := NULLIF(btrim(COALESCE(p->>'planned_recipe_id', '')), '')::bigint;
  v_count numeric := NULLIF(btrim(COALESCE(p->>'planned_count', '')), '')::numeric;
  v_unit numeric := NULLIF(btrim(COALESCE(p->>'planned_unit_size', '')), '')::numeric;
  v_set text := NULLIF(btrim(COALESCE(p->>'planned_component_set', '')), '');
  v_actual text := public.mp_heat_treatment_normalize(p->>'treatment');
  v_start timestamp without time zone := NULLIF(btrim(COALESCE(p->>'start_time', '')), '')::timestamp;
  v_operator text := NULLIF(btrim(COALESCE(p->>'operator', '')), '');
  v_reason text := NULLIF(btrim(COALESCE(p->>'override_reason', '')), '');
  v_notes text := NULLIF(btrim(COALESCE(p->>'notes', '')), '');
  v_key text := NULLIF(btrim(COALESCE(p->>'request_key', '')), '');
  v_temp numeric := NULLIF(btrim(COALESCE(p->>'target_temp_c', '')), '')::numeric;
  v_pressure text := NULLIF(btrim(COALESCE(p->>'pressure_mode', '')), '');
  v_resolved jsonb;
  v_default text;
  v_override boolean;
  v_err text := '';
  v_plan record;
  v_existing record;
  v_run_id bigint;
  v_run_no text;
  v_item record;
  v_recipe_code text;
  v_recipe_name text;
BEGIN
  IF v_key IS NOT NULL THEN
    SELECT nocopk, steri_run_id, process_type, planned_item_id, planned_count
    INTO v_existing FROM public.sterilization_runs WHERE treatment_request_key = v_key;
    IF FOUND THEN
      IF v_existing.planned_item_id IS DISTINCT FROM v_item_id
         OR v_existing.planned_count IS DISTINCT FROM v_count
         OR v_existing.process_type IS DISTINCT FROM v_actual THEN
        RAISE EXCEPTION 'Request key % was already used for a different run', v_key;
      END IF;
      RETURN jsonb_build_object('run_id', v_existing.nocopk, 'steri_run_id', v_existing.steri_run_id,
                                'treatment', v_existing.process_type, 'duplicate', true);
    END IF;
  END IF;

  IF v_item_id IS NULL THEN v_err := v_err || 'Planned Item is required. '; END IF;
  IF v_count IS NULL OR v_count <= 0 THEN v_err := v_err || 'Planned Count must be > 0. '; END IF;
  IF v_count IS NOT NULL AND v_count <> trunc(v_count) THEN v_err := v_err || 'Planned Count must be a whole number. '; END IF;
  IF v_unit IS NULL OR v_unit <= 0 THEN v_err := v_err || 'Planned Unit Size must be > 0. '; END IF;
  IF v_actual IS NULL OR v_actual = 'None' THEN v_err := v_err || 'Process Type must be Sterilize or Pasteurize. '; END IF;
  IF v_start IS NULL THEN v_err := v_err || 'Start Time is required. '; END IF;
  IF v_operator IS NULL THEN v_err := v_err || 'Operator is required. '; END IF;
  IF length(btrim(v_err)) > 0 THEN
    RAISE EXCEPTION '%', btrim(v_err);
  END IF;

  SELECT * INTO v_plan FROM public.mp_sterilizer_validate_component_plan(v_item_id, v_recipe_id, v_unit, v_set);
  v_resolved := public.mp_heat_treatment_resolve(v_item_id, v_recipe_id, v_unit, v_plan.resolved_component_set);
  v_default := v_resolved->>'treatment';

  IF p ? 'expected_default' AND public.mp_heat_treatment_normalize(p->>'expected_default') IS DISTINCT FROM v_default THEN
    RAISE EXCEPTION 'Configured treatment changed to % (%); review the selection again',
      COALESCE(v_default, 'unresolved'), v_resolved->>'source';
  END IF;

  v_override := v_default IS DISTINCT FROM v_actual;
  IF v_override THEN
    IF v_reason IS NULL OR length(v_reason) < 5 THEN
      RAISE EXCEPTION '% differs from the configured treatment % (%). Record an override reason on the Heat Treatment page.',
        v_actual, COALESCE(v_default, 'unresolved'), v_resolved->>'source';
    END IF;
    IF COALESCE(p->>'confirm_override', 'false') <> 'true' THEN
      RAISE EXCEPTION 'Confirm the % override before creating the run', v_actual;
    END IF;
  END IF;

  v_temp := COALESCE(v_temp, CASE WHEN v_actual = 'Sterilize' THEN 121 ELSE 74 END);
  v_pressure := COALESCE(v_pressure, CASE WHEN v_actual = 'Sterilize' THEN 'Closed' ELSE 'Open' END);
  SELECT i.item_id, i.name INTO v_item FROM public.items i WHERE i.nocopk = v_item_id;
  IF v_recipe_id IS NOT NULL THEN
    SELECT r.recipe_id, r.name INTO v_recipe_code, v_recipe_name FROM public.recipes r WHERE r.nocopk = v_recipe_id;
  END IF;

  INSERT INTO public.sterilization_runs
    (planned_item_id, planned_recipe_id, planned_count, planned_unit_size,
     process_type, start_time, operator, target_temp_c, pressure_mode,
     notes, planned_component_set, ui_error, ui_error_at,
     treatment_default, treatment_default_source, treatment_override_reason,
     treatment_confirmed_by, treatment_confirmed_at, treatment_request_key)
  VALUES
    (v_item_id, v_recipe_id, v_count, v_unit, v_actual, v_start, v_operator, v_temp, v_pressure,
     v_notes, v_plan.resolved_component_set, NULL, NULL,
     v_default, v_resolved->>'source', CASE WHEN v_override THEN v_reason END,
     v_operator, now(), v_key)
  RETURNING nocopk, steri_run_id INTO v_run_id, v_run_no;

  PERFORM public.mp_events_insert(
    NULL::bigint, NULL::bigint, 'SterilizerRunCreated'::text, v_start, v_operator::text, 'Sterilizer IN'::text,
    jsonb_strip_nulls(jsonb_build_object(
      'steri_run_id', v_run_no, 'steri_run_nocopk', v_run_id,
      'planned_item_nocopk', v_item_id, 'planned_item_id', v_item.item_id, 'planned_item_name', v_item.name,
      'planned_recipe_nocopk', v_recipe_id, 'planned_recipe_id', v_recipe_code,
      'planned_recipe_name', v_recipe_name,
      'planned_count', v_count, 'planned_unit_size', v_unit,
      'component_mode', v_plan.component_mode, 'planned_component_set', v_plan.resolved_component_set,
      'component_count', v_plan.component_count, 'component_weight_sum', v_plan.component_weight_sum,
      'process_type', v_actual, 'treatment_default', v_default,
      'treatment_default_source', v_resolved->>'source',
      'treatment_override_reason', CASE WHEN v_override THEN v_reason END,
      'target_temp_c', v_temp, 'pressure_mode', v_pressure, 'notes', v_notes,
      'operator', v_operator, 'start_time', v_start)));

  RETURN jsonb_build_object('run_id', v_run_id, 'steri_run_id', v_run_no, 'treatment', v_actual,
                            'treatment_default', v_default, 'treatment_default_source', v_resolved->>'source',
                            'override', v_override, 'duplicate', false);
END;
$$;

-- Legacy signature kept for existing callers. It never records an override:
-- a process type that differs from the configured treatment is refused.
CREATE OR REPLACE FUNCTION public.mp_sterilizer_start_run(
  p_planned_item_id bigint,
  p_planned_recipe_id bigint,
  p_planned_count numeric,
  p_planned_unit_size numeric,
  p_process_type text,
  p_start_time timestamp without time zone,
  p_operator text,
  p_target_temp_c numeric DEFAULT NULL,
  p_pressure_mode text DEFAULT NULL,
  p_notes text DEFAULT NULL,
  p_planned_component_set text DEFAULT NULL
)
RETURNS bigint LANGUAGE plpgsql AS $$
BEGIN
  RETURN (public.mp_heat_treatment_start_run(jsonb_build_object(
    'planned_item_id', p_planned_item_id, 'planned_recipe_id', p_planned_recipe_id,
    'planned_count', p_planned_count, 'planned_unit_size', p_planned_unit_size,
    'treatment', p_process_type, 'start_time', p_start_time,
    'operator', COALESCE(NULLIF(btrim(p_operator), ''), 'system'),
    'target_temp_c', p_target_temp_c, 'pressure_mode', p_pressure_mode,
    'notes', p_notes, 'planned_component_set', p_planned_component_set))->>'run_id')::bigint;
END;
$$;

CREATE OR REPLACE FUNCTION public.mp_heat_treatment_complete_run(p jsonb)
RETURNS jsonb LANGUAGE plpgsql SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  v_run_id bigint := NULLIF(btrim(COALESCE(p->>'run_id', '')), '')::bigint;
  v_expected text := public.mp_heat_treatment_normalize(p->>'expected_treatment');
  v_operator text := NULLIF(btrim(COALESCE(p->>'operator', '')), '');
  v_run record;
  v_result record;
BEGIN
  IF v_run_id IS NULL OR v_expected IS NULL OR v_operator IS NULL THEN
    RAISE EXCEPTION 'run_id, expected_treatment and operator are required';
  END IF;
  SELECT * INTO v_run FROM public.sterilization_runs WHERE nocopk = v_run_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Run not found: %', v_run_id;
  END IF;
  IF v_run.cancelled_at IS NOT NULL THEN
    RAISE EXCEPTION 'Run % was cancelled and cannot be completed', COALESCE(v_run.steri_run_id, v_run_id::text);
  END IF;
  IF v_run.end_time IS NOT NULL THEN
    RAISE EXCEPTION 'Run % is already completed', COALESCE(v_run.steri_run_id, v_run_id::text);
  END IF;
  IF v_run.process_type IS DISTINCT FROM v_expected THEN
    RAISE EXCEPTION 'Run % records % treatment, not %; refresh and review', COALESCE(v_run.steri_run_id, v_run_id::text),
      v_run.process_type, v_expected;
  END IF;
  SELECT * INTO v_result FROM public.mp_sterilizer_complete_run(
    v_run_id,
    NULLIF(btrim(COALESCE(p->>'good_count', '')), '')::numeric,
    NULLIF(btrim(COALESCE(p->>'destroyed_count', '')), '')::numeric,
    v_operator,
    NULLIF(btrim(COALESCE(p->>'end_time', '')), '')::timestamp,
    NULLIF(btrim(COALESCE(p->>'location_id', '')), '')::bigint);
  RETURN jsonb_build_object('run_id', v_run_id, 'steri_run_id', v_run.steri_run_id, 'treatment', v_run.process_type,
    'status', CASE v_run.process_type WHEN 'Pasteurize' THEN 'Pasteurized' ELSE 'Sterilized' END,
    'end_time', v_result.end_time, 'lots_created', v_result.lots_created, 'print_queue_id', v_result.print_queue_id);
END;
$$;

-- Actual treatment and provenance are immutable; a run completes once and a
-- cancelled run never completes (covers the legacy completion signature too).
CREATE OR REPLACE FUNCTION public.mp_heat_treatment_guard_run()
RETURNS trigger LANGUAGE plpgsql SET search_path = pg_catalog, public, pg_temp AS $$
BEGIN
  IF OLD.end_time IS NOT NULL AND (NEW.end_time IS DISTINCT FROM OLD.end_time
      OR NEW.good_count IS DISTINCT FROM OLD.good_count
      OR NEW.destroyed_count IS DISTINCT FROM OLD.destroyed_count) THEN
    RAISE EXCEPTION 'Run % is already completed', COALESCE(OLD.steri_run_id, OLD.nocopk::text);
  END IF;
  IF OLD.cancelled_at IS NOT NULL AND NEW.end_time IS NOT NULL THEN
    RAISE EXCEPTION 'Run % was cancelled and cannot be completed', COALESCE(OLD.steri_run_id, OLD.nocopk::text);
  END IF;
  IF OLD.process_type IS NOT NULL AND NEW.process_type IS DISTINCT FROM OLD.process_type THEN
    RAISE EXCEPTION 'The recorded treatment of run % cannot change', COALESCE(OLD.steri_run_id, OLD.nocopk::text);
  END IF;
  IF (OLD.treatment_confirmed_at IS NOT NULL OR OLD.treatment_default_source IS NOT NULL)
     AND (NEW.treatment_default IS DISTINCT FROM OLD.treatment_default
       OR NEW.treatment_default_source IS DISTINCT FROM OLD.treatment_default_source
       OR NEW.treatment_override_reason IS DISTINCT FROM OLD.treatment_override_reason
       OR NEW.treatment_confirmed_by IS DISTINCT FROM OLD.treatment_confirmed_by
       OR NEW.treatment_confirmed_at IS DISTINCT FROM OLD.treatment_confirmed_at
       OR NEW.treatment_request_key IS DISTINCT FROM OLD.treatment_request_key) THEN
    RAISE EXCEPTION 'Treatment provenance of run % cannot change', COALESCE(OLD.steri_run_id, OLD.nocopk::text);
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS mp_heat_treatment_guard_run ON public.sterilization_runs;
CREATE TRIGGER mp_heat_treatment_guard_run BEFORE UPDATE ON public.sterilization_runs
  FOR EACH ROW EXECUTE FUNCTION public.mp_heat_treatment_guard_run();

-- Per-lot treatment provenance and correction history.
CREATE OR REPLACE VIEW public.mp_heat_treatment_lot_provenance AS
SELECT l.nocopk AS lot_nocopk, l.lot_id, l.item_name_mat AS item_name, l.item_category_mat AS item_category,
       l.unit_size, l.status, l.process_type_mat AS lot_process_type,
       sr.nocopk AS run_nocopk, sr.steri_run_id, sr.process_type AS run_treatment,
       sr.treatment_default, sr.treatment_default_source, sr.treatment_override_reason,
       sr.treatment_confirmed_by, sr.operator AS run_operator, sr.start_time, sr.end_time,
       sr.cancelled_at,
       CASE WHEN sr.nocopk IS NULL THEN NULL WHEN sr.cancelled_at IS NOT NULL THEN 'cancelled'
            WHEN sr.end_time IS NOT NULL THEN 'completed' ELSE 'open' END AS run_state,
       c.correction_id AS last_correction_id, c.applied_at AS last_corrected_at,
       c.operator AS last_corrected_by, c.reason AS last_correction_reason,
       cl.previous_status AS status_before_last_correction
FROM public.lots l
LEFT JOIN public.sterilization_runs sr ON sr.nocopk = l.steri_run_id
LEFT JOIN LATERAL (
  SELECT x.correction_id, x.previous_status FROM public.mp_lot_treatment_correction_lots x
  WHERE x.lot_nocopk = l.nocopk ORDER BY x.correction_id DESC LIMIT 1) cl ON true
LEFT JOIN public.mp_lot_treatment_corrections c ON c.correction_id = cl.correction_id;

CREATE OR REPLACE FUNCTION public.mp_lot_treatment_correction_plan(
  p_codes text[], p_expected text, p_corrected text)
RETURNS TABLE(lot_code text, lot_nocopk bigint, eligible boolean, reason text, current_status text,
              item_name text, unit_size numeric, steri_run_id text, row_version text)
LANGUAGE sql STABLE SET search_path = pg_catalog, public, pg_temp AS $$
  WITH requested AS (
    SELECT btrim(code) AS code, min(ord) AS ord, count(*) AS copies
    FROM unnest(p_codes) WITH ORDINALITY AS u(code, ord)
    GROUP BY btrim(code)
  )
  SELECT q.code, l.nocopk,
         r.reason IS NULL,
         COALESCE(r.reason, 'eligible'),
         l.status, l.item_name_mat, l.unit_size, sr.steri_run_id, md5(to_jsonb(l)::text)
  FROM requested q
  LEFT JOIN public.lots l ON l.lot_id = q.code
  LEFT JOIN public.sterilization_runs sr ON sr.nocopk = l.steri_run_id
  CROSS JOIN LATERAL (SELECT CASE
    WHEN q.copies > 1 THEN 'listed more than once'
    WHEN l.nocopk IS NULL THEN 'lot not found'
    WHEN l.status IS DISTINCT FROM p_expected THEN 'current status is ' || COALESCE(l.status, '(blank)')
    WHEN l.retired_at IS NOT NULL THEN 'retired'
    WHEN l.item_category_mat NOT IN ('casing', 'substrate', 'cordyceps_substrate', 'grain', 'all_in_one_bag')
      THEN 'category ' || COALESCE(l.item_category_mat, '(blank)') || ' is not a bulk heat-treated material'
    WHEN l.inoculated_at IS NOT NULL OR l.spawned_at IS NOT NULL OR l.casing_applied_at IS NOT NULL
      THEN 'already inoculated, spawned or cased'
    WHEN EXISTS (SELECT 1 FROM public.mp_commerce_lot_picks x WHERE x.lot_id = l.nocopk) THEN 'reserved for an order'
    WHEN EXISTS (SELECT 1 FROM public.mp_commerce_inventory_assignments x WHERE x.kind = 'lot' AND x.unit_id = l.nocopk)
      THEN 'assigned to an order'
    WHEN EXISTS (SELECT 1 FROM public.mp_commerce_shipped_lots x WHERE x.lot_id = l.nocopk) THEN 'dispatched'
    WHEN EXISTS (SELECT 1 FROM public.lots c WHERE c.source_lot_id = l.nocopk OR c.parent_lot_id = l.nocopk
                 OR c.casing_lot_id = l.nocopk) THEN 'consumed by another lot'
  END AS reason) r
  ORDER BY q.ord;
$$;

CREATE OR REPLACE FUNCTION public.mp_lot_treatment_correction(p jsonb)
RETURNS jsonb LANGUAGE plpgsql SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  v_action text := lower(btrim(COALESCE(p->>'action', '')));
  v_expected text := btrim(COALESCE(p->>'expected_status', ''));
  v_corrected text := btrim(COALESCE(p->>'corrected_status', ''));
  v_codes text[];
  v_operator text := NULLIF(lower(btrim(COALESCE(p->>'operator', ''))), '');
  v_reason text := NULLIF(btrim(COALESCE(p->>'reason', '')), '');
  v_key text := NULLIF(btrim(COALESCE(p->>'idempotency_key', '')), '');
  v_plan jsonb;
  v_fingerprint text;
  v_confirmation text;
  v_count integer;
  v_ineligible integer;
  v_existing record;
  v_correction_id bigint;
  v_row record;
  v_event bigint;
  v_process text;
BEGIN
  IF v_action NOT IN ('preview', 'apply') THEN
    RAISE EXCEPTION 'action must be preview or apply';
  END IF;
  IF NOT ((v_expected = 'Sterilized' AND v_corrected = 'Pasteurized')
          OR (v_expected = 'Pasteurized' AND v_corrected = 'Sterilized')) THEN
    RAISE EXCEPTION 'Only Sterilized to Pasteurized or Pasteurized to Sterilized corrections are supported';
  END IF;
  IF jsonb_typeof(p->'lot_ids') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'lot_ids must be an array of exact Lot IDs';
  END IF;
  SELECT array_agg(value ORDER BY ord) INTO v_codes
  FROM jsonb_array_elements_text(p->'lot_ids') WITH ORDINALITY AS e(value, ord);
  v_count := COALESCE(cardinality(v_codes), 0);
  IF v_count = 0 OR v_count > 200 THEN
    RAISE EXCEPTION 'Provide between 1 and 200 exact Lot IDs';
  END IF;
  IF EXISTS (SELECT 1 FROM unnest(v_codes) c WHERE btrim(c) !~ '^LOT-[A-Za-z0-9-]+$') THEN
    RAISE EXCEPTION 'Every entry must be an exact Lot ID such as LOT-...';
  END IF;
  v_process := CASE v_corrected WHEN 'Pasteurized' THEN 'Pasteurize' ELSE 'Sterilize' END;
  v_confirmation := format('CORRECT %s LOTS TO %s', v_count, upper(v_corrected));

  IF v_action = 'apply' THEN
    IF v_key IS NULL THEN
      RAISE EXCEPTION 'idempotency_key is required';
    END IF;
    SELECT * INTO v_existing FROM public.mp_lot_treatment_corrections WHERE idempotency_key = v_key;
    IF FOUND THEN
      IF v_existing.lot_codes = (SELECT array_agg(btrim(c)) FROM unnest(v_codes) c)
         AND v_existing.expected_status = v_expected AND v_existing.corrected_status = v_corrected THEN
        RETURN jsonb_build_object('applied', false, 'duplicate', true, 'correction_id', v_existing.correction_id);
      END IF;
      RAISE EXCEPTION 'Correction key % was already used for a different correction', v_key;
    END IF;
    IF v_operator IS NULL OR NOT EXISTS (
        SELECT 1 FROM public.mp_lot_treatment_correction_reviewers r WHERE r.operator = v_operator AND r.active) THEN
      RAISE EXCEPTION 'Operator % is not an authorized treatment correction reviewer', COALESCE(v_operator, '(blank)');
    END IF;
    IF v_reason IS NULL OR length(v_reason) < 10 THEN
      RAISE EXCEPTION 'A correction reason of at least 10 characters is required';
    END IF;
    IF COALESCE(p->>'confirm', 'false') <> 'true' OR btrim(COALESCE(p->>'confirmation', '')) <> v_confirmation THEN
      RAISE EXCEPTION 'Type the confirmation exactly: %', v_confirmation;
    END IF;
    PERFORM pg_advisory_xact_lock(520052);
    PERFORM 1 FROM public.lots l WHERE l.lot_id = ANY (SELECT btrim(c) FROM unnest(v_codes) c)
      ORDER BY l.nocopk FOR UPDATE;
  END IF;

  SELECT jsonb_agg(to_jsonb(x) - 'row_version'),
         md5(string_agg(x.lot_code || ':' || COALESCE(x.lot_nocopk::text, '') || ':' ||
                        COALESCE(x.current_status, '') || ':' || COALESCE(x.row_version, ''), '|' ORDER BY x.lot_code)),
         count(*) FILTER (WHERE NOT x.eligible)
  INTO v_plan, v_fingerprint, v_ineligible
  FROM public.mp_lot_treatment_correction_plan(v_codes, v_expected, v_corrected) x;

  IF v_action = 'preview' THEN
    RETURN jsonb_build_object('lots', v_plan, 'eligible', v_ineligible = 0, 'state_fingerprint', v_fingerprint,
                              'confirmation', v_confirmation, 'expected_status', v_expected,
                              'corrected_status', v_corrected);
  END IF;

  IF v_ineligible > 0 THEN
    RAISE EXCEPTION 'Correction refused; % of % lots are ineligible: %', v_ineligible, v_count,
      (SELECT string_agg(e->>'lot_code' || ' (' || (e->>'reason') || ')', ', ')
       FROM jsonb_array_elements(v_plan) e WHERE NOT (e->>'eligible')::boolean);
  END IF;
  IF COALESCE(p->>'state_fingerprint', '') <> v_fingerprint THEN
    RAISE EXCEPTION 'Lot state changed since preview; preview the correction again';
  END IF;

  INSERT INTO public.mp_lot_treatment_corrections
    (idempotency_key, expected_status, corrected_status, lot_codes, state_fingerprint, operator, reason, confirmation)
  VALUES (v_key, v_expected, v_corrected, (SELECT array_agg(btrim(c)) FROM unnest(v_codes) c),
          v_fingerprint, v_operator, v_reason, v_confirmation)
  RETURNING correction_id INTO v_correction_id;

  FOR v_row IN
    SELECT l.nocopk, l.lot_id, l.status, l.process_type_mat, l.steri_run_id
    FROM public.lots l WHERE l.lot_id = ANY (SELECT btrim(c) FROM unnest(v_codes) c) ORDER BY l.nocopk
  LOOP
    UPDATE public.lots SET status = v_corrected, process_type_mat = v_process WHERE nocopk = v_row.nocopk;
    v_event := public.mp_events_insert_and_link_lot(
      v_row.nocopk, 'HeatTreatmentCorrected', now()::timestamp, v_operator, 'Heat Treatment Correction',
      jsonb_strip_nulls(jsonb_build_object(
        'correction_id', v_correction_id, 'previous_status', v_row.status, 'corrected_status', v_corrected,
        'previous_process_type', v_row.process_type_mat, 'corrected_process_type', v_process,
        'steri_run_nocopk', v_row.steri_run_id, 'reason', v_reason)));
    INSERT INTO public.mp_lot_treatment_correction_lots
      (correction_id, lot_nocopk, lot_code, previous_status, corrected_status, previous_process_type,
       corrected_process_type, steri_run_nocopk, event_id)
    VALUES (v_correction_id, v_row.nocopk, v_row.lot_id, v_row.status, v_corrected, v_row.process_type_mat,
            v_process, v_row.steri_run_id, v_event);
  END LOOP;

  RETURN jsonb_build_object('applied', true, 'duplicate', false, 'correction_id', v_correction_id,
                            'lots_corrected', v_count, 'corrected_status', v_corrected);
END;
$$;

-- Initial configuration (#148). Only unset values are filled; operator
-- configuration is never overwritten. Each value is recorded as a change.
-- All-in-one bags combine grain (Sterilize) with substrate recipes that may be
-- pasteurized alone; the whole bag is sterilized, so the item default resolves
-- the disagreeing component recipes.
WITH seeded AS (
  UPDATE public.recipes r
  SET heat_treatment_default = CASE
    WHEN r.category = 'grain' THEN 'Sterilize'
    WHEN r.category = 'casing' THEN 'Pasteurize'
    WHEN r.category = 'substrate' AND (r.recipe_id ILIKE 'REC-SUB-CVG%' OR r.name ILIKE 'CVG%'
         OR r.name ILIKE '%coco%' OR r.name ILIKE '%coir%') THEN 'Pasteurize'
    WHEN r.category = 'substrate' AND (r.recipe_id ILIKE 'REC-SUB-MM%' OR r.name ILIKE '%masters mix%'
         OR r.name ILIKE '%hardwood%') THEN 'Sterilize'
  END
  WHERE r.heat_treatment_default IS NULL
    AND (r.category IN ('grain', 'casing')
      OR (r.category = 'substrate' AND (r.recipe_id ILIKE 'REC-SUB-CVG%' OR r.name ILIKE 'CVG%'
          OR r.name ILIKE '%coco%' OR r.name ILIKE '%coir%' OR r.recipe_id ILIKE 'REC-SUB-MM%'
          OR r.name ILIKE '%masters mix%' OR r.name ILIKE '%hardwood%')))
  RETURNING r.nocopk, r.recipe_id, r.heat_treatment_default
)
INSERT INTO public.mp_heat_treatment_default_changes
  (entity, entity_nocopk, entity_code, previous_treatment, treatment, operator, reason)
SELECT 'recipe', nocopk, recipe_id, NULL, heat_treatment_default, 'migration 095', 'Initial heat-treatment default (#148)'
FROM seeded;

WITH seeded AS (
  UPDATE public.items i
  SET heat_treatment_default = CASE
    WHEN i.category IN ('grain', 'all_in_one_bag') THEN 'Sterilize'
    WHEN i.category = 'casing' THEN 'Pasteurize'
    WHEN i.category = 'substrate' AND (i.item_id ILIKE 'SUB-CVG%' OR i.name ILIKE '%CVG%'
         OR i.name ILIKE '%coco%') THEN 'Pasteurize'
    WHEN i.category = 'substrate' AND (i.item_id ILIKE 'SUB-HW%' OR i.item_id ILIKE 'SUB-MM%'
         OR i.name ILIKE '%hardwood%' OR i.name ILIKE '%masters mix%') THEN 'Sterilize'
  END
  WHERE i.heat_treatment_default IS NULL
    AND (i.category IN ('grain', 'casing', 'all_in_one_bag')
      OR (i.category = 'substrate' AND (i.item_id ILIKE 'SUB-CVG%' OR i.name ILIKE '%CVG%'
          OR i.name ILIKE '%coco%' OR i.item_id ILIKE 'SUB-HW%' OR i.item_id ILIKE 'SUB-MM%'
          OR i.name ILIKE '%hardwood%' OR i.name ILIKE '%masters mix%')))
  RETURNING i.nocopk, i.item_id, i.heat_treatment_default
)
INSERT INTO public.mp_heat_treatment_default_changes
  (entity, entity_nocopk, entity_code, previous_treatment, treatment, operator, reason)
SELECT 'item', nocopk, item_id, NULL, heat_treatment_default, 'migration 095', 'Initial heat-treatment default (#148)'
FROM seeded;

COMMIT;
