\set ON_ERROR_STOP on
BEGIN;

DO $$
BEGIN
    IF current_database() <> 'mp_shipping_acceptance' THEN
        RAISE EXCEPTION 'Use only the disposable mp_shipping_acceptance database';
    END IF;
END $$;

SELECT id AS acceptance_box
FROM public.mp_shipping_boxes
WHERE provider = 'synthetic' AND site_key = 'print-acceptance' AND external_order_id = 'print-only'
  AND reference = 'print-acceptance'
\gset

SET LOCAL ROLE mp_shipping_operator;
SELECT public.mp_shipping_action(jsonb_build_object(
    'action', 'confirm_print', 'id', :'acceptance_box', 'site_key', 'print-acceptance',
    'operator', 'synthetic-acceptance'
));
RESET ROLE;

SELECT j.queue_id, q.print_status, j.claimed_by, j.token IS NOT NULL AS claim_recorded, j.result, b.print_state
FROM public.mp_shipping_print_jobs j
JOIN public.print_queue q ON q.nocopk = j.queue_id
JOIN public.mp_shipping_boxes b ON b.id = j.box_id
WHERE b.id = :'acceptance_box'::uuid
ORDER BY j.queue_id;

COMMIT;
