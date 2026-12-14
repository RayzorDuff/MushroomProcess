\set ON_ERROR_STOP on
-- Verify grouped USPS Carrier Pickup works in production environment, exposes active_pickup on boxes,
-- and never marks boxes handed over or delivered.
BEGIN;
DO $$
DECLARE
    v_item bigint;
    v_loc bigint;
    v_ec bigint;
    v_ref1 text;
    v_b1 uuid;
    v_pickup_id uuid;
    v_job jsonb;
    v_list jsonb;
    v_scope jsonb := '{"provider":"woocommerce","site_key":"danks.store","external_order_id":"998601","operator":"op@example.test","method":"shipping"}';
    v_pickup_scope jsonb := '{"site_key":"danks.store","origin":"prod-origin-1","operator":"op@example.test"}';
    v_details jsonb := '{
      "pounds":0,"ounces":8,"weight_oz":8,"length":8,"width":6,"height":4,
      "service":"USPS_GROUND_ADVANTAGE","mailing_date":"2026-12-15",
      "checkout_charge":"0.00","checkout_service":"Woo standard","address_source":"operator:test",
      "to_address":{"firstName":"Test","lastName":"Recipient","streetAddress":"100 Main St","secondaryAddress":"","city":"Denver","state":"CO","ZIPCode":"80202"}
    }'::jsonb;
    v_claim jsonb;
    v_print_claim jsonb;
