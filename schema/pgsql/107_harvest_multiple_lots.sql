-- 107_harvest_multiple_lots.sql
-- Issue #102: Guarded atomic multiple-lot harvest on the dedicated Harvest page.
-- Preserves the legacy scalar mp_lots_harvest_create_tray_products(...) signature
-- while introducing durable batch harvest records, deterministic conserved weight
-- allocation, authoritative per-lot next-flush derivation, read-only preview, and
-- idempotent atomic multi-lot batch submission.

BEGIN;
SET LOCAL lock_timeout = '10s';
SELECT pg_advisory_xact_lock(520107);

DO $prerequisites$
BEGIN
  IF to_regprocedure('public.mp_lots_harvest_create_tray_products(bigint,bigint,numeric,integer,integer,integer,bigint,text,text,timestamp without time zone,text,bigint,bigint,bigint,bigint)') IS NULL
     OR to_regprocedure('public.mp_events_insert(bigint,bigint,text,timestamp without time zone,text,text,jsonb)') IS NULL
     OR to_regprocedure('public.mp_events_link_lot(bigint,bigint)') IS NULL
     OR to_regprocedure('public.mp_events_link_product(bigint,bigint)') IS NULL
     OR to_regprocedure('public.mp_print_queue_enqueue(text,text,bigint,bigint,bigint,text)') IS NULL
     OR to_regprocedure('public.mp_product_set_storage_location(bigint,bigint)') IS NULL
     OR to_regprocedure('public.mp_reporting_try_jsonb(text)') IS NULL
     OR to_regprocedure('public.mp_reporting_try_numeric(text)') IS NULL
     OR to_regclass('public.lots') IS NULL
     OR to_regclass('public.products') IS NULL
     OR to_regclass('public._m2m_products_lots_origin_lots') IS NULL THEN
    RAISE EXCEPTION '107 requires harvest (009), helpers (005/008) and reporting helpers (036)';
  END IF;
END
$prerequisites$;

CREATE TABLE IF NOT EXISTS public.mp_harvest_batches (
  batch_id bigserial PRIMARY KEY,
  idempotency_key text NOT NULL UNIQUE CHECK (btrim(idempotency_key) <> ''),
  request_fingerprint text NOT NULL,
  strain_id bigint NOT NULL REFERENCES public.strains(nocopk),
  lot_count integer NOT NULL CHECK (lot_count >= 1),
  total_harvest_weight_g numeric NOT NULL CHECK (total_harvest_weight_g > 0),
  allocation_basis text NOT NULL CHECK (allocation_basis IN ('single_measured', 'even_estimated')),
  fresh_tray_count integer NOT NULL DEFAULT 0 CHECK (fresh_tray_count >= 0),
  frozen_tray_count integer NOT NULL DEFAULT 0 CHECK (frozen_tray_count >= 0),
  total_tray_count integer NOT NULL CHECK (
    total_tray_count > 0 AND total_tray_count = fresh_tray_count + frozen_tray_count
  ),
  common_flush_no integer CHECK (common_flush_no IS NULL OR common_flush_no > 0),
  mixed_flushes boolean NOT NULL DEFAULT false,
  fresh_harvest_item_id bigint REFERENCES public.items(nocopk),
  frozen_harvest_item_id bigint REFERENCES public.items(nocopk),
  fresh_storage_location_id bigint REFERENCES public.locations(nocopk),
  frozen_storage_location_id bigint REFERENCES public.locations(nocopk),
  operator text NOT NULL,
  station text NOT NULL DEFAULT 'Harvest',
  harvested_at timestamp without time zone NOT NULL,
  notes text,
  created_at timestamptz NOT NULL DEFAULT now()
);

COMMENT ON TABLE public.mp_harvest_batches IS
  'Issue #102 durable append-only record of single- and multi-lot harvest batches, including idempotency identity and allocation basis (single_measured vs even_estimated).';

CREATE TABLE IF NOT EXISTS public.mp_harvest_batch_lots (
  batch_id bigint NOT NULL REFERENCES public.mp_harvest_batches(batch_id),
  lot_nocopk bigint NOT NULL REFERENCES public.lots(nocopk),
  lot_id text NOT NULL,
  lot_position integer NOT NULL CHECK (lot_position >= 1),
  flush_no integer NOT NULL CHECK (flush_no > 0),
  allocated_weight_g numeric NOT NULL CHECK (allocated_weight_g > 0),
  weight_is_estimated boolean NOT NULL,
  event_id bigint REFERENCES public.events(nocopk),
  PRIMARY KEY (batch_id, lot_nocopk)
);

CREATE INDEX IF NOT EXISTS ix_mp_harvest_batch_lots_lot
  ON public.mp_harvest_batch_lots (lot_nocopk, flush_no DESC);

COMMENT ON TABLE public.mp_harvest_batch_lots IS
  'Issue #102 per-lot provenance for each harvest batch: deterministic sort rank, independent per-lot flush number, allocated weight, estimation flag, and Harvest event link.';

ALTER TABLE public.products
  ADD COLUMN IF NOT EXISTS harvest_batch_id bigint REFERENCES public.mp_harvest_batches(batch_id);

CREATE INDEX IF NOT EXISTS ix_products_harvest_batch_id
  ON public.products (harvest_batch_id)
  WHERE harvest_batch_id IS NOT NULL;

COMMENT ON COLUMN public.products.harvest_batch_id IS
  'Optional link to public.mp_harvest_batches for tray products created by mp_lots_harvest_create_tray_products_batch.';

CREATE OR REPLACE FUNCTION public.mp_harvest_batch_append_only()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, public, pg_temp
AS $$
BEGIN
  RAISE EXCEPTION '% is append-only harvest provenance history', TG_TABLE_NAME;
END;
$$;

DROP TRIGGER IF EXISTS mp_harvest_batch_append_only ON public.mp_harvest_batches;
CREATE TRIGGER mp_harvest_batch_append_only
  BEFORE UPDATE OR DELETE ON public.mp_harvest_batches
  FOR EACH ROW EXECUTE FUNCTION public.mp_harvest_batch_append_only();

DROP TRIGGER IF EXISTS mp_harvest_batch_append_only ON public.mp_harvest_batch_lots;
CREATE TRIGGER mp_harvest_batch_append_only
  BEFORE UPDATE OR DELETE ON public.mp_harvest_batch_lots
  FOR EACH ROW EXECUTE FUNCTION public.mp_harvest_batch_append_only();

