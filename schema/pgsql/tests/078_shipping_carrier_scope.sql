\set ON_ERROR_STOP on
BEGIN;
DO $$
DECLARE box_id uuid;
        scope jsonb;
        worker constant jsonb := '{"environment":"production"}';
BEGIN
    INSERT INTO public.mp_commerce_orders(provider,site_key,external_order_id,revision,status,snapshot,reservation_confirmed)
    VALUES ('woocommerce','danks.store','990078',1,'processing','{"refunds":[]}',true);
    INSERT INTO public.mp_shipping_boxes(provider,site_key,external_order_id,reference,method,preparation,created_by,service)
    VALUES ('woocommerce','danks.store','990078','synthetic-078','shipping','ready','synthetic','USPS_GROUND_ADVANTAGE')
    RETURNING id INTO box_id;

    scope := jsonb_build_object('action','arm','id',box_id,'order_id','990078','reason','synthetic approval',
                                'expires_at',clock_timestamp() + interval '1 hour');
    BEGIN
        PERFORM public.mp_shipping_carrier_scope(scope || '{"order_id":"wrong"}');
        RAISE data_exception USING MESSAGE='Unmatched Woo order accepted';
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM <> 'Current prepared confirmed Woo shipment without carrier work required' THEN RAISE; END IF;
    END;
    IF public.mp_shipping_carrier_scope(scope)->>'enabled' IS DISTINCT FROM 'true'
        OR public.mp_shipping_carrier_enabled() THEN
        RAISE EXCEPTION 'Scope should be armed but await the worker';
    END IF;
    PERFORM public.mp_shipping_worker(worker || '{"action":"heartbeat"}');
    IF NOT public.mp_shipping_carrier_enabled() THEN RAISE EXCEPTION 'Fresh worker was not ready'; END IF;
    UPDATE public.mp_shipping_boxes SET quote_requested=true WHERE id=box_id;
    UPDATE public.mp_shipping_carrier_config SET production_scope_expires_at=clock_timestamp()-interval '1 second'
    WHERE singleton;
    IF public.mp_shipping_carrier_enabled() OR public.mp_shipping_worker(worker || '{"action":"next"}') <> '{}' THEN
        RAISE EXCEPTION 'Expired carrier scope claimed work';
    END IF;
    IF public.mp_shipping_carrier_scope(scope || '{"action":"drain","reason":"synthetic drain"}')->>'enabled'
        IS DISTINCT FROM 'false' THEN RAISE EXCEPTION 'Drain did not disable scope'; END IF;
    IF EXISTS (SELECT FROM public.mp_shipping_boxes WHERE id=box_id AND quote_requested)
        OR (SELECT count(*) FROM public.mp_shipping_audit WHERE mp_shipping_audit.box_id=(scope->>'id')::uuid) <> 2 THEN
        RAISE EXCEPTION 'Drain did not clear queued work or preserve its audit';
    END IF;
END $$;
ROLLBACK;
