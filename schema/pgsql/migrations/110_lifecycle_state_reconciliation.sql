-- 110_lifecycle_state_reconciliation.sql
-- Issue #208: Detect and resolve lot lifecycle state discrepancies during
-- inventory reconciliation and harvesting, with configurable location-to-state
-- mappings integrated with #91 application settings and a documented timestamp
-- provenance contract for #90 forecasting and #87 reporting.
--
-- Design boundaries:
--   * Location-to-state mappings live in a normalized relational policy table
--     keyed by canonical public.locations(nocopk) (one effective rule per
--     location) with append-only audit history and shared #91 authorization
--     (mp_setting_has_permission(operator, 'settings.write')).
--   * Registers reconciliation.location_state_check_enabled in the canonical
--     public.application_settings registry (#91) without introducing a
--     competing general settings registry.
--   * Both Inventory Reconciliation and Harvest reuse one transactional
--     correction operation: public.mp_lot_correct_lifecycle_state(jsonb).
--   * Corrections record discovery/recording time separately from biological
--     transition time. When actual transition time is unknown (the default for
--     reconciliation and harvest prompts), lots.beganfruiting_at is never
--     populated with correction time and no FullyColonized or FruitingStart
--     milestone event is fabricated.
--   * Corrections never create Harvest events, yield, Products, inventory
--     consumption, print jobs, or fabricated physical location movements.

BEGIN;
SET LOCAL lock_timeout = '10s';
SELECT pg_advisory_xact_lock(520110);

DO $prerequisites$
BEGIN
  IF to_regclass('public.lots') IS NULL
     OR to_regclass('public.locations') IS NULL
     OR to_regclass('public.items') IS NULL
     OR to_regclass('public.events') IS NULL
     OR to_regclass('public.strains') IS NULL
     OR to_regclass('public.personnel_review_subjects') IS NULL
     OR to_regclass('public.application_settings') IS NULL
     OR to_regclass('public.v_reporting_lot_lifecycle') IS NULL
     OR to_regprocedure('public.mp_events_insert(bigint,bigint,text,timestamp without time zone,text,text,jsonb)') IS NULL
     OR to_regprocedure('public.mp_events_link_lot(bigint,bigint)') IS NULL
     OR to_regprocedure('public.mp_reconcile_lots_location(bigint,bigint[],bigint[],text,text,text,timestamp without time zone)') IS NULL
     OR to_regprocedure('public.mp_reporting_try_jsonb(text)') IS NULL
     OR to_regprocedure('public.mp_reporting_try_numeric(text)') IS NULL
     OR to_regprocedure('public.mp_normalize_operator_identity(text)') IS NULL
     OR to_regprocedure('public.mp_operator_identity_email(text)') IS NULL
     OR to_regprocedure('public.mp_setting_resolve_subject_id(text)') IS NULL
     OR to_regprocedure('public.mp_setting_has_permission(text,text)') IS NULL
     OR to_regprocedure('public.mp_setting_get_boolean(text,boolean)') IS NULL
     OR to_regprocedure('public.mp_setting_register(text,text,text,text,text,jsonb,jsonb,numeric,numeric,jsonb,boolean,boolean,integer,text,text)') IS NULL THEN
    RAISE EXCEPTION '110_lifecycle_state_reconciliation requires 005, 008, 023, 025, 036, and 108';
  END IF;
END
$prerequisites$;

-- ---------------------------------------------------------------------------
-- 1. Canonical lifecycle state & location classification helpers
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.mp_lifecycle_normalize_token(p_value text)
RETURNS text
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path = pg_catalog, pg_temp
AS $$
  SELECT regexp_replace(lower(btrim(COALESCE(p_value, ''))), '[^a-z0-9]', '', 'g');
$$;

CREATE OR REPLACE FUNCTION public.mp_lifecycle_canonical_reconciliation_state(p_value text)
RETURNS text
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path = pg_catalog, public, pg_temp
AS $$
  SELECT CASE public.mp_lifecycle_normalize_token(p_value)
    WHEN 'colonizing' THEN 'Colonizing'
    WHEN 'fullycolonized' THEN 'FullyColonized'
    WHEN 'fridge' THEN 'Fridge'
    WHEN 'coldshock' THEN 'ColdShock'
    WHEN 'fruiting' THEN 'Fruiting'
    ELSE NULL
  END;
$$;

CREATE OR REPLACE FUNCTION public.mp_lifecycle_is_terminal_status(p_status text)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path = pg_catalog, public, pg_temp
AS $$
  SELECT public.mp_lifecycle_normalize_token(p_status) IN (
    'consumed', 'retired', 'expired', 'compost', 'composted', 'compose',
    'contaminated', 'destroyed', 'inviable', 'shipped', 'deleted', 'spoiled'
  );
$$;

CREATE OR REPLACE FUNCTION public.mp_lifecycle_is_terminal_location(p_location_name text)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path = pg_catalog, public, pg_temp
AS $$
  SELECT public.mp_lifecycle_normalize_token(p_location_name) IN (
    'missingorlost', 'shipped', 'consumed', 'expired', 'compost', 'retired'
  );
$$;

-- Central operational authorization gate for lifecycle state corrections.
-- Routine operator-confirmed reconciliation/harvest corrections require a
-- concrete authenticated operator identity whose personnel record (when
-- present) is active and permitted to log in. Manual audit corrections and
-- independently verified historical transition-timestamp overrides require
-- settings.write administrative authorization.
CREATE OR REPLACE FUNCTION public.mp_lifecycle_correction_is_authorized(
  p_operator text,
  p_source text DEFAULT 'inventory_reconciliation',
  p_actual_time_known boolean DEFAULT false
)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_op text := lower(COALESCE(public.mp_normalize_operator_identity(p_operator), ''));
  v_email text;
  v_source text := lower(btrim(COALESCE(p_source, '')));
  v_subject_id bigint;
  v_subject record;
BEGIN
  IF v_op = '' OR v_op IN ('system', 'migration', 'anonymous', 'unknown', 'guest') THEN
    RETURN false;
  END IF;

  IF v_source NOT IN ('inventory_reconciliation', 'harvest_selection', 'manual_audit') THEN
    RETURN false;
  END IF;

  v_email := public.mp_operator_identity_email(v_op);
  v_subject_id := public.mp_setting_resolve_subject_id(v_op);

  IF v_subject_id IS NOT NULL THEN
    SELECT s.active, s.can_login
      INTO v_subject
    FROM public.personnel_review_subjects s
    WHERE s.nocopk = v_subject_id;

    IF FOUND THEN
      IF COALESCE(v_subject.active, false) = false THEN
        RETURN false;
      END IF;
      IF v_email IS NOT NULL AND v_subject.can_login IS NOT NULL AND v_subject.can_login = false THEN
        RETURN false;
      END IF;
    END IF;
  END IF;

  IF v_source = 'manual_audit' OR COALESCE(p_actual_time_known, false) = true THEN
    RETURN public.mp_setting_has_permission(v_op, 'settings.write');
  END IF;

  RETURN true;
END;
$$;

-- ---------------------------------------------------------------------------
-- 2. Configurable location-to-state policy table and append-only audit log
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.mp_reconciliation_location_state_policies (
  location_id bigint PRIMARY KEY REFERENCES public.locations(nocopk) ON DELETE RESTRICT,
  expected_status text NOT NULL CHECK (
    expected_status IN ('Colonizing', 'FullyColonized', 'Fridge', 'ColdShock', 'Fruiting')
  ),
  enabled boolean NOT NULL DEFAULT true,
  version bigint NOT NULL DEFAULT 1 CHECK (version >= 1),
  notes text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  updated_by text,
  updated_by_subject_id bigint REFERENCES public.personnel_review_subjects(nocopk) ON DELETE SET NULL
);

COMMENT ON TABLE public.mp_reconciliation_location_state_policies IS
  'Canonical per-location expected lot lifecycle state policy for inventory reconciliation (#208 / #91). Keyed by public.locations(nocopk) so each physical location has at most one unambiguous effective mapping. Current public.locations is flat (no parent hierarchy); effective lookup uses exact location_id.';

CREATE OR REPLACE FUNCTION public.mp_reconciliation_location_state_validate_row()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_loc record;
  v_canonical text;
BEGIN
  SELECT l.nocopk, l.name, l.active
    INTO v_loc
  FROM public.locations l
  WHERE l.nocopk = NEW.location_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Location not found for nocopk: %', NEW.location_id;
  END IF;

  IF public.mp_lifecycle_is_terminal_location(v_loc.name) THEN
    RAISE EXCEPTION 'Location "%" (%) is a terminal/exception location and cannot have a reconciliation lifecycle-state mapping',
      v_loc.name, v_loc.nocopk;
  END IF;

  v_canonical := public.mp_lifecycle_canonical_reconciliation_state(NEW.expected_status);
  IF v_canonical IS NULL OR NEW.expected_status <> v_canonical THEN
    RAISE EXCEPTION 'Invalid expected_status "%". Allowed canonical non-terminal states: Colonizing, FullyColonized, Fridge, ColdShock, Fruiting.',
      COALESCE(NEW.expected_status, '(null)');
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_mp_reconciliation_location_state_policies_validate
  ON public.mp_reconciliation_location_state_policies;
CREATE TRIGGER trg_mp_reconciliation_location_state_policies_validate
BEFORE INSERT OR UPDATE ON public.mp_reconciliation_location_state_policies
FOR EACH ROW
EXECUTE FUNCTION public.mp_reconciliation_location_state_validate_row();

CREATE TABLE IF NOT EXISTS public.mp_reconciliation_location_state_policy_history (
  history_id bigserial PRIMARY KEY,
  location_id bigint NOT NULL REFERENCES public.locations(nocopk) ON DELETE RESTRICT,
  action text NOT NULL CHECK (action IN ('seed', 'upsert', 'enable', 'disable', 'delete')),
  old_expected_status text,
  new_expected_status text,
  old_enabled boolean,
  new_enabled boolean,
  policy_version bigint NOT NULL CHECK (policy_version >= 1),
  changed_at timestamptz NOT NULL DEFAULT now(),
  changed_by text NOT NULL CHECK (btrim(changed_by) <> ''),
  changed_by_subject_id bigint REFERENCES public.personnel_review_subjects(nocopk) ON DELETE SET NULL,
  change_reason text,
  db_role text NOT NULL DEFAULT session_user
);

CREATE INDEX IF NOT EXISTS idx_mp_recon_loc_state_history_loc_time
  ON public.mp_reconciliation_location_state_policy_history (location_id, changed_at DESC, history_id DESC);

CREATE INDEX IF NOT EXISTS idx_mp_recon_loc_state_history_time
  ON public.mp_reconciliation_location_state_policy_history (changed_at DESC, history_id DESC);

COMMENT ON TABLE public.mp_reconciliation_location_state_policy_history IS
  'Append-only audit history of reconciliation location-to-state policy seeds, updates, enables/disables, and deletions (#208 / #91).';

CREATE OR REPLACE FUNCTION public.mp_reconciliation_policy_history_append_only()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, public, pg_temp
AS $$
BEGIN
  RAISE EXCEPTION '% is append-only audit history', TG_TABLE_NAME;
END;
$$;

DROP TRIGGER IF EXISTS trg_mp_reconciliation_location_state_policy_history_append_only
  ON public.mp_reconciliation_location_state_policy_history;
CREATE TRIGGER trg_mp_reconciliation_location_state_policy_history_append_only
BEFORE UPDATE OR DELETE ON public.mp_reconciliation_location_state_policy_history
FOR EACH ROW
EXECUTE FUNCTION public.mp_reconciliation_policy_history_append_only();

-- ---------------------------------------------------------------------------
-- 3. Location-to-state policy read / admin write API (consumable by #91)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.mp_reconciliation_location_state_get(p_location_id bigint)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_check_enabled boolean := public.mp_setting_get_boolean('reconciliation.location_state_check_enabled', true);
  v_loc record;
  v_pol record;
BEGIN
  IF p_location_id IS NULL THEN
    RETURN jsonb_build_object(
      'check_enabled', v_check_enabled,
      'location_found', false,
      'location_id', NULL,
      'location_name', NULL,
      'has_mapping', false,
      'enabled', false,
      'expected_status', NULL,
      'policy_version', NULL,
      'inheritance_mode', 'exact_location_only'
    );
  END IF;

  SELECT l.nocopk, l.name, COALESCE(l.active, true) AS active
    INTO v_loc
  FROM public.locations l
  WHERE l.nocopk = p_location_id;

  IF NOT FOUND THEN
    RETURN jsonb_build_object(
      'check_enabled', v_check_enabled,
      'location_found', false,
      'location_id', p_location_id,
      'location_name', NULL,
      'has_mapping', false,
      'enabled', false,
      'expected_status', NULL,
      'policy_version', NULL,
      'inheritance_mode', 'exact_location_only'
    );
  END IF;

  SELECT p.*
    INTO v_pol
  FROM public.mp_reconciliation_location_state_policies p
  WHERE p.location_id = p_location_id;

  IF NOT FOUND THEN
    RETURN jsonb_build_object(
      'check_enabled', v_check_enabled,
      'location_found', true,
      'location_id', v_loc.nocopk,
      'location_name', v_loc.name,
      'location_active', v_loc.active,
      'has_mapping', false,
      'enabled', false,
      'expected_status', NULL,
      'policy_version', NULL,
      'inheritance_mode', 'exact_location_only'
    );
  END IF;

  RETURN jsonb_build_object(
    'check_enabled', v_check_enabled,
    'location_found', true,
    'location_id', v_loc.nocopk,
    'location_name', v_loc.name,
    'location_active', v_loc.active,
    'has_mapping', true,
    'enabled', v_pol.enabled,
    'effective', (v_check_enabled AND v_pol.enabled AND NOT public.mp_lifecycle_is_terminal_location(v_loc.name)),
    'expected_status', CASE WHEN v_check_enabled AND v_pol.enabled THEN v_pol.expected_status ELSE NULL END,
    'configured_expected_status', v_pol.expected_status,
    'policy_version', v_pol.version,
    'notes', v_pol.notes,
    'updated_at', v_pol.updated_at,
    'updated_by', v_pol.updated_by,
    'inheritance_mode', 'exact_location_only'
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.mp_reconciliation_location_state_list(
  p_include_disabled boolean DEFAULT true,
  p_include_unmapped boolean DEFAULT false
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_check_enabled boolean := public.mp_setting_get_boolean('reconciliation.location_state_check_enabled', true);
  v_policies jsonb;
  v_locations jsonb;
BEGIN
  SELECT COALESCE(jsonb_agg(
    jsonb_build_object(
      'location_id', p.location_id,
      'location_name', l.name,
      'location_active', COALESCE(l.active, true),
      'expected_status', p.expected_status,
      'enabled', p.enabled,
      'effective', (v_check_enabled AND p.enabled AND NOT public.mp_lifecycle_is_terminal_location(l.name)),
      'version', p.version,
      'notes', p.notes,
      'updated_at', p.updated_at,
      'updated_by', p.updated_by
    )
    ORDER BY l.name, p.location_id
  ), '[]'::jsonb)
    INTO v_policies
  FROM public.mp_reconciliation_location_state_policies p
  JOIN public.locations l ON l.nocopk = p.location_id
  WHERE COALESCE(p_include_disabled, true) OR p.enabled = true;

  IF COALESCE(p_include_unmapped, false) THEN
    SELECT COALESCE(jsonb_agg(
      jsonb_build_object(
        'location_id', l.nocopk,
        'location_name', l.name,
        'location_active', COALESCE(l.active, true),
        'has_mapping', (p.location_id IS NOT NULL),
        'expected_status', p.expected_status,
        'enabled', COALESCE(p.enabled, false),
        'version', p.version
      )
      ORDER BY l.name, l.nocopk
    ), '[]'::jsonb)
      INTO v_locations
    FROM public.locations l
    LEFT JOIN public.mp_reconciliation_location_state_policies p ON p.location_id = l.nocopk
    WHERE NULLIF(btrim(l.name), '') IS NOT NULL
      AND NOT public.mp_lifecycle_is_terminal_location(l.name);
  ELSE
    v_locations := NULL;
  END IF;

  RETURN jsonb_strip_nulls(jsonb_build_object(
    'check_enabled', v_check_enabled,
    'inheritance_mode', 'exact_location_only',
    'allowed_states', '["Colonizing", "FullyColonized", "Fridge", "ColdShock", "Fruiting"]'::jsonb,
    'policies', v_policies,
    'locations', v_locations
  ));
END;
$$;

CREATE OR REPLACE FUNCTION public.mp_reconciliation_location_state_set(
  p_location_id bigint,
  p_expected_status text,
  p_enabled boolean DEFAULT true,
  p_operator text DEFAULT NULL,
  p_reason text DEFAULT NULL,
  p_expected_version bigint DEFAULT NULL,
  p_notes text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_operator text := lower(COALESCE(public.mp_normalize_operator_identity(p_operator), ''));
  v_reason text := NULLIF(btrim(COALESCE(p_reason, '')), '');
  v_notes text := NULLIF(btrim(COALESCE(p_notes, '')), '');
  v_status text := public.mp_lifecycle_canonical_reconciliation_state(p_expected_status);
  v_enabled boolean := COALESCE(p_enabled, true);
  v_loc record;
  v_existing public.mp_reconciliation_location_state_policies%ROWTYPE;
  v_found boolean := false;
  v_subject_id bigint;
  v_now timestamptz := clock_timestamp();
  v_new_version bigint;
  v_action text;
  v_history_id bigint;
BEGIN
  IF v_operator = '' THEN
    RAISE EXCEPTION 'An authenticated operator identity is required to modify reconciliation location policies';
  END IF;

  IF NOT public.mp_setting_has_permission(v_operator, 'settings.write') THEN
    RAISE EXCEPTION 'Operator % is not authorized to modify reconciliation location policies (requires settings.write)', v_operator;
  END IF;

  IF p_location_id IS NULL THEN
    RAISE EXCEPTION 'location_id is required';
  END IF;

  IF v_status IS NULL THEN
    RAISE EXCEPTION 'Invalid expected_status "%". Allowed canonical non-terminal states: Colonizing, FullyColonized, Fridge, ColdShock, Fruiting.',
      COALESCE(p_expected_status, '(null)');
  END IF;

  IF v_reason IS NOT NULL AND length(v_reason) > 500 THEN
    RAISE EXCEPTION 'Change reason must be 500 characters or fewer';
  END IF;

  SELECT l.nocopk, l.name, COALESCE(l.active, true) AS active
    INTO v_loc
  FROM public.locations l
  WHERE l.nocopk = p_location_id
  FOR SHARE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Location not found for nocopk: %', p_location_id;
  END IF;

  IF public.mp_lifecycle_is_terminal_location(v_loc.name) THEN
    RAISE EXCEPTION 'Location "%" (%) is a terminal/exception location and cannot be mapped',
      v_loc.name, v_loc.nocopk;
  END IF;

  SELECT * INTO v_existing
  FROM public.mp_reconciliation_location_state_policies
  WHERE location_id = p_location_id
  FOR UPDATE;
  v_found := FOUND;

  IF v_found AND p_expected_version IS NOT NULL AND v_existing.version <> p_expected_version THEN
    RAISE EXCEPTION 'Location policy for "%" (%) was modified concurrently (expected version %, current version %); refresh before saving',
      v_loc.name, p_location_id, p_expected_version, v_existing.version;
  END IF;

  IF NOT v_found AND p_expected_version IS NOT NULL THEN
    RAISE EXCEPTION 'Location policy for "%" (%) does not exist (expected version %)',
      v_loc.name, p_location_id, p_expected_version;
  END IF;

  IF v_found
     AND v_existing.expected_status = v_status
     AND v_existing.enabled = v_enabled
     AND v_existing.notes IS NOT DISTINCT FROM COALESCE(v_notes, v_existing.notes) THEN
    RETURN jsonb_build_object(
      'ok', true,
      'changed', false,
      'location_id', v_existing.location_id,
      'location_name', v_loc.name,
      'expected_status', v_existing.expected_status,
      'enabled', v_existing.enabled,
      'version', v_existing.version,
      'updated_at', v_existing.updated_at,
      'updated_by', v_existing.updated_by
    );
  END IF;

  v_subject_id := public.mp_setting_resolve_subject_id(v_operator);

  IF NOT v_found THEN
    v_new_version := 1;
    v_action := 'upsert';
    INSERT INTO public.mp_reconciliation_location_state_policies (
      location_id, expected_status, enabled, version, notes,
      created_at, updated_at, updated_by, updated_by_subject_id
    )
    VALUES (
      p_location_id, v_status, v_enabled, v_new_version, v_notes,
      v_now, v_now, v_operator, v_subject_id
    );
  ELSE
    v_new_version := v_existing.version + 1;
    IF v_existing.expected_status = v_status AND v_existing.enabled <> v_enabled THEN
      v_action := CASE WHEN v_enabled THEN 'enable' ELSE 'disable' END;
    ELSE
      v_action := 'upsert';
    END IF;

    UPDATE public.mp_reconciliation_location_state_policies
    SET expected_status = v_status,
        enabled = v_enabled,
        version = v_new_version,
        notes = COALESCE(v_notes, notes),
        updated_at = v_now,
        updated_by = v_operator,
        updated_by_subject_id = v_subject_id
    WHERE location_id = p_location_id;
  END IF;

  INSERT INTO public.mp_reconciliation_location_state_policy_history (
    location_id, action, old_expected_status, new_expected_status,
    old_enabled, new_enabled, policy_version, changed_at,
    changed_by, changed_by_subject_id, change_reason, db_role
  )
  VALUES (
    p_location_id,
    v_action,
    CASE WHEN v_found THEN v_existing.expected_status ELSE NULL END,
    v_status,
    CASE WHEN v_found THEN v_existing.enabled ELSE NULL END,
    v_enabled,
    v_new_version,
    v_now,
    v_operator,
    v_subject_id,
    v_reason,
    session_user
  )
  RETURNING history_id INTO v_history_id;

  RETURN jsonb_build_object(
    'ok', true,
    'changed', true,
    'action', v_action,
    'location_id', p_location_id,
    'location_name', v_loc.name,
    'old_expected_status', CASE WHEN v_found THEN v_existing.expected_status ELSE NULL END,
    'expected_status', v_status,
    'old_enabled', CASE WHEN v_found THEN v_existing.enabled ELSE NULL END,
    'enabled', v_enabled,
    'version', v_new_version,
    'updated_at', v_now,
    'updated_by', v_operator,
    'history_id', v_history_id
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.mp_reconciliation_location_state_delete(
  p_location_id bigint,
  p_operator text,
  p_reason text DEFAULT NULL,
  p_expected_version bigint DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_operator text := lower(COALESCE(public.mp_normalize_operator_identity(p_operator), ''));
  v_reason text := NULLIF(btrim(COALESCE(p_reason, '')), '');
  v_existing public.mp_reconciliation_location_state_policies%ROWTYPE;
  v_loc_name text;
  v_subject_id bigint;
  v_now timestamptz := clock_timestamp();
  v_history_id bigint;
BEGIN
  IF v_operator = '' THEN
    RAISE EXCEPTION 'An authenticated operator identity is required to delete reconciliation location policies';
  END IF;

  IF NOT public.mp_setting_has_permission(v_operator, 'settings.write') THEN
    RAISE EXCEPTION 'Operator % is not authorized to modify reconciliation location policies (requires settings.write)', v_operator;
  END IF;

  IF p_location_id IS NULL THEN
    RAISE EXCEPTION 'location_id is required';
  END IF;

  SELECT * INTO v_existing
  FROM public.mp_reconciliation_location_state_policies
  WHERE location_id = p_location_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object(
      'ok', true,
      'deleted', false,
      'location_id', p_location_id
    );
  END IF;

  SELECT l.name INTO v_loc_name FROM public.locations l WHERE l.nocopk = p_location_id;

  IF p_expected_version IS NOT NULL AND v_existing.version <> p_expected_version THEN
    RAISE EXCEPTION 'Location policy for "%" (%) was modified concurrently (expected version %, current version %); refresh before deleting',
      COALESCE(v_loc_name, p_location_id::text), p_location_id, p_expected_version, v_existing.version;
  END IF;

  v_subject_id := public.mp_setting_resolve_subject_id(v_operator);

  DELETE FROM public.mp_reconciliation_location_state_policies
  WHERE location_id = p_location_id;

  INSERT INTO public.mp_reconciliation_location_state_policy_history (
    location_id, action, old_expected_status, new_expected_status,
    old_enabled, new_enabled, policy_version, changed_at,
    changed_by, changed_by_subject_id, change_reason, db_role
  )
  VALUES (
    p_location_id, 'delete', v_existing.expected_status, NULL,
    v_existing.enabled, NULL, v_existing.version + 1, v_now,
    v_operator, v_subject_id, COALESCE(v_reason, 'Mapping removed'), session_user
  )
  RETURNING history_id INTO v_history_id;

  RETURN jsonb_build_object(
    'ok', true,
    'deleted', true,
    'location_id', p_location_id,
    'location_name', v_loc_name,
    'old_expected_status', v_existing.expected_status,
    'old_enabled', v_existing.enabled,
    'history_id', v_history_id
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.mp_reconciliation_location_state_history(
  p_location_id bigint DEFAULT NULL,
  p_limit integer DEFAULT 100
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_limit integer := LEAST(GREATEST(COALESCE(p_limit, 100), 1), 500);
  v_rows jsonb;
BEGIN
  SELECT COALESCE(jsonb_agg(row_obj ORDER BY changed_at DESC, history_id DESC), '[]'::jsonb)
    INTO v_rows
  FROM (
    SELECT
      h.history_id,
      h.changed_at,
      jsonb_build_object(
        'history_id', h.history_id,
        'location_id', h.location_id,
        'location_name', l.name,
        'action', h.action,
        'old_expected_status', h.old_expected_status,
        'new_expected_status', h.new_expected_status,
        'old_enabled', h.old_enabled,
        'new_enabled', h.new_enabled,
        'policy_version', h.policy_version,
        'changed_at', h.changed_at,
        'changed_by', h.changed_by,
        'change_reason', h.change_reason
      ) AS row_obj
    FROM public.mp_reconciliation_location_state_policy_history h
    LEFT JOIN public.locations l ON l.nocopk = h.location_id
    WHERE p_location_id IS NULL OR h.location_id = p_location_id
    ORDER BY h.changed_at DESC, h.history_id DESC
    LIMIT v_limit
  ) sub;

  RETURN jsonb_build_object(
    'location_id', p_location_id,
    'limit', v_limit,
    'history', v_rows
  );
END;
$$;

-- Unified JSON RPC matching mp_settings_admin_action(jsonb) so future #91
-- Administration -> Settings UI can manage location policies through one endpoint.
CREATE OR REPLACE FUNCTION public.mp_reconciliation_location_state_admin_action(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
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

-- Idempotent default seeder: seeds canonical Dark Room -> Colonizing,
-- Fruiting Chamber -> Fruiting, and Fridge -> Fridge mappings by canonical
-- locations.nocopk without ever overwriting administrator changes or
-- re-creating mappings that an administrator previously configured or deleted.
CREATE OR REPLACE FUNCTION public.mp_reconciliation_location_state_seed_defaults(
  p_actor text DEFAULT 'migration 110'
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_actor text := COALESCE(NULLIF(btrim(p_actor), ''), 'migration 110');
  v_seed record;
  v_loc record;
  v_seeded jsonb := '[]'::jsonb;
  v_now timestamptz := clock_timestamp();
BEGIN
  FOR v_seed IN
    SELECT * FROM (VALUES
      ('dark room', ARRAY['dark room']::text[], 'Colonizing', 'Seeded canonical Dark Room -> Colonizing mapping (#208)'),
      ('fruiting chamber', ARRAY['fruiting chamber']::text[], 'Fruiting', 'Seeded canonical Fruiting Chamber -> Fruiting mapping (#208)'),
      ('fridge', ARRAY['fridge', 'refrigerator']::text[], 'Fridge', 'Seeded canonical Fridge -> Fridge mapping (#208)')
    ) AS t(seed_key, match_names, expected_status, note)
  LOOP
    SELECT l.nocopk, l.name
      INTO v_loc
    FROM public.locations l
    WHERE lower(btrim(COALESCE(l.name, ''))) = ANY(v_seed.match_names)
      AND NOT public.mp_lifecycle_is_terminal_location(l.name)
    ORDER BY
      CASE WHEN lower(btrim(l.name)) = v_seed.seed_key THEN 0 ELSE 1 END,
      COALESCE(l.active, true) DESC,
      l.nocopk ASC
    LIMIT 1;

    IF NOT FOUND THEN
      CONTINUE;
    END IF;

    -- Preserve administrator overrides, disables, and explicit deletions:
    -- if a policy exists OR history already records any action for this
    -- location_id, never re-seed it.
    IF EXISTS (
      SELECT 1 FROM public.mp_reconciliation_location_state_policies p
      WHERE p.location_id = v_loc.nocopk
    ) OR EXISTS (
      SELECT 1 FROM public.mp_reconciliation_location_state_policy_history h
      WHERE h.location_id = v_loc.nocopk
    ) THEN
      CONTINUE;
    END IF;

    INSERT INTO public.mp_reconciliation_location_state_policies (
      location_id, expected_status, enabled, version, notes,
      created_at, updated_at, updated_by, updated_by_subject_id
    )
    VALUES (
      v_loc.nocopk, v_seed.expected_status, true, 1, v_seed.note,
      v_now, v_now, v_actor, NULL
    )
    ON CONFLICT (location_id) DO NOTHING;

    IF FOUND THEN
      INSERT INTO public.mp_reconciliation_location_state_policy_history (
        location_id, action, old_expected_status, new_expected_status,
        old_enabled, new_enabled, policy_version, changed_at,
        changed_by, changed_by_subject_id, change_reason, db_role
      )
      VALUES (
        v_loc.nocopk, 'seed', NULL, v_seed.expected_status,
        NULL, true, 1, v_now,
        v_actor, NULL, v_seed.note, session_user
      );

      v_seeded := v_seeded || jsonb_build_array(jsonb_build_object(
        'location_id', v_loc.nocopk,
        'location_name', v_loc.name,
        'expected_status', v_seed.expected_status
      ));
    END IF;
  END LOOP;

  RETURN jsonb_build_object('seeded', v_seeded);
END;
$$;

-- ---------------------------------------------------------------------------
-- 4. Shared append-only lifecycle state correction audit table
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.mp_lot_lifecycle_state_corrections (
  correction_id bigserial PRIMARY KEY,
  idempotency_key text UNIQUE CHECK (idempotency_key IS NULL OR btrim(idempotency_key) <> ''),
  request_fingerprint text,
  lot_nocopk bigint NOT NULL REFERENCES public.lots(nocopk) ON DELETE RESTRICT,
  lot_id text NOT NULL CHECK (btrim(lot_id) <> ''),
  previous_status text NOT NULL,
  corrected_status text NOT NULL CHECK (
    corrected_status IN ('Colonizing', 'FullyColonized', 'Fridge', 'ColdShock', 'Fruiting')
  ),
  operator text NOT NULL CHECK (btrim(operator) <> ''),
  operator_subject_id bigint REFERENCES public.personnel_review_subjects(nocopk) ON DELETE SET NULL,
  corrected_at timestamptz NOT NULL DEFAULT now(),
  actual_transition_at timestamp without time zone,
  actual_transition_time_known boolean NOT NULL DEFAULT false,
  correction_source text NOT NULL CHECK (
    correction_source IN ('inventory_reconciliation', 'harvest_selection', 'manual_audit')
  ),
  reconciliation_session_id text,
  location_id bigint REFERENCES public.locations(nocopk) ON DELETE RESTRICT,
  location_name text,
  policy_version bigint,
  reason text,
  evidence_json jsonb NOT NULL DEFAULT '{}'::jsonb,
  event_id bigint REFERENCES public.events(nocopk) ON DELETE RESTRICT,
  db_role text NOT NULL DEFAULT session_user,
  CONSTRAINT chk_mp_lot_lifecycle_corr_actual_time CHECK (
    (actual_transition_time_known = false AND actual_transition_at IS NULL)
    OR (actual_transition_time_known = true AND actual_transition_at IS NOT NULL)
  ),
  CONSTRAINT chk_mp_lot_lifecycle_corr_status_changed CHECK (
    lower(btrim(previous_status)) <> lower(btrim(corrected_status))
  )
);

CREATE INDEX IF NOT EXISTS idx_mp_lot_lifecycle_corr_lot_time
  ON public.mp_lot_lifecycle_state_corrections (lot_nocopk, corrected_at DESC, correction_id DESC);

CREATE INDEX IF NOT EXISTS idx_mp_lot_lifecycle_corr_lot_status
  ON public.mp_lot_lifecycle_state_corrections (lot_nocopk, corrected_status);

CREATE INDEX IF NOT EXISTS idx_mp_lot_lifecycle_corr_session
  ON public.mp_lot_lifecycle_state_corrections (reconciliation_session_id)
  WHERE reconciliation_session_id IS NOT NULL;

COMMENT ON TABLE public.mp_lot_lifecycle_state_corrections IS
  'Append-only provenance and audit record of missed lifecycle transition corrections applied during inventory reconciliation, harvest selection, or audited review (#208). Separates correction discovery timestamp (corrected_at) from actual biological transition timestamp (actual_transition_at / actual_transition_time_known) so reporting (#87) and forecasting (#90) never mistake correction times for biological milestone timestamps.';

DROP TRIGGER IF EXISTS trg_mp_lot_lifecycle_state_corrections_append_only
  ON public.mp_lot_lifecycle_state_corrections;
CREATE TRIGGER trg_mp_lot_lifecycle_state_corrections_append_only
BEFORE UPDATE OR DELETE ON public.mp_lot_lifecycle_state_corrections
FOR EACH ROW
EXECUTE FUNCTION public.mp_reconciliation_policy_history_append_only();

-- ---------------------------------------------------------------------------
-- 5. Compatibility validation, discrepancy evaluation, and shared correction RPC
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.mp_lot_lifecycle_correction_eligibility(
  p_lot_nocopk bigint,
  p_target_status text,
  p_source text DEFAULT 'inventory_reconciliation'
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_lot record;
  v_target text := public.mp_lifecycle_canonical_reconciliation_state(p_target_status);
  v_source text := lower(btrim(COALESCE(p_source, 'inventory_reconciliation')));
  v_norm_cat text;
  v_norm_status text;
  v_norm_target text;
  v_is_packed boolean := false;
BEGIN
  IF p_lot_nocopk IS NULL THEN
    RETURN jsonb_build_object(
      'eligible', false, 'blocked', true, 'incompatible', false,
      'reason', 'Lot identifier is required.'
    );
  END IF;

  IF v_target IS NULL THEN
    RETURN jsonb_build_object(
      'eligible', false, 'blocked', false, 'incompatible', true,
      'reason', format('Unsupported target lifecycle state "%s".', COALESCE(p_target_status, '(null)'))
    );
  END IF;

  SELECT
    l.nocopk,
    COALESCE(NULLIF(btrim(l.lot_id), ''), l.nocopk::text) AS lot_id,
    l.status,
    l.retired_at,
    l.strain_id,
    l.location_id,
    loc.name AS location_name,
    COALESCE(NULLIF(btrim(l.item_category_mat), ''), i.category) AS item_category,
    COALESCE(NULLIF(btrim(l.item_name_mat), ''), i.name) AS item_name,
    COALESCE(NULLIF(btrim(l.strain_species_strain_mat), ''), s.species_strain) AS species_strain,
    l.beganfruiting_at,
    l.inoculated_at,
    l.spawned_at
  INTO v_lot
  FROM public.lots l
  LEFT JOIN public.items i ON i.nocopk = l.item_id
  LEFT JOIN public.locations loc ON loc.nocopk = l.location_id
  LEFT JOIN public.strains s ON s.nocopk = l.strain_id
  WHERE l.nocopk = p_lot_nocopk;

  IF NOT FOUND THEN
    RETURN jsonb_build_object(
      'eligible', false, 'blocked', true, 'incompatible', false,
      'reason', format('Lot not found: %s', p_lot_nocopk)
    );
  END IF;

  v_norm_cat := public.mp_lifecycle_normalize_token(v_lot.item_category);
  v_norm_status := public.mp_lifecycle_normalize_token(v_lot.status);
  v_norm_target := public.mp_lifecycle_normalize_token(v_target);

  -- Terminal / unavailable lots can never be silently reactivated.
  IF v_lot.retired_at IS NOT NULL
     OR public.mp_lifecycle_is_terminal_status(v_lot.status)
     OR public.mp_lifecycle_is_terminal_location(v_lot.location_name) THEN
    RETURN jsonb_build_object(
      'eligible', false,
      'blocked', true,
      'incompatible', false,
      'lot_nocopk', v_lot.nocopk,
      'lot_id', v_lot.lot_id,
      'current_status', v_lot.status,
      'target_status', v_target,
      'reason', format('%s is in a terminal/unavailable state (%s / %s) and cannot be reactivated through state correction.',
        v_lot.lot_id, COALESCE(NULLIF(v_lot.status, ''), 'retired'), COALESCE(NULLIF(v_lot.location_name, ''), 'unassigned'))
    );
  END IF;

  -- Guard Woo packed commerce lots from state mutation while packing.
  IF to_regclass('public.mp_commerce_lot_picks') IS NOT NULL
     AND to_regclass('public.mp_commerce_packages') IS NOT NULL THEN
    SELECT EXISTS (
      SELECT 1
      FROM public.mp_commerce_lot_picks x
      JOIN public.mp_commerce_packages k USING (provider, site_key, reference)
      WHERE x.lot_id = v_lot.nocopk
        AND k.state = 'packing'
    ) INTO v_is_packed;

    IF v_is_packed THEN
      RETURN jsonb_build_object(
        'eligible', false,
        'blocked', true,
        'incompatible', false,
        'lot_nocopk', v_lot.nocopk,
        'lot_id', v_lot.lot_id,
        'current_status', v_lot.status,
        'target_status', v_target,
        'reason', format('%s is currently packed for an order and requires dispatch or cancellation before changing state.', v_lot.lot_id)
      );
    END IF;
  END IF;

  -- Harvest selection specifically handles Colonizing -> Fruiting on harvest-compatible lots.
  IF v_source = 'harvest_selection' THEN
    IF v_target <> 'Fruiting' THEN
      RETURN jsonb_build_object(
        'eligible', false, 'blocked', false, 'incompatible', true,
        'lot_nocopk', v_lot.nocopk, 'lot_id', v_lot.lot_id,
        'current_status', v_lot.status, 'target_status', v_target,
        'reason', 'Harvest state correction only supports changing Colonizing lots to Fruiting.'
      );
    END IF;
    IF v_norm_cat NOT IN ('fruitingblock', 'cordycepssubstrate', 'allinonebag') THEN
      RETURN jsonb_build_object(
        'eligible', false, 'blocked', false, 'incompatible', true,
        'lot_nocopk', v_lot.nocopk, 'lot_id', v_lot.lot_id,
        'current_status', v_lot.status, 'target_status', v_target,
        'reason', format('%s has category %s; only fruiting_block, cordyceps_substrate, or all_in_one_bag lots can be harvested.',
          v_lot.lot_id, COALESCE(NULLIF(v_lot.item_category, ''), '(blank)'))
      );
    END IF;
    IF v_lot.strain_id IS NULL THEN
      RETURN jsonb_build_object(
        'eligible', false, 'blocked', false, 'incompatible', true,
        'lot_nocopk', v_lot.nocopk, 'lot_id', v_lot.lot_id,
        'current_status', v_lot.status, 'target_status', v_target,
        'reason', format('%s is missing a canonical strain and cannot be corrected for harvest.', v_lot.lot_id)
      );
    END IF;
    IF v_norm_status <> 'colonizing' THEN
      RETURN jsonb_build_object(
        'eligible', false, 'blocked', false, 'incompatible', true,
        'lot_nocopk', v_lot.nocopk, 'lot_id', v_lot.lot_id,
        'current_status', v_lot.status, 'target_status', v_target,
        'reason', format('%s has status %s; harvest pre-check correction applies to Colonizing lots.',
          v_lot.lot_id, COALESCE(NULLIF(v_lot.status, ''), '(blank)'))
      );
    END IF;

    RETURN jsonb_build_object(
      'eligible', true, 'blocked', false, 'incompatible', false,
      'lot_nocopk', v_lot.nocopk, 'lot_id', v_lot.lot_id,
      'current_status', v_lot.status, 'target_status', v_target,
      'item_category', v_lot.item_category, 'item_name', v_lot.item_name,
      'strain_id', v_lot.strain_id, 'species_strain', v_lot.species_strain
    );
  END IF;

  -- Reconciliation & manual audit target-state compatibility checks.
  IF v_norm_status = v_norm_target THEN
    RETURN jsonb_build_object(
      'eligible', false, 'blocked', false, 'incompatible', false,
      'lot_nocopk', v_lot.nocopk, 'lot_id', v_lot.lot_id,
      'current_status', v_lot.status, 'target_status', v_target,
      'reason', format('%s is already recorded as %s.', v_lot.lot_id, v_target)
    );
  END IF;

  IF v_target = 'Fruiting' THEN
    IF v_norm_cat NOT IN ('fruitingblock', 'cordycepssubstrate', 'allinonebag') THEN
      RETURN jsonb_build_object(
        'eligible', false, 'blocked', false, 'incompatible', true,
        'lot_nocopk', v_lot.nocopk, 'lot_id', v_lot.lot_id,
        'current_status', v_lot.status, 'target_status', v_target,
        'reason', format('%s has category %s and cannot transition to Fruiting.',
          v_lot.lot_id, COALESCE(NULLIF(v_lot.item_category, ''), '(blank)'))
      );
    END IF;
    IF v_lot.strain_id IS NULL THEN
      RETURN jsonb_build_object(
        'eligible', false, 'blocked', false, 'incompatible', true,
        'lot_nocopk', v_lot.nocopk, 'lot_id', v_lot.lot_id,
        'current_status', v_lot.status, 'target_status', v_target,
        'reason', format('%s has no canonical strain and cannot transition to Fruiting.', v_lot.lot_id)
      );
    END IF;
    IF v_norm_status NOT IN ('colonizing', 'fullycolonized', 'spawned', 'inoculated', 'fridge', 'coldshock') THEN
      RETURN jsonb_build_object(
        'eligible', false, 'blocked', false, 'incompatible', true,
        'lot_nocopk', v_lot.nocopk, 'lot_id', v_lot.lot_id,
        'current_status', v_lot.status, 'target_status', v_target,
        'reason', format('%s has status %s, which cannot be directly corrected to Fruiting.',
          v_lot.lot_id, COALESCE(NULLIF(v_lot.status, ''), '(blank)'))
      );
    END IF;

  ELSIF v_target IN ('Colonizing', 'FullyColonized') THEN
    IF v_norm_cat NOT IN (
      'fruitingblock', 'cordycepssubstrate', 'allinonebag',
      'grain', 'lcflask', 'lcsyringe', 'plate', 'agarflask'
    ) THEN
      RETURN jsonb_build_object(
        'eligible', false, 'blocked', false, 'incompatible', true,
        'lot_nocopk', v_lot.nocopk, 'lot_id', v_lot.lot_id,
        'current_status', v_lot.status, 'target_status', v_target,
        'reason', format('%s has category %s and cannot transition to %s.',
          v_lot.lot_id, COALESCE(NULLIF(v_lot.item_category, ''), '(blank)'), v_target)
      );
    END IF;
    IF v_lot.strain_id IS NULL THEN
      RETURN jsonb_build_object(
        'eligible', false, 'blocked', false, 'incompatible', true,
        'lot_nocopk', v_lot.nocopk, 'lot_id', v_lot.lot_id,
        'current_status', v_lot.status, 'target_status', v_target,
        'reason', format('%s has no canonical strain (uninoculated media) and cannot be corrected to %s.',
          v_lot.lot_id, v_target)
      );
    END IF;
    IF v_norm_status NOT IN ('inoculated', 'spawned', 'colonizing', 'fullycolonized', 'fridge', 'coldshock', 'fruiting') THEN
      RETURN jsonb_build_object(
        'eligible', false, 'blocked', false, 'incompatible', true,
        'lot_nocopk', v_lot.nocopk, 'lot_id', v_lot.lot_id,
        'current_status', v_lot.status, 'target_status', v_target,
        'reason', format('%s has status %s and cannot be corrected to %s.',
          v_lot.lot_id, COALESCE(NULLIF(v_lot.status, ''), '(blank)'), v_target)
      );
    END IF;

  ELSIF v_target = 'Fridge' THEN
    IF v_norm_cat NOT IN (
      'fruitingblock', 'cordycepssubstrate', 'allinonebag',
      'grain', 'lcflask', 'lcsyringe', 'plate', 'agarflask', 'substrate', 'casing'
    ) THEN
      RETURN jsonb_build_object(
        'eligible', false, 'blocked', false, 'incompatible', true,
        'lot_nocopk', v_lot.nocopk, 'lot_id', v_lot.lot_id,
        'current_status', v_lot.status, 'target_status', v_target,
        'reason', format('%s has category %s and is not eligible for Fridge state correction.',
          v_lot.lot_id, COALESCE(NULLIF(v_lot.item_category, ''), '(blank)'))
      );
    END IF;
    IF v_norm_status NOT IN (
      'colonizing', 'fullycolonized', 'coldshock', 'fruiting',
      'inoculated', 'spawned', 'sterilized', 'pasteurized', 'sealed'
    ) THEN
      RETURN jsonb_build_object(
        'eligible', false, 'blocked', false, 'incompatible', true,
        'lot_nocopk', v_lot.nocopk, 'lot_id', v_lot.lot_id,
        'current_status', v_lot.status, 'target_status', v_target,
        'reason', format('%s has status %s and cannot be corrected to Fridge.',
          v_lot.lot_id, COALESCE(NULLIF(v_lot.status, ''), '(blank)'))
      );
    END IF;

  ELSIF v_target = 'ColdShock' THEN
    IF v_norm_cat NOT IN (
      'fruitingblock', 'cordycepssubstrate', 'allinonebag', 'grain', 'lcflask', 'plate'
    ) OR v_lot.strain_id IS NULL THEN
      RETURN jsonb_build_object(
        'eligible', false, 'blocked', false, 'incompatible', true,
        'lot_nocopk', v_lot.nocopk, 'lot_id', v_lot.lot_id,
        'current_status', v_lot.status, 'target_status', v_target,
        'reason', format('%s is not eligible for ColdShock state correction.', v_lot.lot_id)
      );
    END IF;
    IF v_norm_status NOT IN ('colonizing', 'fullycolonized', 'fridge', 'fruiting') THEN
      RETURN jsonb_build_object(
        'eligible', false, 'blocked', false, 'incompatible', true,
        'lot_nocopk', v_lot.nocopk, 'lot_id', v_lot.lot_id,
        'current_status', v_lot.status, 'target_status', v_target,
        'reason', format('%s has status %s and cannot be corrected to ColdShock.',
          v_lot.lot_id, COALESCE(NULLIF(v_lot.status, ''), '(blank)'))
      );
    END IF;
  END IF;

  RETURN jsonb_build_object(
    'eligible', true,
    'blocked', false,
    'incompatible', false,
    'lot_nocopk', v_lot.nocopk,
    'lot_id', v_lot.lot_id,
    'current_status', v_lot.status,
    'target_status', v_target,
    'item_category', v_lot.item_category,
    'item_name', v_lot.item_name,
    'strain_id', v_lot.strain_id,
    'species_strain', v_lot.species_strain
  );
END;
$$;

-- Shared read-only discrepancy evaluator called by both Inventory Reconciliation
-- and Harvest before displaying the confirmation dialog.
CREATE OR REPLACE FUNCTION public.mp_lot_evaluate_state_discrepancy(
  p_lot_nocopk bigint,
  p_source text,
  p_location_id bigint DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_source text := lower(btrim(COALESCE(p_source, '')));
  v_lot record;
  v_policy jsonb;
  v_expected_status text;
  v_elig jsonb;
  v_prompt text;
BEGIN
  IF v_source NOT IN ('inventory_reconciliation', 'harvest_selection') THEN
    RAISE EXCEPTION 'Unsupported discrepancy source "%". Use inventory_reconciliation or harvest_selection.',
      COALESCE(NULLIF(v_source, ''), '(blank)');
  END IF;

  SELECT
    l.nocopk,
    COALESCE(NULLIF(btrim(l.lot_id), ''), l.nocopk::text) AS lot_id,
    l.status,
    l.retired_at,
    l.strain_id,
    l.location_id,
    loc.name AS location_name,
    COALESCE(NULLIF(btrim(l.item_category_mat), ''), i.category) AS item_category,
    COALESCE(NULLIF(btrim(l.item_name_mat), ''), i.name) AS item_name,
    COALESCE(NULLIF(btrim(l.strain_species_strain_mat), ''), s.species_strain) AS species_strain
  INTO v_lot
  FROM public.lots l
  LEFT JOIN public.items i ON i.nocopk = l.item_id
  LEFT JOIN public.locations loc ON loc.nocopk = l.location_id
  LEFT JOIN public.strains s ON s.nocopk = l.strain_id
  WHERE l.nocopk = p_lot_nocopk;

  IF NOT FOUND THEN
    RETURN jsonb_build_object(
      'ok', false,
      'has_discrepancy', false,
      'eligible_for_correction', false,
      'blocked', true,
      'error', format('Lot not found: %s', p_lot_nocopk)
    );
  END IF;

  IF v_source = 'inventory_reconciliation' THEN
    v_policy := public.mp_reconciliation_location_state_get(p_location_id);
    v_expected_status := NULLIF(btrim(COALESCE(v_policy ->> 'expected_status', '')), '');

    IF v_expected_status IS NULL THEN
      RETURN jsonb_build_object(
        'ok', true,
        'source', v_source,
        'lot_nocopk', v_lot.nocopk,
        'lot_id', v_lot.lot_id,
        'current_status', v_lot.status,
        'expected_status', NULL,
        'location_id', (v_policy ->> 'location_id')::bigint,
        'location_name', v_policy ->> 'location_name',
        'policy_version', (v_policy ->> 'policy_version')::bigint,
        'has_mapping', COALESCE((v_policy ->> 'has_mapping')::boolean, false),
        'has_discrepancy', false,
        'eligible_for_correction', false,
        'blocked', false,
        'incompatible', false,
        'prompt_message', NULL
      );
    END IF;

    IF public.mp_lifecycle_normalize_token(v_lot.status) = public.mp_lifecycle_normalize_token(v_expected_status) THEN
      RETURN jsonb_build_object(
        'ok', true,
        'source', v_source,
        'lot_nocopk', v_lot.nocopk,
        'lot_id', v_lot.lot_id,
        'current_status', v_lot.status,
        'expected_status', v_expected_status,
        'location_id', (v_policy ->> 'location_id')::bigint,
        'location_name', v_policy ->> 'location_name',
        'policy_version', (v_policy ->> 'policy_version')::bigint,
        'has_mapping', true,
        'has_discrepancy', false,
        'eligible_for_correction', false,
        'blocked', false,
        'incompatible', false,
        'prompt_message', NULL
      );
    END IF;

    v_elig := public.mp_lot_lifecycle_correction_eligibility(v_lot.nocopk, v_expected_status, v_source);
    v_prompt := CASE
      WHEN COALESCE((v_elig ->> 'eligible')::boolean, false) THEN
        format(
          'This lot (%s) is recorded as %s, but you are reconciling %s. Would you like to change its state to %s?',
          v_lot.lot_id,
          COALESCE(NULLIF(v_lot.status, ''), '(blank)'),
          COALESCE(NULLIF(v_policy ->> 'location_name', ''), 'this location'),
          v_expected_status
        )
      ELSE NULL
    END;

    RETURN jsonb_build_object(
      'ok', true,
      'source', v_source,
      'lot_nocopk', v_lot.nocopk,
      'lot_id', v_lot.lot_id,
      'item_name', v_lot.item_name,
      'item_category', v_lot.item_category,
      'species_strain', v_lot.species_strain,
      'current_status', v_lot.status,
      'expected_status', v_expected_status,
      'location_id', (v_policy ->> 'location_id')::bigint,
      'location_name', v_policy ->> 'location_name',
      'policy_version', (v_policy ->> 'policy_version')::bigint,
      'has_mapping', true,
      'has_discrepancy', true,
      'eligible_for_correction', COALESCE((v_elig ->> 'eligible')::boolean, false),
      'blocked', COALESCE((v_elig ->> 'blocked')::boolean, false),
      'incompatible', COALESCE((v_elig ->> 'incompatible')::boolean, false),
      'reason', v_elig ->> 'reason',
      'prompt_message', v_prompt
    );
  END IF;

  -- Harvest selection path: operates independently of reconciliation location
  -- mappings and #91 settings. Prompts ONLY for harvest-compatible non-terminal
  -- lots currently recorded as Colonizing.
  IF public.mp_lifecycle_normalize_token(v_lot.status) = 'fruiting'
     AND v_lot.retired_at IS NULL
     AND NOT public.mp_lifecycle_is_terminal_location(v_lot.location_name) THEN
    RETURN jsonb_build_object(
      'ok', true,
      'source', v_source,
      'lot_nocopk', v_lot.nocopk,
      'lot_id', v_lot.lot_id,
      'item_name', v_lot.item_name,
      'item_category', v_lot.item_category,
      'species_strain', v_lot.species_strain,
      'current_status', v_lot.status,
      'expected_status', 'Fruiting',
      'has_discrepancy', false,
      'eligible_for_correction', false,
      'blocked', false,
      'incompatible', false,
      'prompt_message', NULL
    );
  END IF;

  v_elig := public.mp_lot_lifecycle_correction_eligibility(v_lot.nocopk, 'Fruiting', 'harvest_selection');
  IF COALESCE((v_elig ->> 'eligible')::boolean, false) THEN
    v_prompt := format(
      'This lot (%s) is still recorded as %s. Would you like to change its state to Fruiting before harvesting?',
      v_lot.lot_id,
      COALESCE(NULLIF(v_lot.status, ''), 'Colonizing')
    );
    RETURN jsonb_build_object(
      'ok', true,
      'source', v_source,
      'lot_nocopk', v_lot.nocopk,
      'lot_id', v_lot.lot_id,
      'item_name', v_lot.item_name,
      'item_category', v_lot.item_category,
      'species_strain', v_lot.species_strain,
      'current_status', v_lot.status,
      'expected_status', 'Fruiting',
      'has_discrepancy', true,
      'eligible_for_correction', true,
      'blocked', false,
      'incompatible', false,
      'prompt_message', v_prompt
    );
  END IF;

  RETURN jsonb_build_object(
    'ok', true,
    'source', v_source,
    'lot_nocopk', v_lot.nocopk,
    'lot_id', v_lot.lot_id,
    'item_name', v_lot.item_name,
    'item_category', v_lot.item_category,
    'species_strain', v_lot.species_strain,
    'current_status', v_lot.status,
    'expected_status', 'Fruiting',
    'has_discrepancy', false,
    'eligible_for_correction', false,
    'blocked', COALESCE((v_elig ->> 'blocked')::boolean, false),
    'incompatible', COALESCE((v_elig ->> 'incompatible')::boolean, false),
    'reason', v_elig ->> 'reason',
    'prompt_message', NULL
  );
END;
$$;

-- Canonical shared state correction operation used by both Inventory
-- Reconciliation and Harvest (plus audited manual corrections).
CREATE OR REPLACE FUNCTION public.mp_lot_correct_lifecycle_state(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_lot_nocopk bigint;
  v_target_status text;
  v_expected_current_status text;
  v_source text;
  v_operator text;
  v_operator_subject_id bigint;
  v_idempotency_key text;
  v_reconciliation_session_id text;
  v_location_id bigint;
  v_location_name text;
  v_expected_policy_version bigint;
  v_policy_version bigint;
  v_policy_row public.mp_reconciliation_location_state_policies%ROWTYPE;
  v_reason text;
  v_evidence jsonb;
  v_actual_time_known boolean := false;
  v_actual_transition_at timestamp without time zone := NULL;
  v_fingerprint text;
  v_existing public.mp_lot_lifecycle_state_corrections%ROWTYPE;
  v_lot record;
  v_elig jsonb;
  v_now timestamptz := clock_timestamp();
  v_event_ts timestamp without time zone := clock_timestamp()::timestamp without time zone;
  v_station text;
  v_event_id bigint;
  v_correction_id bigint;
  v_beganfruiting_before timestamp without time zone;
  v_beganfruiting_after timestamp without time zone;
  v_populated_beganfruiting boolean := false;
BEGIN
  IF p IS NULL OR jsonb_typeof(p) <> 'object' THEN
    RAISE EXCEPTION 'Lifecycle state correction payload must be a JSON object';
  END IF;

  IF NULLIF(btrim(COALESCE(p->>'lot_nocopk', '')), '') IS NULL THEN
    RAISE EXCEPTION 'lot_nocopk is required';
  END IF;
  v_lot_nocopk := (p->>'lot_nocopk')::bigint;

  v_target_status := public.mp_lifecycle_canonical_reconciliation_state(p->>'target_status');
  IF v_target_status IS NULL THEN
    RAISE EXCEPTION 'Invalid target_status "%". Allowed canonical states: Colonizing, FullyColonized, Fridge, ColdShock, Fruiting.',
      COALESCE(p->>'target_status', '(null)');
  END IF;

  v_source := lower(btrim(COALESCE(p->>'correction_source', '')));
  IF v_source NOT IN ('inventory_reconciliation', 'harvest_selection', 'manual_audit') THEN
    RAISE EXCEPTION 'Invalid correction_source "%". Use inventory_reconciliation, harvest_selection, or manual_audit.',
      COALESCE(NULLIF(v_source, ''), '(blank)');
  END IF;

  v_operator := lower(COALESCE(public.mp_normalize_operator_identity(p->>'operator'), ''));
  v_expected_current_status := NULLIF(btrim(COALESCE(p->>'expected_current_status', '')), '');
  v_idempotency_key := NULLIF(btrim(COALESCE(p->>'idempotency_key', '')), '');
  v_reconciliation_session_id := NULLIF(btrim(COALESCE(p->>'reconciliation_session_id', '')), '');
  v_reason := NULLIF(btrim(COALESCE(p->>'reason', '')), '');

  IF p ? 'location_id' AND NULLIF(btrim(COALESCE(p->>'location_id', '')), '') IS NOT NULL THEN
    v_location_id := (p->>'location_id')::bigint;
  END IF;

  IF p ? 'expected_policy_version' AND NULLIF(btrim(COALESCE(p->>'expected_policy_version', '')), '') IS NOT NULL THEN
    v_expected_policy_version := (p->>'expected_policy_version')::bigint;
  END IF;

  IF p ? 'evidence' AND jsonb_typeof(p->'evidence') = 'object' THEN
    v_evidence := p->'evidence';
  ELSE
    v_evidence := '{}'::jsonb;
  END IF;

  IF p ? 'actual_transition_at' AND NULLIF(btrim(COALESCE(p->>'actual_transition_at', '')), '') IS NOT NULL THEN
    v_actual_transition_at := (p->>'actual_transition_at')::timestamp without time zone;
    v_actual_time_known := true;
    IF p ? 'actual_transition_time_known' AND (p->>'actual_transition_time_known')::boolean = false THEN
      RAISE EXCEPTION 'actual_transition_at cannot be provided when actual_transition_time_known is false';
    END IF;
    IF v_actual_transition_at > (v_event_ts + interval '5 minutes') THEN
      RAISE EXCEPTION 'actual_transition_at cannot be in the future';
    END IF;
    IF v_reason IS NULL THEN
      RAISE EXCEPTION 'A documented reason/evidence note is required when supplying a verified actual_transition_at';
    END IF;
  ELSE
    IF p ? 'actual_transition_time_known' AND (p->>'actual_transition_time_known')::boolean = true THEN
      RAISE EXCEPTION 'actual_transition_at is required when actual_transition_time_known is true';
    END IF;
    v_actual_time_known := false;
    v_actual_transition_at := NULL;
  END IF;

  -- Authorization check (enforced before any lock or write).
  IF NOT public.mp_lifecycle_correction_is_authorized(v_operator, v_source, v_actual_time_known) THEN
    RAISE EXCEPTION 'Operator % is not authorized to perform this lifecycle state correction (source: %)',
      COALESCE(NULLIF(v_operator, ''), '(blank)'), v_source;
  END IF;

  IF v_reason IS NOT NULL AND length(v_reason) > 500 THEN
    RAISE EXCEPTION 'Correction reason must be 500 characters or fewer';
  END IF;

  -- Lock the target lot first to serialize concurrent corrections and transitions.
  SELECT
    l.nocopk,
    COALESCE(NULLIF(btrim(l.lot_id), ''), l.nocopk::text) AS lot_id,
    l.status,
    l.location_id,
    l.beganfruiting_at,
    l.inoculated_at,
    l.spawned_at,
    l.retired_at
  INTO v_lot
  FROM public.lots l
  WHERE l.nocopk = v_lot_nocopk
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Lot not found: %', v_lot_nocopk;
  END IF;

  v_fingerprint := md5(concat_ws('|',
    v_lot_nocopk::text,
    COALESCE(lower(btrim(v_expected_current_status)), ''),
    v_target_status,
    v_source,
    COALESCE(v_location_id::text, ''),
    COALESCE(v_reconciliation_session_id, ''),
    v_actual_time_known::text,
    COALESCE(v_actual_transition_at::text, '')
  ));

  -- Safe idempotent replay for duplicate clicks / retries of the exact same confirmation.
  IF v_idempotency_key IS NOT NULL THEN
    SELECT * INTO v_existing
    FROM public.mp_lot_lifecycle_state_corrections c
    WHERE c.idempotency_key = v_idempotency_key;

    IF FOUND THEN
      IF v_existing.request_fingerprint = v_fingerprint THEN
        RETURN jsonb_build_object(
          'ok', true,
          'applied', false,
          'replayed', true,
          'correction_id', v_existing.correction_id,
          'event_id', v_existing.event_id,
          'lot_nocopk', v_existing.lot_nocopk,
          'lot_id', v_existing.lot_id,
          'previous_status', v_existing.previous_status,
          'corrected_status', v_existing.corrected_status,
          'current_status', v_lot.status,
          'corrected_at', v_existing.corrected_at,
          'actual_transition_time_known', v_existing.actual_transition_time_known,
          'actual_transition_at', v_existing.actual_transition_at,
          'correction_source', v_existing.correction_source,
          'location_id', v_existing.location_id,
          'location_name', v_existing.location_name,
          'policy_version', v_existing.policy_version,
          'beganfruiting_at', v_lot.beganfruiting_at,
          'lot_location_id', v_lot.location_id
        );
      END IF;
      RAISE EXCEPTION 'Idempotency key "%" was already used for a different lifecycle state correction', v_idempotency_key;
    END IF;
  END IF;

  -- Stale selection / concurrent state change guard.
  IF v_expected_current_status IS NULL THEN
    RAISE EXCEPTION 'expected_current_status is required to protect against stale state corrections';
  END IF;

  IF public.mp_lifecycle_normalize_token(v_lot.status) <> public.mp_lifecycle_normalize_token(v_expected_current_status) THEN
    RAISE EXCEPTION 'Lot % status changed concurrently (expected "%", current "%"); refresh and review before confirming.',
      v_lot.lot_id, v_expected_current_status, COALESCE(NULLIF(v_lot.status, ''), '(blank)');
  END IF;

  -- Source-specific context & live configuration validation at confirmation time.
  IF v_source = 'inventory_reconciliation' THEN
    IF v_location_id IS NULL THEN
      RAISE EXCEPTION 'location_id is required for inventory_reconciliation state corrections';
    END IF;

    IF NOT public.mp_setting_get_boolean('reconciliation.location_state_check_enabled', true) THEN
      RAISE EXCEPTION 'Location-based lifecycle state checks are currently disabled in application settings; refresh before continuing.';
    END IF;

    SELECT l.name INTO v_location_name
    FROM public.locations l
    WHERE l.nocopk = v_location_id;

    IF v_location_name IS NULL THEN
      RAISE EXCEPTION 'Reconciliation location not found for nocopk: %', v_location_id;
    END IF;

    SELECT * INTO v_policy_row
    FROM public.mp_reconciliation_location_state_policies p
    WHERE p.location_id = v_location_id
    FOR SHARE;

    IF NOT FOUND OR NOT v_policy_row.enabled THEN
      RAISE EXCEPTION 'Location mapping for "%" is disabled or no longer configured; refresh before continuing.', v_location_name;
    END IF;

    IF v_policy_row.expected_status <> v_target_status THEN
      RAISE EXCEPTION 'Configured expected state for "%" changed to "%" (requested "%"); refresh and review before confirming.',
        v_location_name, v_policy_row.expected_status, v_target_status;
    END IF;

    IF v_expected_policy_version IS NOT NULL AND v_policy_row.version <> v_expected_policy_version THEN
      RAISE EXCEPTION 'Location mapping policy for "%" changed during the session (expected version %, current version %); refresh before confirming.',
        v_location_name, v_expected_policy_version, v_policy_row.version;
    END IF;

    v_policy_version := v_policy_row.version;
  ELSIF v_location_id IS NOT NULL THEN
    SELECT l.name INTO v_location_name
    FROM public.locations l
    WHERE l.nocopk = v_location_id;
  END IF;

  -- Re-validate terminal/packed/category/stage compatibility under lock.
  v_elig := public.mp_lot_lifecycle_correction_eligibility(v_lot_nocopk, v_target_status, v_source);
  IF NOT COALESCE((v_elig ->> 'eligible')::boolean, false) THEN
    RAISE EXCEPTION '%', COALESCE(v_elig ->> 'reason', 'Lot is not eligible for this lifecycle state correction.');
  END IF;

  -- Validate verified actual_transition_at chronology when explicitly provided.
  IF v_actual_time_known THEN
    IF v_lot.inoculated_at IS NOT NULL AND v_actual_transition_at < v_lot.inoculated_at THEN
      RAISE EXCEPTION 'Verified actual_transition_at (%) cannot precede lot inoculated_at (%)',
        v_actual_transition_at, v_lot.inoculated_at;
    END IF;
    IF v_lot.spawned_at IS NOT NULL AND v_target_status = 'Fruiting' AND v_actual_transition_at < v_lot.spawned_at THEN
      RAISE EXCEPTION 'Verified actual_transition_at (%) cannot precede lot spawned_at (%)',
        v_actual_transition_at, v_lot.spawned_at;
    END IF;
  END IF;

  v_operator_subject_id := public.mp_setting_resolve_subject_id(v_operator);
  v_beganfruiting_before := v_lot.beganfruiting_at;

  -- CRITICAL (#208 Section 7): Update ONLY lots.status (never move location_id,
  -- never populate beganfruiting_at with correction time, never overwrite any
  -- independently established beganfruiting_at).
  IF v_actual_time_known AND v_target_status = 'Fruiting' AND v_lot.beganfruiting_at IS NULL THEN
    UPDATE public.lots
    SET status = v_target_status,
        beganfruiting_at = v_actual_transition_at
    WHERE nocopk = v_lot_nocopk;
    v_beganfruiting_after := v_actual_transition_at;
    v_populated_beganfruiting := true;
  ELSE
    UPDATE public.lots
    SET status = v_target_status
    WHERE nocopk = v_lot_nocopk;
    v_beganfruiting_after := v_lot.beganfruiting_at;
    v_populated_beganfruiting := false;
  END IF;

  v_station := CASE v_source
    WHEN 'inventory_reconciliation' THEN 'Inventory Reconcile'
    WHEN 'harvest_selection' THEN 'Harvest'
    ELSE 'Lifecycle Correction'
  END;

  -- Emit a clearly distinct LifecycleStateCorrected event (NEVER FruitingStart,
  -- FullyColonized, Harvest, or Move) so Reporting and Forecasting never
  -- reinterpret correction time as an actual biological milestone.
  v_event_id := public.mp_events_insert(
    p_lot_id => v_lot_nocopk,
    p_product_id => NULL::bigint,
    p_type => 'LifecycleStateCorrected',
    p_timestamp => v_event_ts,
    p_operator => v_operator,
    p_station => v_station,
    p_fields_json => jsonb_strip_nulls(jsonb_build_object(
      'action', 'lifecycle_state_correction',
      'lot_nocopk', v_lot_nocopk,
      'lot_id', v_lot.lot_id,
      'from_status', v_lot.status,
      'to_status', v_target_status,
      'correction_source', v_source,
      'corrected_at', v_now,
      'actual_transition_time_known', v_actual_time_known,
      'actual_transition_at', v_actual_transition_at,
      'timestamp_provenance', CASE
        WHEN v_actual_time_known THEN 'correction_verified_actual'
        ELSE 'correction_discovery_unknown_actual'
      END,
      'reconciliation_session_id', v_reconciliation_session_id,
      'location_id', v_location_id,
      'location_name', v_location_name,
      'policy_version', v_policy_version,
      'reason', v_reason,
      'evidence', CASE WHEN v_evidence = '{}'::jsonb THEN NULL ELSE v_evidence END,
      'beganfruiting_at_populated', v_populated_beganfruiting,
      'beganfruiting_at_preserved', (v_beganfruiting_before IS NOT NULL),
      'location_unchanged', true
    ))
  );
  PERFORM public.mp_events_link_lot(v_event_id, v_lot_nocopk);

  INSERT INTO public.mp_lot_lifecycle_state_corrections (
    idempotency_key,
    request_fingerprint,
    lot_nocopk,
    lot_id,
    previous_status,
    corrected_status,
    operator,
    operator_subject_id,
    corrected_at,
    actual_transition_at,
    actual_transition_time_known,
    correction_source,
    reconciliation_session_id,
    location_id,
    location_name,
    policy_version,
    reason,
    evidence_json,
    event_id,
    db_role
  )
  VALUES (
    v_idempotency_key,
    v_fingerprint,
    v_lot_nocopk,
    v_lot.lot_id,
    v_lot.status,
    v_target_status,
    v_operator,
    v_operator_subject_id,
    v_now,
    v_actual_transition_at,
    v_actual_time_known,
    v_source,
    v_reconciliation_session_id,
    v_location_id,
    v_location_name,
    v_policy_version,
    v_reason,
    v_evidence,
    v_event_id,
    session_user
  )
  RETURNING correction_id INTO v_correction_id;

  RETURN jsonb_build_object(
    'ok', true,
    'applied', true,
    'replayed', false,
    'correction_id', v_correction_id,
    'event_id', v_event_id,
    'lot_nocopk', v_lot_nocopk,
    'lot_id', v_lot.lot_id,
    'previous_status', v_lot.status,
    'corrected_status', v_target_status,
    'current_status', v_target_status,
    'operator', v_operator,
    'corrected_at', v_now,
    'actual_transition_time_known', v_actual_time_known,
    'actual_transition_at', v_actual_transition_at,
    'timestamp_provenance', CASE
      WHEN v_actual_time_known THEN 'correction_verified_actual'
      ELSE 'correction_discovery_unknown_actual'
    END,
    'correction_source', v_source,
    'reconciliation_session_id', v_reconciliation_session_id,
    'location_id', v_location_id,
    'location_name', v_location_name,
    'policy_version', v_policy_version,
    'beganfruiting_at', v_beganfruiting_after,
    'lot_location_id', v_lot.location_id
  );
END;
$$;

-- ---------------------------------------------------------------------------
-- 6. Historical lifecycle data integrity: update v_reporting_lot_lifecycle
--    (backward-compatible) and expose canonical timestamp provenance contract
--    for #90 forecasting and #87 reporting.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE VIEW public.v_reporting_lot_lifecycle AS
WITH event_normalized AS (
  SELECT
    e.nocopk,
    e.event_id,
    e.lot_id,
    e.type,
    e."timestamp",
    e.operator,
    e.station,
    public.mp_reporting_try_jsonb(e.fields_json) AS fields
  FROM public.events e
  WHERE e.lot_id IS NOT NULL
),
event_rollup AS (
  SELECT
    e.lot_id,
    count(*)::bigint AS event_count,
    count(*) FILTER (WHERE e."timestamp" IS NOT NULL)::bigint AS dated_event_count,
    count(*) FILTER (WHERE e."timestamp" IS NULL)::bigint AS undated_event_count,
    min(e."timestamp") AS first_event_at,
    max(e."timestamp") AS last_event_at,
    min(e."timestamp") FILTER (WHERE lower(COALESCE(e.type, '')) = 'received') AS received_event_at,
    min(e."timestamp") FILTER (WHERE lower(COALESCE(e.type, '')) IN ('sterilized', 'pasteurized')) AS processed_event_at,
    (array_agg(e.type ORDER BY e."timestamp", e.nocopk) FILTER (
      WHERE e."timestamp" IS NOT NULL
        AND lower(COALESCE(e.type, '')) IN ('sterilized', 'pasteurized')
    ))[1] AS processed_event_type,
    min(e."timestamp") FILTER (WHERE lower(COALESCE(e.type, '')) = 'inoculated') AS inoculated_event_at,
    -- Defensive provenance guard (#208): never treat an event flagged as
    -- discovery-only / unknown actual transition time as a real milestone.
    min(e."timestamp") FILTER (
      WHERE lower(COALESCE(e.type, '')) = 'fullycolonized'
        AND COALESCE(e.fields ->> 'actual_transition_time_known', 'true') <> 'false'
        AND COALESCE(e.fields ->> 'timestamp_provenance', '') <> 'correction_discovery_unknown_actual'
    ) AS fully_colonized_event_at,
    min(e."timestamp") FILTER (WHERE lower(COALESCE(e.type, '')) = 'spawnedtobulk') AS spawned_event_at,
    min(e."timestamp") FILTER (
      WHERE lower(COALESCE(e.type, '')) IN ('fruitingstart', 'startfruiting')
        AND COALESCE(e.fields ->> 'actual_transition_time_known', 'true') <> 'false'
        AND COALESCE(e.fields ->> 'timestamp_provenance', '') <> 'correction_discovery_unknown_actual'
    ) AS fruiting_start_event_at,
    min(e."timestamp") FILTER (WHERE lower(COALESCE(e.type, '')) = 'harvest') AS first_harvest_event_at,
    max(e."timestamp") FILTER (WHERE lower(COALESCE(e.type, '')) = 'harvest') AS last_harvest_event_at,
    min(e."timestamp") FILTER (WHERE lower(COALESCE(e.type, '')) = 'contaminated') AS contaminated_event_at,
    max(e."timestamp") FILTER (
      WHERE lower(COALESCE(e.type, '')) IN (
        'contaminated', 'inviable', 'composted', 'consumed', 'destroyed', 'expired', 'retired'
      )
    ) AS terminal_event_at
  FROM event_normalized e
  GROUP BY e.lot_id
),
correction_rollup AS (
  SELECT
    c.lot_nocopk,
    count(*)::bigint AS correction_count,
    count(*) FILTER (WHERE NOT c.actual_transition_time_known)::bigint AS unknown_actual_correction_count,
    bool_or(c.corrected_status = 'Fruiting' AND NOT c.actual_transition_time_known) AS has_unknown_fruiting_start_correction,
    bool_or(c.corrected_status = 'FullyColonized' AND NOT c.actual_transition_time_known) AS has_unknown_fully_colonized_correction
  FROM public.mp_lot_lifecycle_state_corrections c
  GROUP BY c.lot_nocopk
),
first_event AS (
  SELECT DISTINCT ON (e.lot_id)
    e.lot_id,
    e.type AS first_event_type
  FROM event_normalized e
  WHERE e."timestamp" IS NOT NULL
  ORDER BY e.lot_id, e."timestamp", e.nocopk
),
latest_dated_terminal_event AS (
  SELECT DISTINCT ON (e.lot_id)
    e.lot_id,
    e.type AS terminal_event_type,
    e."timestamp" AS terminal_event_at,
    COALESCE(
      NULLIF(e.fields ->> 'reason', ''),
      NULLIF(e.fields ->> 'terminal_status', ''),
      NULLIF(e.fields ->> 'note', '')
    ) AS terminal_event_detail
  FROM event_normalized e
  WHERE e."timestamp" IS NOT NULL
    AND lower(COALESCE(e.type, '')) IN (
      'contaminated', 'inviable', 'composted', 'consumed', 'destroyed', 'expired', 'retired'
    )
  ORDER BY e.lot_id, e."timestamp" DESC, e.nocopk DESC
),
latest_terminal_event_any AS (
  SELECT DISTINCT ON (e.lot_id)
    e.lot_id,
    e.type AS terminal_event_type_any,
    e."timestamp" AS terminal_event_at_any,
    COALESCE(
      NULLIF(e.fields ->> 'reason', ''),
      NULLIF(e.fields ->> 'terminal_status', ''),
      NULLIF(e.fields ->> 'note', '')
    ) AS terminal_event_detail_any
  FROM event_normalized e
  WHERE lower(COALESCE(e.type, '')) IN (
    'contaminated', 'inviable', 'composted', 'consumed', 'destroyed', 'expired', 'retired'
  )
  ORDER BY
    e.lot_id,
    (e."timestamp" IS NOT NULL) DESC,
    e."timestamp" DESC NULLS LAST,
    e.nocopk DESC
),
harvest_event_rows AS (
  SELECT
    e.nocopk AS event_nocopk,
    e.lot_id,
    e."timestamp",
    public.mp_reporting_try_numeric(e.fields ->> 'flush_no') AS flush_no,
    public.mp_reporting_try_numeric(e.fields ->> 'harvest_weight_g') AS harvest_weight_g
  FROM event_normalized e
  WHERE lower(COALESCE(e.type, '')) = 'harvest'
),
harvest_rollup AS (
  SELECT
    h.lot_id,
    count(*)::bigint AS harvest_event_count,
    count(*) FILTER (WHERE h."timestamp" IS NULL)::bigint AS undated_harvest_event_count,
    count(*) FILTER (WHERE h.harvest_weight_g IS NULL)::bigint AS harvest_event_missing_weight_count,
    count(*) FILTER (WHERE h.flush_no IS NULL)::bigint AS harvest_event_missing_flush_count,
    count(DISTINCT h.flush_no) FILTER (
      WHERE h.flush_no IS NOT NULL
        AND h.flush_no > 0
        AND h.flush_no = trunc(h.flush_no)
    )::bigint AS flush_count,
    max(h.flush_no) FILTER (
      WHERE h.flush_no IS NOT NULL
        AND h.flush_no > 0
        AND h.flush_no = trunc(h.flush_no)
    ) AS max_flush_no,
    sum(h.harvest_weight_g) FILTER (
      WHERE h.flush_no = 1
    ) AS first_flush_g,
    sum(h.harvest_weight_g) AS total_harvest_g,
    EXISTS (
      SELECT 1
      FROM harvest_event_rows hd
      WHERE hd.lot_id = h.lot_id
        AND hd.flush_no IS NOT NULL
      GROUP BY hd.flush_no
      HAVING count(*) > 1
    ) AS has_duplicate_flush_events
  FROM harvest_event_rows h
  GROUP BY h.lot_id
),
harvest_quality AS (
  SELECT
    hr.*,
    CASE
      WHEN COALESCE(hr.flush_count, 0) = 0 THEN false
      WHEN COALESCE(hr.max_flush_no, 0) <> hr.flush_count::numeric THEN true
      ELSE false
    END AS has_noncontiguous_flush_numbers
  FROM harvest_rollup hr
),
grain_inputs AS (
  SELECT
    j.lots_id,
    count(*)::bigint AS grain_input_count,
    array_agg(gl.nocopk ORDER BY gl.nocopk) AS grain_input_nocopks,
    array_agg(gl.lot_id ORDER BY gl.nocopk) AS grain_input_lot_ids,
    array_agg(gl.item_name_mat ORDER BY gl.nocopk) AS grain_input_item_names,
    array_agg(COALESCE(gl.inoculated_at, ger.inoculated_event_at) ORDER BY gl.nocopk) AS grain_input_inoculated_ats
  FROM public._m2m_lots_lots_grain_inputs j
  JOIN public.lots gl ON gl.nocopk = j.lots1_id
  LEFT JOIN event_rollup ger ON ger.lot_id = gl.nocopk
  GROUP BY j.lots_id
),
substrate_inputs AS (
  SELECT
    j.lots_id,
    count(*)::bigint AS substrate_input_count,
    array_agg(sl.nocopk ORDER BY sl.nocopk) AS substrate_input_nocopks,
    array_agg(sl.lot_id ORDER BY sl.nocopk) AS substrate_input_lot_ids,
    array_agg(sl.item_name_mat ORDER BY sl.nocopk) AS substrate_input_item_names,
    array_agg(COALESCE(sl.sterilized_at, ser.processed_event_at) ORDER BY sl.nocopk) AS substrate_input_processed_ats
  FROM public._m2m_lots_lots_substrate_inputs j
  JOIN public.lots sl ON sl.nocopk = j.lots1_id
  LEFT JOIN event_rollup ser ON ser.lot_id = sl.nocopk
  GROUP BY j.lots_id
),
base AS (
  SELECT
    l.nocopk AS lot_nocopk,
    l.lot_id,
    l.airtable_id,
    l.item_id AS item_nocopk,
    COALESCE(i.item_id, NULL) AS item_id,
    COALESCE(NULLIF(l.item_name_mat, ''), i.name) AS item_name,
    COALESCE(NULLIF(l.item_category_mat, ''), i.category) AS item_category,
    l.recipe_id AS recipe_nocopk,
    r.recipe_id,
    r.name AS recipe_name,
    l.strain_id AS strain_nocopk,
    s.strain_id,
    COALESCE(NULLIF(l.strain_species_strain_mat, ''), s.species_strain) AS species_strain,
    s.regulated AS strain_regulated,
    l.location_id AS location_nocopk,
    loc.name AS location_name,
    l.source_lot_id AS source_lot_nocopk,
    source_lot.lot_id AS source_lot_id,
    l.parent_lot_id AS parent_lot_nocopk,
    parent_lot.lot_id AS parent_lot_id,
    l.status,
    l.process_type_mat,
    l.qty,
    l.unit_size,
    l.use_by,
    l.created_at AS record_created_at,
    l.received_date::timestamp without time zone AS received_direct_at,
    er.received_event_at,
    l.sterilized_at AS processed_direct_at,
    er.processed_event_at,
    er.processed_event_type,
    l.inoculated_at AS inoculated_direct_at,
    er.inoculated_event_at,
    er.fully_colonized_event_at,
    l.spawned_at AS spawned_direct_at,
    er.spawned_event_at,
    l.beganfruiting_at AS fruiting_start_direct_at,
    er.fruiting_start_event_at,
    l.firstharvested_at AS first_harvest_direct_at,
    er.first_harvest_event_at,
    l.lastharvested_at AS last_harvest_direct_at,
    er.last_harvest_event_at,
    er.contaminated_event_at,
    l.retired_at AS terminal_direct_at,
    er.terminal_event_at,
    er.first_event_at,
    er.last_event_at,
    fe.first_event_type,
    ldte.terminal_event_type,
    ldte.terminal_event_detail,
    ltea.terminal_event_type_any,
    ltea.terminal_event_at_any,
    ltea.terminal_event_detail_any,
    COALESCE(er.event_count, 0) AS event_count,
    COALESCE(er.dated_event_count, 0) AS dated_event_count,
    COALESCE(er.undated_event_count, 0) AS undated_event_count,
    COALESCE(hq.harvest_event_count, 0) AS harvest_event_count,
    COALESCE(hq.undated_harvest_event_count, 0) AS undated_harvest_event_count,
    COALESCE(hq.harvest_event_missing_weight_count, 0) AS harvest_event_missing_weight_count,
    COALESCE(hq.harvest_event_missing_flush_count, 0) AS harvest_event_missing_flush_count,
    COALESCE(hq.flush_count, 0) AS flush_count,
    hq.max_flush_no,
    hq.first_flush_g,
    hq.total_harvest_g,
    COALESCE(hq.has_duplicate_flush_events, false) AS has_duplicate_flush_events,
    COALESCE(hq.has_noncontiguous_flush_numbers, false) AS has_noncontiguous_flush_numbers,
    COALESCE(gi.grain_input_count, 0) AS grain_input_count,
    COALESCE(gi.grain_input_nocopks, ARRAY[]::bigint[]) AS grain_input_nocopks,
    COALESCE(gi.grain_input_lot_ids, ARRAY[]::text[]) AS grain_input_lot_ids,
    COALESCE(gi.grain_input_item_names, ARRAY[]::text[]) AS grain_input_item_names,
    COALESCE(gi.grain_input_inoculated_ats, ARRAY[]::timestamp without time zone[]) AS grain_input_inoculated_ats,
    COALESCE(si.substrate_input_count, 0) AS substrate_input_count,
    COALESCE(si.substrate_input_nocopks, ARRAY[]::bigint[]) AS substrate_input_nocopks,
    COALESCE(si.substrate_input_lot_ids, ARRAY[]::text[]) AS substrate_input_lot_ids,
    COALESCE(si.substrate_input_item_names, ARRAY[]::text[]) AS substrate_input_item_names,
    COALESCE(si.substrate_input_processed_ats, ARRAY[]::timestamp without time zone[]) AS substrate_input_processed_ats,
    COALESCE(cr.unknown_actual_correction_count, 0) AS unknown_actual_correction_count,
    COALESCE(cr.has_unknown_fruiting_start_correction, false) AS has_unknown_fruiting_start_correction,
    COALESCE(cr.has_unknown_fully_colonized_correction, false) AS has_unknown_fully_colonized_correction
  FROM public.lots l
  LEFT JOIN public.items i ON i.nocopk = l.item_id
  LEFT JOIN public.recipes r ON r.nocopk = l.recipe_id
  LEFT JOIN public.strains s ON s.nocopk = l.strain_id
  LEFT JOIN public.locations loc ON loc.nocopk = l.location_id
  LEFT JOIN public.lots source_lot ON source_lot.nocopk = l.source_lot_id
  LEFT JOIN public.lots parent_lot ON parent_lot.nocopk = l.parent_lot_id
  LEFT JOIN event_rollup er ON er.lot_id = l.nocopk
  LEFT JOIN correction_rollup cr ON cr.lot_nocopk = l.nocopk
  LEFT JOIN first_event fe ON fe.lot_id = l.nocopk
  LEFT JOIN latest_dated_terminal_event ldte ON ldte.lot_id = l.nocopk
  LEFT JOIN latest_terminal_event_any ltea ON ltea.lot_id = l.nocopk
  LEFT JOIN harvest_quality hq ON hq.lot_id = l.nocopk
  LEFT JOIN grain_inputs gi ON gi.lots_id = l.nocopk
  LEFT JOIN substrate_inputs si ON si.lots_id = l.nocopk
),
normalized AS (
  SELECT
    b.lot_nocopk, b.lot_id, b.airtable_id, b.item_nocopk, b.item_id, b.item_name, b.item_category,
    b.recipe_nocopk, b.recipe_id, b.recipe_name, b.strain_nocopk, b.strain_id, b.species_strain,
    b.strain_regulated, b.location_nocopk, b.location_name, b.source_lot_nocopk, b.source_lot_id,
    b.parent_lot_nocopk, b.parent_lot_id, b.status, b.process_type_mat, b.qty, b.unit_size, b.use_by,
    b.record_created_at, b.received_direct_at, b.received_event_at, b.processed_direct_at,
    b.processed_event_at, b.processed_event_type, b.inoculated_direct_at, b.inoculated_event_at,
    b.fully_colonized_event_at, b.spawned_direct_at, b.spawned_event_at, b.fruiting_start_direct_at,
    b.fruiting_start_event_at, b.first_harvest_direct_at, b.first_harvest_event_at,
    b.last_harvest_direct_at, b.last_harvest_event_at, b.contaminated_event_at,
    b.terminal_direct_at, b.terminal_event_at, b.first_event_at, b.last_event_at,
    b.first_event_type, b.terminal_event_type, b.terminal_event_detail,
    b.terminal_event_type_any, b.terminal_event_at_any, b.terminal_event_detail_any,
    b.event_count, b.dated_event_count, b.undated_event_count,
    b.harvest_event_count, b.undated_harvest_event_count, b.harvest_event_missing_weight_count,
    b.harvest_event_missing_flush_count, b.flush_count, b.max_flush_no, b.first_flush_g,
    b.total_harvest_g, b.has_duplicate_flush_events, b.has_noncontiguous_flush_numbers,
    b.grain_input_count, b.grain_input_nocopks, b.grain_input_lot_ids, b.grain_input_item_names,
    b.grain_input_inoculated_ats, b.substrate_input_count, b.substrate_input_nocopks,
    b.substrate_input_lot_ids, b.substrate_input_item_names, b.substrate_input_processed_ats,
    COALESCE(b.received_direct_at, b.received_event_at) AS received_at,
    CASE
      WHEN b.received_direct_at IS NOT NULL THEN 'lots.received_date'
      WHEN b.received_event_at IS NOT NULL THEN 'event:Received'
      ELSE NULL
    END AS received_at_source,
    COALESCE(b.processed_direct_at, b.processed_event_at) AS processed_at,
    CASE
      WHEN b.processed_direct_at IS NOT NULL THEN 'lots.sterilized_at'
      WHEN b.processed_event_at IS NOT NULL THEN 'event:Sterilized/Pasteurized'
      ELSE NULL
    END AS processed_at_source,
    CASE
      WHEN lower(COALESCE(b.process_type_mat, '')) = 'pasteurize' THEN 'Pasteurized'
      WHEN lower(COALESCE(b.process_type_mat, '')) = 'sterilize' THEN 'Sterilized'
      WHEN lower(COALESCE(b.processed_event_type, '')) = 'pasteurized' THEN 'Pasteurized'
      WHEN lower(COALESCE(b.processed_event_type, '')) = 'sterilized' THEN 'Sterilized'
      ELSE NULL
    END AS processed_type,
    CASE
      WHEN NULLIF(b.process_type_mat, '') IS NOT NULL THEN 'lots.process_type_mat'
      WHEN b.processed_event_type IS NOT NULL THEN 'event:' || b.processed_event_type
      ELSE NULL
    END AS processed_type_source,
    COALESCE(b.inoculated_direct_at, b.inoculated_event_at) AS inoculated_at,
    CASE
      WHEN b.inoculated_direct_at IS NOT NULL THEN 'lots.inoculated_at'
      WHEN b.inoculated_event_at IS NOT NULL THEN 'event:Inoculated'
      ELSE NULL
    END AS inoculated_at_source,
    b.fully_colonized_event_at AS fully_colonized_at,
    CASE WHEN b.fully_colonized_event_at IS NOT NULL THEN 'event:FullyColonized' ELSE NULL END AS fully_colonized_at_source,
    COALESCE(b.spawned_direct_at, b.spawned_event_at) AS spawned_at,
    CASE
      WHEN b.spawned_direct_at IS NOT NULL THEN 'lots.spawned_at'
      WHEN b.spawned_event_at IS NOT NULL THEN 'event:SpawnedToBulk'
      ELSE NULL
    END AS spawned_at_source,
    COALESCE(b.fruiting_start_direct_at, b.fruiting_start_event_at) AS fruiting_start_at,
    CASE
      WHEN b.fruiting_start_direct_at IS NOT NULL THEN 'lots.beganfruiting_at'
      WHEN b.fruiting_start_event_at IS NOT NULL THEN 'event:FruitingStart'
      ELSE NULL
    END AS fruiting_start_at_source,
    COALESCE(b.first_harvest_direct_at, b.first_harvest_event_at) AS first_harvest_at,
    CASE
      WHEN b.first_harvest_direct_at IS NOT NULL THEN 'lots.firstharvested_at'
      WHEN b.first_harvest_event_at IS NOT NULL THEN 'event:Harvest'
      ELSE NULL
    END AS first_harvest_at_source,
    COALESCE(b.last_harvest_direct_at, b.last_harvest_event_at) AS last_harvest_at,
    CASE
      WHEN b.last_harvest_direct_at IS NOT NULL THEN 'lots.lastharvested_at'
      WHEN b.last_harvest_event_at IS NOT NULL THEN 'event:Harvest'
      ELSE NULL
    END AS last_harvest_at_source,
    b.contaminated_event_at AS contaminated_at,
    CASE WHEN b.contaminated_event_at IS NOT NULL THEN 'event:Contaminated' ELSE NULL END AS contaminated_at_source,
    COALESCE(b.terminal_direct_at, b.terminal_event_at) AS terminal_at,
    CASE
      WHEN b.terminal_direct_at IS NOT NULL THEN 'lots.retired_at'
      WHEN b.terminal_event_at IS NOT NULL THEN 'event:terminal'
      ELSE NULL
    END AS terminal_at_source,
    CASE
      WHEN b.terminal_event_type_any IS NOT NULL THEN b.terminal_event_type_any
      WHEN lower(COALESCE(b.status, '')) IN ('retired', 'consumed', 'contaminated', 'composted', 'inviable', 'destroyed', 'expired') THEN b.status
      ELSE NULL
    END AS terminal_reason,
    CASE
      WHEN b.terminal_event_type_any IS NOT NULL THEN 'event:' || b.terminal_event_type_any
      WHEN lower(COALESCE(b.status, '')) IN ('retired', 'consumed', 'contaminated', 'composted', 'inviable', 'destroyed', 'expired') THEN 'lots.status'
      ELSE NULL
    END AS terminal_reason_source,
    CASE
      WHEN b.airtable_id IS NOT NULL THEN 'airtable_migrated'
      ELSE 'postgres_native'
    END AS data_origin,
    b.unknown_actual_correction_count,
    b.has_unknown_fruiting_start_correction,
    b.has_unknown_fully_colonized_correction
  FROM base b
),
with_start AS (
  SELECT
    n.*,
    start_choice.lifecycle_start_at,
    start_choice.lifecycle_start_source,
    COALESCE(start_choice.lifecycle_start_source = 'lots.created_at:fallback', false) AS lifecycle_start_is_record_created_fallback
  FROM normalized n
  LEFT JOIN LATERAL (
    SELECT candidate_at AS lifecycle_start_at, candidate_source AS lifecycle_start_source
    FROM (VALUES
      (n.received_at, 'received_at', 10),
      (n.processed_at, 'processed_at', 20),
      (n.inoculated_at, 'inoculated_at', 30),
      (n.fully_colonized_at, 'fully_colonized_at', 40),
      (n.spawned_at, 'spawned_at', 50),
      (n.fruiting_start_at, 'fruiting_start_at', 60),
      (n.first_harvest_at, 'first_harvest_at', 70),
      (n.contaminated_at, 'contaminated_at', 80),
      (n.terminal_at, 'terminal_at', 90),
      (n.first_event_at, 'event:' || COALESCE(n.first_event_type, 'unknown'), 100),
      (n.record_created_at, 'lots.created_at:fallback', 110)
    ) AS candidates(candidate_at, candidate_source, candidate_priority)
    WHERE candidate_at IS NOT NULL
    ORDER BY candidate_at, candidate_priority
    LIMIT 1
  ) start_choice ON true
),
with_durations AS (
  SELECT
    s.*,
    CASE
      WHEN s.processed_at IS NOT NULL AND s.inoculated_at IS NOT NULL
        THEN round((extract(epoch FROM (s.inoculated_at - s.processed_at)) / 86400.0)::numeric, 3)
      ELSE NULL
    END AS days_processed_to_inoculation,
    CASE
      WHEN s.inoculated_at IS NOT NULL AND s.fully_colonized_at IS NOT NULL
        THEN round((extract(epoch FROM (s.fully_colonized_at - s.inoculated_at)) / 86400.0)::numeric, 3)
      ELSE NULL
    END AS days_inoculation_to_fully_colonized,
    CASE
      WHEN s.spawned_at IS NOT NULL AND s.fruiting_start_at IS NOT NULL
        THEN round((extract(epoch FROM (s.fruiting_start_at - s.spawned_at)) / 86400.0)::numeric, 3)
      ELSE NULL
    END AS days_spawn_to_fruiting,
    CASE
      WHEN s.fruiting_start_at IS NOT NULL AND COALESCE(s.terminal_at, s.last_harvest_at) IS NOT NULL
        THEN round((extract(epoch FROM (COALESCE(s.terminal_at, s.last_harvest_at) - s.fruiting_start_at)) / 86400.0)::numeric, 3)
      ELSE NULL
    END AS days_in_fruiting,
    CASE
      WHEN s.inoculated_at IS NOT NULL AND s.contaminated_at IS NOT NULL
        THEN round((extract(epoch FROM (s.contaminated_at - s.inoculated_at)) / 86400.0)::numeric, 3)
      ELSE NULL
    END AS days_inoculation_to_contamination,
    CASE
      WHEN s.processed_direct_at IS NOT NULL AND s.processed_event_at IS NOT NULL
        THEN abs(extract(epoch FROM (s.processed_direct_at - s.processed_event_at))) > 60
      ELSE false
    END AS processed_at_direct_event_mismatch,
    CASE
      WHEN s.inoculated_direct_at IS NOT NULL AND s.inoculated_event_at IS NOT NULL
        THEN abs(extract(epoch FROM (s.inoculated_direct_at - s.inoculated_event_at))) > 86400
      ELSE false
    END AS inoculated_at_direct_event_mismatch,
    CASE
      WHEN s.spawned_direct_at IS NOT NULL AND s.spawned_event_at IS NOT NULL
        THEN abs(extract(epoch FROM (s.spawned_direct_at - s.spawned_event_at))) > 60
      ELSE false
    END AS spawned_at_direct_event_mismatch,
    CASE
      WHEN s.fruiting_start_direct_at IS NOT NULL AND s.fruiting_start_event_at IS NOT NULL
        THEN abs(extract(epoch FROM (s.fruiting_start_direct_at - s.fruiting_start_event_at))) > 60
      ELSE false
    END AS fruiting_start_at_direct_event_mismatch,
    CASE
      WHEN s.first_harvest_direct_at IS NOT NULL AND s.first_harvest_event_at IS NOT NULL
        THEN abs(extract(epoch FROM (s.first_harvest_direct_at - s.first_harvest_event_at))) > 60
      ELSE false
    END AS first_harvest_at_direct_event_mismatch,
    CASE
      WHEN s.last_harvest_direct_at IS NOT NULL AND s.last_harvest_event_at IS NOT NULL
        THEN abs(extract(epoch FROM (s.last_harvest_direct_at - s.last_harvest_event_at))) > 60
      ELSE false
    END AS last_harvest_at_direct_event_mismatch,
    CASE
      WHEN s.terminal_direct_at IS NOT NULL AND s.terminal_event_at IS NOT NULL
        THEN abs(extract(epoch FROM (s.terminal_direct_at - s.terminal_event_at))) > 60
      ELSE false
    END AS terminal_at_direct_event_mismatch
  FROM with_start s
)
SELECT
  -- Exact column list and order of 036_reporting_lifecycle.sql preserved:
  d.lot_nocopk, d.lot_id, d.airtable_id, d.item_nocopk, d.item_id, d.item_name, d.item_category,
  d.recipe_nocopk, d.recipe_id, d.recipe_name, d.strain_nocopk, d.strain_id, d.species_strain,
  d.strain_regulated, d.location_nocopk, d.location_name, d.source_lot_nocopk, d.source_lot_id,
  d.parent_lot_nocopk, d.parent_lot_id, d.status, d.process_type_mat, d.qty, d.unit_size, d.use_by,
  d.record_created_at, d.received_direct_at, d.received_event_at, d.processed_direct_at,
  d.processed_event_at, d.processed_event_type, d.inoculated_direct_at, d.inoculated_event_at,
  d.fully_colonized_event_at, d.spawned_direct_at, d.spawned_event_at, d.fruiting_start_direct_at,
  d.fruiting_start_event_at, d.first_harvest_direct_at, d.first_harvest_event_at,
  d.last_harvest_direct_at, d.last_harvest_event_at, d.contaminated_event_at,
  d.terminal_direct_at, d.terminal_event_at, d.first_event_at, d.last_event_at,
  d.first_event_type, d.terminal_event_type, d.terminal_event_detail,
  d.terminal_event_type_any, d.terminal_event_at_any, d.terminal_event_detail_any,
  d.event_count, d.dated_event_count, d.undated_event_count,
  d.harvest_event_count, d.undated_harvest_event_count, d.harvest_event_missing_weight_count,
  d.harvest_event_missing_flush_count, d.flush_count, d.max_flush_no, d.first_flush_g,
  d.total_harvest_g, d.has_duplicate_flush_events, d.has_noncontiguous_flush_numbers,
  d.grain_input_count, d.grain_input_nocopks, d.grain_input_lot_ids, d.grain_input_item_names,
  d.grain_input_inoculated_ats, d.substrate_input_count, d.substrate_input_nocopks,
  d.substrate_input_lot_ids, d.substrate_input_item_names, d.substrate_input_processed_ats,
  d.received_at, d.received_at_source, d.processed_at, d.processed_at_source,
  d.processed_type, d.processed_type_source, d.inoculated_at, d.inoculated_at_source,
  d.fully_colonized_at, d.fully_colonized_at_source, d.spawned_at, d.spawned_at_source,
  d.fruiting_start_at, d.fruiting_start_at_source, d.first_harvest_at, d.first_harvest_at_source,
  d.last_harvest_at, d.last_harvest_at_source, d.contaminated_at, d.contaminated_at_source,
  d.terminal_at, d.terminal_at_source, d.terminal_reason, d.terminal_reason_source, d.data_origin,
  d.lifecycle_start_at, d.lifecycle_start_source, d.lifecycle_start_is_record_created_fallback,
  d.days_processed_to_inoculation, d.days_inoculation_to_fully_colonized,
  d.days_spawn_to_fruiting, d.days_in_fruiting, d.days_inoculation_to_contamination,
  d.processed_at_direct_event_mismatch, d.inoculated_at_direct_event_mismatch,
  d.spawned_at_direct_event_mismatch, d.fruiting_start_at_direct_event_mismatch,
  d.first_harvest_at_direct_event_mismatch, d.last_harvest_at_direct_event_mismatch,
  d.terminal_at_direct_event_mismatch,
  ARRAY_REMOVE(ARRAY[
    CASE WHEN d.event_count = 0 THEN 'no_events' END,
    CASE WHEN d.event_count > 0 AND d.dated_event_count = 0 THEN 'no_dated_events' END,
    CASE WHEN d.undated_event_count > 0 THEN 'has_undated_events' END,
    CASE WHEN d.lifecycle_start_is_record_created_fallback THEN 'lifecycle_start_record_created_fallback' END,
    CASE WHEN d.processed_at_direct_event_mismatch THEN 'processed_direct_event_mismatch' END,
    CASE WHEN d.inoculated_at_direct_event_mismatch THEN 'inoculated_direct_event_mismatch' END,
    CASE WHEN d.spawned_at_direct_event_mismatch THEN 'spawned_direct_event_mismatch' END,
    CASE WHEN d.fruiting_start_at_direct_event_mismatch THEN 'fruiting_start_direct_event_mismatch' END,
    CASE WHEN d.first_harvest_at_direct_event_mismatch THEN 'first_harvest_direct_event_mismatch' END,
    CASE WHEN d.last_harvest_at_direct_event_mismatch THEN 'last_harvest_direct_event_mismatch' END,
    CASE WHEN d.terminal_at_direct_event_mismatch THEN 'terminal_direct_event_mismatch' END,
    CASE WHEN d.has_duplicate_flush_events THEN 'duplicate_harvest_flush_events' END,
    CASE WHEN d.has_noncontiguous_flush_numbers THEN 'noncontiguous_flush_numbers' END,
    CASE WHEN d.harvest_event_missing_weight_count > 0 THEN 'harvest_event_missing_weight' END,
    CASE WHEN d.harvest_event_missing_flush_count > 0 THEN 'harvest_event_missing_flush_number' END,
    CASE WHEN d.days_processed_to_inoculation < 0 THEN 'negative_processed_to_inoculation_duration' END,
    CASE WHEN d.days_inoculation_to_fully_colonized < 0 THEN 'negative_inoculation_to_colonization_duration' END,
    CASE WHEN d.days_spawn_to_fruiting < 0 THEN 'negative_spawn_to_fruiting_duration' END,
    CASE WHEN d.days_in_fruiting < 0 THEN 'negative_fruiting_duration' END,
    CASE WHEN d.days_inoculation_to_contamination < 0 THEN 'negative_inoculation_to_contamination_duration' END,
    CASE WHEN d.has_unknown_fruiting_start_correction AND d.fruiting_start_at IS NULL THEN 'lifecycle_state_corrected_unknown_fruiting_start' END,
    CASE WHEN d.has_unknown_fully_colonized_correction AND d.fully_colonized_at IS NULL THEN 'lifecycle_state_corrected_unknown_fully_colonized' END,
    CASE WHEN d.unknown_actual_correction_count > 0 THEN 'lifecycle_state_corrected_unknown_transition_time' END
  ], NULL)::text[] AS quality_flags
FROM with_durations d;

-- Canonical timestamp provenance & forecasting observation eligibility contract (#208 -> #90, #87).
CREATE OR REPLACE VIEW public.v_reporting_lot_timestamp_provenance AS
WITH corr_summary AS (
  SELECT
    c.lot_nocopk,
    count(*)::bigint AS lifecycle_correction_count,
    count(*) FILTER (WHERE NOT c.actual_transition_time_known)::bigint AS unknown_transition_correction_count,
    bool_or(c.corrected_status = 'Fruiting' AND NOT c.actual_transition_time_known) AS has_unknown_fruiting_start_correction,
    bool_or(c.corrected_status = 'Fruiting' AND c.actual_transition_time_known) AS has_verified_fruiting_start_correction,
    bool_or(c.corrected_status = 'FullyColonized' AND NOT c.actual_transition_time_known) AS has_unknown_fully_colonized_correction,
    bool_or(c.corrected_status = 'FullyColonized' AND c.actual_transition_time_known) AS has_verified_fully_colonized_correction,
    bool_or(c.corrected_status = 'Colonizing' AND NOT c.actual_transition_time_known) AS has_unknown_colonizing_correction,
    bool_or(c.corrected_status = 'Fridge' AND NOT c.actual_transition_time_known) AS has_unknown_fridge_correction
  FROM public.mp_lot_lifecycle_state_corrections c
  GROUP BY c.lot_nocopk
),
latest_corr AS (
  SELECT DISTINCT ON (c.lot_nocopk)
    c.lot_nocopk,
    c.correction_id AS latest_correction_id,
    c.corrected_at AS latest_correction_at,
    c.correction_source AS latest_correction_source,
    c.previous_status AS latest_correction_previous_status,
    c.corrected_status AS latest_corrected_status,
    c.actual_transition_time_known AS latest_correction_actual_time_known,
    c.actual_transition_at AS latest_correction_actual_transition_at
  FROM public.mp_lot_lifecycle_state_corrections c
  ORDER BY c.lot_nocopk, c.corrected_at DESC, c.correction_id DESC
),
base AS (
  SELECT
    l.lot_nocopk,
    l.lot_id,
    l.item_nocopk,
    l.item_name,
    l.item_category,
    l.recipe_nocopk,
    l.strain_nocopk,
    l.species_strain,
    l.status,
    l.inoculated_at,
    l.inoculated_at_source,
    CASE WHEN l.inoculated_at IS NOT NULL THEN 'recorded' ELSE 'missing' END AS inoculated_time_provenance,
    l.spawned_at,
    l.spawned_at_source,
    CASE WHEN l.spawned_at IS NOT NULL THEN 'recorded' ELSE 'missing' END AS spawned_time_provenance,
    l.fully_colonized_at,
    l.fully_colonized_at_source,
    CASE
      WHEN l.fully_colonized_at IS NOT NULL AND COALESCE(cs.has_verified_fully_colonized_correction, false)
        THEN 'verified_correction'
      WHEN l.fully_colonized_at IS NOT NULL
        THEN 'recorded'
      WHEN COALESCE(cs.has_unknown_fully_colonized_correction, false)
        THEN 'unknown_after_correction'
      ELSE 'missing'
    END AS fully_colonized_time_provenance,
    l.fruiting_start_at,
    l.fruiting_start_at_source,
    CASE
      WHEN l.fruiting_start_at IS NOT NULL AND COALESCE(cs.has_verified_fruiting_start_correction, false)
           AND l.fruiting_start_event_at IS NULL
        THEN 'verified_correction'
      WHEN l.fruiting_start_at IS NOT NULL
        THEN 'recorded'
      WHEN COALESCE(cs.has_unknown_fruiting_start_correction, false)
        THEN 'unknown_after_correction'
      ELSE 'missing'
    END AS fruiting_start_time_provenance,
    l.first_harvest_at,
    l.first_harvest_at_source,
    CASE WHEN l.first_harvest_at IS NOT NULL THEN 'recorded' ELSE 'missing' END AS first_harvest_time_provenance,
    l.days_inoculation_to_fully_colonized,
    CASE
      WHEN l.spawned_at IS NOT NULL AND l.fully_colonized_at IS NOT NULL
        THEN round((extract(epoch FROM (l.fully_colonized_at - l.spawned_at)) / 86400.0)::numeric, 3)
      ELSE NULL
    END AS days_spawn_to_fully_colonized,
    l.days_spawn_to_fruiting,
    CASE
      WHEN l.fruiting_start_at IS NOT NULL AND l.first_harvest_at IS NOT NULL
        THEN round((extract(epoch FROM (l.first_harvest_at - l.fruiting_start_at)) / 86400.0)::numeric, 3)
      ELSE NULL
    END AS days_fruiting_to_first_harvest,
    l.days_in_fruiting,
    l.harvest_event_count,
    l.flush_count,
    l.first_flush_g,
    l.total_harvest_g,
    (l.harvest_event_count > 0 AND l.total_harvest_g IS NOT NULL) AS yield_measurements_available,
    COALESCE(cs.lifecycle_correction_count, 0) AS lifecycle_correction_count,
    COALESCE(cs.unknown_transition_correction_count, 0) AS unknown_transition_correction_count,
    COALESCE(cs.has_unknown_fruiting_start_correction, false) AS has_unknown_fruiting_start_correction,
    COALESCE(cs.has_unknown_fully_colonized_correction, false) AS has_unknown_fully_colonized_correction,
    COALESCE(cs.has_unknown_colonizing_correction, false) AS has_unknown_colonizing_correction,
    COALESCE(cs.has_unknown_fridge_correction, false) AS has_unknown_fridge_correction,
    lc.latest_correction_id,
    lc.latest_correction_at,
    lc.latest_correction_source,
    lc.latest_correction_previous_status,
    lc.latest_corrected_status,
    lc.latest_correction_actual_time_known,
    lc.latest_correction_actual_transition_at
  FROM public.v_reporting_lot_lifecycle l
  LEFT JOIN corr_summary cs ON cs.lot_nocopk = l.lot_nocopk
  LEFT JOIN latest_corr lc ON lc.lot_nocopk = l.lot_nocopk
)
SELECT
  b.*,
  -- Granular per-duration forecasting eligibility: unknown fruiting start excludes
  -- only fruiting-dependent durations while preserving valid colonization and yield data.
  (
    b.inoculated_at IS NOT NULL
    AND b.fully_colonized_at IS NOT NULL
    AND b.fully_colonized_time_provenance IN ('recorded', 'verified_correction')
    AND b.days_inoculation_to_fully_colonized >= 0
  ) AS inoculation_to_colonization_reliable,
  CASE
    WHEN b.inoculated_at IS NULL THEN 'missing_inoculated_at'
    WHEN b.fully_colonized_time_provenance = 'unknown_after_correction' THEN 'fully_colonized_unknown_after_state_correction'
    WHEN b.fully_colonized_at IS NULL THEN 'missing_fully_colonized_at'
    WHEN b.days_inoculation_to_fully_colonized < 0 THEN 'negative_duration'
    ELSE NULL
  END AS inoculation_to_colonization_exclusion_reason,

  (
    b.spawned_at IS NOT NULL
    AND b.fully_colonized_at IS NOT NULL
    AND b.fully_colonized_time_provenance IN ('recorded', 'verified_correction')
    AND b.days_spawn_to_fully_colonized >= 0
  ) AS spawn_to_colonization_reliable,
  CASE
    WHEN b.spawned_at IS NULL THEN 'missing_spawned_at'
    WHEN b.fully_colonized_time_provenance = 'unknown_after_correction' THEN 'fully_colonized_unknown_after_state_correction'
    WHEN b.fully_colonized_at IS NULL THEN 'missing_fully_colonized_at'
    WHEN b.days_spawn_to_fully_colonized < 0 THEN 'negative_duration'
    ELSE NULL
  END AS spawn_to_colonization_exclusion_reason,

  (
    b.spawned_at IS NOT NULL
    AND b.fruiting_start_at IS NOT NULL
    AND b.fruiting_start_time_provenance IN ('recorded', 'verified_correction')
    AND b.days_spawn_to_fruiting >= 0
  ) AS spawn_to_fruiting_reliable,
  CASE
    WHEN b.spawned_at IS NULL THEN 'missing_spawned_at'
    WHEN b.fruiting_start_time_provenance = 'unknown_after_correction' THEN 'fruiting_start_unknown_after_state_correction'
    WHEN b.fruiting_start_at IS NULL THEN 'missing_fruiting_start_at'
    WHEN b.days_spawn_to_fruiting < 0 THEN 'negative_duration'
    ELSE NULL
  END AS spawn_to_fruiting_exclusion_reason,

  (
    b.fruiting_start_at IS NOT NULL
    AND b.fruiting_start_time_provenance IN ('recorded', 'verified_correction')
    AND b.first_harvest_at IS NOT NULL
    AND b.days_fruiting_to_first_harvest >= 0
  ) AS fruiting_to_first_harvest_reliable,
  CASE
    WHEN b.fruiting_start_time_provenance = 'unknown_after_correction' THEN 'fruiting_start_unknown_after_state_correction'
    WHEN b.fruiting_start_at IS NULL THEN 'missing_fruiting_start_at'
    WHEN b.first_harvest_at IS NULL THEN 'missing_first_harvest_at'
    WHEN b.days_fruiting_to_first_harvest < 0 THEN 'negative_duration'
    ELSE NULL
  END AS fruiting_to_first_harvest_exclusion_reason
FROM base b;

COMMENT ON VIEW public.v_reporting_lot_timestamp_provenance IS
  'Issue #208 timestamp provenance and per-duration forecasting eligibility contract for #90 historical forecasting and #87 reporting. Excludes only duration measurements whose endpoint timestamp is missing or unknown after a state correction while keeping other valid lifecycle and yield measurements available.';

CREATE OR REPLACE FUNCTION public.mp_lot_milestone_is_reliable_for_forecast(
  p_lot_nocopk bigint,
  p_duration_kind text
)
RETURNS boolean
LANGUAGE sql
STABLE
SET search_path = pg_catalog, public, pg_temp
AS $$
  SELECT COALESCE((
    SELECT CASE lower(btrim(COALESCE(p_duration_kind, '')))
      WHEN 'inoculation_to_colonization' THEN v.inoculation_to_colonization_reliable
      WHEN 'spawn_to_colonization' THEN v.spawn_to_colonization_reliable
      WHEN 'spawn_to_fruiting' THEN v.spawn_to_fruiting_reliable
      WHEN 'fruiting_to_first_harvest' THEN v.fruiting_to_first_harvest_reliable
      ELSE false
    END
    FROM public.v_reporting_lot_timestamp_provenance v
    WHERE v.lot_nocopk = p_lot_nocopk
  ), false);
$$;

-- ---------------------------------------------------------------------------
-- 7. Privilege hardening (mirrors 108_application_settings.sql)
-- ---------------------------------------------------------------------------
REVOKE ALL ON TABLE
  public.mp_reconciliation_location_state_policies,
  public.mp_reconciliation_location_state_policy_history,
  public.mp_lot_lifecycle_state_corrections
FROM PUBLIC;

REVOKE ALL ON SEQUENCE
  public.mp_reconciliation_location_state_policy_history_history_id_seq,
  public.mp_lot_lifecycle_state_corrections_correction_id_seq
FROM PUBLIC;

REVOKE ALL ON FUNCTION
  public.mp_lifecycle_correction_is_authorized(text, text, boolean),
  public.mp_reconciliation_location_state_get(bigint),
  public.mp_reconciliation_location_state_list(boolean, boolean),
  public.mp_reconciliation_location_state_set(bigint, text, boolean, text, text, bigint, text),
  public.mp_reconciliation_location_state_delete(bigint, text, text, bigint),
  public.mp_reconciliation_location_state_history(bigint, integer),
  public.mp_reconciliation_location_state_admin_action(jsonb),
  public.mp_reconciliation_location_state_seed_defaults(text),
  public.mp_lot_evaluate_state_discrepancy(bigint, text, bigint),
  public.mp_lot_correct_lifecycle_state(jsonb)
FROM PUBLIC;

-- ---------------------------------------------------------------------------
-- 8. Register #91 setting & idempotently seed canonical location policies
-- ---------------------------------------------------------------------------
DO $seed_reconciliation_policies$
BEGIN
  PERFORM public.mp_setting_register(
    'reconciliation.location_state_check_enabled',
    'Inventory Reconciliation',
    'Check expected lot lifecycle state by location',
    'Enables expected lot lifecycle state discrepancy prompts during location-based inventory reconciliation using public.mp_reconciliation_location_state_policies (#208). Does not affect the Harvest colonizing-to-fruiting safeguard.',
    'boolean',
    'true'::jsonb,
    NULL, NULL, NULL, NULL,
    true, false, 10, 'implemented', 'migration 110'
  );

  PERFORM public.mp_reconciliation_location_state_seed_defaults('migration 110');
END
$seed_reconciliation_policies$;

COMMIT;
