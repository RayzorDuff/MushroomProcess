\set ON_ERROR_STOP on
-- Verify permanent ordinary production USPS shipping policy, spend limits, pause/resume/drain,
-- and fail-closed behavior across consecutive boxes without per-box shell arming.
BEGIN;
DO $$
DECLARE
    v_item bigint;
    v_loc bigint;
    v_ec bigint;
    v_ref1 text;
    v_ref2 text;
    v_b1 uuid;
    v_b2 uuid;
    v_scope1 jsonb := '{"provider":"woocommerce","site_key":"danks.store","external_order_id":"998501","operator":"op@example.test","method":"shipping"}';
    v_scope2 jsonb := '{"provider":"woocommerce","site_key":"danks.store","external_order_id":"998502","operator":"op@example.test","method":"shipping"}';
    v_details jsonb := '{
      "pounds":0,"ounces":6,"weight_oz":6,"length":8,"width":6,"height":4,
      "service":"USPS_GROUND_ADVANTAGE","mailing_date":"2026-12-15",
      "checkout_charge":"0.00","checkout_service":"Woo standard","address_source":"operator:test",
      "to_address":{"firstName":"Test","lastName":"Recipient","streetAddress":"100 Main St","secondaryAddress":"","city":"Denver","state":"CO","ZIPCode":"80202"}
    }'::jsonb;
    v_res jsonb;
    v_claim jsonb;
    v_failed boolean;
