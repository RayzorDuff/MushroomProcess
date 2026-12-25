-- 107_application_settings.sql
-- Canonical PostgreSQL application settings registry, change history,
-- typed readers, validated/audited writers, and extensible authorization
-- boundary (#91).
--
-- Design boundaries:
--   * Stores application-policy settings only; credentials, secrets, and
--     machine-local deployment settings stay outside this registry.
--   * Idempotent DDL and setting registration: preserves administrator-selected
--     values during re-runs and upgrades, and safely adopts/extends the table
--     if an earlier feature migration created the base structure.
--   * Write authorization is enforced at the database API boundary via the
--     central mp_setting_has_permission(operator, 'settings.write') gate,
--     backed by database-owner-managed mp_setting_administrators until a
--     future RBAC migration replaces that gate with normalized permission
--     group tables.
--   * Prospective settings are explicitly marked implementation_status =
--     'prospective' so registering them never activates commerce providers,
--     payment processors, forecasting, or QR policies prematurely.

BEGIN;
SET LOCAL lock_timeout = '10s';
SELECT pg_advisory_xact_lock(520052);

DO $prerequisites$
BEGIN
  IF to_regclass('public.personnel_review_subjects') IS NULL
     OR to_regprocedure('public.mp_normalize_operator_identity(text)') IS NULL
     OR to_regprocedure('public.mp_operator_identity_email(text)') IS NULL THEN
    RAISE EXCEPTION '107_application_settings requires 021_personnel_reviews.sql and 023_operator_identity.sql';
  END IF;
END
$prerequisites$;

-- ---------------------------------------------------------------------------
-- 1. Canonical application_settings table (idempotent / adopt-or-extend)
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.application_settings (
  setting_key text PRIMARY KEY,
  setting_group text NOT NULL,
  display_name text NOT NULL,
  description text NOT NULL DEFAULT '',
  implementation_status text NOT NULL DEFAULT 'implemented',
  value_type text NOT NULL,
  value_json jsonb NOT NULL,
  default_value_json jsonb NOT NULL,
  allowed_values jsonb,
  min_value numeric,
  max_value numeric,
  validation_schema jsonb,
  admin_editable boolean NOT NULL DEFAULT true,
  restart_required boolean NOT NULL DEFAULT false,
  sort_order integer NOT NULL DEFAULT 100,
  version bigint NOT NULL DEFAULT 1,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  updated_by text,
  updated_by_subject_id bigint REFERENCES public.personnel_review_subjects(nocopk) ON DELETE SET NULL
);

ALTER TABLE public.application_settings
  ADD COLUMN IF NOT EXISTS implementation_status text NOT NULL DEFAULT 'implemented',
  ADD COLUMN IF NOT EXISTS validation_schema jsonb,
  ADD COLUMN IF NOT EXISTS sort_order integer NOT NULL DEFAULT 100,
  ADD COLUMN IF NOT EXISTS version bigint NOT NULL DEFAULT 1,
  ADD COLUMN IF NOT EXISTS created_at timestamptz NOT NULL DEFAULT now(),
  ADD COLUMN IF NOT EXISTS updated_by_subject_id bigint REFERENCES public.personnel_review_subjects(nocopk) ON DELETE SET NULL;

UPDATE public.application_settings
SET default_value_json = value_json
WHERE default_value_json IS NULL;

UPDATE public.application_settings
SET description = ''
WHERE description IS NULL;

ALTER TABLE public.application_settings
  ALTER COLUMN description SET DEFAULT '',
  ALTER COLUMN description SET NOT NULL,
  ALTER COLUMN default_value_json SET NOT NULL;

DO $settings_constraints$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.application_settings'::regclass
      AND conname = 'chk_application_settings_key_format'
  ) THEN
    ALTER TABLE public.application_settings
      ADD CONSTRAINT chk_application_settings_key_format
      CHECK (setting_key ~ '^[a-z][a-z0-9_]*(\.[a-z][a-z0-9_]*)+$');
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.application_settings'::regclass
      AND conname = 'chk_application_settings_no_secret_keys'
  ) THEN
    ALTER TABLE public.application_settings
      ADD CONSTRAINT chk_application_settings_no_secret_keys
      CHECK (
        setting_key !~* '(^|[._])(password|passwd|secret|api_key|apikey|token|private_key|credential|credentials|auth_header|bearer)([._]|$)'
      );
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.application_settings'::regclass
      AND conname = 'chk_application_settings_nonempty_labels'
  ) THEN
    ALTER TABLE public.application_settings
      ADD CONSTRAINT chk_application_settings_nonempty_labels
      CHECK (btrim(setting_group) <> '' AND btrim(display_name) <> '');
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.application_settings'::regclass
      AND conname = 'chk_application_settings_implementation_status'
  ) THEN
    ALTER TABLE public.application_settings
      ADD CONSTRAINT chk_application_settings_implementation_status
      CHECK (implementation_status IN ('implemented', 'prospective'));
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.application_settings'::regclass
      AND conname = 'chk_application_settings_value_type'
  ) THEN
    ALTER TABLE public.application_settings
      ADD CONSTRAINT chk_application_settings_value_type
      CHECK (value_type IN ('boolean', 'integer', 'numeric', 'text', 'json'));
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.application_settings'::regclass
      AND conname = 'chk_application_settings_nonnull_json'
  ) THEN
    ALTER TABLE public.application_settings
      ADD CONSTRAINT chk_application_settings_nonnull_json
      CHECK (jsonb_typeof(value_json) <> 'null' AND jsonb_typeof(default_value_json) <> 'null');
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.application_settings'::regclass
      AND conname = 'chk_application_settings_allowed_values'
  ) THEN
    ALTER TABLE public.application_settings
      ADD CONSTRAINT chk_application_settings_allowed_values
      CHECK (
        allowed_values IS NULL
        OR (jsonb_typeof(allowed_values) = 'array' AND jsonb_array_length(allowed_values) > 0)
      );
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.application_settings'::regclass
      AND conname = 'chk_application_settings_bounds'
  ) THEN
    ALTER TABLE public.application_settings
      ADD CONSTRAINT chk_application_settings_bounds
      CHECK (min_value IS NULL OR max_value IS NULL OR min_value <= max_value);
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.application_settings'::regclass
      AND conname = 'chk_application_settings_validation_schema'
  ) THEN
    ALTER TABLE public.application_settings
      ADD CONSTRAINT chk_application_settings_validation_schema
      CHECK (validation_schema IS NULL OR jsonb_typeof(validation_schema) = 'object');
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.application_settings'::regclass
      AND conname = 'chk_application_settings_version'
  ) THEN
    ALTER TABLE public.application_settings
      ADD CONSTRAINT chk_application_settings_version
      CHECK (version >= 1);
  END IF;
END
$settings_constraints$;

CREATE INDEX IF NOT EXISTS idx_application_settings_group_sort
  ON public.application_settings (setting_group, sort_order, setting_key);

COMMENT ON TABLE public.application_settings IS
  'Canonical MushroomProcess application policy settings registry (#91). Never store secrets, credentials, machine-local paths, or user/group permissions here.';

-- ---------------------------------------------------------------------------
-- 2. Append-only change history table
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.application_setting_history (
  history_id bigserial PRIMARY KEY,
  setting_key text NOT NULL REFERENCES public.application_settings(setting_key) ON DELETE RESTRICT,
  action text NOT NULL CHECK (action IN ('register', 'set', 'reset')),
  old_value_json jsonb,
  new_value_json jsonb NOT NULL CHECK (jsonb_typeof(new_value_json) <> 'null'),
  setting_version bigint NOT NULL CHECK (setting_version >= 1),
  changed_at timestamptz NOT NULL DEFAULT now(),
  changed_by text NOT NULL CHECK (btrim(changed_by) <> ''),
  changed_by_subject_id bigint REFERENCES public.personnel_review_subjects(nocopk) ON DELETE SET NULL,
  change_reason text,
  db_role text NOT NULL DEFAULT session_user
);

