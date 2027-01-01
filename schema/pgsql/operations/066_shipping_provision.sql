\set ON_ERROR_STOP on
BEGIN;

-- Start new roles disabled. Configure each login password interactively after review.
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

ALTER ROLE mp_shipping_worker NOLOGIN;
REVOKE ALL ON FUNCTION public.mp_shipping_list(jsonb), public.mp_shipping_action(jsonb),
    public.mp_shipping_print(jsonb), public.mp_shipping_worker(jsonb)
    FROM PUBLIC, mp_shipping_operator, mp_shipping_print, mp_shipping_worker;
GRANT USAGE ON SCHEMA public TO mp_shipping_operator, mp_shipping_print, mp_shipping_worker;
GRANT EXECUTE ON FUNCTION public.mp_shipping_list(jsonb), public.mp_shipping_action(jsonb) TO mp_shipping_operator;
GRANT EXECUTE ON FUNCTION public.mp_shipping_print(jsonb) TO mp_shipping_print;
GRANT EXECUTE ON FUNCTION public.mp_shipping_worker(jsonb) TO mp_shipping_worker;

-- Installed by migration 102.
SELECT to_regprocedure('public.mp_shipping_correct_manual(jsonb)') IS NOT NULL AS has_correction \gset
\if :has_correction
REVOKE ALL ON FUNCTION public.mp_shipping_correct_manual(jsonb) FROM PUBLIC, mp_shipping_print, mp_shipping_worker;
GRANT EXECUTE ON FUNCTION public.mp_shipping_correct_manual(jsonb) TO mp_shipping_operator;
\endif

-- Installed by migration 103.
SELECT to_regprocedure('public.mp_commerce_completion_status(text,text)') IS NOT NULL AS has_completion \gset
\if :has_completion
REVOKE ALL ON FUNCTION public.mp_commerce_completion_status(text, text) FROM PUBLIC, mp_shipping_print, mp_shipping_worker;
GRANT EXECUTE ON FUNCTION public.mp_commerce_completion_status(text, text) TO mp_shipping_operator;
\endif

-- Installed by migration 123.
SELECT to_regprocedure('public.mp_shipping_carton(jsonb)') IS NOT NULL AS has_cartons \gset
\if :has_cartons
REVOKE ALL ON FUNCTION public.mp_shipping_carton(jsonb) FROM PUBLIC, mp_shipping_print, mp_shipping_worker;
GRANT EXECUTE ON FUNCTION public.mp_shipping_carton(jsonb) TO mp_shipping_operator;
\endif

-- Installed by migration 126. The print login also stores the order facts that its n8n workflow reads.
SELECT to_regprocedure('public.mp_packing_slip(jsonb)') IS NOT NULL AS has_packing_slips \gset
\if :has_packing_slips
REVOKE ALL ON FUNCTION public.mp_packing_slip(jsonb), public.mp_packing_slip_print(jsonb), public.mp_packing_slip_worker(jsonb)
    FROM PUBLIC, mp_shipping_operator, mp_shipping_print, mp_shipping_worker;
GRANT EXECUTE ON FUNCTION public.mp_packing_slip(jsonb) TO mp_shipping_operator;
GRANT EXECUTE ON FUNCTION public.mp_packing_slip_print(jsonb), public.mp_packing_slip_worker(jsonb) TO mp_shipping_print;
\endif

-- Installed by migration 127.
SELECT to_regprocedure('public.mp_delivery_photo(jsonb)') IS NOT NULL AS has_delivery_photos \gset
\if :has_delivery_photos
REVOKE ALL ON FUNCTION public.mp_delivery_photo(jsonb) FROM PUBLIC, mp_shipping_operator, mp_shipping_print, mp_shipping_worker;
GRANT EXECUTE ON FUNCTION public.mp_delivery_photo(jsonb) TO mp_shipping_operator;
\endif

\ir 066_shipping_verify_roles.inc
COMMIT;