BEGIN
    INSERT INTO public.items(item_id, name, category, active)
    VALUES ('PKP-086', 'Synthetic Pickup Grain', 'grain', true) RETURNING nocopk INTO v_item;
    INSERT INTO public.locations(name, active, type)
    VALUES ('PKP-PROD-LOC', true, 'Storage') RETURNING nocopk INTO v_loc;
    IF NOT EXISTS (SELECT FROM public.locations WHERE active AND regexp_replace(lower(name),'[^a-z0-9]','','g')='shipped') THEN
        INSERT INTO public.locations(name, active, type) VALUES ('Shipped', true, 'Terminal');
    END IF;

    INSERT INTO public.products(product_id, item_id, storage_location_id, package_size, use_by)
    VALUES ('PROD-PKP-1', v_item, v_loc, '1 oz', CURRENT_DATE + 30);

    INSERT INTO public.ecommerce(name, item_id, provider, site_key, external_sku, erp_item_code, sync_enabled, status)
    VALUES ('Pickup Item', v_item, 'woocommerce', 'danks.store', 'SKU-086', 'ERP-086', true, 'Sterilized')
    RETURNING nocopk INTO v_ec;

    PERFORM public.mp_commerce_ingest(v_scope || jsonb_build_object(
        'schema_version', 1, 'event_id', 'ev-086', 'revision', 1, 'status', 'processing',
        'currency', 'USD', 'total', '15', 'refunds', '[]'::jsonb,
        'payment_processor', 'clover', 'processor_payment_id', 'cap-086',
        'lines', jsonb_build_array(jsonb_build_object('line_id', '1', 'name', 'Item P', 'ecommerce_id', v_ec, 'erp_item_code', 'ERP-086', 'quantity', 1))
    ));
    PERFORM public.mp_commerce_match_payment(v_scope || '{"processor":"clover","verification":"verified_adapter","state":"captured","payment_id":"cap-086","currency":"USD","captured_amount":"15","refunded_amount":"0"}');
    PERFORM public.mp_commerce_link_erp(v_scope || '{"erp_site":"synthetic","sales_order":"SO-086","sales_invoice":"SI-086","payment_entry":"PE-086"}');
    PERFORM public.mp_commerce_confirm_reservation('woocommerce', 'danks.store', '998601');

    v_ref1 := public.mp_commerce_assign_inventory(v_scope || '{"line_id":"1","product_code":"PROD-PKP-1"}')->>'reference';

    PERFORM public.mp_shipping_carrier_policy('{"action":"enable_ordinary","site_key":"danks.store","reason":"Pickup test"}'::jsonb);
    PERFORM public.mp_shipping_worker('{"action":"heartbeat","environment":"production"}'::jsonb);

    -- Prepare, purchase, print, and physically confirm production box
    v_b1 := (public.mp_shipping_action(v_scope || jsonb_build_object('action','create','reference','PKP-BOX-1','references',jsonb_build_array(v_ref1)))->>'id')::uuid;
    PERFORM public.mp_shipping_action(v_scope || jsonb_build_object('action','prepare','id',v_b1,'details',v_details,'contract','shipping-operations'));
    PERFORM public.mp_shipping_action(v_scope || jsonb_build_object('action','quote','id',v_b1));
    v_claim := public.mp_shipping_worker('{"action":"next","environment":"production"}'::jsonb);
    PERFORM public.mp_shipping_worker(jsonb_build_object(
        'action','quote','environment','production','id',v_b1,'purchase_id',v_claim->>'purchase_id',
        'version',(v_claim->>'version')::int,'quote_claim_id',v_claim->>'quote_claim_id',
        'quote',jsonb_build_object('id','qp-1','amount','6.00','service','USPS_GROUND_ADVANTAGE','payload','{}'::jsonb)
    ));
    PERFORM public.mp_shipping_action(v_scope || jsonb_build_object(
        'action','approve','id',v_b1,'quote_id','qp-1','amount','6.00','service','USPS_GROUND_ADVANTAGE','reviewed_rate_difference',true
    ));
    v_claim := public.mp_shipping_worker('{"action":"next","environment":"production"}'::jsonb);
    PERFORM public.mp_shipping_worker(jsonb_build_object(
        'action','purchased','environment','production','id',v_b1,'purchase_id',v_claim->>'purchase_id',
        'tracking','9400100000000000000086','carrier_reference','9400100000000000000086','amount','6.00',
        'pdf_base64',(SELECT encode(public.mp_shipping_internal_pdf(b,'test'),'base64') FROM public.mp_shipping_boxes b WHERE b.id = v_b1),
        'carrier_receipt',jsonb_build_object('trackingNumber','9400100000000000000086','postage',6.00)
    ));
    PERFORM public.mp_shipping_action(v_scope || jsonb_build_object('action','print','id',v_b1));
    v_print_claim := public.mp_shipping_print('{"action":"claim","daemon":"synthetic-jadens"}');
    PERFORM public.mp_shipping_print(v_print_claim || '{"action":"result","daemon":"synthetic-jadens","result":"submitted"}');
    PERFORM public.mp_shipping_action(v_scope || jsonb_build_object('action','confirm_print','id',v_b1));

    -- Production pickup facility heartbeat, eligibility, and candidate dates
    PERFORM public.mp_pickup_worker(v_pickup_scope || '{"action":"heartbeat","environment":"production"}'::jsonb);
    PERFORM public.mp_pickup_worker(v_pickup_scope || '{"action":"eligibility","environment":"production","address":{"streetAddress":"100 Farm Rd","city":"Denver","state":"CO","ZIPCode":"80202"}}'::jsonb);
    PERFORM public.mp_pickup_worker(v_pickup_scope || '{"action":"next","environment":"production","dates":["2026-12-16","2026-12-17"]}'::jsonb);

    -- Schedule pickup for box 1
    v_pickup_id := (public.mp_pickup_operator(v_pickup_scope || jsonb_build_object(
        'action','schedule','date','2026-12-16','next_available',false,'boxes',jsonb_build_array(v_b1)
    ))->>'id')::uuid;

    v_job := public.mp_pickup_worker(v_pickup_scope || '{"action":"next","environment":"production","dates":["2026-12-16","2026-12-17"]}'::jsonb);
    IF (v_job->>'id')::uuid IS DISTINCT FROM v_pickup_id OR v_job->>'environment' IS DISTINCT FROM 'production' THEN
        RAISE EXCEPTION 'Expected production pickup job, got %', v_job;
    END IF;

    PERFORM public.mp_pickup_worker(jsonb_build_object(
        'action','finish','environment','production','id',v_pickup_id,'claim',v_job->>'claim',
        'status','scheduled','confirmation','WTC8601PROD','confirmed_date','2026-12-16',
        'counts',jsonb_build_object('USPS_GROUND_ADVANTAGE',1)
    ));

    -- Verify active_pickup appears on box in mp_shipping_list AND handover_at remains NULL!
    v_list := public.mp_shipping_list(v_scope);
    IF (v_list->'boxes'->0->'active_pickup'->>'confirmation') IS DISTINCT FROM 'WTC8601PROD' THEN
        RAISE EXCEPTION 'Expected active_pickup confirmation on box, got %', v_list->'boxes'->0;
    END IF;
    IF (v_list->'boxes'->0->>'handover_at') IS NOT NULL OR (v_list->'boxes'->0->>'delivered_at') IS NOT NULL THEN
        RAISE EXCEPTION 'Scheduled pickup must never mark box handed over or delivered';
    END IF;
END $$;
ROLLBACK;
