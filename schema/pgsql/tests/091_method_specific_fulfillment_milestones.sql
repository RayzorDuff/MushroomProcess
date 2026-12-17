\set ON_ERROR_STOP on
-- Regression tests for MP #175 method-specific fulfillment milestones:
-- - Local delivery: ready -> start_local_delivery (facility departure) -> delivered (recipient/drop location)
-- - Customer pickup: ready -> confirm_customer_collection (single atomic completion, no separate delivery step)
-- - Commercial carrier shipping: existing postage/label/carrier custody/tracking/delivery preserved
-- - Zero fictional carrier/tracking fields on non-carrier packages; excluded from USPS postage/pickup/tracking
-- - Historical completed records preserved untouched
BEGIN;
DO $$
DECLARE
    v_item bigint;
    v_loc bigint;
    v_ec bigint;
    v_ref_local text;
    v_ref_pickup text;
    v_ref_ship text;
    v_b_local uuid;
    v_b_pickup uuid;
    v_b_ship uuid;
    v_res jsonb;
    v_list jsonb;
    v_box public.mp_shipping_boxes%ROWTYPE;
    v_pkg public.mp_commerce_packages%ROWTYPE;
    v_failed boolean;
    v_ship_details jsonb := '{
      "pounds":0,"ounces":8,"weight_oz":8,"length":8,"width":6,"height":4,
      "service":"USPS_GROUND_ADVANTAGE","mailing_date":"2026-12-14",
      "checkout_charge":"5.50","checkout_service":"USPS Ground Advantage","address_source":"operator:test",
      "to_address":{"firstName":"Carrier","lastName":"Buyer","streetAddress":"100 Main St","secondaryAddress":"","city":"Denver","state":"CO","ZIPCode":"80202"}
    }'::jsonb;
    v_local_details jsonb := '{
      "to_address":{"firstName":"Local","lastName":"Buyer","streetAddress":"200 Oak St","secondaryAddress":"","city":"Johnstown","state":"CO","ZIPCode":"80534"}
    }'::jsonb;
