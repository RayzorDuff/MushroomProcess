\set ON_ERROR_STOP on
\getenv label_base64 MP_SYNTHETIC_LABEL_BASE64
BEGIN;

-- This database must be disposable and disconnected from all integration writers.
DO $$
BEGIN
    IF current_database() <> 'mp_shipping_acceptance'
        OR EXISTS (SELECT FROM public.products)
        OR EXISTS (SELECT FROM public.mp_commerce_orders)
        OR EXISTS (SELECT FROM public.mp_shipping_print_jobs)
    THEN
        RAISE EXCEPTION 'Use the empty disposable mp_shipping_acceptance database';
    END IF;
END $$;

INSERT INTO public.mp_commerce_orders(provider, site_key, external_order_id, revision, status, snapshot, reservation_confirmed)
VALUES ('synthetic', 'print-acceptance', 'print-only', 1, 'processing', '{"refunds":[]}'::jsonb, true);

WITH artifact AS (SELECT decode(:'label_base64', 'base64') AS pdf)
INSERT INTO public.mp_shipping_boxes (
    provider, site_key, external_order_id, reference, method, postage, created_by, label_pdf, label_sha256
)
SELECT 'synthetic', 'print-acceptance', 'print-only', 'print-acceptance', 'shipping',
       'purchased', 'synthetic', pdf, encode(sha256(pdf), 'hex')
FROM artifact;

SELECT public.mp_shipping_action(jsonb_build_object(
    'action', 'print', 'id', id, 'operator', 'synthetic',
    'provider', provider, 'site_key', site_key, 'external_order_id', external_order_id
))
FROM public.mp_shipping_boxes WHERE reference = 'print-acceptance';

COMMIT;
