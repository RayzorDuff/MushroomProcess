\set ON_ERROR_STOP on
-- Comprehensive SQL acceptance tests for MP #166 (USPS tracking, non-regressive state
-- machine, timezone preservation, historical reconciliation, preservation of manual
-- custody evidence, TEM isolation, and independence from postage purchase authority).
BEGIN;
DO $$
DECLARE
    v_item bigint;
    v_loc bigint;
    v_ec bigint;
    v_ref1 text;
    v_ref2 text;
    v_ref3 text;
    v_ref4 text;
    v_b1 uuid;
    v_b2 uuid;
    v_b3 uuid;
    v_b_tem uuid;
    v_pdf bytea;
    v_cands jsonb;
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
    VALUES ('TRK-089', 'Synthetic Tracking Grain', 'grain', true) RETURNING nocopk INTO v_item;
    INSERT INTO public.locations(name, active, type)
    VALUES ('TRK-TEST-LOC', true, 'Storage') RETURNING nocopk INTO v_loc;
    IF NOT EXISTS (SELECT FROM public.locations WHERE active AND regexp_replace(lower(name),'[^a-z0-9]','','g')='shipped') THEN
        INSERT INTO public.locations(name, active, type) VALUES ('Shipped', true, 'Terminal');
    END IF;
    INSERT INTO public.products(product_id, item_id, storage_location_id, package_size, use_by)
    VALUES
        ('PROD-TRK-1', v_item, v_loc, '1 oz', CURRENT_DATE + 30),
        ('PROD-TRK-2', v_item, v_loc, '1 oz', CURRENT_DATE + 30),
        ('PROD-TRK-3', v_item, v_loc, '1 oz', CURRENT_DATE + 30),
        ('PROD-TRK-4', v_item, v_loc, '1 oz', CURRENT_DATE + 30);
    INSERT INTO public.ecommerce(name, item_id, provider, site_key, external_sku, erp_item_code, sync_enabled, status)
    VALUES ('Track Item', v_item, 'woocommerce', 'danks.store', 'SKU-089', 'ERP-089', true, 'Sterilized')
    RETURNING nocopk INTO v_ec;

    -- Create 3 synthetic production orders (simulating unconfirmed 240/242 + manually confirmed 244) and 1 TEM order.
    FOR i IN 1..4 LOOP
        PERFORM public.mp_commerce_ingest(jsonb_build_object(
            'provider','woocommerce','site_key','danks.store','external_order_id','99890'||i::text,
            'schema_version',1,'event_id','ev-089-'||i::text,'revision',1,'status','processing',
            'currency','USD','total','20','refunds','[]'::jsonb,
            'payment_processor','clover','processor_payment_id','cap-089-'||i::text,
            'lines',jsonb_build_array(jsonb_build_object('line_id','1','name','Item '||i::text,'ecommerce_id',v_ec,'erp_item_code','ERP-089','quantity',1))
        ));
        PERFORM public.mp_commerce_match_payment(jsonb_build_object(
            'provider','woocommerce','site_key','danks.store','external_order_id','99890'||i::text,
            'processor','clover','verification','verified_adapter','state','captured',
            'payment_id','cap-089-'||i::text,'currency','USD','captured_amount','20','refunded_amount','0'
        ));
        PERFORM public.mp_commerce_link_erp(jsonb_build_object(
            'provider','woocommerce','site_key','danks.store','external_order_id','99890'||i::text,
            'erp_site','synthetic','sales_order','SO-089-'||i::text,'sales_invoice','SI-089-'||i::text,'payment_entry','PE-089-'||i::text
        ));
        PERFORM public.mp_commerce_confirm_reservation('woocommerce', 'danks.store', '99890'||i::text);
    END LOOP;

    v_ref1 := public.mp_commerce_assign_inventory('{"provider":"woocommerce","site_key":"danks.store","external_order_id":"998901","operator":"op@test","method":"shipping","line_id":"1","product_code":"PROD-TRK-1"}')->>'reference';
    v_ref2 := public.mp_commerce_assign_inventory('{"provider":"woocommerce","site_key":"danks.store","external_order_id":"998902","operator":"op@test","method":"shipping","line_id":"1","product_code":"PROD-TRK-2"}')->>'reference';
    v_ref3 := public.mp_commerce_assign_inventory('{"provider":"woocommerce","site_key":"danks.store","external_order_id":"998903","operator":"op@test","method":"shipping","line_id":"1","product_code":"PROD-TRK-3"}')->>'reference';
    v_ref4 := public.mp_commerce_assign_inventory('{"provider":"woocommerce","site_key":"danks.store","external_order_id":"998904","operator":"op@test","method":"shipping","line_id":"1","product_code":"PROD-TRK-4"}')->>'reference';

    v_b1 := (public.mp_shipping_action(jsonb_build_object('provider','woocommerce','site_key','danks.store','external_order_id','998901','operator','op@test','method','shipping','action','create','reference','TRK-BOX-1','references',jsonb_build_array(v_ref1)))->>'id')::uuid;
    v_b2 := (public.mp_shipping_action(jsonb_build_object('provider','woocommerce','site_key','danks.store','external_order_id','998902','operator','op@test','method','shipping','action','create','reference','TRK-BOX-2','references',jsonb_build_array(v_ref2)))->>'id')::uuid;
    v_b3 := (public.mp_shipping_action(jsonb_build_object('provider','woocommerce','site_key','danks.store','external_order_id','998903','operator','op@test','method','shipping','action','create','reference','TRK-BOX-3','references',jsonb_build_array(v_ref3)))->>'id')::uuid;
    v_b_tem := (public.mp_shipping_action(jsonb_build_object('provider','woocommerce','site_key','danks.store','external_order_id','998904','operator','op@test','method','shipping','action','create','reference','TRK-BOX-TEM','references',jsonb_build_array(v_ref4)))->>'id')::uuid;

    PERFORM public.mp_shipping_action(jsonb_build_object('site_key','danks.store','operator','op@test','action','prepare','id',v_b1,'details',v_details));
    PERFORM public.mp_shipping_action(jsonb_build_object('site_key','danks.store','operator','op@test','action','prepare','id',v_b2,'details',v_details));
    PERFORM public.mp_shipping_action(jsonb_build_object('site_key','danks.store','operator','op@test','action','prepare','id',v_b3,'details',v_details));
    PERFORM public.mp_shipping_action(jsonb_build_object('site_key','danks.store','operator','op@test','action','prepare','id',v_b_tem,'details',v_details));

    -- Purchase production postage on b1, b2, b3 via ordinary policy, then DRAIN/DISABLE postage purchasing!
    PERFORM public.mp_shipping_carrier_policy('{"action":"enable_ordinary","site_key":"danks.store","reason":"Test setup"}'::jsonb);
    PERFORM public.mp_shipping_worker('{"action":"heartbeat","environment":"production"}'::jsonb);

    FOREACH v_box.id IN ARRAY ARRAY[v_b1, v_b2, v_b3] LOOP
        PERFORM public.mp_shipping_action(jsonb_build_object('site_key','danks.store','operator','op@test','action','quote','id',v_box.id));
        v_res := public.mp_shipping_worker('{"action":"next","environment":"production"}'::jsonb);
        PERFORM public.mp_shipping_worker(jsonb_build_object(
            'action','quote','environment','production','id',v_box.id,'purchase_id',v_res->>'purchase_id',
            'version',(v_res->>'version')::int,'quote_claim_id',v_res->>'quote_claim_id',
            'quote',jsonb_build_object('id','q-'||v_box.id::text,'amount','6.50','service','USPS_GROUND_ADVANTAGE','payload','{}'::jsonb)
        ));
        PERFORM public.mp_shipping_action(jsonb_build_object(
            'site_key','danks.store','operator','op@test','action','approve','id',v_box.id,
            'quote_id','q-'||v_box.id::text,'amount','6.50','service','USPS_GROUND_ADVANTAGE','reviewed_rate_difference',true
        ));
        v_res := public.mp_shipping_worker('{"action":"next","environment":"production"}'::jsonb);
        SELECT public.mp_shipping_internal_pdf(b, 'test') INTO v_pdf FROM public.mp_shipping_boxes b WHERE b.id = v_box.id;
        PERFORM public.mp_shipping_worker(jsonb_build_object(
            'action','purchased','environment','production','id',v_box.id,'purchase_id',v_res->>'purchase_id',
            'tracking','9400089'||right(replace(v_box.id::text,'-',''),10),
            'carrier_reference','9400089'||right(replace(v_box.id::text,'-',''),10),
            'amount','6.50','pdf_base64',encode(v_pdf,'base64'),
            'carrier_receipt',jsonb_build_object('trackingNumber','9400089'||right(replace(v_box.id::text,'-',''),10),'postage',6.50)
        ));
        UPDATE public.mp_shipping_boxes SET print_state = 'confirmed' WHERE id = v_box.id;
    END LOOP;

    -- Manually confirm handover on b3 BEFORE tracking runs (simulating orders 244 & 245)
    PERFORM public.mp_shipping_action(jsonb_build_object(
        'site_key','danks.store','operator','owner@test','action','handover','id',v_b3,
        'reason','Prior manual operator confirmation'
    ));
    UPDATE public.mp_shipping_boxes
    SET handover_recorded_at = handover_at, handover_source = 'manual_operator', handover_time_precision = 'recorded_only'
    WHERE id = v_b3;

    -- Mark b_tem as TEM purchased so we verify production tracking NEVER selects TEM boxes!
    UPDATE public.mp_shipping_carrier_config SET enabled = true, environment = 'tem', heartbeat_at = now(), paused = false, production_box_id = NULL WHERE singleton;
    PERFORM public.mp_shipping_action(jsonb_build_object('site_key','danks.store','operator','op@test','action','quote','id',v_b_tem));
    v_res := public.mp_shipping_worker('{"action":"next","environment":"tem"}'::jsonb);
    PERFORM public.mp_shipping_worker(jsonb_build_object(
        'action','quote','environment','tem','id',v_b_tem,'purchase_id',v_res->>'purchase_id',
        'version',(v_res->>'version')::int,'quote_claim_id',v_res->>'quote_claim_id',
        'quote',jsonb_build_object('id','q-tem','amount','6.50','service','USPS_GROUND_ADVANTAGE','payload','{}'::jsonb)
    ));
    PERFORM public.mp_shipping_action(jsonb_build_object(
        'site_key','danks.store','operator','op@test','action','approve','id',v_b_tem,
        'quote_id','q-tem','amount','6.50','service','USPS_GROUND_ADVANTAGE','reviewed_rate_difference',true
    ));
    v_res := public.mp_shipping_worker('{"action":"next","environment":"tem"}'::jsonb);
    SELECT public.mp_shipping_internal_pdf(b, 'test') INTO v_pdf FROM public.mp_shipping_boxes b WHERE b.id = v_b_tem;
    PERFORM public.mp_shipping_worker(jsonb_build_object(
        'action','purchased','environment','tem','id',v_b_tem,'purchase_id',v_res->>'purchase_id',
        'tracking','9400089TEM00001','carrier_reference','9400089TEM00001','amount','6.50',
        'pdf_base64',encode(v_pdf,'base64'),
        'carrier_receipt',jsonb_build_object('trackingNumber','9400089TEM00001','postage',6.50)
    ));
    UPDATE public.mp_shipping_boxes SET print_state = 'confirmed' WHERE id = v_b_tem;

    -- Drain & disable postage purchasing completely: tracking MUST still work independently!
    PERFORM public.mp_shipping_carrier_policy('{"action":"drain","reason":"Verify tracking works without purchase authority"}'::jsonb);

    -- 1. Production candidates exclude TEM box
    v_cands := public.mp_shipping_tracking_worker('{"action":"candidates","environment":"production","site_key":"danks.store"}'::jsonb);
    IF (v_cands->'candidates') @> jsonb_build_array(jsonb_build_object('id', v_b_tem)) THEN
        RAISE EXCEPTION 'Production tracking candidates must never include TEM box';
    END IF;
    -- Attempt to record production tracking against TEM box MUST fail
    v_failed := false;
    BEGIN
        PERFORM public.mp_shipping_tracking_worker(jsonb_build_object(
            'action','record','environment','production','box_id',v_b_tem,'tracking_number','9400089TEM00001',
            'source','usps_tracking_synthetic','events','[]'::jsonb
        ));
    EXCEPTION WHEN OTHERS THEN v_failed := true; END;
    IF NOT v_failed THEN RAISE EXCEPTION 'Expected TEM/production environment mismatch rejection'; END IF;

    -- 2. Label created + pre_advice + pickup_scheduled NEVER establish carrier custody
    SELECT * INTO v_box FROM public.mp_shipping_boxes WHERE id = v_b1;
    v_res := public.mp_shipping_tracking_worker(jsonb_build_object(
        'action','record','environment','production','box_id',v_b1,'tracking_number',v_box.tracking,
        'source','usps_tracking_synthetic',
        'events',jsonb_build_array(
            jsonb_build_object('carrier_event_id','e1','event_code','GX','event_type','Shipping Label Created','normalized_status','label_created','occurred_at','2026-12-13T18:00:00-07:00','occurred_date','2026-12-13','time_precision','exact','event_timezone','-07:00'),
            jsonb_build_object('carrier_event_id','e2','event_code','MA','event_type','Pre-Shipment Info Sent','normalized_status','pre_advice','occurred_at','2026-12-13T18:05:00-07:00','occurred_date','2026-12-13','time_precision','exact','event_timezone','-07:00'),
            jsonb_build_object('carrier_event_id','e3','event_type','Carrier Pickup Scheduled','normalized_status','pickup_scheduled','occurred_date','2026-12-14','time_precision','date_only')
        )
    ));
    SELECT * INTO v_box FROM public.mp_shipping_boxes WHERE id = v_b1;
    IF v_box.handover_at IS NOT NULL OR v_box.tracking_status <> 'pickup_scheduled' THEN
        RAISE EXCEPTION 'Pre-shipment/scheduled pickup must not establish custody: handover=%, status=%', v_box.handover_at, v_box.tracking_status;
    END IF;

    -- 3. Genuine acceptance (synthetic Johnstown CO 15:13 MST) establishes custody with exact timezone
    v_res := public.mp_shipping_tracking_worker(jsonb_build_object(
        'action','record','environment','production','box_id',v_b1,'tracking_number',v_box.tracking,
        'source','usps_tracking_synthetic','historical_reconciliation',true,'suppress_woo_sync',true,
        'events',jsonb_build_array(
            jsonb_build_object('carrier_event_id','e4','event_code','03','event_type','USPS picked up item','normalized_status','carrier_accepted','occurred_at','2026-12-14T15:13:00-07:00','occurred_date','2026-12-14','time_precision','exact','event_timezone','-07:00','location','JOHNSTOWN, CO 80534')
        )
    ));
    SELECT * INTO v_box FROM public.mp_shipping_boxes WHERE id = v_b1;
    IF v_box.handover_at IS NULL OR v_box.handover_source <> 'usps_tracking'
       OR v_box.handover_occurred_at <> '2026-12-14T15:13:00-07:00'::timestamptz
       OR v_box.handover_timezone <> '-07:00'
       OR NOT v_box.tracking_historical_reconciled THEN
        RAISE EXCEPTION 'Expected USPS tracking custody with MST timestamp on b1, got %', to_jsonb(v_box)-'label_pdf';
    END IF;
    -- suppress_woo_sync=true must have enqueued erp only, not woo
    IF EXISTS (SELECT FROM public.mp_commerce_shipment_delivery d JOIN public.mp_shipping_box_units u ON u.assignment_reference=d.movement_reference WHERE u.box_id=v_b1 AND d.target='woo') THEN
        RAISE EXCEPTION 'Expected suppress_woo_sync=true to suppress woo dispatch row';
    END IF;

    -- 4. In-transit without separate acceptance scan STILL establishes custody (b2)
    SELECT * INTO v_box FROM public.mp_shipping_boxes WHERE id = v_b2;
    v_res := public.mp_shipping_tracking_worker(jsonb_build_object(
        'action','record','environment','production','box_id',v_b2,'tracking_number',v_box.tracking,
        'source','usps_tracking_synthetic',
        'events',jsonb_build_array(
            jsonb_build_object('carrier_event_id','e2-1','event_code','10','event_type','Arrived at USPS Regional Facility','normalized_status','in_transit','occurred_at','2026-12-15T02:00:00-07:00','occurred_date','2026-12-15','time_precision','exact','event_timezone','-07:00','location','DENVER CO DISTRIBUTION CENTER')
        )
    ));
    SELECT * INTO v_box FROM public.mp_shipping_boxes WHERE id = v_b2;
    IF v_box.handover_at IS NULL OR v_box.tracking_status <> 'in_transit' THEN
        RAISE EXCEPTION 'Expected in_transit without pickup scan to establish custody on b2';
    END IF;

    -- 5. Delivery followed by duplicate and delayed out-of-order pre_advice/in_transit scans NEVER regresses!
    v_res := public.mp_shipping_tracking_worker(jsonb_build_object(
        'action','record','environment','production','box_id',v_b2,'tracking_number',v_box.tracking,
        'source','usps_tracking_synthetic',
        'events',jsonb_build_array(
            jsonb_build_object('carrier_event_id','e2-deliv','event_code','01','event_type','Delivered, Front Door/Porch','normalized_status','delivered','occurred_at','2026-12-16T14:22:00-07:00','occurred_date','2026-12-16','time_precision','exact','event_timezone','-07:00','location','DENVER, CO 80202')
        )
    ));
    -- Replay duplicate + delayed out-of-order scan
    v_res := public.mp_shipping_tracking_worker(jsonb_build_object(
        'action','record','environment','production','box_id',v_b2,'tracking_number',v_box.tracking,
        'source','usps_tracking_synthetic',
        'events',jsonb_build_array(
            jsonb_build_object('carrier_event_id','e2-deliv','event_code','01','event_type','Delivered, Front Door/Porch','normalized_status','delivered','occurred_at','2026-12-16T14:22:00-07:00','occurred_date','2026-12-16','time_precision','exact','event_timezone','-07:00'),
            jsonb_build_object('carrier_event_id','e2-late-pre','event_code','MA','event_type','Late Pre-Shipment Scan','normalized_status','pre_advice','occurred_at','2026-12-13T12:00:00-07:00','occurred_date','2026-12-13','time_precision','exact','event_timezone','-07:00')
        )
    ));
    SELECT * INTO v_box FROM public.mp_shipping_boxes WHERE id = v_b2;
    IF v_box.tracking_status <> 'delivered' OR v_box.delivered_at <> '2026-12-16T14:22:00-07:00'::timestamptz THEN
        RAISE EXCEPTION 'Delayed scan regressed delivered state on b2: status=%, delivered_at=%', v_box.tracking_status, v_box.delivered_at;
    END IF;
    IF (v_res->>'events_inserted')::int <> 1 THEN
        RAISE EXCEPTION 'Expected duplicate event to be ignored and only 1 new event inserted, got %', v_res;
    END IF;

    -- 6. Prior manual custody on b3 MUST be preserved intact when USPS tracking arrives!
    SELECT * INTO v_box FROM public.mp_shipping_boxes WHERE id = v_b3;
    v_res := public.mp_shipping_tracking_worker(jsonb_build_object(
        'action','record','environment','production','box_id',v_b3,'tracking_number',v_box.tracking,
        'source','usps_tracking_synthetic',
        'events',jsonb_build_array(
            jsonb_build_object('carrier_event_id','e3-acc','event_code','03','event_type','USPS picked up item','normalized_status','carrier_accepted','occurred_at','2026-12-14T15:13:00-07:00','occurred_date','2026-12-14','time_precision','exact','event_timezone','-07:00','location','JOHNSTOWN, CO 80534')
        )
    ));
    SELECT * INTO v_box FROM public.mp_shipping_boxes WHERE id = v_b3;
    IF v_box.handover_source <> 'manual_operator' OR v_box.delivery_note <> 'Prior manual operator confirmation'
       OR (v_res->>'preserved_manual_handover') IS DISTINCT FROM 'true'
       OR v_box.tracking_status <> 'carrier_accepted' THEN
        RAISE EXCEPTION 'Manual handover evidence on b3 was overwritten or tracking status not updated: %', v_res;
    END IF;

    -- 7. Error action records backoff without mutating handover/postage
    v_res := public.mp_shipping_tracking_worker(jsonb_build_object(
        'action','error','environment','production','box_id',v_b1,'tracking_number',(SELECT tracking FROM public.mp_shipping_boxes WHERE id = v_b1),
        'error_kind','upstream_unavailable','error','USPS tracking temporarily unavailable (HTTP 503)'
    ));
    SELECT * INTO v_box FROM public.mp_shipping_boxes WHERE id = v_b1;
    IF v_box.tracking_poll_attempts <> 1 OR v_box.tracking_next_poll_at IS NULL OR v_box.tracking_last_error IS NULL THEN
        RAISE EXCEPTION 'Expected backoff and error recorded on b1';
    END IF;
END $$;
ROLLBACK;