BEGIN
    INSERT INTO public.items(item_id, name, category, active)
    VALUES ('MFM-091', 'Synthetic Method Milestone Item', 'grain', true) RETURNING nocopk INTO v_item;
    INSERT INTO public.locations(name, active, type)
    VALUES ('MFM-LOC-091', true, 'Storage') RETURNING nocopk INTO v_loc;
    IF NOT EXISTS (SELECT FROM public.locations WHERE active AND regexp_replace(lower(name),'[^a-z0-9]','','g')='shipped') THEN
        INSERT INTO public.locations(name, active, type) VALUES ('Shipped', true, 'Terminal');
    END IF;
    INSERT INTO public.products(product_id, item_id, storage_location_id, package_size, use_by)
    VALUES
        ('PROD-MFM-LOCAL', v_item, v_loc, '1 lb', CURRENT_DATE + 30),
        ('PROD-MFM-PICKUP', v_item, v_loc, '1 lb', CURRENT_DATE + 30),
        ('PROD-MFM-SHIP', v_item, v_loc, '1 lb', CURRENT_DATE + 30);
    INSERT INTO public.ecommerce(name, item_id, provider, site_key, external_sku, erp_item_code, sync_enabled, status)
    VALUES ('Method Item', v_item, 'woocommerce', 'danks.store', 'SKU-091', 'ERP-091', true, 'Sterilized')
    RETURNING nocopk INTO v_ec;

    FOR i IN 1..3 LOOP
        PERFORM public.mp_commerce_ingest(jsonb_build_object(
            'provider','woocommerce','site_key','danks.store','external_order_id','99100'||i::text,
            'schema_version',1,'event_id','ev-091-'||i::text,'revision',1,'status','processing',
            'currency','USD','total','25','refunds','[]'::jsonb,
            'payment_processor','clover','processor_payment_id','cap-091-'||i::text,
            'lines',jsonb_build_array(jsonb_build_object('line_id','1','name','Method Item '||i::text,'ecommerce_id',v_ec,'erp_item_code','ERP-091','quantity',1))
        ));
        PERFORM public.mp_commerce_match_payment(jsonb_build_object(
            'provider','woocommerce','site_key','danks.store','external_order_id','99100'||i::text,
            'processor','clover','verification','verified_adapter','state','captured',
            'payment_id','cap-091-'||i::text,'currency','USD','captured_amount','25','refunded_amount','0'
        ));
        PERFORM public.mp_commerce_link_erp(jsonb_build_object(
            'provider','woocommerce','site_key','danks.store','external_order_id','99100'||i::text,
            'erp_site','synthetic','sales_order','SO-091-'||i::text,'sales_invoice','SI-091-'||i::text,'payment_entry','PE-091-'||i::text
        ));
        PERFORM public.mp_commerce_confirm_reservation('woocommerce', 'danks.store', '99100'||i::text);
    END LOOP;

    v_ref_local := public.mp_commerce_assign_inventory('{"provider":"woocommerce","site_key":"danks.store","external_order_id":"991001","operator":"op@test","method":"local_delivery","line_id":"1","product_code":"PROD-MFM-LOCAL"}')->>'reference';
    v_ref_pickup := public.mp_commerce_assign_inventory('{"provider":"woocommerce","site_key":"danks.store","external_order_id":"991002","operator":"op@test","method":"pickup","line_id":"1","product_code":"PROD-MFM-PICKUP"}')->>'reference';
    v_ref_ship := public.mp_commerce_assign_inventory('{"provider":"woocommerce","site_key":"danks.store","external_order_id":"991003","operator":"op@test","method":"shipping","line_id":"1","product_code":"PROD-MFM-SHIP"}')->>'reference';

    v_b_local := (public.mp_shipping_action(jsonb_build_object('provider','woocommerce','site_key','danks.store','external_order_id','991001','operator','op@test','method','local_delivery','action','create','reference','MFM-LOCAL-1','references',jsonb_build_array(v_ref_local)))->>'id')::uuid;
    -- After 092 a stale confirmed method must fail under the box lock.
    IF position('expected_method' in pg_get_functiondef('public.mp_shipping_action(jsonb)'::regprocedure))>0 THEN
        BEGIN
            PERFORM public.mp_shipping_action(jsonb_build_object('provider','woocommerce','site_key','danks.store',
                'external_order_id','991001','operator','op@test','id',v_b_local,'action','change_method',
                'expected_method','shipping','method','pickup','reason','stale selection'));
            RAISE EXCEPTION 'Stale change accepted';
        EXCEPTION WHEN raise_exception THEN
            IF SQLERRM NOT LIKE 'Shipment changed.%' THEN RAISE; END IF;
        END;
    FOR v_res IN SELECT * FROM (VALUES ('{"expected_method":"local_delivery","method":"pickup"}'::jsonb),
             ('{"expected_method":"pickup","method":"local_delivery"}'::jsonb)) as cases(packet)
    LOOP
      PERFORM public.mp_shipping_action(jsonb_build_object('provider','woocommerce','site_key','danks.store',
         'external_order_id','991001','operator','op@test','id',v_b_local,'action','change_method',
         'reason','Confirmed fixture change') || v_res);
      IF NOT EXISTS (SELECT 1 FROM mp_shipping_boxes WHERE id=v_b_local AND method=v_res->>'method')
        OR NOT EXISTS (SELECT 1 FROM mp_commerce_inventory_assignments WHERE reference=v_ref_local
             AND delivery_method=v_res->>'method')
        OR NOT EXISTS (SELECT 1 FROM mp_shipping_audit WHERE box_id=v_b_local AND action='change_method'
             AND detail->>'previous_method'=v_res->>'expected_method') THEN RAISE EXCEPTION 'missing method audit'; END IF;
    END LOOP;
    END IF;

    v_b_pickup := (public.mp_shipping_action(jsonb_build_object('provider','woocommerce','site_key','danks.store','external_order_id','991002','operator','op@test','method','pickup','action','create','reference','MFM-PICKUP-1','references',jsonb_build_array(v_ref_pickup)))->>'id')::uuid;
    v_b_ship := (public.mp_shipping_action(jsonb_build_object('provider','woocommerce','site_key','danks.store','external_order_id','991003','operator','op@test','method','shipping','action','create','reference','MFM-SHIP-1','references',jsonb_build_array(v_ref_ship)))->>'id')::uuid;

    -- Prepare all three boxes
    PERFORM public.mp_shipping_action(jsonb_build_object('site_key','danks.store','operator','op@test','action','prepare','id',v_b_local,'details',v_local_details));
    PERFORM public.mp_shipping_action(jsonb_build_object('site_key','danks.store','operator','op@test','action','prepare','id',v_b_pickup,'details','{}'::jsonb));
    PERFORM public.mp_shipping_action(jsonb_build_object('site_key','danks.store','operator','op@test','action','prepare','id',v_b_ship,'details',v_ship_details));

    -- 1. Cross-method guardrails: non-carrier boxes cannot enter postage, pickup scheduling, bulk carrier custody, or tracking
    v_failed := false;
    BEGIN
        PERFORM public.mp_shipping_action(jsonb_build_object('site_key','danks.store','operator','op@test','action','quote','id',v_b_local));
    EXCEPTION WHEN OTHERS THEN v_failed := true; END;
    IF NOT v_failed THEN RAISE EXCEPTION 'Local delivery box must not enter postage quote queue'; END IF;

    v_failed := false;
    BEGIN
        PERFORM public.mp_shipping_action(jsonb_build_object('site_key','danks.store','operator','op@test','action','confirm_customer_collection','id',v_b_local,'reason','wrong method'));
    EXCEPTION WHEN OTHERS THEN v_failed := true; END;
    IF NOT v_failed THEN RAISE EXCEPTION 'confirm_customer_collection must reject local_delivery'; END IF;

    v_failed := false;
    BEGIN
        PERFORM public.mp_shipping_action(jsonb_build_object('site_key','danks.store','operator','op@test','action','start_local_delivery','id',v_b_pickup,'reason','wrong method'));
    EXCEPTION WHEN OTHERS THEN v_failed := true; END;
    IF NOT v_failed THEN RAISE EXCEPTION 'start_local_delivery must reject pickup'; END IF;

    v_failed := false;
    BEGIN
        PERFORM public.mp_shipping_action(jsonb_build_object('site_key','danks.store','operator','op@test','action','delivered','id',v_b_pickup,'reason','must use collection'));
    EXCEPTION WHEN OTHERS THEN v_failed := true; END;
    IF NOT v_failed THEN RAISE EXCEPTION 'delivered must reject uncollected pickup'; END IF;

    SELECT * INTO v_box FROM public.mp_shipping_boxes WHERE id = v_b_local;
    IF public.mp_pickup_box_eligible(v_box) THEN RAISE EXCEPTION 'Local delivery box must not be USPS pickup eligible'; END IF;
    SELECT * INTO v_box FROM public.mp_shipping_boxes WHERE id = v_b_pickup;
    IF public.mp_pickup_box_eligible(v_box) THEN RAISE EXCEPTION 'Customer pickup box must not be USPS pickup eligible'; END IF;

    -- 2. Local delivery workflow: ready_for_local_delivery -> start_local_delivery -> delivered
    v_res := public.mp_shipping_action(jsonb_build_object(
        'site_key','danks.store','operator','op@test','action','start_local_delivery','id',v_b_local,
        'time_precision','exact','occurred_at','2026-12-14T10:15:00-07:00','event_timezone','America/Denver',
        'reason','Driver departed facility for Johnstown route'
    ));
    IF v_res->>'milestone' <> 'out_for_local_delivery' THEN
        RAISE EXCEPTION 'Expected out_for_local_delivery, got %', v_res;
    END IF;
    SELECT * INTO v_box FROM public.mp_shipping_boxes WHERE id = v_b_local;
    IF v_box.handover_occurred_at <> '2026-12-14T10:15:00-07:00'::timestamptz
       OR v_box.handover_recorded_at IS NULL
       OR v_box.delivered_at IS NOT NULL
       OR v_box.carrier IS NOT NULL OR v_box.tracking IS NOT NULL THEN
        RAISE EXCEPTION 'Local delivery departure timestamps or non-carrier cleanliness mismatch';
    END IF;
    SELECT * INTO v_pkg FROM public.mp_commerce_packages WHERE provider='woocommerce' AND site_key='danks.store' AND reference=v_ref_local;
    IF v_pkg.tracking <> '{}'::jsonb THEN
        RAISE EXCEPTION 'Local delivery package must carry empty tracking object, got %', v_pkg.tracking;
    END IF;

    -- Duplicate start_local_delivery is idempotent
    v_res := public.mp_shipping_action(jsonb_build_object(
        'site_key','danks.store','operator','op@test','action','start_local_delivery','id',v_b_local,
        'reason','Retry departure'
    ));
    IF NOT coalesce((v_res->>'duplicate')::boolean, false) THEN
        RAISE EXCEPTION 'Expected idempotent duplicate on repeated start_local_delivery';
    END IF;

    -- Complete local delivery with distinct actual occurred_at
    v_res := public.mp_shipping_action(jsonb_build_object(
        'site_key','danks.store','operator','op@test','action','delivered','id',v_b_local,
        'time_precision','exact','occurred_at','2026-12-14T11:05:00-07:00','event_timezone','America/Denver',
        'reason','Handed directly to recipient at front door'
    ));
    IF v_res->>'milestone' <> 'local_delivery_completed' THEN
        RAISE EXCEPTION 'Expected local_delivery_completed, got %', v_res;
    END IF;
    SELECT * INTO v_box FROM public.mp_shipping_boxes WHERE id = v_b_local;
    IF v_box.delivered_occurred_at <> '2026-12-14T11:05:00-07:00'::timestamptz OR v_box.delivered_recorded_at IS NULL THEN
        RAISE EXCEPTION 'Local delivery completion timestamps mismatch';
    END IF;

    -- 3. Customer pickup workflow: single atomic confirm_customer_collection completes fulfillment
    v_res := public.mp_shipping_action(jsonb_build_object(
        'site_key','danks.store','operator','op@test','action','confirm_customer_collection','id',v_b_pickup,
        'time_precision','exact','occurred_at','2026-12-14T13:30:00-07:00','event_timezone','America/Denver',
        'reason','Customer collected order at Johnstown pickup window'
    ));
    IF v_res->>'milestone' <> 'customer_collected' THEN
        RAISE EXCEPTION 'Expected customer_collected, got %', v_res;
    END IF;
    SELECT * INTO v_box FROM public.mp_shipping_boxes WHERE id = v_b_pickup;
    IF v_box.handover_at IS NULL OR v_box.delivered_at IS NULL
       OR v_box.handover_at <> v_box.delivered_at
       OR v_box.delivered_occurred_at <> '2026-12-14T13:30:00-07:00'::timestamptz
       OR v_box.carrier IS NOT NULL OR v_box.tracking IS NOT NULL THEN
        RAISE EXCEPTION 'Customer pickup must complete atomically with no carrier fields';
    END IF;
    IF (SELECT count(*) FROM public.mp_commerce_shipment_delivery WHERE provider='woocommerce' AND site_key='danks.store' AND movement_reference=v_ref_pickup) <> 2 THEN
        RAISE EXCEPTION 'Customer pickup collection must enqueue Woo and ERP dispatch delivery rows';
    END IF;
    -- Duplicate collection is idempotent
    v_res := public.mp_shipping_action(jsonb_build_object(
        'site_key','danks.store','operator','op@test','action','confirm_customer_collection','id',v_b_pickup,
        'reason','Duplicate collection click'
    ));
    IF NOT coalesce((v_res->>'duplicate')::boolean, false) THEN
        RAISE EXCEPTION 'Expected idempotent duplicate on repeated confirm_customer_collection';
    END IF;

    -- 4. Commercial shipping workflow still works identically & exposes tracking_url
    PERFORM public.mp_shipping_action(jsonb_build_object(
        'site_key','danks.store','operator','op@test','action','manual','id',v_b_ship,
        'carrier','USPS','service','USPS_GROUND_ADVANTAGE','tracking','94000910000000000001',
        'amount','6.75','purchase_reference','MAN-091-1'
    ));
    v_res := public.mp_shipping_action(jsonb_build_object(
        'site_key','danks.store','operator','op@test','action','handover','id',v_b_ship,
        'reason','USPS counter acceptance scan'
    ));
    IF v_res->>'milestone' <> 'with_carrier' THEN
        RAISE EXCEPTION 'Expected with_carrier for commercial shipping, got %', v_res;
    END IF;

    -- 5. Verify mp_shipping_list exposes fulfillment_milestone and hides carrier tracking for non-carrier boxes
    v_list := public.mp_shipping_list(jsonb_build_object('site_key','danks.store','external_order_id',''));
    IF NOT EXISTS (
        SELECT 1 FROM jsonb_array_elements(v_list->'boxes') bx
        WHERE bx->>'reference' = 'MFM-LOCAL-1'
          AND bx->>'fulfillment_milestone' = 'local_delivery_completed'
          AND bx->'tracking_url' = 'null'::jsonb
    ) THEN
        RAISE EXCEPTION 'mp_shipping_list missing expected local delivery milestone/null tracking_url';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM jsonb_array_elements(v_list->'boxes') bx
        WHERE bx->>'reference' = 'MFM-PICKUP-1'
          AND bx->>'fulfillment_milestone' = 'customer_collected'
          AND bx->'tracking_url' = 'null'::jsonb
    ) THEN
        RAISE EXCEPTION 'mp_shipping_list missing expected customer pickup milestone/null tracking_url';
    END IF;

    -- 6. Verify tracking worker never selects local_delivery or pickup boxes
    v_res := public.mp_shipping_tracking_worker(jsonb_build_object('action','candidates','environment','production','site_key','danks.store'));
    IF EXISTS (
        SELECT 1 FROM jsonb_array_elements(v_res->'candidates') bx
        WHERE bx->>'reference' IN ('MFM-LOCAL-1', 'MFM-PICKUP-1')
    ) THEN
        RAISE EXCEPTION 'Non-carrier boxes must never enter USPS tracking queue';
    END IF;
END $$;
ROLLBACK;