CREATE INDEX IF NOT EXISTS idx_application_setting_history_key_time
  ON public.application_setting_history (setting_key, changed_at DESC, history_id DESC);

CREATE INDEX IF NOT EXISTS idx_application_setting_history_time
  ON public.application_setting_history (changed_at DESC, history_id DESC);

COMMENT ON TABLE public.application_setting_history IS
  'Append-only audit history of application setting registrations, updates, and resets (#91).';

CREATE OR REPLACE FUNCTION public.mp_application_setting_history_append_only()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, public, pg_temp
AS $$
BEGIN
  RAISE EXCEPTION 'application_setting_history is append-only audit history';
END;
$$;

DROP TRIGGER IF EXISTS trg_application_setting_history_append_only ON public.application_setting_history;
CREATE TRIGGER trg_application_setting_history_append_only
BEFORE UPDATE OR DELETE ON public.application_setting_history
FOR EACH ROW
EXECUTE FUNCTION public.mp_application_setting_history_append_only();

-- ---------------------------------------------------------------------------
-- 3. Extensible authorization boundary (DB-owner managed until future RBAC)
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.mp_setting_administrators (
  operator text NOT NULL CHECK (operator = lower(btrim(operator)) AND operator <> ''),
  permission text NOT NULL DEFAULT 'settings.write' CHECK (permission IN ('settings.write')),
  subject_id bigint REFERENCES public.personnel_review_subjects(nocopk) ON DELETE SET NULL,
  active boolean NOT NULL DEFAULT true,
  granted_by text NOT NULL CHECK (btrim(granted_by) <> ''),
  granted_at timestamptz NOT NULL DEFAULT now(),
  note text,
  PRIMARY KEY (operator, permission)
);

COMMENT ON TABLE public.mp_setting_administrators IS
  'Database-owner-managed settings write authorization bridge (#91). Maintained outside Appsmith until normalized RBAC tables replace mp_setting_has_permission.';

REVOKE ALL ON TABLE
  public.application_settings,
  public.application_setting_history,
  public.mp_setting_administrators
FROM PUBLIC;

REVOKE ALL ON SEQUENCE
  public.application_setting_history_history_id_seq
FROM PUBLIC;

-- ---------------------------------------------------------------------------
-- 4. Operator identity resolution & central permission check
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.mp_setting_resolve_subject_id(p_operator text)
RETURNS bigint
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_norm text;
  v_email text;
  v_id bigint;
BEGIN
  v_norm := public.mp_normalize_operator_identity(p_operator);
  IF v_norm IS NULL THEN
    RETURN NULL;
  END IF;

  v_email := public.mp_operator_identity_email(v_norm);
  IF v_email IS NOT NULL THEN
    SELECT s.nocopk
      INTO v_id
    FROM public.personnel_review_subjects s
    WHERE lower(s.appsmith_email) = v_email
    ORDER BY s.nocopk
    LIMIT 1;
    RETURN v_id;
  END IF;

  SELECT s.nocopk
    INTO v_id
  FROM public.personnel_review_subjects s
  WHERE lower(COALESCE(s.appsmith_name, '')) = lower(v_norm)
     OR lower(COALESCE(s.full_name, '')) = lower(v_norm)
  ORDER BY
    CASE WHEN lower(COALESCE(s.appsmith_name, '')) = lower(v_norm) THEN 1 ELSE 2 END,
    s.nocopk
  LIMIT 1;

  RETURN v_id;
END;
$$;

-- Central authorization gate. A future RBAC migration replaces only this
-- function body to query normalized permission_groups/permissions tables.
CREATE OR REPLACE FUNCTION public.mp_setting_has_permission(
  p_operator text,
  p_permission text DEFAULT 'settings.write'
)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_op text;
  v_perm text := lower(btrim(COALESCE(p_permission, '')));
  v_admin record;
  v_subject_active boolean;
BEGIN
  IF v_perm NOT IN ('settings.write') THEN
    RETURN false;
  END IF;

  v_op := lower(COALESCE(public.mp_normalize_operator_identity(p_operator), ''));
  IF v_op = '' OR v_op IN ('system', 'migration', 'anonymous', 'unknown') THEN
    RETURN false;
  END IF;

  SELECT a.operator, a.subject_id, a.active
    INTO v_admin
  FROM public.mp_setting_administrators a
  WHERE a.operator = v_op
    AND a.permission = v_perm
    AND a.active = true;

  IF NOT FOUND THEN
    RETURN false;
  END IF;

  -- If the operator is linked to a personnel subject (explicitly or by email),
  -- deactivating that personnel subject immediately revokes write permission.
  IF v_admin.subject_id IS NOT NULL THEN
    SELECT s.active INTO v_subject_active
    FROM public.personnel_review_subjects s
    WHERE s.nocopk = v_admin.subject_id;
    IF FOUND AND COALESCE(v_subject_active, false) = false THEN
      RETURN false;
    END IF;
  ELSE
    SELECT s.active INTO v_subject_active
    FROM public.personnel_review_subjects s
    WHERE lower(s.appsmith_email) = v_op
    ORDER BY s.nocopk
    LIMIT 1;
    IF FOUND AND COALESCE(v_subject_active, false) = false THEN
      RETURN false;
    END IF;
  END IF;

  RETURN true;
END;
$$;