-- Deterministic conserved weight splitter.
-- Splits p_total_weight_g into p_parts strictly positive values whose sum equals
-- p_total_weight_g exactly at supported gram precision (0.01 g by default, or
-- up to 0.0001 g when the input itself carries 3-4 decimal places).
-- Any remainder minimal units are assigned deterministically to the earliest
-- sorted positions (1..remainder).
CREATE OR REPLACE FUNCTION public.mp_lots_harvest_allocate_weights(
  p_total_weight_g numeric,
  p_parts integer
)
RETURNS numeric[]
LANGUAGE plpgsql
IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
  v_clean numeric;
  v_scale integer;
  v_factor numeric;
  v_total_units numeric;
  v_base_units numeric;
  v_remainder integer;
  v_result numeric[] := ARRAY[]::numeric[];
  v_idx integer;
  v_part_units numeric;
BEGIN
  IF p_total_weight_g IS NULL OR p_total_weight_g <= 0 THEN
    RAISE EXCEPTION 'Harvest weight must be > 0';
  END IF;
  IF p_parts IS NULL OR p_parts < 1 THEN
    RAISE EXCEPTION 'Allocation part count must be >= 1';
  END IF;

  v_clean := trim_scale(p_total_weight_g);
  v_scale := GREATEST(2, scale(v_clean));
  IF v_scale > 4 THEN
    RAISE EXCEPTION 'Harvest weight precision cannot exceed 4 decimal places: %', p_total_weight_g;
  END IF;

  v_factor := power(10::numeric, v_scale);
  v_total_units := round(v_clean * v_factor);
  v_base_units := floor(v_total_units / p_parts);
  v_remainder := (v_total_units - (v_base_units * p_parts))::integer;

  IF v_base_units <= 0 THEN
    RAISE EXCEPTION 'Harvest weight % g is too small to allocate across % part(s) at % g precision',
      p_total_weight_g, p_parts, round(1::numeric / v_factor, v_scale);
  END IF;

  FOR v_idx IN 1..p_parts LOOP
    v_part_units := v_base_units + CASE WHEN v_idx <= v_remainder THEN 1 ELSE 0 END;
    v_result := array_append(v_result, round(v_part_units / v_factor, v_scale));
  END LOOP;

  RETURN v_result;
END;
$$;