BEGIN
    INSERT INTO public.items(item_id, name, category, active)
    VALUES ('POL-085', 'Synthetic Policy Grain', 'grain', true) RETURNING nocopk INTO v_item;
    INSERT INTO public.locations(name, active, type)
    VALUES ('POL-TEST-LOC', true, 'Storage') RETURNING nocopk INTO v_loc;
    IF NOT EXISTS (SELECT FROM public.locations WHERE active AND regexp_replace(lower(name),'[^a-z0-9]','','g')='shipped') THEN
        INSERT INTO public.locations(name, active, type) VALUES ('Shipped', true, 'Terminal');
    END IF;

    INSERT INTO public.products(product_id, item_id, storage_location_id, package_size, use_by)
    VALUES
        ('PROD-POL-1', v_item, v_loc, '1 oz', CURRENT_DATE + 30),
        ('PROD-POL-2', v_item, v_loc, '1 oz', CURRENT_DATE + 30);

    INSERT INTO public.ecommerce(name, item_id, provider, site_key, external_sku, erp_item_code, sync_enabled, status)
    VALUES ('Policy Item', v_item, 'woocommerce', 'danks.store', 'SKU-085', 'ERP-085', true, 'Sterilized')
    RETURNING nocopk INTO v_ec;

    -- Two distinct confirmed WooCommerce orders on danks.store
    PERFORM public.mp_commerce_ingest(v_scope1 || jsonb_build_object(
        'schema_version', 1, 'event_id', 'ev-085-1', 'revision', 1, 'status', 'processing',
        'currency', 'USD', 'total', '15', 'refunds', '[]'::jsonb,
        'payment_processor', 'clover', 'processor_payment_id', 'cap-085-1',
        'lines', jsonb_build_array(jsonb_build_object('line_id', '1', 'name', 'Item A', 'ecommerce_id', v_ec, 'erp_item_code', 'ERP-085', 'quantity', 1))
    ));
    PERFORM public.mp_commerce_match_payment(v_scope1 || '{"processor":"clover","verification":"verified_adapter","state":"captured","payment_id":"cap-085-1","currency":"USD","captured_amount":"15","refunded_amount":"0"}');
    PERFORM public.mp_commerce_link_erp(v_scope1 || '{"erp_site":"synthetic","sales_order":"SO-085-1","sales_invoice":"SI-085-1","payment_entry":"PE-085-1"}');
    PERFORM public.mp_commerce_confirm_reservation('woocommerce', 'danks.store', '998501');

    PERFORM public.mp_commerce_ingest(v_scope2 || jsonb_build_object(
        'schema_version', 1, 'event_id', 'ev-085-2', 'revision', 1, 'status', 'processing',
        'currency', 'USD', 'total', '15', 'refunds', '[]'::jsonb,
        'payment_processor', 'clover', 'processor_payment_id', 'cap-085-2',
        'lines', jsonb_build_array(jsonb_build_object('line_id', '1', 'name', 'Item B', 'ecommerce_id', v_ec, 'erp_item_code', 'ERP-085', 'quantity', 1))
    ));
    PERFORM public.mp_commerce_match_payment(v_scope2 || '{"processor":"clover","verification":"verified_adapter","state":"captured","payment_id":"cap-085-2","currency":"USD","captured_amount":"15","refunded_amount":"0"}');
    PERFORM public.mp_commerce_link_erp(v_scope2 || '{"erp_site":"synthetic","sales_order":"SO-085-2","sales_invoice":"SI-085-2","payment_entry":"PE-085-2"}');
    PERFORM public.mp_commerce_confirm_reservation('woocommerce', 'danks.store', '998502');

    v_ref1 := public.mp_commerce_assign_inventory(v_scope1 || '{"line_id":"1","product_code":"PROD-POL-1"}')->>'reference';
    v_ref2 := public.mp_commerce_assign_inventory(v_scope2 || '{"line_id":"1","product_code":"PROD-POL-2"}')->>'reference';

    v_b1 := (public.mp_shipping_action(v_scope1 || jsonb_build_object('action','create','reference','POL-BOX-1','references',jsonb_build_array(v_ref1)))->>'id')::uuid;
    PERFORM public.mp_shipping_action(v_scope1 || jsonb_build_object('action','prepare','id',v_b1,'details',v_details,'contract','shipping-operations'));

    v_b2 := (public.mp_shipping_action(v_scope2 || jsonb_build_object('action','create','reference','POL-BOX-2','references',jsonb_build_array(v_ref2)))->>'id')::uuid;
    PERFORM public.mp_shipping_action(v_scope2 || jsonb_build_object('action','prepare','id',v_b2,'details',v_details,'contract','shipping-operations'));

    -- Reject non-production site_key on enable_ordinary
    v_failed := false;
    BEGIN
        PERFORM public.mp_shipping_carrier_policy('{"action":"enable_ordinary","site_key":"other.test","reason":"bad site"}'::jsonb);
    EXCEPTION WHEN OTHERS THEN v_failed := true; END;
    IF NOT v_failed THEN RAISE EXCEPTION 'Expected non-production site_key rejection'; END IF;

    -- Enable ordinary production policy with $10 per-box limit and $15 daily limit
    v_res := public.mp_shipping_carrier_policy('{"action":"enable_ordinary","site_key":"danks.store","max_box_postage_cents":1000,"max_daily_postage_cents":1500,"reason":"Test ordinary production"}'::jsonb);
    IF (v_res->>'policy_mode') IS DISTINCT FROM 'ordinary_production' OR (v_res->>'enabled') IS DISTINCT FROM 'true' THEN
        RAISE EXCEPTION 'Expected enabled ordinary_production policy, got %', v_res;
    END IF;

    -- Worker heartbeat activates readiness
    PERFORM public.mp_shipping_worker('{"action":"heartbeat","environment":"production"}'::jsonb);
    IF NOT public.mp_shipping_carrier_enabled() THEN
        RAISE EXCEPTION 'Expected carrier enabled after heartbeat';
    END IF;

    -- Both consecutive boxes across two orders can request quotes and be claimed without per-box arming!
    PERFORM public.mp_shipping_action(v_scope1 || jsonb_build_object('action','quote','id',v_b1));
    PERFORM public.mp_shipping_action(v_scope2 || jsonb_build_object('action','quote','id',v_b2));

    -- Claim both queued quotes (order within a single transaction may tie on created_at)
    v_claim := public.mp_shipping_worker('{"action":"next","environment":"production"}'::jsonb);
    IF (v_claim->>'id')::uuid NOT IN (v_b1, v_b2) THEN RAISE EXCEPTION 'Unexpected first box claim: %', v_claim; END IF;
    IF (v_claim->>'id')::uuid = v_b1 THEN
        PERFORM public.mp_shipping_worker(jsonb_build_object(
            'action','quote','environment','production','id',v_b1,'purchase_id',v_claim->>'purchase_id',
            'version',(v_claim->>'version')::int,'quote_claim_id',v_claim->>'quote_claim_id',
            'quote',jsonb_build_object('id','q-1','amount','8.50','service','USPS_GROUND_ADVANTAGE','payload','{}'::jsonb)
        ));
        v_claim := public.mp_shipping_worker('{"action":"next","environment":"production"}'::jsonb);
        IF (v_claim->>'id')::uuid IS DISTINCT FROM v_b2 THEN RAISE EXCEPTION 'Expected box 2 claim, got %', v_claim; END IF;
        PERFORM public.mp_shipping_worker(jsonb_build_object(
            'action','quote','environment','production','id',v_b2,'purchase_id',v_claim->>'purchase_id',
            'version',(v_claim->>'version')::int,'quote_claim_id',v_claim->>'quote_claim_id',
            'quote',jsonb_build_object('id','q-2-high','amount','12.00','service','USPS_GROUND_ADVANTAGE','payload','{}'::jsonb)
        ));
    ELSE
        PERFORM public.mp_shipping_worker(jsonb_build_object(
            'action','quote','environment','production','id',v_b2,'purchase_id',v_claim->>'purchase_id',
            'version',(v_claim->>'version')::int,'quote_claim_id',v_claim->>'quote_claim_id',
            'quote',jsonb_build_object('id','q-2-high','amount','12.00','service','USPS_GROUND_ADVANTAGE','payload','{}'::jsonb)
        ));
        v_claim := public.mp_shipping_worker('{"action":"next","environment":"production"}'::jsonb);
        IF (v_claim->>'id')::uuid IS DISTINCT FROM v_b1 THEN RAISE EXCEPTION 'Expected box 1 claim, got %', v_claim; END IF;
        PERFORM public.mp_shipping_worker(jsonb_build_object(
            'action','quote','environment','production','id',v_b1,'purchase_id',v_claim->>'purchase_id',
            'version',(v_claim->>'version')::int,'quote_claim_id',v_claim->>'quote_claim_id',
            'quote',jsonb_build_object('id','q-1','amount','8.50','service','USPS_GROUND_ADVANTAGE','payload','{}'::jsonb)
        ));
    END IF;

    -- Approving box 2 at $12.00 MUST fail per-box limit!
    v_failed := false;
    BEGIN
        PERFORM public.mp_shipping_action(v_scope2 || jsonb_build_object(
            'action','approve','id',v_b2,'quote_id','q-2-high',
            'amount','12.00','service','USPS_GROUND_ADVANTAGE','reviewed_rate_difference',true
        ));
    EXCEPTION WHEN OTHERS THEN v_failed := true; END;
    IF NOT v_failed THEN RAISE EXCEPTION 'Expected per-box spending limit rejection'; END IF;

    -- Approve box 1 at $8.50 (within $10 box and $15 daily limits) and claim purchase
    PERFORM public.mp_shipping_action(v_scope1 || jsonb_build_object(
        'action','approve','id',v_b1,'quote_id','q-1',
        'amount','8.50','service','USPS_GROUND_ADVANTAGE','reviewed_rate_difference',true
    ));
    v_claim := public.mp_shipping_worker('{"action":"next","environment":"production"}'::jsonb);
    IF v_claim->>'postage' IS DISTINCT FROM 'approved' THEN RAISE EXCEPTION 'Expected approved claim for box 1'; END IF;

    -- Now daily spend is $8.50; remaining daily budget is $6.50. Set box 2 quote to $7.00 -> must fail daily limit!
    UPDATE public.mp_shipping_boxes SET quote = jsonb_set(quote, '{amount}', '"7.00"') WHERE id = v_b2;
    v_failed := false;
    BEGIN
        PERFORM public.mp_shipping_action(v_scope2 || jsonb_build_object(
            'action','approve','id',v_b2,'quote_id','q-2-high',
            'amount','7.00','service','USPS_GROUND_ADVANTAGE','reviewed_rate_difference',true
        ));
    EXCEPTION WHEN OTHERS THEN v_failed := true; END;
    IF NOT v_failed THEN RAISE EXCEPTION 'Expected daily spending limit rejection'; END IF;

    -- Pause blocks new claims and sets carrier_enabled=false, while in-flight box 1 purchase receipt STILL succeeds!
    PERFORM public.mp_shipping_carrier_policy('{"action":"pause","reason":"Verify pause safety"}'::jsonb);
    IF public.mp_shipping_carrier_enabled() THEN RAISE EXCEPTION 'Expected carrier disabled while paused'; END IF;

    PERFORM public.mp_shipping_worker(jsonb_build_object(
        'action','purchased','environment','production','id',v_b1,'purchase_id',v_claim->>'purchase_id',
        'tracking','9400100000000000000085','carrier_reference','9400100000000000000085','amount','8.50',
        'pdf_base64',(SELECT encode(public.mp_shipping_internal_pdf(b,'test'),'base64') FROM public.mp_shipping_boxes b WHERE b.id = v_b1),
        'carrier_receipt',jsonb_build_object('trackingNumber','9400100000000000000085','postage',8.50)
    ));

    -- Drain disables policy cleanly
    v_res := public.mp_shipping_carrier_policy('{"action":"drain","reason":"End test"}'::jsonb);
    IF (v_res->>'enabled') IS DISTINCT FROM 'false' OR (v_res->>'paused') IS DISTINCT FROM 'true' THEN
        RAISE EXCEPTION 'Expected drained state, got %', v_res;
    END IF;
END $$;
ROLLBACK;
