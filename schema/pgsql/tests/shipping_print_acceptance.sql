\set ON_ERROR_STOP on
BEGIN;

DO $$
DECLARE
    first_job jsonb;
    second_job jsonb;
BEGIN
    IF current_database() <> 'mp_shipping_acceptance' THEN
        RAISE EXCEPTION 'Use only the disposable mp_shipping_acceptance database';
    END IF;

    SET LOCAL ROLE mp_shipping_print;
    first_job := public.mp_shipping_print('{"action":"claim","daemon":"acceptance-ci"}');
    IF first_job->>'queue_id' IS NULL
       OR encode(sha256(decode(first_job->>'pdf_base64', 'base64')), 'hex') IS DISTINCT FROM first_job->>'sha256'
       OR public.mp_shipping_print('{"action":"claim","daemon":"other-daemon"}') <> '{}'::jsonb
    THEN
        RAISE EXCEPTION 'Expected a single claim and intact print artifact';
    END IF;
    PERFORM public.mp_shipping_print(first_job - 'pdf_base64' ||
        '{"action":"result","daemon":"acceptance-ci","result":"failed","error":"synthetic driver failure"}');
    RESET ROLE;

    SET LOCAL ROLE mp_shipping_operator;
    PERFORM public.mp_shipping_action(jsonb_build_object(
        'action', 'reprint', 'site_key', 'print-acceptance', 'operator', 'acceptance-ci',
        'id', public.mp_shipping_list('{"site_key":"print-acceptance"}')->'boxes'->0->>'id',
        'reason', 'Checked idle printer after synthetic failure'
    ));
    RESET ROLE;

    SET LOCAL ROLE mp_shipping_print;
    second_job := public.mp_shipping_print('{"action":"claim","daemon":"acceptance-ci"}');
    IF second_job->>'queue_id' IS NULL OR second_job->>'queue_id' = first_job->>'queue_id'
       OR second_job->>'sha256' IS DISTINCT FROM first_job->>'sha256'
       OR second_job->>'pdf_base64' IS DISTINCT FROM first_job->>'pdf_base64'
    THEN
        RAISE EXCEPTION 'Deliberate reprint must use a new queue entry and the original artifact';
    END IF;
    PERFORM public.mp_shipping_print(second_job - 'pdf_base64' ||
        '{"action":"result","daemon":"acceptance-ci","result":"submitted"}');
    RESET ROLE;

    IF EXISTS (SELECT FROM public.mp_shipping_cost_events)
        OR EXISTS (SELECT FROM public.mp_commerce_shipment_delivery)
        OR EXISTS (SELECT FROM public.mp_shipping_box_units)
    THEN
        RAISE EXCEPTION 'Unexpected accounting event or inventory movement';
    END IF;
END $$;

COMMIT;