CREATE OR REPLACE FUNCTION public.mp_setting_grant_admin(
  p_operator text,
  p_granted_by text DEFAULT session_user,
  p_note text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_op text := lower(COALESCE(public.mp_normalize_operator_identity(p_operator), ''));
  v_granter text := NULLIF(btrim(COALESCE(p_granted_by, session_user)), '');
  v_subject_id bigint;
BEGIN
  IF v_op = '' OR v_op IN ('system', 'migration', 'anonymous', 'unknown') THEN
    RAISE EXCEPTION 'Provide a concrete operator identity (for example, an Appsmith email) to grant settings.write';
  END IF;
  IF v_granter IS NULL THEN
    RAISE EXCEPTION 'granted_by is required';
  END IF;

  v_subject_id := public.mp_setting_resolve_subject_id(v_op);

  INSERT INTO public.mp_setting_administrators (
    operator, permission, subject_id, active, granted_by, granted_at, note
  )
  VALUES (
    v_op, 'settings.write', v_subject_id, true, v_granter, clock_timestamp(), NULLIF(btrim(COALESCE(p_note, '')), '')
  )
  ON CONFLICT (operator, permission) DO UPDATE
  SET subject_id = COALESCE(EXCLUDED.subject_id, mp_setting_administrators.subject_id),
      active = true,
      granted_by = EXCLUDED.granted_by,
      granted_at = EXCLUDED.granted_at,
      note = COALESCE(EXCLUDED.note, mp_setting_administrators.note);

  RETURN jsonb_build_object(
    'operator', v_op,
    'permission', 'settings.write',
    'subject_id', v_subject_id,
    'active', true
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.mp_setting_revoke_admin(p_operator text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_op text := lower(COALESCE(public.mp_normalize_operator_identity(p_operator), ''));
  v_updated integer;
BEGIN
  IF v_op = '' THEN
    RAISE EXCEPTION 'operator is required';
  END IF;

  UPDATE public.mp_setting_administrators
  SET active = false
  WHERE operator = v_op
    AND permission = 'settings.write';
  GET DIAGNOSTICS v_updated = ROW_COUNT;

  RETURN jsonb_build_object(
    'operator', v_op,
    'permission', 'settings.write',
    'active', false,
    'updated', v_updated > 0
  );
END;
$$;

REVOKE ALL ON FUNCTION
  public.mp_setting_grant_admin(text, text, text),
  public.mp_setting_revoke_admin(text)
FROM PUBLIC;

-- ---------------------------------------------------------------------------
-- 5. Type, range, allowlist, and structured JSON validator
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.mp_setting_validate_value(
  p_value_type text,
  p_value_json jsonb,
  p_allowed_values jsonb DEFAULT NULL,
  p_min_value numeric DEFAULT NULL,
  p_max_value numeric DEFAULT NULL,
  p_validation_schema jsonb DEFAULT NULL
)
RETURNS void
LANGUAGE plpgsql
IMMUTABLE
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_typeof text;
  v_num numeric;
  v_text text;
  v_raw text;
  v_schema_type text;
  v_key text;
  v_req text;
  v_prop jsonb;
  v_prop_type text;
  v_prop_val jsonb;
  v_elem jsonb;
  v_elem_text text;
  v_seen text[];
  v_arr_len integer;
  v_scheme_ok boolean;
  v_scheme text;
BEGIN
  IF p_value_type NOT IN ('boolean', 'integer', 'numeric', 'text', 'json') THEN
    RAISE EXCEPTION 'Unsupported setting value_type: %', COALESCE(p_value_type, '(null)');
  END IF;

  IF p_value_json IS NULL OR jsonb_typeof(p_value_json) = 'null' THEN
    RAISE EXCEPTION 'Setting value cannot be null';
  END IF;

  v_typeof := jsonb_typeof(p_value_json);

  IF p_value_type = 'boolean' THEN
    IF v_typeof <> 'boolean' THEN
      RAISE EXCEPTION 'Expected a boolean value, got %', v_typeof;
    END IF;
    IF p_min_value IS NOT NULL OR p_max_value IS NOT NULL THEN
      RAISE EXCEPTION 'min_value/max_value are only valid for integer or numeric settings';
    END IF;

  ELSIF p_value_type = 'integer' THEN
    v_raw := p_value_json::text;
    IF v_typeof <> 'number' OR v_raw !~ '^-?[0-9]+$' THEN
      RAISE EXCEPTION 'Expected a whole integer value, got %', v_raw;
    END IF;
    v_num := v_raw::numeric;
    IF v_num < -2147483648 OR v_num > 2147483647 THEN
      RAISE EXCEPTION 'Integer value % is outside 32-bit integer range', v_raw;
    END IF;
    IF p_min_value IS NOT NULL AND v_num < p_min_value THEN
      RAISE EXCEPTION 'Value % is below the minimum allowed value (%)', v_num, p_min_value;
    END IF;
    IF p_max_value IS NOT NULL AND v_num > p_max_value THEN
      RAISE EXCEPTION 'Value % exceeds the maximum allowed value (%)', v_num, p_max_value;
    END IF;

  ELSIF p_value_type = 'numeric' THEN
    IF v_typeof <> 'number' THEN
      RAISE EXCEPTION 'Expected a numeric value, got %', v_typeof;
    END IF;
    v_num := (p_value_json #>> '{}')::numeric;
    IF p_min_value IS NOT NULL AND v_num < p_min_value THEN
      RAISE EXCEPTION 'Value % is below the minimum allowed value (%)', v_num, p_min_value;
    END IF;
    IF p_max_value IS NOT NULL AND v_num > p_max_value THEN
      RAISE EXCEPTION 'Value % exceeds the maximum allowed value (%)', v_num, p_max_value;
    END IF;

  ELSIF p_value_type = 'text' THEN
    IF v_typeof <> 'string' THEN
      RAISE EXCEPTION 'Expected a text string value, got %', v_typeof;
    END IF;
    IF p_min_value IS NOT NULL OR p_max_value IS NOT NULL THEN
      RAISE EXCEPTION 'min_value/max_value are only valid for integer or numeric settings';
    END IF;
    v_text := p_value_json #>> '{}';
    IF p_validation_schema IS NOT NULL THEN
      IF COALESCE((p_validation_schema->>'allow_blank')::boolean, false) = false
         AND btrim(v_text) = '' THEN
        RAISE EXCEPTION 'Text value cannot be blank';
      END IF;
      IF p_validation_schema ? 'min_length' AND length(v_text) < (p_validation_schema->>'min_length')::integer THEN
        RAISE EXCEPTION 'Text value is shorter than minimum length (%)', p_validation_schema->>'min_length';
      END IF;
      IF p_validation_schema ? 'max_length' AND length(v_text) > (p_validation_schema->>'max_length')::integer THEN
        RAISE EXCEPTION 'Text value exceeds maximum length (%)', p_validation_schema->>'max_length';
      END IF;
      IF p_validation_schema ? 'pattern' AND v_text !~ (p_validation_schema->>'pattern') THEN
        RAISE EXCEPTION 'Text value does not match the required format';
      END IF;
      IF p_validation_schema ? 'url_schemes' THEN
        IF v_text ~ '\s' OR v_text ~ '@' THEN
          RAISE EXCEPTION 'URL must not contain whitespace or embedded credentials';
        END IF;
        v_scheme_ok := false;
        FOR v_scheme IN SELECT jsonb_array_elements_text(p_validation_schema->'url_schemes') LOOP
          IF lower(v_text) LIKE lower(v_scheme) || '://%' THEN
            v_scheme_ok := true;
            EXIT;
          END IF;
        END LOOP;
        IF NOT v_scheme_ok OR v_text !~* '^[a-z][a-z0-9+.-]*://[a-z0-9.-]+(:[0-9]+)?(/[^[:space:]]*)?$' THEN
          RAISE EXCEPTION 'URL must use an allowed scheme (%) and valid host', p_validation_schema->>'url_schemes';
        END IF;
      END IF;
    END IF;

  ELSIF p_value_type = 'json' THEN
    IF v_typeof NOT IN ('object', 'array') THEN
      RAISE EXCEPTION 'Expected a structured JSON object or array, got %', v_typeof;
    END IF;
    IF p_min_value IS NOT NULL OR p_max_value IS NOT NULL THEN
      RAISE EXCEPTION 'min_value/max_value are only valid for integer or numeric settings';
    END IF;
    IF p_validation_schema IS NOT NULL THEN
      v_schema_type := p_validation_schema->>'type';
      IF v_schema_type IS NOT NULL AND v_typeof <> v_schema_type THEN
        RAISE EXCEPTION 'Expected a JSON %, got %', v_schema_type, v_typeof;
      END IF;

      IF v_typeof = 'object' THEN
        IF p_validation_schema ? 'allowed_keys' THEN
          FOR v_key IN SELECT jsonb_object_keys(p_value_json) LOOP
            IF NOT EXISTS (
              SELECT 1 FROM jsonb_array_elements_text(p_validation_schema->'allowed_keys') AS t(ak)
              WHERE t.ak = v_key
            ) THEN
              RAISE EXCEPTION 'Unknown JSON property: %', v_key;
            END IF;
          END LOOP;
        END IF;

        IF p_validation_schema ? 'required_keys' THEN
          FOR v_req IN SELECT jsonb_array_elements_text(p_validation_schema->'required_keys') LOOP
            IF NOT (p_value_json ? v_req) THEN
              RAISE EXCEPTION 'Missing required JSON property: %', v_req;
            END IF;
          END LOOP;
        END IF;

        IF p_validation_schema ? 'properties' THEN
          FOR v_key IN SELECT jsonb_object_keys(p_value_json) LOOP
            IF (p_validation_schema->'properties') ? v_key THEN
              v_prop := p_validation_schema->'properties'->v_key;
              v_prop_type := v_prop->>'type';
              v_prop_val := p_value_json->v_key;

              IF v_prop_type = 'string_array' THEN
                IF jsonb_typeof(v_prop_val) <> 'array' THEN
                  RAISE EXCEPTION 'Property % must be a JSON array of strings', v_key;
                END IF;
                v_arr_len := jsonb_array_length(v_prop_val);
                IF v_prop ? 'min_items' AND v_arr_len < (v_prop->>'min_items')::integer THEN
                  RAISE EXCEPTION 'Property % requires at least % item(s)', v_key, v_prop->>'min_items';
                END IF;
                IF v_prop ? 'max_items' AND v_arr_len > (v_prop->>'max_items')::integer THEN
                  RAISE EXCEPTION 'Property % allows at most % item(s)', v_key, v_prop->>'max_items';
                END IF;
                v_seen := ARRAY[]::text[];
                FOR v_elem IN SELECT jsonb_array_elements(v_prop_val) LOOP
                  IF jsonb_typeof(v_elem) <> 'string' THEN
                    RAISE EXCEPTION 'Property % elements must be strings', v_key;
                  END IF;
                  v_elem_text := v_elem #>> '{}';
                  IF btrim(v_elem_text) = '' THEN
                    RAISE EXCEPTION 'Property % elements cannot be blank', v_key;
                  END IF;
                  IF COALESCE((v_prop->>'unique_items')::boolean, true) AND v_elem_text = ANY(v_seen) THEN
                    RAISE EXCEPTION 'Property % contains duplicate value: %', v_key, v_elem_text;
                  END IF;
                  v_seen := array_append(v_seen, v_elem_text);
                  IF v_prop ? 'allowed_values' AND NOT EXISTS (
                    SELECT 1 FROM jsonb_array_elements_text(v_prop->'allowed_values') AS t(av)
                    WHERE t.av = v_elem_text
                  ) THEN
                    RAISE EXCEPTION 'Property % value "%" is not in the allowlist', v_key, v_elem_text;
                  END IF;
                END LOOP;
                IF v_prop ? 'required_values' THEN
                  FOR v_req IN SELECT jsonb_array_elements_text(v_prop->'required_values') LOOP
                    IF NOT (v_req = ANY(v_seen)) THEN
                      RAISE EXCEPTION 'Property % must include mandatory value "%"', v_key, v_req;
                    END IF;
                  END LOOP;
                END IF;
              ELSIF v_prop_type IN ('boolean', 'integer', 'numeric', 'text') THEN
                PERFORM public.mp_setting_validate_value(
                  v_prop_type,
                  v_prop_val,
                  v_prop->'allowed_values',
                  (v_prop->>'min_value')::numeric,
                  (v_prop->>'max_value')::numeric,
                  v_prop->'validation_schema'
                );
              ELSE
                RAISE EXCEPTION 'Unsupported property schema type "%" for key "%"', COALESCE(v_prop_type, '(null)'), v_key;
              END IF;
            END IF;
          END LOOP;
        END IF;

      ELSIF v_typeof = 'array' THEN
        v_arr_len := jsonb_array_length(p_value_json);
        IF p_validation_schema ? 'min_items' AND v_arr_len < (p_validation_schema->>'min_items')::integer THEN
          RAISE EXCEPTION 'Array requires at least % item(s)', p_validation_schema->>'min_items';
        END IF;
        IF p_validation_schema ? 'max_items' AND v_arr_len > (p_validation_schema->>'max_items')::integer THEN
          RAISE EXCEPTION 'Array allows at most % item(s)', p_validation_schema->>'max_items';
        END IF;
        v_prop_type := COALESCE(p_validation_schema->>'item_type', 'text');
        v_seen := ARRAY[]::text[];
        FOR v_elem IN SELECT jsonb_array_elements(p_value_json) LOOP
          PERFORM public.mp_setting_validate_value(
            v_prop_type,
            v_elem,
            p_validation_schema->'allowed_values',
            (p_validation_schema->>'min_value')::numeric,
            (p_validation_schema->>'max_value')::numeric,
            NULL
          );
          v_elem_text := v_elem::text;
          IF COALESCE((p_validation_schema->>'unique_items')::boolean, true) AND v_elem_text = ANY(v_seen) THEN
            RAISE EXCEPTION 'Array contains duplicate value: %', v_elem_text;
          END IF;
          v_seen := array_append(v_seen, v_elem_text);
        END LOOP;
        IF p_validation_schema ? 'required_values' THEN
          FOR v_elem IN SELECT jsonb_array_elements(p_validation_schema->'required_values') LOOP
            IF NOT (v_elem::text = ANY(v_seen)) THEN
              RAISE EXCEPTION 'Array must include mandatory value %', v_elem::text;
            END IF;
          END LOOP;
        END IF;
      END IF;
    END IF;
  END IF;

  IF p_allowed_values IS NOT NULL THEN
    IF jsonb_typeof(p_allowed_values) <> 'array' OR jsonb_array_length(p_allowed_values) = 0 THEN
      RAISE EXCEPTION 'allowed_values must be a non-empty JSON array';
    END IF;
    IF NOT EXISTS (
      SELECT 1
      FROM jsonb_array_elements(p_allowed_values) AS t(e)
      WHERE jsonb_typeof(t.e) = jsonb_typeof(p_value_json)
        AND t.e = p_value_json
    ) THEN
      RAISE EXCEPTION 'Value % is not in allowed_values %', p_value_json::text, p_allowed_values::text;
    END IF;
  END IF;
END;
$$;

-- Trigger defense-in-depth: prevent invalid typed rows even via direct SQL.
CREATE OR REPLACE FUNCTION public.mp_application_settings_validate_row()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_elem jsonb;
BEGIN
  IF NEW.allowed_values IS NOT NULL THEN
    FOR v_elem IN SELECT jsonb_array_elements(NEW.allowed_values) LOOP
      PERFORM public.mp_setting_validate_value(
        NEW.value_type, v_elem, NULL, NEW.min_value, NEW.max_value, NEW.validation_schema
      );
    END LOOP;
  END IF;

  PERFORM public.mp_setting_validate_value(
    NEW.value_type, NEW.default_value_json, NEW.allowed_values, NEW.min_value, NEW.max_value, NEW.validation_schema
  );
  PERFORM public.mp_setting_validate_value(
    NEW.value_type, NEW.value_json, NEW.allowed_values, NEW.min_value, NEW.max_value, NEW.validation_schema
  );

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_application_settings_validate_row ON public.application_settings;
CREATE TRIGGER trg_application_settings_validate_row
BEFORE INSERT OR UPDATE ON public.application_settings
FOR EACH ROW
EXECUTE FUNCTION public.mp_application_settings_validate_row();

-- ---------------------------------------------------------------------------
-- 6. Idempotent setting registration helper (owner / migration only)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.mp_setting_register(
  p_setting_key text,
  p_setting_group text,
  p_display_name text,
  p_description text,
  p_value_type text,
  p_default_value_json jsonb,
  p_allowed_values jsonb DEFAULT NULL,
  p_min_value numeric DEFAULT NULL,
  p_max_value numeric DEFAULT NULL,
  p_validation_schema jsonb DEFAULT NULL,
  p_admin_editable boolean DEFAULT true,
  p_restart_required boolean DEFAULT false,
  p_sort_order integer DEFAULT 100,
  p_implementation_status text DEFAULT 'implemented',
  p_registered_by text DEFAULT 'migration'
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_key text := lower(btrim(COALESCE(p_setting_key, '')));
  v_group text := btrim(COALESCE(p_setting_group, ''));
  v_name text := btrim(COALESCE(p_display_name, ''));
  v_desc text := COALESCE(p_description, '');
  v_actor text := COALESCE(NULLIF(public.mp_normalize_operator_identity(p_registered_by), ''), 'migration');
  v_existing public.application_settings%ROWTYPE;
BEGIN
  IF v_key !~ '^[a-z][a-z0-9_]*(\.[a-z][a-z0-9_]*)+$' THEN
    RAISE EXCEPTION 'Invalid namespaced setting_key: %', COALESCE(p_setting_key, '(null)');
  END IF;
  IF v_key ~* '(^|[._])(password|passwd|secret|api_key|apikey|token|private_key|credential|credentials|auth_header|bearer)([._]|$)' THEN
    RAISE EXCEPTION 'Secret or credential keys are forbidden in application_settings: %', v_key;
  END IF;
  IF v_group = '' OR v_name = '' THEN
    RAISE EXCEPTION 'setting_group and display_name are required for %', v_key;
  END IF;
  IF p_implementation_status NOT IN ('implemented', 'prospective') THEN
    RAISE EXCEPTION 'implementation_status must be implemented or prospective';
  END IF;

  PERFORM public.mp_setting_validate_value(
    p_value_type, p_default_value_json, p_allowed_values, p_min_value, p_max_value, p_validation_schema
  );

  SELECT * INTO v_existing
  FROM public.application_settings
  WHERE setting_key = v_key
  FOR UPDATE;

  IF NOT FOUND THEN
    INSERT INTO public.application_settings (
      setting_key, setting_group, display_name, description, implementation_status,
      value_type, value_json, default_value_json, allowed_values, min_value, max_value,
      validation_schema, admin_editable, restart_required, sort_order, version,
      created_at, updated_at, updated_by, updated_by_subject_id
    )
    VALUES (
      v_key, v_group, v_name, v_desc, p_implementation_status,
      p_value_type, p_default_value_json, p_default_value_json, p_allowed_values, p_min_value, p_max_value,
      p_validation_schema, COALESCE(p_admin_editable, true), COALESCE(p_restart_required, false),
      COALESCE(p_sort_order, 100), 1,
      clock_timestamp(), clock_timestamp(), v_actor, NULL
    );

    INSERT INTO public.application_setting_history (
      setting_key, action, old_value_json, new_value_json, setting_version,
      changed_at, changed_by, changed_by_subject_id, change_reason, db_role
    )
    VALUES (
      v_key, 'register', NULL, p_default_value_json, 1,
      clock_timestamp(), v_actor, NULL, 'Initial setting registration', session_user
    );

    RETURN jsonb_build_object(
      'setting_key', v_key,
      'action', 'registered',
      'value_json', p_default_value_json,
      'default_value_json', p_default_value_json,
      'version', 1
    );
  END IF;

  IF v_existing.value_type <> p_value_type THEN
    RAISE EXCEPTION 'Cannot change value_type of setting % from % to %', v_key, v_existing.value_type, p_value_type;
  END IF;

  -- Preserve administrator-selected value_json, version, updated_at, and updated_by.
  -- Validate that the preserved value still satisfies any updated constraints.
  PERFORM public.mp_setting_validate_value(
    p_value_type, v_existing.value_json, p_allowed_values, p_min_value, p_max_value, p_validation_schema
  );

  UPDATE public.application_settings
  SET setting_group = v_group,
      display_name = v_name,
      description = v_desc,
      implementation_status = p_implementation_status,
      default_value_json = p_default_value_json,
      allowed_values = p_allowed_values,
      min_value = p_min_value,
      max_value = p_max_value,
      validation_schema = p_validation_schema,
      admin_editable = COALESCE(p_admin_editable, true),
      restart_required = COALESCE(p_restart_required, false),
      sort_order = COALESCE(p_sort_order, 100)
  WHERE setting_key = v_key;

  RETURN jsonb_build_object(
    'setting_key', v_key,
    'action', 'preserved',
    'value_json', v_existing.value_json,
    'default_value_json', p_default_value_json,
    'version', v_existing.version
  );
END;
$$;

REVOKE ALL ON FUNCTION public.mp_setting_register(
  text, text, text, text, text, jsonb, jsonb, numeric, numeric, jsonb, boolean, boolean, integer, text, text
) FROM PUBLIC;

-- ---------------------------------------------------------------------------
-- 7. Canonical typed getter functions (safe fallback when setting is absent)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.mp_setting_get_boolean(
  p_setting_key text,
  p_default boolean DEFAULT NULL
)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_type text;
  v_val jsonb;
BEGIN
  SELECT value_type, COALESCE(value_json, default_value_json)
    INTO v_type, v_val
  FROM public.application_settings
  WHERE setting_key = p_setting_key;

  IF NOT FOUND OR v_val IS NULL OR jsonb_typeof(v_val) = 'null' THEN
    RETURN p_default;
  END IF;
  IF v_type <> 'boolean' THEN
    RAISE EXCEPTION 'Application setting "%" has type %, not boolean', p_setting_key, v_type;
  END IF;
  RETURN (v_val #>> '{}')::boolean;
END;
$$;

CREATE OR REPLACE FUNCTION public.mp_setting_get_integer(
  p_setting_key text,
  p_default integer DEFAULT NULL
)
RETURNS integer
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_type text;
  v_val jsonb;
BEGIN
  SELECT value_type, COALESCE(value_json, default_value_json)
    INTO v_type, v_val
  FROM public.application_settings
  WHERE setting_key = p_setting_key;

  IF NOT FOUND OR v_val IS NULL OR jsonb_typeof(v_val) = 'null' THEN
    RETURN p_default;
  END IF;
  IF v_type <> 'integer' THEN
    RAISE EXCEPTION 'Application setting "%" has type %, not integer', p_setting_key, v_type;
  END IF;
  RETURN (v_val #>> '{}')::integer;
END;
$$;

CREATE OR REPLACE FUNCTION public.mp_setting_get_numeric(
  p_setting_key text,
  p_default numeric DEFAULT NULL
)
RETURNS numeric
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_type text;
  v_val jsonb;
BEGIN
  SELECT value_type, COALESCE(value_json, default_value_json)
    INTO v_type, v_val
  FROM public.application_settings
  WHERE setting_key = p_setting_key;

  IF NOT FOUND OR v_val IS NULL OR jsonb_typeof(v_val) = 'null' THEN
    RETURN p_default;
  END IF;
  IF v_type NOT IN ('numeric', 'integer') THEN
    RAISE EXCEPTION 'Application setting "%" has type %, not numeric', p_setting_key, v_type;
  END IF;
  RETURN (v_val #>> '{}')::numeric;
END;
$$;

CREATE OR REPLACE FUNCTION public.mp_setting_get_text(
  p_setting_key text,
  p_default text DEFAULT NULL
)
RETURNS text
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_type text;
  v_val jsonb;
BEGIN
  SELECT value_type, COALESCE(value_json, default_value_json)
    INTO v_type, v_val
  FROM public.application_settings
  WHERE setting_key = p_setting_key;

  IF NOT FOUND OR v_val IS NULL OR jsonb_typeof(v_val) = 'null' THEN
    RETURN p_default;
  END IF;
  IF v_type <> 'text' THEN
    RAISE EXCEPTION 'Application setting "%" has type %, not text', p_setting_key, v_type;
  END IF;
  RETURN v_val #>> '{}';
END;
$$;

CREATE OR REPLACE FUNCTION public.mp_setting_get_json(
  p_setting_key text,
  p_default jsonb DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_type text;
  v_val jsonb;
BEGIN
  SELECT value_type, COALESCE(value_json, default_value_json)
    INTO v_type, v_val
  FROM public.application_settings
  WHERE setting_key = p_setting_key;

  IF NOT FOUND OR v_val IS NULL OR jsonb_typeof(v_val) = 'null' THEN
    RETURN p_default;
  END IF;
  IF v_type <> 'json' THEN
    RAISE EXCEPTION 'Application setting "%" has type %, not json', p_setting_key, v_type;
  END IF;
  RETURN v_val;
END;
$$;

-- ---------------------------------------------------------------------------
-- 8. Validated & audited setter and reset-to-default functions
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.mp_setting_set(
  p_setting_key text,
  p_value_json jsonb,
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
  v_row public.application_settings%ROWTYPE;
  v_subject_id bigint;
  v_now timestamptz;
  v_new_version bigint;
  v_history_id bigint;
BEGIN
  IF v_operator = '' THEN
    RAISE EXCEPTION 'An authenticated operator identity is required to modify application settings';
  END IF;

  IF NOT public.mp_setting_has_permission(v_operator, 'settings.write') THEN
    RAISE EXCEPTION 'Operator % is not authorized to modify application settings (requires settings.write)', v_operator;
  END IF;

  IF v_reason IS NOT NULL AND length(v_reason) > 500 THEN
    RAISE EXCEPTION 'Change reason must be 500 characters or fewer';
  END IF;

  SELECT * INTO v_row
  FROM public.application_settings
  WHERE setting_key = p_setting_key
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Unknown application setting: %', COALESCE(p_setting_key, '(null)');
  END IF;

  IF NOT v_row.admin_editable THEN
    RAISE EXCEPTION 'Setting "%" is read-only and cannot be edited through administration settings', v_row.setting_key;
  END IF;

  IF p_expected_version IS NOT NULL AND v_row.version <> p_expected_version THEN
    RAISE EXCEPTION 'Setting "%" was modified concurrently (expected version %, current version %); refresh and review before saving',
      v_row.setting_key, p_expected_version, v_row.version;
  END IF;

  PERFORM public.mp_setting_validate_value(
    v_row.value_type,
    p_value_json,
    v_row.allowed_values,
    v_row.min_value,
    v_row.max_value,
    v_row.validation_schema
  );

  IF v_row.value_json = p_value_json AND jsonb_typeof(v_row.value_json) = jsonb_typeof(p_value_json) THEN
    RETURN jsonb_build_object(
      'ok', true,
      'changed', false,
      'setting_key', v_row.setting_key,
      'value_json', v_row.value_json,
      'default_value_json', v_row.default_value_json,
      'version', v_row.version,
      'updated_at', v_row.updated_at,
      'updated_by', v_row.updated_by,
      'restart_required', v_row.restart_required
    );
  END IF;

  v_subject_id := public.mp_setting_resolve_subject_id(v_operator);
  v_now := clock_timestamp();
  v_new_version := v_row.version + 1;

  UPDATE public.application_settings
  SET value_json = p_value_json,
      version = v_new_version,
      updated_at = v_now,
      updated_by = v_operator,
      updated_by_subject_id = v_subject_id
  WHERE setting_key = v_row.setting_key;

  INSERT INTO public.application_setting_history (
    setting_key, action, old_value_json, new_value_json, setting_version,
    changed_at, changed_by, changed_by_subject_id, change_reason, db_role
  )
  VALUES (
    v_row.setting_key, 'set', v_row.value_json, p_value_json, v_new_version,
    v_now, v_operator, v_subject_id, v_reason, session_user
  )
  RETURNING history_id INTO v_history_id;

  RETURN jsonb_build_object(
    'ok', true,
    'changed', true,
    'setting_key', v_row.setting_key,
    'old_value_json', v_row.value_json,
    'value_json', p_value_json,
    'default_value_json', v_row.default_value_json,
    'version', v_new_version,
    'updated_at', v_now,
    'updated_by', v_operator,
    'history_id', v_history_id,
    'restart_required', v_row.restart_required
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.mp_setting_reset(
  p_setting_key text,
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
  v_reason text := COALESCE(NULLIF(btrim(COALESCE(p_reason, '')), ''), 'Reset to default');
  v_row public.application_settings%ROWTYPE;
  v_subject_id bigint;
  v_now timestamptz;
  v_new_version bigint;
  v_history_id bigint;
BEGIN
  IF v_operator = '' THEN
    RAISE EXCEPTION 'An authenticated operator identity is required to reset application settings';
  END IF;

  IF NOT public.mp_setting_has_permission(v_operator, 'settings.write') THEN
    RAISE EXCEPTION 'Operator % is not authorized to modify application settings (requires settings.write)', v_operator;
  END IF;

  IF length(v_reason) > 500 THEN
    RAISE EXCEPTION 'Change reason must be 500 characters or fewer';
  END IF;

  SELECT * INTO v_row
  FROM public.application_settings
  WHERE setting_key = p_setting_key
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Unknown application setting: %', COALESCE(p_setting_key, '(null)');
  END IF;

  IF NOT v_row.admin_editable THEN
    RAISE EXCEPTION 'Setting "%" is read-only and cannot be reset through administration settings', v_row.setting_key;
  END IF;

  IF p_expected_version IS NOT NULL AND v_row.version <> p_expected_version THEN
    RAISE EXCEPTION 'Setting "%" was modified concurrently (expected version %, current version %); refresh and review before resetting',
      v_row.setting_key, p_expected_version, v_row.version;
  END IF;

  PERFORM public.mp_setting_validate_value(
    v_row.value_type,
    v_row.default_value_json,
    v_row.allowed_values,
    v_row.min_value,
    v_row.max_value,
    v_row.validation_schema
  );

  IF v_row.value_json = v_row.default_value_json
     AND jsonb_typeof(v_row.value_json) = jsonb_typeof(v_row.default_value_json) THEN
    RETURN jsonb_build_object(
      'ok', true,
      'changed', false,
      'reset', false,
      'setting_key', v_row.setting_key,
      'value_json', v_row.value_json,
      'default_value_json', v_row.default_value_json,
      'version', v_row.version,
      'updated_at', v_row.updated_at,
      'updated_by', v_row.updated_by,
      'restart_required', v_row.restart_required
    );
  END IF;

  v_subject_id := public.mp_setting_resolve_subject_id(v_operator);
  v_now := clock_timestamp();
  v_new_version := v_row.version + 1;

  UPDATE public.application_settings
  SET value_json = v_row.default_value_json,
      version = v_new_version,
      updated_at = v_now,
      updated_by = v_operator,
      updated_by_subject_id = v_subject_id
  WHERE setting_key = v_row.setting_key;

  INSERT INTO public.application_setting_history (
    setting_key, action, old_value_json, new_value_json, setting_version,
    changed_at, changed_by, changed_by_subject_id, change_reason, db_role
  )
  VALUES (
    v_row.setting_key, 'reset', v_row.value_json, v_row.default_value_json, v_new_version,
    v_now, v_operator, v_subject_id, v_reason, session_user
  )
  RETURNING history_id INTO v_history_id;

  RETURN jsonb_build_object(
    'ok', true,
    'changed', true,
    'reset', true,
    'setting_key', v_row.setting_key,
    'old_value_json', v_row.value_json,
    'value_json', v_row.default_value_json,
    'default_value_json', v_row.default_value_json,
    'version', v_new_version,
    'updated_at', v_now,
    'updated_by', v_operator,
    'history_id', v_history_id,
    'restart_required', v_row.restart_required
  );
END;
$$;

-- ---------------------------------------------------------------------------
-- 9. Appsmith Administration -> Settings RPCs
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.mp_settings_admin_list(
  p_operator text DEFAULT NULL,
  p_group text DEFAULT NULL,
  p_search text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_op text := lower(COALESCE(public.mp_normalize_operator_identity(p_operator), ''));
  v_group text := NULLIF(btrim(COALESCE(p_group, '')), '');
  v_search text := NULLIF(btrim(COALESCE(p_search, '')), '');
  v_can_write boolean := public.mp_setting_has_permission(v_op, 'settings.write');
  v_groups jsonb;
  v_rows jsonb;
BEGIN
  SELECT COALESCE(jsonb_agg(g ORDER BY g), '[]'::jsonb)
    INTO v_groups
  FROM (
    SELECT DISTINCT setting_group AS g
    FROM public.application_settings
  ) grp;

  SELECT COALESCE(jsonb_agg(
    jsonb_build_object(
      'setting_key', s.setting_key,
      'setting_group', s.setting_group,
      'display_name', s.display_name,
      'description', s.description,
      'implementation_status', s.implementation_status,
      'value_type', s.value_type,
      'value_json', s.value_json,
      'default_value_json', s.default_value_json,
      'is_modified', (s.value_json IS DISTINCT FROM s.default_value_json),
      'allowed_values', s.allowed_values,
      'min_value', s.min_value,
      'max_value', s.max_value,
      'validation_schema', s.validation_schema,
      'admin_editable', s.admin_editable,
      'restart_required', s.restart_required,
      'sort_order', s.sort_order,
      'version', s.version,
      'updated_at', s.updated_at,
      'updated_by', s.updated_by
    )
    ORDER BY s.setting_group, s.sort_order, s.setting_key
  ), '[]'::jsonb)
    INTO v_rows
  FROM public.application_settings s
  WHERE (v_group IS NULL OR v_group = 'ALL' OR s.setting_group = v_group)
    AND (
      v_search IS NULL
      OR s.setting_key ILIKE '%' || v_search || '%'
      OR s.display_name ILIKE '%' || v_search || '%'
      OR s.description ILIKE '%' || v_search || '%'
      OR s.setting_group ILIKE '%' || v_search || '%'
    );

  RETURN jsonb_build_object(
    'operator', NULLIF(v_op, ''),
    'can_write', v_can_write,
    'permission_checked', 'settings.write',
    'groups', v_groups,
    'settings', v_rows
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.mp_settings_admin_history(
  p_setting_key text DEFAULT NULL,
  p_limit integer DEFAULT 100
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_key text := NULLIF(btrim(COALESCE(p_setting_key, '')), '');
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
        'setting_key', h.setting_key,
        'display_name', s.display_name,
        'setting_group', s.setting_group,
        'action', h.action,
        'old_value_json', h.old_value_json,
        'new_value_json', h.new_value_json,
        'setting_version', h.setting_version,
        'changed_at', h.changed_at,
        'changed_by', h.changed_by,
        'change_reason', h.change_reason
      ) AS row_obj
    FROM public.application_setting_history h
    JOIN public.application_settings s ON s.setting_key = h.setting_key
    WHERE v_key IS NULL OR h.setting_key = v_key
    ORDER BY h.changed_at DESC, h.history_id DESC
    LIMIT v_limit
  ) sub;

  RETURN jsonb_build_object(
    'setting_key', v_key,
    'limit', v_limit,
    'history', v_rows
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.mp_settings_admin_action(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_action text := lower(btrim(COALESCE(p->>'action', '')));
  v_key text := NULLIF(btrim(COALESCE(p->>'setting_key', '')), '');
  v_operator text := p->>'operator';
  v_reason text := p->>'reason';
  v_expected_version bigint;
BEGIN
  IF p IS NULL OR jsonb_typeof(p) <> 'object' THEN
    RAISE EXCEPTION 'Settings action payload must be a JSON object';
  END IF;
  IF v_key IS NULL THEN
    RAISE EXCEPTION 'setting_key is required';
  END IF;
  IF p ? 'expected_version' AND NULLIF(btrim(COALESCE(p->>'expected_version', '')), '') IS NOT NULL THEN
    v_expected_version := (p->>'expected_version')::bigint;
  END IF;

  IF v_action = 'set' THEN
    IF NOT (p ? 'value_json') THEN
      RAISE EXCEPTION 'value_json is required for action set';
    END IF;
    RETURN public.mp_setting_set(v_key, p->'value_json', v_operator, v_reason, v_expected_version);
  ELSIF v_action = 'reset' THEN
    RETURN public.mp_setting_reset(v_key, v_operator, v_reason, v_expected_version);
  ELSE
    RAISE EXCEPTION 'Unsupported settings action: %. Use set or reset.', COALESCE(NULLIF(v_action, ''), '(blank)');
  END IF;
END;
$$;

-- Revoke PUBLIC execution on every SECURITY DEFINER routine so restricted
-- commerce/shipping/catalog/stock-publisher roles never inherit settings access.
-- Database owners retain execution; dedicated non-owner app roles receive
-- least-privilege grants via schema/pgsql/ops/settings_role_grants.sql.
REVOKE ALL ON FUNCTION
  public.mp_setting_resolve_subject_id(text),
  public.mp_setting_has_permission(text, text),
  public.mp_setting_grant_admin(text, text, text),
  public.mp_setting_revoke_admin(text),
  public.mp_setting_register(text, text, text, text, text, jsonb, jsonb, numeric, numeric, jsonb, boolean, boolean, integer, text, text),
  public.mp_setting_get_boolean(text, boolean),
  public.mp_setting_get_integer(text, integer),
  public.mp_setting_get_numeric(text, numeric),
  public.mp_setting_get_text(text, text),
  public.mp_setting_get_json(text, jsonb),
  public.mp_setting_set(text, jsonb, text, text, bigint),
  public.mp_setting_reset(text, text, text, bigint),
  public.mp_settings_admin_list(text, text, text),
  public.mp_settings_admin_history(text, integer),
  public.mp_settings_admin_action(jsonb)
FROM PUBLIC;

-- ---------------------------------------------------------------------------
-- 10. Idempotent initial setting registrations
--     Prospective settings are explicitly marked 'prospective' and do NOT
--     activate providers, payment processors, forecasting, or QR policies.
-- ---------------------------------------------------------------------------
DO $seed_settings$
BEGIN
  -- System (implemented, read-only operational reference)
  PERFORM public.mp_setting_register(
    'system.cultivation_operating_timezone',
    'System',
    'Cultivation operating timezone',
    'Canonical operating timezone centralized in mp_cultivation_operating_date(). Read-only: changing the cultivation calendar requires a reviewed database migration.',
    'text',
    '"America/Denver"'::jsonb,
    NULL, NULL, NULL,
    '{"allow_blank": false, "max_length": 64}'::jsonb,
    false, false, 10, 'implemented', 'migration 107'
  );

  -- Forecasting (prospective: ready for #90 historical lifecycle forecasting)
  PERFORM public.mp_setting_register(
    'forecasting.enabled',
    'Forecasting',
    'Enable lifecycle forecasting',
    'Prospective (#90): controls whether inoculation and Spawn to Bulk workflows calculate and persist historical lifecycle forecasts. Registering this setting does not activate forecasting until #90 is deployed.',
    'boolean',
    'true'::jsonb,
    NULL, NULL, NULL, NULL,
    true, false, 10, 'prospective', 'migration 107'
  );

  PERFORM public.mp_setting_register(
    'forecasting.colonization_min_observations',
    'Forecasting',
    'Colonization minimum observations',
    'Prospective (#90): minimum number of completed compatible historical colonization observations required before publishing an anticipated colonization date.',
    'integer',
    '1'::jsonb,
    NULL, 1, 1000, NULL,
    true, false, 20, 'prospective', 'migration 107'
  );

  PERFORM public.mp_setting_register(
    'forecasting.first_flush_min_observations',
    'Forecasting',
    'First flush minimum observations',
    'Prospective (#90): minimum number of completed Fruiting Start to First Harvest observations required before publishing a first-flush duration forecast.',
    'integer',
    '1'::jsonb,
    NULL, 1, 1000, NULL,
    true, false, 30, 'prospective', 'migration 107'
  );

  PERFORM public.mp_setting_register(
    'forecasting.minimum_confidence_to_display',
    'Forecasting',
    'Minimum confidence to display (%)',
    'Prospective (#90): suppresses forecasts whose calculated confidence (0-100) falls below this threshold, displaying Unknown instead.',
    'integer',
    '0'::jsonb,
    NULL, 0, 100, NULL,
    true, false, 40, 'prospective', 'migration 107'
  );

  PERFORM public.mp_setting_register(
    'forecasting.history_window_days',
    'Forecasting',
    'Forecasting history window (days)',
    'Prospective (#90): 0 uses all qualifying historical observations; a positive number restricts historical observations to the most recent N days.',
    'integer',
    '0'::jsonb,
    NULL, 0, 3650, NULL,
    true, false, 50, 'prospective', 'migration 107'
  );

  -- QR Context (prospective: ready for #204 per-interface QR candidate grouping)
  -- Mandatory eligibility (fruiting stage, exact strain, quantity/volume, expiry,
  -- contamination, holds, and transaction guards) is NEVER overridable here.
  PERFORM public.mp_setting_register(
    'qr_context.harvest',
    'QR Context',
    'QR candidate grouping — Harvest',
    'Prospective (#204): allowlisted peer grouping dimensions for Harvest QR scanning. Mandatory Harvest eligibility (currently fruiting, exact canonical strain, harvest-eligible categories, non-terminal) cannot be weakened by settings.',
    'json',
    '{"grouping_dimensions": ["strain_id"]}'::jsonb,
    NULL, NULL, NULL,
    '{
      "type": "object",
      "required_keys": ["grouping_dimensions"],
      "allowed_keys": ["grouping_dimensions"],
      "properties": {
        "grouping_dimensions": {
          "type": "string_array",
          "required_values": ["strain_id"],
          "allowed_values": ["strain_id", "item_category", "item_id", "location_id"],
          "unique_items": true,
          "min_items": 1,
          "max_items": 4
        }
      }
    }'::jsonb,
    true, false, 10, 'prospective', 'migration 107'
  );

  PERFORM public.mp_setting_register(
    'qr_context.lots',
    'QR Context',
    'QR candidate grouping — Lots',
    'Prospective (#204): allowlisted peer grouping dimensions for Lots QR scanning. Exact canonical strain remains mandatory; no rack field exists.',
    'json',
    '{"grouping_dimensions": ["strain_id", "status", "item_category", "location_id"]}'::jsonb,
    NULL, NULL, NULL,
    '{
      "type": "object",
      "required_keys": ["grouping_dimensions"],
      "allowed_keys": ["grouping_dimensions"],
      "properties": {
        "grouping_dimensions": {
          "type": "string_array",
          "required_values": ["strain_id"],
          "allowed_values": ["strain_id", "status", "item_category", "item_id", "location_id", "location_group"],
          "unique_items": true,
          "min_items": 1,
          "max_items": 6
        }
      }
    }'::jsonb,
    true, false, 20, 'prospective', 'migration 107'
  );

  PERFORM public.mp_setting_register(
    'qr_context.products',
    'QR Context',
    'QR candidate grouping — Products',
    'Prospective (#204): allowlisted peer grouping dimensions for Products QR scanning. Product action and tray eligibility guards cannot be overridden.',
    'json',
    '{"grouping_dimensions": ["strain_id", "item_category", "location_id", "tray_state"]}'::jsonb,
    NULL, NULL, NULL,
    '{
      "type": "object",
      "required_keys": ["grouping_dimensions"],
      "allowed_keys": ["grouping_dimensions"],
      "properties": {
        "grouping_dimensions": {
          "type": "string_array",
          "required_values": ["strain_id"],
          "allowed_values": ["strain_id", "item_category", "item_id", "location_id", "tray_state"],
          "unique_items": true,
          "min_items": 1,
          "max_items": 5
        }
      }
    }'::jsonb,
    true, false, 30, 'prospective', 'migration 107'
  );

  PERFORM public.mp_setting_register(
    'qr_context.inoculate',
    'QR Context',
    'QR candidate grouping — Inoculate',
    'Prospective (#204): allowlisted peer grouping dimensions for Lab - Inoculate source QR scanning. Positive volume, source mode, and target validation remain mandatory.',
    'json',
    '{"grouping_dimensions": ["strain_id", "source_category"]}'::jsonb,
    NULL, NULL, NULL,
    '{
      "type": "object",
      "required_keys": ["grouping_dimensions"],
      "allowed_keys": ["grouping_dimensions"],
      "properties": {
        "grouping_dimensions": {
          "type": "string_array",
          "required_values": ["strain_id"],
          "allowed_values": ["strain_id", "source_category", "item_id", "location_id", "status"],
          "unique_items": true,
          "min_items": 1,
          "max_items": 5
        }
      }
    }'::jsonb,
    true, false, 40, 'prospective', 'migration 107'
  );

  PERFORM public.mp_setting_register(
    'qr_context.spawn_to_bulk',
    'QR Context',
    'QR candidate grouping — Spawn to Bulk',
    'Prospective (#204): allowlisted peer grouping dimensions for Lab - Spawn to Bulk grain source QR scanning. Eligible colonized spawn statuses and mixed-strain safeguards remain mandatory.',
    'json',
    '{"grouping_dimensions": ["strain_id"]}'::jsonb,
    NULL, NULL, NULL,
    '{
      "type": "object",
      "required_keys": ["grouping_dimensions"],
      "allowed_keys": ["grouping_dimensions"],
      "properties": {
        "grouping_dimensions": {
          "type": "string_array",
          "required_values": ["strain_id"],
          "allowed_values": ["strain_id", "item_id", "location_id", "status"],
          "unique_items": true,
          "min_items": 1,
          "max_items": 4
        }
      }
    }'::jsonb,
    true, false, 50, 'prospective', 'migration 107'
  );

  PERFORM public.mp_setting_register(
    'qr_context.draw_syringes',
    'QR Context',
    'QR candidate grouping — Draw Syringes',
    'Prospective (#204): allowlisted peer grouping dimensions for Lab - Draw Syringes liquid culture source QR scanning. Available volume, expiry, quality, and single-source safeguards remain mandatory.',
    'json',
    '{"grouping_dimensions": ["strain_id"]}'::jsonb,
    NULL, NULL, NULL,
    '{
      "type": "object",
      "required_keys": ["grouping_dimensions"],
      "allowed_keys": ["grouping_dimensions"],
      "properties": {
        "grouping_dimensions": {
          "type": "string_array",
          "required_values": ["strain_id"],
          "allowed_values": ["strain_id", "item_id", "location_id", "status"],
          "unique_items": true,
          "min_items": 1,
          "max_items": 4
        }
      }
    }'::jsonb,
    true, false, 60, 'prospective', 'migration 107'
  );

  -- Commerce (prospective system default; does NOT activate providers or alter per-record provider fields)
  PERFORM public.mp_setting_register(
    'commerce.default_provider',
    'Commerce',
    'Default commerce provider',
    'Prospective system default for future provider-neutral commerce workflows. Does not activate providers, alter per-record ecommerce/order provider fields, or store provider credentials.',
    'text',
    '"woocommerce"'::jsonb,
    '["woocommerce", "ecwid"]'::jsonb, NULL, NULL, NULL,
    true, false, 10, 'prospective', 'migration 107'
  );

  -- Payments (prospective read-only until alternative processor workflows are implemented)
  PERFORM public.mp_setting_register(
    'payments.default_processor',
    'Payments',
    'Default payment processor',
    'Prospective system default for future provider-neutral payment workflows. Read-only until additional payment processors are implemented; does not replace per-transaction processor records or store credentials.',
    'text',
    '"clover"'::jsonb,
    '["clover", "moov"]'::jsonb, NULL, NULL, NULL,
    false, false, 10, 'prospective', 'migration 107'
  );

  -- Printing (prospective shared non-secret label defaults; machine-local .env stays local)
  PERFORM public.mp_setting_register(
    'printing.qr_resolver_base_url',
    'Printing',
    'QR resolver base URL',
    'Prospective shared QR resolver URL for future print-daemon adoption. Machine-local printer names, paths, and API tokens remain in print-daemon/.env; daemons keep safe startup defaults if unavailable.',
    'text',
    '"https://qr.danks.store/r"'::jsonb,
    NULL, NULL, NULL,
    '{"allow_blank": false, "max_length": 255, "url_schemes": ["https", "http"]}'::jsonb,
    true, true, 10, 'prospective', 'migration 107'
  );

  PERFORM public.mp_setting_register(
    'printing.default_label_width_in',
    'Printing',
    'Default label width (inches)',
    'Prospective shared default label width in inches for future label-layout adoption. Does not override machine-local printer driver settings in print-daemon/.env.',
    'numeric',
    '4.0'::jsonb,
    NULL, 1.0, 8.5, NULL,
    true, true, 20, 'prospective', 'migration 107'
  );

  PERFORM public.mp_setting_register(
    'printing.default_label_height_in',
    'Printing',
    'Default label height (inches)',
    'Prospective shared default label height in inches for future label-layout adoption. Does not override machine-local printer driver settings in print-daemon/.env.',
    'numeric',
    '2.0'::jsonb,
    NULL, 1.0, 11.0, NULL,
    true, true, 30, 'prospective', 'migration 107'
  );
END
$seed_settings$;

COMMIT;
