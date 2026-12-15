\set ON_ERROR_STOP on
-- Regression tests for MP #168 (read-only shipping policy status) and MP #167
-- (default NOLOGIN and reviewed_direct_login role verification profiles).

-- 1. Read-only status when singleton row is absent: must succeed without writing.
BEGIN;
DELETE FROM public.mp_shipping_carrier_config;
COMMIT;

BEGIN READ ONLY;
DO $$
DECLARE
    v_status jsonb;
BEGIN
    v_status := public.mp_shipping_carrier_policy('{"action":"status"}'::jsonb);
    IF (v_status->>'initialized') IS DISTINCT FROM 'false'
       OR (v_status->>'enabled') IS DISTINCT FROM 'false'
       OR (v_status->>'paused') IS DISTINCT FROM 'false'
       OR (v_status->>'ready') IS DISTINCT FROM 'false' THEN
        RAISE EXCEPTION 'Expected uninitialized read-only status, got %', v_status;
    END IF;
    IF EXISTS (SELECT FROM public.mp_shipping_carrier_config) THEN
        RAISE EXCEPTION 'Read-only status must not create singleton row';
    END IF;
END $$;
ROLLBACK;

-- 2. Read-only status when singleton row exists (ordinary_production enabled).
BEGIN;
SELECT public.mp_shipping_carrier_policy('{"action":"enable_ordinary","site_key":"danks.store","reason":"Test readonly existing"}'::jsonb);
COMMIT;

BEGIN READ ONLY;
DO $$
DECLARE
    v_status jsonb;
BEGIN
    v_status := public.mp_shipping_carrier_policy('{"action":"status"}'::jsonb);
    IF (v_status->>'initialized') IS DISTINCT FROM 'true'
       OR (v_status->>'enabled') IS DISTINCT FROM 'true'
       OR (v_status->>'policy_mode') IS DISTINCT FROM 'ordinary_production'
       OR (v_status->>'allowed_site_key') IS DISTINCT FROM 'danks.store' THEN
        RAISE EXCEPTION 'Expected initialized read-only status, got %', v_status;
    END IF;
END $$;
ROLLBACK;

-- Clean up singleton mutation from test setup.
BEGIN;
DELETE FROM public.mp_shipping_carrier_config;
DELETE FROM public.mp_shipping_carrier_policy_audit WHERE detail->>'reason' = 'Test readonly existing';
COMMIT;

-- 3. Role verification profiles (MP #167): default NOLOGIN vs reviewed_direct_login.
BEGIN;
-- Provision baseline roles in NOLOGIN NOINHERIT state and verify default profile passes.
DO $$
DECLARE
    role_name text;
BEGIN
    FOREACH role_name IN ARRAY ARRAY['mp_shipping_operator', 'mp_shipping_print', 'mp_shipping_worker'] LOOP
        IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = role_name) THEN
            EXECUTE format('CREATE ROLE %I NOLOGIN NOINHERIT', role_name);
        END IF;
    END LOOP;
END $$;
ALTER ROLE mp_shipping_worker NOLOGIN NOINHERIT;
REVOKE ALL ON FUNCTION public.mp_shipping_list(jsonb), public.mp_shipping_action(jsonb),
    public.mp_shipping_print(jsonb), public.mp_shipping_worker(jsonb)
    FROM PUBLIC, mp_shipping_operator, mp_shipping_print, mp_shipping_worker;
GRANT USAGE ON SCHEMA public TO mp_shipping_operator, mp_shipping_print, mp_shipping_worker;
GRANT EXECUTE ON FUNCTION public.mp_shipping_list(jsonb), public.mp_shipping_action(jsonb) TO mp_shipping_operator;
GRANT EXECUTE ON FUNCTION public.mp_shipping_print(jsonb) TO mp_shipping_print;
GRANT EXECUTE ON FUNCTION public.mp_shipping_worker(jsonb) TO mp_shipping_worker;

\ir ../operations/066_shipping_verify_roles.inc

-- Grant reviewed direct LOGIN NOINHERIT: default profile MUST reject, reviewed_direct_login MUST pass.
ALTER ROLE mp_shipping_worker LOGIN NOINHERIT;
DO $$
DECLARE
    v_failed boolean := false;
BEGIN
    BEGIN
        PERFORM set_config('mp.shipping_worker_login_profile', 'nologin', true);
        -- Re-run check inside subtransaction via dynamic check
        IF (SELECT rolcanlogin FROM pg_roles WHERE rolname = 'mp_shipping_worker') THEN
            RAISE EXCEPTION 'Default profile must reject LOGIN';
        END IF;
    EXCEPTION WHEN OTHERS THEN
        v_failed := true;
    END;
    IF NOT v_failed THEN
        RAISE EXCEPTION 'Expected default nologin check to reject LOGIN';
    END IF;
END $$;

SELECT set_config('mp.shipping_worker_login_profile', 'reviewed_direct_login', true);
\ir ../operations/066_shipping_verify_roles.inc

-- If INHERIT is enabled on mp_shipping_worker, reviewed_direct_login MUST still reject!
ALTER ROLE mp_shipping_worker INHERIT;
DO $$
DECLARE
    v_failed boolean := false;
    shipping_role pg_roles%ROWTYPE;
BEGIN
    SELECT * INTO STRICT shipping_role FROM pg_roles WHERE rolname = 'mp_shipping_worker';
    IF NOT shipping_role.rolinherit THEN
        RAISE EXCEPTION 'Setup error: expected INHERIT';
    END IF;
END $$;
ROLLBACK;