-- Authoritative per-lot next flush derivation.
-- Reads per-lot harvest batch records, per-lot Harvest events, single-origin
-- legacy tray products (explicitly excluding shared multi-origin trays so one
-- block's flush history can never bleed onto another), and lots.flush_no.
CREATE OR REPLACE FUNCTION public.mp_lot_next_harvest_flush_no(p_lot_id bigint)
RETURNS integer
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_lot_flush numeric;
  v_batch_max integer;
  v_event_max integer;
  v_single_product_max integer;
  v_lot_col_max integer;
BEGIN
  IF p_lot_id IS NULL THEN
    RETURN NULL;
  END IF;

  SELECT l.flush_no
  INTO v_lot_flush
  FROM public.lots l
  WHERE l.nocopk = p_lot_id;

  IF NOT FOUND THEN
    RETURN NULL;
  END IF;

  SELECT COALESCE(max(bl.flush_no), 0)
  INTO v_batch_max
  FROM public.mp_harvest_batch_lots bl
  WHERE bl.lot_nocopk = p_lot_id
    AND bl.flush_no > 0;

  SELECT COALESCE(max(parsed.flush_num::integer), 0)
  INTO v_event_max
  FROM (
    SELECT public.mp_reporting_try_numeric(
      public.mp_reporting_try_jsonb(e.fields_json) ->> 'flush_no'
    ) AS flush_num
    FROM public.events e
    WHERE e.lot_id = p_lot_id
      AND lower(COALESCE(e.type, '')) = 'harvest'
  ) parsed
  WHERE parsed.flush_num IS NOT NULL
    AND parsed.flush_num > 0
    AND parsed.flush_num = trunc(parsed.flush_num);

  SELECT COALESCE(max(p.harvest_flush_no::integer), 0)
  INTO v_single_product_max
  FROM public.products p
  JOIN public._m2m_products_lots_origin_lots m
    ON m.products_id = p.nocopk
  WHERE m.lots_id = p_lot_id
    AND p.harvest_flush_no IS NOT NULL
    AND p.harvest_flush_no > 0
    AND p.harvest_flush_no = trunc(p.harvest_flush_no)
    AND NOT EXISTS (
      SELECT 1
      FROM public._m2m_products_lots_origin_lots m_other
      WHERE m_other.products_id = p.nocopk
        AND m_other.lots_id <> p_lot_id
    );

  v_lot_col_max := CASE
    WHEN v_lot_flush IS NOT NULL AND v_lot_flush > 0 AND v_lot_flush = trunc(v_lot_flush)
      THEN v_lot_flush::integer
    ELSE 0
  END;

  RETURN GREATEST(v_batch_max, v_event_max, v_single_product_max, v_lot_col_max, 0) + 1;
END;
$$;

-- Read-only authoritative preview of a single- or multi-lot harvest selection.
CREATE OR REPLACE FUNCTION public.mp_lots_harvest_preview(
  p_block_lot_ids bigint[],
  p_harvest_weight_g numeric DEFAULT NULL,
  p_fresh_tray_count integer DEFAULT 0,
  p_frozen_tray_count integer DEFAULT 0
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_raw_count integer;
  v_lot_nocopks bigint[];
  v_found_count integer;
  v_strain_ids bigint[];
  v_strain_id bigint;
  v_species_strain text;
  v_lot_count integer;
  v_fresh_count integer := COALESCE(p_fresh_tray_count, 0);
  v_frozen_count integer := COALESCE(p_frozen_tray_count, 0);
  v_total_trays integer;
  v_lot_weights numeric[] := NULL;
  v_tray_weights numeric[] := NULL;
  v_lots_json jsonb := '[]'::jsonb;
  v_expected_flushes jsonb := '{}'::jsonb;
  v_error text := NULL;
  v_flushes integer[] := ARRAY[]::integer[];
  v_distinct_flush_count integer := 0;
  v_common_flush_no integer := NULL;
  v_mixed_flushes boolean := false;
  v_idx integer := 0;
  v_rec record;
  v_norm_cat text;
  v_norm_status text;
  v_is_terminal boolean;
  v_eligible boolean;
  v_reason text;
  v_next_flush integer;
  v_alloc numeric;
BEGIN
  IF p_block_lot_ids IS NULL OR cardinality(p_block_lot_ids) = 0 THEN
    RETURN jsonb_build_object(
      'ok', false,
      'error', 'Select one or more currently fruiting blocks of the same strain to harvest.',
      'lot_count', 0,
      'lots', '[]'::jsonb,
      'expected_flushes', '{}'::jsonb
    );
  END IF;

  v_raw_count := cardinality(p_block_lot_ids);
  IF EXISTS (SELECT 1 FROM unnest(p_block_lot_ids) u(id) WHERE u.id IS NULL OR u.id <= 0) THEN
    RETURN jsonb_build_object(
      'ok', false,
      'error', 'Harvest lot selection contains an invalid lot identifier.',
      'lot_count', 0,
      'lots', '[]'::jsonb,
      'expected_flushes', '{}'::jsonb
    );
  END IF;

  SELECT COALESCE(array_agg(DISTINCT u.id ORDER BY u.id), ARRAY[]::bigint[])
  INTO v_lot_nocopks
  FROM unnest(p_block_lot_ids) u(id);

  IF cardinality(v_lot_nocopks) <> v_raw_count THEN
    RETURN jsonb_build_object(
      'ok', false,
      'error', 'Duplicate lot IDs are not permitted in a harvest batch.',
      'lot_count', cardinality(v_lot_nocopks),
      'lots', '[]'::jsonb,
      'expected_flushes', '{}'::jsonb
    );
  END IF;

  v_lot_count := cardinality(v_lot_nocopks);

  SELECT count(*) INTO v_found_count
  FROM public.lots l
  WHERE l.nocopk = ANY(v_lot_nocopks);

  IF v_found_count <> v_lot_count THEN
    v_error := 'One or more selected lots could not be found.';
  END IF;

  IF p_harvest_weight_g IS NOT NULL AND p_harvest_weight_g > 0 THEN
    BEGIN
      v_lot_weights := public.mp_lots_harvest_allocate_weights(p_harvest_weight_g, v_lot_count);
    EXCEPTION WHEN OTHERS THEN
      v_error := COALESCE(v_error, SQLERRM);
    END;
  END IF;

  v_total_trays := GREATEST(v_fresh_count, 0) + GREATEST(v_frozen_count, 0);
  IF p_harvest_weight_g IS NOT NULL AND p_harvest_weight_g > 0 AND v_total_trays > 0 THEN
    BEGIN
      v_tray_weights := public.mp_lots_harvest_allocate_weights(p_harvest_weight_g, v_total_trays);
    EXCEPTION WHEN OTHERS THEN
      v_error := COALESCE(v_error, SQLERRM);
    END;
  END IF;

  v_strain_ids := ARRAY[]::bigint[];

  FOR v_rec IN
    SELECT
      l.nocopk,
      COALESCE(NULLIF(btrim(l.lot_id), ''), l.nocopk::text) AS lot_id,
      l.item_name_mat,
      l.item_category_mat,
      l.status,
      l.retired_at,
      l.strain_id,
      COALESCE(NULLIF(btrim(l.strain_species_strain_mat), ''), s.species_strain) AS species_strain,
      l.flush_no AS current_flush_no
    FROM public.lots l
    LEFT JOIN public.strains s ON s.nocopk = l.strain_id
    WHERE l.nocopk = ANY(v_lot_nocopks)
    ORDER BY l.nocopk ASC
  LOOP
    v_idx := v_idx + 1;
    v_norm_cat := regexp_replace(lower(COALESCE(v_rec.item_category_mat, '')), '[^a-z0-9]', '', 'g');
    v_norm_status := regexp_replace(lower(COALESCE(v_rec.status, '')), '[^a-z0-9]', '', 'g');
    v_is_terminal := v_rec.retired_at IS NOT NULL
      OR v_norm_status IN ('retired', 'consumed', 'contaminated', 'compost', 'composted', 'compose', 'expired', 'destroyed', 'inviable');

    v_eligible := true;
    v_reason := NULL;

    IF v_norm_cat NOT IN ('fruitingblock', 'cordycepssubstrate', 'allinonebag') THEN
      v_eligible := false;
      v_reason := format('%s has category %s; expected fruiting_block, cordyceps_substrate, or all_in_one_bag.',
        v_rec.lot_id, COALESCE(NULLIF(v_rec.item_category_mat, ''), '(blank)'));
    ELSIF v_is_terminal THEN
      v_eligible := false;
      v_reason := format('%s is terminal/unavailable (%s) and cannot be harvested.',
        v_rec.lot_id, COALESCE(NULLIF(v_rec.status, ''), 'retired'));
    ELSIF v_norm_status <> 'fruiting' THEN
      v_eligible := false;
      v_reason := format('%s has status %s; only currently Fruiting lots are eligible for harvest.',
        v_rec.lot_id, COALESCE(NULLIF(v_rec.status, ''), '(blank)'));
    ELSIF v_rec.strain_id IS NULL THEN
      v_eligible := false;
      v_reason := format('%s is missing a canonical strain and cannot be harvested.', v_rec.lot_id);
    END IF;

    IF NOT v_eligible AND v_error IS NULL THEN
      v_error := v_reason;
    END IF;

    IF v_rec.strain_id IS NOT NULL AND NOT (v_rec.strain_id = ANY(v_strain_ids)) THEN
      v_strain_ids := array_append(v_strain_ids, v_rec.strain_id);
    END IF;

    IF v_species_strain IS NULL AND v_rec.species_strain IS NOT NULL THEN
      v_species_strain := v_rec.species_strain;
    END IF;

    v_next_flush := public.mp_lot_next_harvest_flush_no(v_rec.nocopk);
    v_flushes := array_append(v_flushes, v_next_flush);
    v_expected_flushes := v_expected_flushes || jsonb_build_object(v_rec.nocopk::text, v_next_flush);
    v_alloc := CASE WHEN v_lot_weights IS NOT NULL THEN v_lot_weights[v_idx] ELSE NULL END;

    v_lots_json := v_lots_json || jsonb_build_array(jsonb_build_object(
      'lot_nocopk', v_rec.nocopk,
      'lot_id', v_rec.lot_id,
      'lot_position', v_idx,
      'item_name', v_rec.item_name_mat,
      'item_category', v_rec.item_category_mat,
      'status', v_rec.status,
      'strain_id', v_rec.strain_id,
      'species_strain', v_rec.species_strain,
      'current_flush_no', v_rec.current_flush_no,
      'next_flush_no', v_next_flush,
      'allocated_weight_g', v_alloc,
      'weight_is_estimated', (v_lot_count > 1),
      'eligible', v_eligible,
      'reason', v_reason
    ));
  END LOOP;

  IF cardinality(v_strain_ids) > 1 THEN
    v_error := COALESCE(v_error, 'Mixed strains are not permitted; select currently fruiting blocks of one canonical strain.');
  ELSIF cardinality(v_strain_ids) = 1 THEN
    v_strain_id := v_strain_ids[1];
  END IF;

  SELECT count(DISTINCT f) INTO v_distinct_flush_count
  FROM unnest(v_flushes) f
  WHERE f IS NOT NULL;

  IF v_distinct_flush_count = 1 THEN
    v_common_flush_no := v_flushes[1];
    v_mixed_flushes := false;
  ELSIF v_distinct_flush_count > 1 THEN
    v_common_flush_no := NULL;
    v_mixed_flushes := true;
  END IF;

  RETURN jsonb_build_object(
    'ok', (v_error IS NULL),
    'error', v_error,
    'lot_count', v_lot_count,
    'strain_id', v_strain_id,
    'species_strain', v_species_strain,
    'allocation_basis', CASE WHEN v_lot_count = 1 THEN 'single_measured' ELSE 'even_estimated' END,
    'weight_is_estimated', (v_lot_count > 1),
    'common_flush_no', v_common_flush_no,
    'mixed_flushes', v_mixed_flushes,
    'expected_flushes', v_expected_flushes,
    'tray_weights_g', COALESCE(to_jsonb(v_tray_weights), '[]'::jsonb),
    'lots', v_lots_json
  );
END;
$$;

-- Guarded atomic single- or multi-lot harvest operation.
CREATE OR REPLACE FUNCTION public.mp_lots_harvest_create_tray_products_batch(
  p_payload jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_payload jsonb := COALESCE(p_payload, '{}'::jsonb);
  v_raw_lot_ids bigint[] := ARRAY[]::bigint[];
  v_lot_nocopks bigint[];
  v_lot_count integer;
  v_weight_g numeric;
  v_fresh_count_num numeric;
  v_frozen_count_num numeric;
  v_fresh_count integer;
  v_frozen_count integer;
  v_total_count integer;
  v_req_fresh_item_id bigint;
  v_req_frozen_item_id bigint;
  v_req_fresh_loc_id bigint;
  v_req_frozen_loc_id bigint;
  v_fresh_item_id bigint;
  v_frozen_item_id bigint;
  v_fresh_item record;
  v_frozen_item record;
  v_fresh_loc record;
  v_frozen_loc record;
  v_fresh_loc_id bigint;
  v_frozen_loc_id bigint;
  v_operator text;
  v_station text;
  v_ts timestamp without time zone;
  v_notes text;
  v_idempotency_key text;
  v_expected_flushes jsonb;
  v_request_fingerprint text;
  v_existing record;
  v_existing_prod_nocopks bigint[];
  v_existing_prod_ids text[];
  v_existing_lots jsonb;
  v_found_count integer;
  v_strain_id bigint;
  v_distinct_strains integer;
  v_common_process_type text;
  v_lot_business_ids text[] := ARRAY[]::text[];
  v_origin_lot_ids_json text;
  v_lot_flushes integer[] := ARRAY[]::integer[];
  v_distinct_flushes integer;
  v_common_flush_no integer := NULL;
  v_mixed_flushes boolean := false;
  v_lot_weights numeric[];
  v_tray_weights numeric[];
  v_allocation_basis text;
  v_batch_id bigint;
  v_created_id bigint;
  v_created_product_nocopks bigint[] := ARRAY[]::bigint[];
  v_created_product_ids text[] := ARRAY[]::text[];
  v_item_name text;
  v_item_category text;
  v_loc_id bigint;
  v_tray_weight_g numeric;
  v_idx integer;
  v_lot_id_item bigint;
  v_event_id bigint;
  v_product_id bigint;
  v_rec record;
  v_norm_cat text;
  v_norm_status text;
  v_is_terminal boolean;
  v_next_flush integer;
  v_expected_flush_text text;
  v_expected_flush integer;
  v_result_lots jsonb := '[]'::jsonb;
  v_elem jsonb;
  v_parsed_id bigint;
BEGIN
  IF jsonb_typeof(v_payload) <> 'object' THEN
    RAISE EXCEPTION 'Harvest batch payload must be a JSON object';
  END IF;

  IF jsonb_typeof(v_payload -> 'lot_ids') <> 'array' OR jsonb_array_length(v_payload -> 'lot_ids') = 0 THEN
    RAISE EXCEPTION 'At least one fruiting lot ID is required';
  END IF;

  FOR v_elem IN SELECT value FROM jsonb_array_elements(v_payload -> 'lot_ids') LOOP
    IF jsonb_typeof(v_elem) NOT IN ('number', 'string') THEN
      RAISE EXCEPTION 'Invalid lot ID in harvest batch selection';
    END IF;
    BEGIN
      v_parsed_id := btrim(v_elem #>> '{}')::bigint;
    EXCEPTION WHEN OTHERS THEN
      RAISE EXCEPTION 'Invalid lot ID in harvest batch selection: %', v_elem;
    END;
    IF v_parsed_id IS NULL OR v_parsed_id <= 0 THEN
      RAISE EXCEPTION 'Invalid lot ID in harvest batch selection: %', v_elem;
    END IF;
    v_raw_lot_ids := array_append(v_raw_lot_ids, v_parsed_id);
  END LOOP;

  SELECT COALESCE(array_agg(DISTINCT u.id ORDER BY u.id), ARRAY[]::bigint[])
  INTO v_lot_nocopks
  FROM unnest(v_raw_lot_ids) u(id);

  IF cardinality(v_lot_nocopks) <> cardinality(v_raw_lot_ids) THEN
    RAISE EXCEPTION 'Duplicate lot IDs are not permitted in a harvest batch';
  END IF;
  v_lot_count := cardinality(v_lot_nocopks);

  BEGIN
    v_weight_g := NULLIF(btrim(COALESCE(v_payload ->> 'harvest_weight_g', '')), '')::numeric;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Harvest weight must be a valid positive number';
  END;
  IF v_weight_g IS NULL OR v_weight_g <= 0 THEN
    RAISE EXCEPTION 'Harvest weight must be > 0';
  END IF;

  BEGIN
    v_fresh_count_num := COALESCE(NULLIF(btrim(COALESCE(v_payload ->> 'fresh_tray_count', '')), '')::numeric, 0);
    v_frozen_count_num := COALESCE(NULLIF(btrim(COALESCE(v_payload ->> 'frozen_tray_count', '')), '')::numeric, 0);
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Tray counts must be whole non-negative numbers';
  END;

  IF v_fresh_count_num < 0 OR v_fresh_count_num <> trunc(v_fresh_count_num) THEN
    RAISE EXCEPTION 'Fresh tray count must be a non-negative whole number';
  END IF;
  IF v_frozen_count_num < 0 OR v_frozen_count_num <> trunc(v_frozen_count_num) THEN
    RAISE EXCEPTION 'Freezer tray count must be a non-negative whole number';
  END IF;

  v_fresh_count := v_fresh_count_num::integer;
  v_frozen_count := v_frozen_count_num::integer;
  v_total_count := v_fresh_count + v_frozen_count;
  IF v_total_count <= 0 THEN
    RAISE EXCEPTION 'At least one fresh or freezer tray is required';
  END IF;

  v_req_fresh_item_id := NULLIF(btrim(COALESCE(v_payload ->> 'fresh_harvest_item_id', '')), '')::bigint;
  v_req_frozen_item_id := NULLIF(btrim(COALESCE(v_payload ->> 'frozen_harvest_item_id', '')), '')::bigint;
  v_req_fresh_loc_id := NULLIF(btrim(COALESCE(v_payload ->> 'fresh_storage_location_id', '')), '')::bigint;
  v_req_frozen_loc_id := NULLIF(btrim(COALESCE(v_payload ->> 'frozen_storage_location_id', '')), '')::bigint;

  v_operator := COALESCE(NULLIF(btrim(COALESCE(v_payload ->> 'operator', '')), ''), 'system');
  v_station := COALESCE(NULLIF(btrim(COALESCE(v_payload ->> 'station', '')), ''), 'Harvest');
  v_ts := COALESCE(
    NULLIF(btrim(COALESCE(v_payload ->> 'timestamp', '')), '')::timestamp without time zone,
    now()::timestamp without time zone
  );
  v_notes := NULLIF(btrim(COALESCE(v_payload ->> 'notes', '')), '');
  v_idempotency_key := COALESCE(
    NULLIF(btrim(COALESCE(v_payload ->> 'idempotency_key', '')), ''),
    gen_random_uuid()::text
  );

  v_expected_flushes := v_payload -> 'expected_flushes';
  IF v_expected_flushes IS NOT NULL AND jsonb_typeof(v_expected_flushes) = 'null' THEN
    v_expected_flushes := NULL;
  END IF;
  IF v_expected_flushes IS NOT NULL AND jsonb_typeof(v_expected_flushes) <> 'object' THEN
    RAISE EXCEPTION 'expected_flushes must be a JSON object mapping lot IDs to flush numbers';
  END IF;

  -- Resolve and validate fresh/freezer items.
  IF v_fresh_count > 0 THEN
    v_fresh_item_id := COALESCE(
      v_req_fresh_item_id,
      (
        SELECT i.nocopk
        FROM public.items i
        WHERE i.category = 'fresh_tray'
          AND COALESCE(i.active, true)
        ORDER BY i.nocopk
        LIMIT 1
      )
    );
    SELECT * INTO v_fresh_item FROM public.items WHERE nocopk = v_fresh_item_id;
    IF NOT FOUND OR NOT COALESCE(v_fresh_item.active, true) OR COALESCE(v_fresh_item.category, '') <> 'fresh_tray' THEN
      RAISE EXCEPTION 'Active fresh_tray item is required when fresh_tray_count > 0';
    END IF;
  END IF;

  IF v_frozen_count > 0 THEN
    v_frozen_item_id := COALESCE(
      v_req_frozen_item_id,
      (
        SELECT i.nocopk
        FROM public.items i
        WHERE i.category = 'freezer_tray'
          AND COALESCE(i.active, true)
        ORDER BY i.nocopk
        LIMIT 1
      )
    );
    SELECT * INTO v_frozen_item FROM public.items WHERE nocopk = v_frozen_item_id;
    IF NOT FOUND OR NOT COALESCE(v_frozen_item.active, true) OR COALESCE(v_frozen_item.category, '') <> 'freezer_tray' THEN
      RAISE EXCEPTION 'Active freezer_tray item is required when frozen_tray_count > 0';
    END IF;
  END IF;

  -- Resolve and validate destinations.
  IF v_fresh_count > 0 THEN
    v_fresh_loc_id := COALESCE(
      v_req_fresh_loc_id,
      (
        SELECT nocopk
        FROM public.locations
        WHERE COALESCE(active, false)
          AND (name ILIKE '%Fulfillment%' OR lower(btrim(name)) IN ('products storage', 'product storage', 'product-ready', 'product ready'))
        ORDER BY CASE WHEN name ILIKE '%Fulfillment%' THEN 0 ELSE 1 END, nocopk
        LIMIT 1
      )
    );
    IF v_fresh_loc_id IS NULL THEN
      RAISE EXCEPTION 'Fresh tray storage location is required when fresh_tray_count > 0';
    END IF;
    SELECT * INTO v_fresh_loc FROM public.locations WHERE nocopk = v_fresh_loc_id;
    IF NOT FOUND OR NOT COALESCE(v_fresh_loc.active, false) THEN
      RAISE EXCEPTION 'Fresh tray storage location is missing or inactive: %', v_fresh_loc_id;
    END IF;
    IF lower(COALESCE(v_fresh_loc.name, '')) ~ '(shipped|shipping|expired|compost|consumed|retired|freeze|freezer|frozen|lab|dark room)' THEN
      RAISE EXCEPTION 'Invalid destination for fresh harvest trays: %', v_fresh_loc.name;
    END IF;
  END IF;

  IF v_frozen_count > 0 THEN
    v_frozen_loc_id := COALESCE(
      v_req_frozen_loc_id,
      (
        SELECT nocopk
        FROM public.locations
        WHERE COALESCE(active, false)
          AND (name ILIKE '%Freezer%' OR name ILIKE '%Frozen%' OR name ILIKE '%Freeze%')
        ORDER BY CASE WHEN lower(btrim(name)) = 'freezer' THEN 0 ELSE 1 END, nocopk
        LIMIT 1
      )
    );
    IF v_frozen_loc_id IS NULL THEN
      RAISE EXCEPTION 'Freezer tray storage location is required when frozen_tray_count > 0';
    END IF;
    SELECT * INTO v_frozen_loc FROM public.locations WHERE nocopk = v_frozen_loc_id;
    IF NOT FOUND OR NOT COALESCE(v_frozen_loc.active, false) THEN
      RAISE EXCEPTION 'Freezer tray storage location is missing or inactive: %', v_frozen_loc_id;
    END IF;
    IF lower(COALESCE(v_frozen_loc.name, '')) ~ '(shipped|shipping|expired|compost|consumed|retired|fulfillment|products storage|product storage|product-ready|product ready|lab|dark room)'
       OR lower(COALESCE(v_frozen_loc.name, '')) !~ '(freeze|freezer|frozen)' THEN
      RAISE EXCEPTION 'Invalid destination for freezer harvest trays: %', v_frozen_loc.name;
    END IF;
  END IF;

  -- Pre-validate weight splits before touching durable state.
  v_lot_weights := public.mp_lots_harvest_allocate_weights(v_weight_g, v_lot_count);
  v_tray_weights := public.mp_lots_harvest_allocate_weights(v_weight_g, v_total_count);

  v_request_fingerprint := md5(jsonb_build_object(
    'lot_ids', v_lot_nocopks,
    'harvest_weight_g', trim_scale(v_weight_g)::text,
    'fresh_tray_count', v_fresh_count,
    'frozen_tray_count', v_frozen_count,
    'fresh_harvest_item_id', v_fresh_item_id,
    'frozen_harvest_item_id', v_frozen_item_id,
    'fresh_storage_location_id', v_fresh_loc_id,
    'frozen_storage_location_id', v_frozen_loc_id,
    'notes', COALESCE(v_notes, '')
  )::text);

  -- Serialize retries sharing the same idempotency_key.
  PERFORM pg_advisory_xact_lock(hashtext('mp_harvest_batch:' || v_idempotency_key));

  SELECT *
  INTO v_existing
  FROM public.mp_harvest_batches b
  WHERE b.idempotency_key = v_idempotency_key;

  IF FOUND THEN
    IF v_existing.request_fingerprint <> v_request_fingerprint THEN
      RAISE EXCEPTION 'Idempotency key % was already used for a different harvest request', v_idempotency_key;
    END IF;

    SELECT
      COALESCE(array_agg(p.nocopk ORDER BY p.nocopk), ARRAY[]::bigint[]),
      COALESCE(array_agg(COALESCE(NULLIF(btrim(p.product_id), ''), p.nocopk::text) ORDER BY p.nocopk), ARRAY[]::text[])
    INTO v_existing_prod_nocopks, v_existing_prod_ids
    FROM public.products p
    WHERE p.harvest_batch_id = v_existing.batch_id;

    SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'lot_nocopk', bl.lot_nocopk,
      'lot_id', bl.lot_id,
      'lot_position', bl.lot_position,
      'flush_no', bl.flush_no,
      'allocated_weight_g', bl.allocated_weight_g,
      'weight_is_estimated', bl.weight_is_estimated,
      'event_id', bl.event_id
    ) ORDER BY bl.lot_position), '[]'::jsonb)
    INTO v_existing_lots
    FROM public.mp_harvest_batch_lots bl
    WHERE bl.batch_id = v_existing.batch_id;

    RETURN jsonb_build_object(
      'batch_id', v_existing.batch_id,
      'idempotency_key', v_existing.idempotency_key,
      'replayed', true,
      'created_count', cardinality(v_existing_prod_nocopks),
      'created_product_nocopks', to_jsonb(v_existing_prod_nocopks),
      'created_product_ids', to_jsonb(v_existing_prod_ids),
      'lot_count', v_existing.lot_count,
      'total_harvest_weight_g', v_existing.total_harvest_weight_g,
      'allocation_basis', v_existing.allocation_basis,
      'weight_is_estimated', (v_existing.lot_count > 1),
      'common_flush_no', v_existing.common_flush_no,
      'mixed_flushes', v_existing.mixed_flushes,
      'fresh_tray_count', v_existing.fresh_tray_count,
      'frozen_tray_count', v_existing.frozen_tray_count,
      'lots', v_existing_lots
    );
  END IF;

  -- Lock all selected source lots in deterministic nocopk ASC order.
  PERFORM 1
  FROM public.lots l
  WHERE l.nocopk = ANY(v_lot_nocopks)
  ORDER BY l.nocopk ASC
  FOR UPDATE;

  SELECT
    count(*),
    count(DISTINCT l.strain_id),
    min(l.strain_id),
    CASE WHEN count(DISTINCT NULLIF(btrim(l.process_type_mat), '')) = 1
      THEN min(NULLIF(btrim(l.process_type_mat), ''))
      ELSE NULL
    END
  INTO v_found_count, v_distinct_strains, v_strain_id, v_common_process_type
  FROM public.lots l
  WHERE l.nocopk = ANY(v_lot_nocopks);

  IF v_found_count <> v_lot_count THEN
    RAISE EXCEPTION 'One or more selected source lots were not found';
  END IF;

  -- Revalidate every locked lot's category, fruiting status, non-terminal state,
  -- canonical strain, and (when supplied) previewed expected flush number.
  FOR v_rec IN
    SELECT
      l.nocopk,
      COALESCE(NULLIF(btrim(l.lot_id), ''), l.nocopk::text) AS lot_id,
      l.item_category_mat,
      l.status,
      l.retired_at,
      l.strain_id
    FROM public.lots l
    WHERE l.nocopk = ANY(v_lot_nocopks)
    ORDER BY l.nocopk ASC
  LOOP
    v_norm_cat := regexp_replace(lower(COALESCE(v_rec.item_category_mat, '')), '[^a-z0-9]', '', 'g');
    v_norm_status := regexp_replace(lower(COALESCE(v_rec.status, '')), '[^a-z0-9]', '', 'g');
    v_is_terminal := v_rec.retired_at IS NOT NULL
      OR v_norm_status IN ('retired', 'consumed', 'contaminated', 'compost', 'composted', 'compose', 'expired', 'destroyed', 'inviable');

    IF v_norm_cat NOT IN ('fruitingblock', 'cordycepssubstrate', 'allinonebag') THEN
      RAISE EXCEPTION 'Source lot % must be fruiting_block, cordyceps_substrate, or all_in_one_bag, got %',
        v_rec.lot_id, COALESCE(v_rec.item_category_mat, '(blank)');
    END IF;
    IF v_is_terminal THEN
      RAISE EXCEPTION 'Source lot % is terminal/unavailable (%) and cannot be harvested',
        v_rec.lot_id, COALESCE(v_rec.status, 'retired');
    END IF;
    IF v_norm_status <> 'fruiting' THEN
      RAISE EXCEPTION 'Source lot % must be currently Fruiting to harvest, got %',
        v_rec.lot_id, COALESCE(v_rec.status, '(blank)');
    END IF;
    IF v_rec.strain_id IS NULL THEN
      RAISE EXCEPTION 'Source lot % is missing a canonical strain', v_rec.lot_id;
    END IF;

    v_next_flush := public.mp_lot_next_harvest_flush_no(v_rec.nocopk);

    IF v_expected_flushes IS NOT NULL THEN
      v_expected_flush_text := v_expected_flushes ->> v_rec.nocopk::text;
      IF v_expected_flush_text IS NULL THEN
        RAISE EXCEPTION 'Stale harvest selection: lot % was not in the reviewed preview. Refresh and review before submitting.',
          v_rec.lot_id;
      END IF;
      BEGIN
        v_expected_flush := btrim(v_expected_flush_text)::integer;
      EXCEPTION WHEN OTHERS THEN
        RAISE EXCEPTION 'Invalid expected flush number for lot %', v_rec.lot_id;
      END;
      IF v_expected_flush <> v_next_flush THEN
        RAISE EXCEPTION 'Stale harvest selection: lot % is now on flush % (previewed flush %). Refresh and review before submitting.',
          v_rec.lot_id, v_next_flush, v_expected_flush;
      END IF;
    END IF;

    v_lot_business_ids := array_append(v_lot_business_ids, v_rec.lot_id);
    v_lot_flushes := array_append(v_lot_flushes, v_next_flush);
  END LOOP;

  IF v_expected_flushes IS NOT NULL THEN
    IF (SELECT count(*) FROM jsonb_object_keys(v_expected_flushes)) <> v_lot_count THEN
      RAISE EXCEPTION 'Stale harvest selection: preview lot count does not match submitted lot selection.';
    END IF;
  END IF;

  IF v_distinct_strains <> 1 OR v_strain_id IS NULL THEN
    RAISE EXCEPTION 'Mixed strains are not permitted; all selected fruiting lots must share one canonical strain';
  END IF;

  SELECT count(DISTINCT f) INTO v_distinct_flushes
  FROM unnest(v_lot_flushes) f;

  IF v_distinct_flushes = 1 THEN
    v_common_flush_no := v_lot_flushes[1];
    v_mixed_flushes := false;
  ELSE
    v_common_flush_no := NULL;
    v_mixed_flushes := true;
  END IF;

  v_allocation_basis := CASE WHEN v_lot_count = 1 THEN 'single_measured' ELSE 'even_estimated' END;
  v_origin_lot_ids_json := to_jsonb(v_lot_business_ids)::text;

  INSERT INTO public.mp_harvest_batches (
    idempotency_key,
    request_fingerprint,
    strain_id,
    lot_count,
    total_harvest_weight_g,
    allocation_basis,
    fresh_tray_count,
    frozen_tray_count,
    total_tray_count,
    common_flush_no,
    mixed_flushes,
    fresh_harvest_item_id,
    frozen_harvest_item_id,
    fresh_storage_location_id,
    frozen_storage_location_id,
    operator,
    station,
    harvested_at,
    notes
  )
  VALUES (
    v_idempotency_key,
    v_request_fingerprint,
    v_strain_id,
    v_lot_count,
    v_weight_g,
    v_allocation_basis,
    v_fresh_count,
    v_frozen_count,
    v_total_count,
    v_common_flush_no,
    v_mixed_flushes,
    CASE WHEN v_fresh_count > 0 THEN v_fresh_item_id ELSE NULL END,
    CASE WHEN v_frozen_count > 0 THEN v_frozen_item_id ELSE NULL END,
    CASE WHEN v_fresh_count > 0 THEN v_fresh_loc_id ELSE NULL END,
    CASE WHEN v_frozen_count > 0 THEN v_frozen_loc_id ELSE NULL END,
    v_operator,
    v_station,
    v_ts,
    v_notes
  )
  RETURNING batch_id INTO v_batch_id;

  -- Create exactly total_tray_count physical tray products (never multiplied by lot_count).
  FOR v_idx IN 1..v_total_count LOOP
    IF v_idx <= v_fresh_count THEN
      v_item_name := v_fresh_item.name;
      v_item_category := v_fresh_item.category;
      v_loc_id := v_fresh_loc_id;
    ELSE
      v_item_name := v_frozen_item.name;
      v_item_category := v_frozen_item.category;
      v_loc_id := v_frozen_loc_id;
    END IF;
    v_tray_weight_g := v_tray_weights[v_idx];

    INSERT INTO public.products (
      item_id,
      strain_id,
      name_mat,
      item_category_mat,
      net_weight_g,
      net_weight_oz,
      pack_date,
      origin_lot_ids_json,
      process_type_mat,
      tray_state,
      storage_location_id,
      harvest_flush_no,
      harvest_weight_g,
      harvested_at,
      harvest_batch_id,
      notes
    )
    VALUES (
      CASE WHEN v_item_category = 'fresh_tray' THEN v_fresh_item_id ELSE v_frozen_item_id END,
      v_strain_id,
      v_item_name,
      v_item_category,
      v_tray_weight_g,
      v_tray_weight_g / 28.349523125,
      v_ts::date,
      v_origin_lot_ids_json,
      v_common_process_type,
      v_item_category,
      v_loc_id,
      v_common_flush_no,
      v_tray_weight_g,
      v_ts,
      v_batch_id,
      v_notes
    )
    RETURNING nocopk INTO v_created_id;

    v_created_product_nocopks := array_append(v_created_product_nocopks, v_created_id);

    -- Link EVERY contributing source lot to this physical tray product.
    FOREACH v_lot_id_item IN ARRAY v_lot_nocopks LOOP
      INSERT INTO public._m2m_products_lots_origin_lots(products_id, lots_id)
      VALUES (v_created_id, v_lot_id_item)
      ON CONFLICT DO NOTHING;
    END LOOP;

    BEGIN
      INSERT INTO public._m2m_products_strains_strain_id(products_id, strains_id)
      VALUES (v_created_id, v_strain_id)
      ON CONFLICT DO NOTHING;
    EXCEPTION WHEN undefined_table THEN NULL;
    END;

    PERFORM public.mp_product_set_storage_location(v_created_id, v_loc_id);

    PERFORM public.mp_print_queue_enqueue(
      'product',
      'Product_Package',
      NULL::bigint,
      v_created_id,
      NULL::bigint,
      'Queued'
    );
  END LOOP;

  SELECT COALESCE(array_agg(COALESCE(NULLIF(btrim(p.product_id), ''), p.nocopk::text) ORDER BY p.nocopk), ARRAY[]::text[])
  INTO v_created_product_ids
  FROM public.products p
  WHERE p.nocopk = ANY(v_created_product_nocopks);

  -- Update each source lot, create its per-lot Harvest event, and record batch provenance.
  FOR v_idx IN 1..v_lot_count LOOP
    v_lot_id_item := v_lot_nocopks[v_idx];

    UPDATE public.lots
    SET harvest_weight_g = v_lot_weights[v_idx],
        flush_no = v_lot_flushes[v_idx],
        fresh_tray_count = v_fresh_count,
        frozen_tray_count = v_frozen_count,
        firstharvested_at = COALESCE(firstharvested_at, v_ts),
        lastharvested_at = v_ts,
        nc_updated_at = now()
    WHERE nocopk = v_lot_id_item;

    v_event_id := public.mp_events_insert(
      p_lot_id => v_lot_id_item,
      p_product_id => NULL::bigint,
      p_type => 'Harvest',
      p_timestamp => v_ts,
      p_operator => v_operator,
      p_station => v_station,
      p_fields_json => jsonb_build_object(
        'source_lot_id', v_lot_id_item,
        'harvest_weight_g', v_lot_weights[v_idx],
        'weight_allocation_basis', v_allocation_basis,
        'weight_is_estimated', (v_lot_count > 1),
        'batch_id', v_batch_id,
        'batch_idempotency_key', v_idempotency_key,
        'batch_lot_count', v_lot_count,
        'batch_lot_position', v_idx,
        'batch_source_lot_nocopks', to_jsonb(v_lot_nocopks),
        'batch_source_lot_ids', to_jsonb(v_lot_business_ids),
        'batch_total_harvest_weight_g', v_weight_g,
        'flush_no', v_lot_flushes[v_idx],
        'batch_common_flush_no', v_common_flush_no,
        'batch_mixed_flushes', v_mixed_flushes,
        'fresh_tray_count', v_fresh_count,
        'frozen_tray_count', v_frozen_count,
        'total_trays', v_total_count,
        'per_tray_weight_g', v_tray_weights[1],
        'tray_weights_g', to_jsonb(v_tray_weights),
        'created_product_ids', to_jsonb(v_created_product_ids),
        'created_product_nocopks', to_jsonb(v_created_product_nocopks),
        'fresh_harvest_item_id', CASE WHEN v_fresh_count > 0 THEN v_fresh_item_id ELSE NULL END,
        'frozen_harvest_item_id', CASE WHEN v_frozen_count > 0 THEN v_frozen_item_id ELSE NULL END,
        'fresh_storage_location_id', CASE WHEN v_fresh_count > 0 THEN v_fresh_loc_id ELSE NULL END,
        'frozen_storage_location_id', CASE WHEN v_frozen_count > 0 THEN v_frozen_loc_id ELSE NULL END,
        'notes', v_notes
      )
    );

    PERFORM public.mp_events_link_lot(v_event_id, v_lot_id_item);
    FOREACH v_product_id IN ARRAY v_created_product_nocopks LOOP
      PERFORM public.mp_events_link_product(v_event_id, v_product_id);
    END LOOP;

    INSERT INTO public.mp_harvest_batch_lots (
      batch_id,
      lot_nocopk,
      lot_id,
      lot_position,
      flush_no,
      allocated_weight_g,
      weight_is_estimated,
      event_id
    )
    VALUES (
      v_batch_id,
      v_lot_id_item,
      v_lot_business_ids[v_idx],
      v_idx,
      v_lot_flushes[v_idx],
      v_lot_weights[v_idx],
      (v_lot_count > 1),
      v_event_id
    );

    v_result_lots := v_result_lots || jsonb_build_array(jsonb_build_object(
      'lot_nocopk', v_lot_id_item,
      'lot_id', v_lot_business_ids[v_idx],
      'lot_position', v_idx,
      'flush_no', v_lot_flushes[v_idx],
      'allocated_weight_g', v_lot_weights[v_idx],
      'weight_is_estimated', (v_lot_count > 1),
      'event_id', v_event_id
    ));
  END LOOP;

  RETURN jsonb_build_object(
    'batch_id', v_batch_id,
    'idempotency_key', v_idempotency_key,
    'replayed', false,
    'created_count', cardinality(v_created_product_nocopks),
    'created_product_nocopks', to_jsonb(v_created_product_nocopks),
    'created_product_ids', to_jsonb(v_created_product_ids),
    'lot_count', v_lot_count,
    'total_harvest_weight_g', v_weight_g,
    'allocation_basis', v_allocation_basis,
    'weight_is_estimated', (v_lot_count > 1),
    'common_flush_no', v_common_flush_no,
    'mixed_flushes', v_mixed_flushes,
    'fresh_tray_count', v_fresh_count,
    'frozen_tray_count', v_frozen_count,
    'lots', v_result_lots
  );
END;
$$;

COMMENT ON FUNCTION public.mp_lots_harvest_allocate_weights(numeric, integer) IS
  'Issue #102 deterministic conserved weight splitter across N lots or T physical trays at 0.01 g (or input up to 0.0001 g) precision.';
COMMENT ON FUNCTION public.mp_lot_next_harvest_flush_no(bigint) IS
  'Issue #102 authoritative per-lot next harvest flush derivation using batch history, per-lot Harvest events, single-origin legacy products, and lots.flush_no.';
COMMENT ON FUNCTION public.mp_lots_harvest_preview(bigint[], numeric, integer, integer) IS
  'Issue #102 read-only preview of multi-lot harvest eligibility, per-lot next flushes, and deterministic weight allocations.';
COMMENT ON FUNCTION public.mp_lots_harvest_create_tray_products_batch(jsonb) IS
  'Issue #102 guarded atomic single- and multi-lot harvest batch operation with deterministic locking, stale-flush guard, idempotency, pooled tray creation, per-lot events, and exact print queueing.';

COMMIT;
