-- Provision restricted catalog operator and worker roles (#145).
-- Separate from shipping roles. Never sets passwords here; configure login interactively.
\set ON_ERROR_STOP on
BEGIN;

DO $$
DECLARE r text;
BEGIN
  FOREACH r IN ARRAY ARRAY['mp_catalog_operator', 'mp_catalog_worker'] LOOP
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = r) THEN
      EXECUTE format('CREATE ROLE %I NOLOGIN NOINHERIT', r);
    END IF;
  END LOOP;
END $$;

REVOKE ALL ON FUNCTION public.mp_catalog_operator(jsonb), public.mp_catalog_worker(jsonb)
  FROM PUBLIC, mp_catalog_operator, mp_catalog_worker;

GRANT USAGE ON SCHEMA public TO mp_catalog_operator, mp_catalog_worker;
GRANT EXECUTE ON FUNCTION public.mp_catalog_operator(jsonb) TO mp_catalog_operator;
GRANT EXECUTE ON FUNCTION public.mp_catalog_worker(jsonb) TO mp_catalog_worker;

DO $$
BEGIN
  IF to_regprocedure('public.mp_catalog_tax_status(bigint)') IS NOT NULL THEN
    GRANT EXECUTE ON FUNCTION public.mp_catalog_tax_status(bigint) TO mp_catalog_operator;
    GRANT EXECUTE ON FUNCTION public.mp_catalog_tax_worker(jsonb) TO mp_catalog_worker;
  END IF;
END;
$$;

DO $$
BEGIN
  IF to_regprocedure('public.mp_catalog_visibility(jsonb)') IS NOT NULL THEN
    REVOKE ALL ON FUNCTION public.mp_catalog_visibility(jsonb), public.mp_catalog_visibility_worker(jsonb)
      FROM PUBLIC, mp_catalog_operator, mp_catalog_worker;
    GRANT EXECUTE ON FUNCTION public.mp_catalog_visibility(jsonb) TO mp_catalog_operator;
    GRANT EXECUTE ON FUNCTION public.mp_catalog_visibility_worker(jsonb) TO mp_catalog_worker;
  END IF;
END;
$$;

DO $$
BEGIN
  IF to_regprocedure('public.mp_product_family(jsonb)') IS NOT NULL THEN
    GRANT EXECUTE ON FUNCTION public.mp_product_family(jsonb) TO mp_catalog_operator;
  END IF;
  IF to_regprocedure('public.mp_lc_admin(jsonb)') IS NOT NULL THEN
    GRANT EXECUTE ON FUNCTION public.mp_lc_admin(jsonb) TO mp_catalog_operator;
  END IF;
END;
$$;

\ir 074_catalog_verify_roles.inc
COMMIT;
