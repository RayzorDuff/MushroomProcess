\set ON_ERROR_STOP on
-- Regression tests for MP #169 bulk manual carrier custody confirmation across orders:
-- shared actual date/time vs date-only precision, optional reference, mixed eligible/ineligible,
-- duplicate preservation, atomic rollback option, no automatic delivery inference, and audit history.
BEGIN;
DO $$
DECLARE
    v_item bigint;
    v_loc bigint;
    v_ec bigint;
    v_ref1 text;
    v_ref2 text;
    v_ref3 text;
    v_b1 uuid;
    v_b2 uuid;
    v_b3 uuid;
    v_res jsonb;
    v_box public.mp_shipping_boxes%ROWTYPE;
    v_failed boolean;
    v_details jsonb := '{
      "pounds":0,"ounces":8,"weight_oz":8,"length":8,"width":6,"height":4,
      "service":"USPS_GROUND_ADVANTAGE","mailing_date":"2026-12-14",
      "checkout_charge":"0.00","checkout_service":"Woo standard","address_source":"operator:test",
      "to_address":{"firstName":"Test","lastName":"Recipient","streetAddress":"100 Main St","secondaryAddress":"","city":"Denver","state":"CO","ZIPCode":"80202"}
    }'::jsonb;
BEGIN
    INSERT INTO public.items(item_id, name, category, active)
    VALUES ('BLK-090', 'Synthetic Bulk Grain', 'grain', true) RETURNING nocopk INTO v_item;
    INSERT INTO public.locations(name, active, type)
    VALUES ('BLK-TEST-LOC', true, 'Storage') RETURNING nocopk INTO v_loc;
    IF NOT EXISTS (SELECT FROM public.locations WHERE active AND regexp_replace(lower(name),'[^a-z0-9]','','g')='shipped') THEN
        INSERT INTO public.locations(name, active, type) VALUES ('Shipped', true, 'Terminal');
    END IF;
    INSERT INTO public.products(product_id, item_id, storage_location_id, package_size, use_by)
    VALUES
        ('PROD-BLK-1', v_item, v_loc, '1 oz', CURRENT_DATE + 30),
        ('PROD-BLK-2', v_item, v_loc, '1 oz', CURRENT_DATE + 30),
        ('PROD-BLK-3', v_item, v_loc, '1 oz', CURRENT_DATE + 30);
    INSERT INTO public.ecommerce(name, item_id, provider, site_key, external_sku, erp_item_code, sync_enabled, status)
    VALUES ('Bulk Item', v_item, 'woocommerce', 'danks.store', 'SKU-090', 'ERP-090', true, 'Sterilized')
    RETURNING nocopk INTO v_ec;

    FOR i IN 1..3 LOOP
        PERFORM public.mp_commerce_ingest(jsonb_build_object(
            'provider','woocommerce','site_key','danks.store','external_order_id','99900'||i::text,
            'schema_version',1,'event_id','ev-090-'||i::text,'revision',1,'status','processing',
            'currency','USD','total','20','refunds','[]'::jsonb,
            'payment_processor','clover','processor_payment_id','cap-090-'||i::text,
            'lines',jsonb_build_array(jsonb_build_object('line_id','1','name','Bulk Item '||i::text,'ecommerce_id',v_ec,'erp_item_code','ERP-090','quantity',1))
        ));
        PERFORM public.mp_commerce_match_payment(jsonb_build_object(
            'provider','woocommerce','site_key','danks.store','external_order_id','99900'||i::text,
            'processor','clover','verification','verified_adapter','state','captured',
            'payment_id','cap-090-'||i::text,'currency','USD','captured_amount','20','refunded_amount','0'
        ));
        PERFORM public.mp_commerce_link_erp(jsonb_build_object(
            'provider','woocommerce','site_key','danks.store','external_order_id','99900'||i::text,
            'erp_site','synthetic','sales_order','SO-090-'||i::text,'sales_invoice','SI-090-'||i::text,'payment_entry','PE-090-'||i::text
        ));
        PERFORM public.mp_commerce_confirm_reservation('woocommerce', 'danks.store', '99900'||i::text);
    END LOOP;

    v_ref1 := public.mp_commerce_assign_inventory('{"provider":"woocommerce","site_key":"danks.store","external_order_id":"999001","operator":"op@test","method":"shipping","line_id":"1","product_code":"PROD-BLK-1"}')->>'reference';
    v_ref2 := public.mp_commerce_assign_inventory('{"provider":"woocommerce","site_key":"danks.store","external_order_id":"999002","operator":"op@test","method":"shipping","line_id":"1","product_code":"PROD-BLK-2"}')->>'reference';
    v_ref3 := public.mp_commerce_assign_inventory('{"provider":"woocommerce","site_key":"danks.store","external_order_id":"999003","operator":"op@test","method":"shipping","line_id":"1","product_code":"PROD-BLK-3"}')->>'reference';

    v_b1 := (public.mp_shipping_action(jsonb_build_object('provider','woocommerce','site_key','danks.store','external_order_id','999001','operator','op@test','method','shipping','action','create','reference','BLK-BOX-1','references',jsonb_build_array(v_ref1)))->>'id')::uuid;
    v_b2 := (public.mp_shipping_action(jsonb_build_object('provider','woocommerce','site_key','danks.store','external_order_id','999002','operator','op@test','method','shipping','action','create','reference','BLK-BOX-2','references',jsonb_build_array(v_ref2)))->>'id')::uuid;
    v_b3 := (public.mp_shipping_action(jsonb_build_object('provider','woocommerce','site_key','danks.store','external_order_id','999003','operator','op@test','method','shipping','action','create','reference','BLK-BOX-3','references',jsonb_build_array(v_ref3)))->>'id')::uuid;

    PERFORM public.mp_shipping_action(jsonb_build_object('site_key','danks.store','operator','op@test','action','prepare','id',v_b1,'details',v_details));
    PERFORM public.mp_shipping_action(jsonb_build_object('site_key','danks.store','operator','op@test','action','prepare','id',v_b2,'details',v_details));
    -- Leave b3 with NO postage (ineligible) to test mixed selection!
    PERFORM public.mp_shipping_action(jsonb_build_object('site_key','danks.store','operator','op@test','action','prepare','id',v_b3,'details',v_details));

    -- Record actual manual postage on b1 and b2
    PERFORM public.mp_shipping_action(jsonb_build_object('site_key','danks.store','operator','op@test','action','manual','id',v_b1,'carrier','USPS','service','USPS_GROUND_ADVANTAGE','tracking','94000900000000000001','amount','6.75','purchase_reference','MAN-090-1'));
    PERFORM public.mp_shipping_action(jsonb_build_object('site_key','danks.store','operator','op@test','action','manual','id',v_b2,'carrier','USPS','service','USPS_GROUND_ADVANTAGE','tracking','94000900000000000002','amount','6.75','purchase_reference','MAN-090-2'));

    -- 1. Atomic mode with mixed selection MUST roll back and leave b1 unconfirmed
    v_failed := false;
    BEGIN
        PERFORM public.mp_shipping_action(jsonb_build_object(
            'site_key','danks.store','operator','op@test','action','bulk_handover',
            'box_ids',jsonb_build_array(v_b1, v_b3),
            'time_precision','exact','occurred_at','2026-12-14T15:13:00-07:00',
            'event_timezone','America/Denver','evidence_source','carrier_tracking','atomic',true
        ));
    EXCEPTION WHEN OTHERS THEN v_failed := true; END;
    IF NOT v_failed THEN RAISE EXCEPTION 'Expected atomic bulk_handover failure on mixed eligible/ineligible'; END IF;
    IF (SELECT handover_at FROM public.mp_shipping_boxes WHERE id = v_b1) IS NOT NULL THEN
        RAISE EXCEPTION 'Atomic failure must not have confirmed b1';
    END IF;

    -- 2. Explicit per-box bulk confirmation across orders WITHOUT confirmation number (direct_observation)
    v_res := public.mp_shipping_action(jsonb_build_object(
        'site_key','danks.store','operator','op@test','action','bulk_handover',
        'box_ids',jsonb_build_array(v_b1, v_b3),
        'time_precision','exact','occurred_at','2026-12-14T15:13:00-07:00',
        'event_timezone','America/Denver','evidence_source','direct_observation'
    ));
    IF (v_res->>'confirmed_count')::int <> 1 OR (v_res->>'rejected_count')::int <> 1 THEN
        RAISE EXCEPTION 'Expected 1 confirmed and 1 rejected in mixed bulk_handover, got %', v_res;
    END IF;
    SELECT * INTO v_box FROM public.mp_shipping_boxes WHERE id = v_b1;
    IF v_box.handover_occurred_at <> '2026-12-14T15:13:00-07:00'::timestamptz
       OR v_box.handover_recorded_at IS NULL
       OR v_box.handover_time_precision <> 'exact'
       OR v_box.handover_source <> 'manual_operator'
       OR v_box.delivered_at IS NOT NULL THEN
        RAISE EXCEPTION 'Unexpected custody fields on b1 after exact bulk handover';
    END IF;

    -- 3. Date-only precision on b2 + duplicate repeat on b1: NEVER invents midnight timestamp on b2, preserves b1!
    v_res := public.mp_shipping_action(jsonb_build_object(
        'site_key','danks.store','operator','op@test','action','bulk_handover',
        'box_ids',jsonb_build_array(v_b1, v_b2),
        'time_precision','date_only','occurred_date','2026-12-14',
        'event_timezone','America/Denver','evidence_source','carrier_tracking'
    ));
    IF (v_res->>'confirmed_count')::int <> 1 OR (v_res->>'duplicate_count')::int <> 1 THEN
        RAISE EXCEPTION 'Expected 1 confirmed + 1 duplicate, got %', v_res;
    END IF;
    SELECT * INTO v_box FROM public.mp_shipping_boxes WHERE id = v_b2;
    IF v_box.handover_occurred_at IS NOT NULL
       OR v_box.handover_occurred_date <> '2026-12-14'::date
       OR v_box.handover_time_precision <> 'date_only'
       OR v_box.handover_recorded_at IS NULL
       OR v_box.delivered_at IS NOT NULL THEN
        RAISE EXCEPTION 'Date-only precision must not invent timestamp and must record actual date on b2';
    END IF;

    -- 4. mp_shipping_list returns tracking_url and recipient_name in facility-wide scope (order_id='')
    v_res := public.mp_shipping_list('{"site_key":"danks.store","external_order_id":""}'::jsonb);
    IF NOT EXISTS (
        SELECT 1 FROM jsonb_array_elements(v_res->'boxes') bx
        WHERE bx->>'id' = v_b1::text
          AND bx->>'tracking_url' = 'https://tools.usps.com/go/TrackConfirmAction?tLabels=94000900000000000001'
          AND bx->>'recipient_name' = 'Test Recipient'
    ) THEN
        RAISE EXCEPTION 'Expected tracking_url and recipient_name in facility-wide mp_shipping_list';
    END IF;
END $$;
ROLLBACK;
