\set ON_ERROR_STOP on
-- Verify persisted size fallback in mp_shipping_unit_display for products with blank package_size.
BEGIN;
DO $$
DECLARE
    v_item bigint;
    v_loc bigint;
    v_ec bigint;
    v_scope jsonb := '{"provider":"woocommerce","site_key":"synthetic-084","external_order_id":"998401","operator":"test@example.test","method":"shipping"}';
    v_res jsonb;
    v_sizes jsonb;
BEGIN
    INSERT INTO public.items(item_id, name, category, active)
    VALUES ('SIZE-084', 'Synthetic Dried Mushroom', 'dried', true) RETURNING nocopk INTO v_item;
    INSERT INTO public.locations(name, active, type)
    VALUES ('SIZE-TEST-LOC', true, 'Storage') RETURNING nocopk INTO v_loc;
    IF NOT EXISTS (SELECT FROM public.locations WHERE active AND regexp_replace(lower(name),'[^a-z0-9]','','g')='shipped') THEN
        INSERT INTO public.locations(name, active, type) VALUES ('Shipped', true, 'Terminal');
    END IF;

    INSERT INTO public.products(product_id, item_id, storage_location_id, package_size, net_weight_g, net_weight_oz, use_by)
    VALUES
        ('PROD-SIZE-G-1OZ', v_item, v_loc, NULL, 28.9, NULL, CURRENT_DATE + 30),
        ('PROD-SIZE-OZ-2OZ', v_item, v_loc, '', NULL, 2.00, CURRENT_DATE + 30),
        ('PROD-SIZE-PKG-5G', v_item, v_loc, '5 g', 5.0, NULL, CURRENT_DATE + 30);

    INSERT INTO public.ecommerce(name, item_id, provider, site_key, external_sku, erp_item_code, sync_enabled, status)
    VALUES ('Size Fallback Item', v_item, 'woocommerce', 'synthetic-084', 'SKU-084', 'ERP-084', true, 'Dried')
    RETURNING nocopk INTO v_ec;

    PERFORM public.mp_commerce_ingest(v_scope || jsonb_build_object(
        'schema_version', 1, 'event_id', 'ev-084', 'revision', 1, 'status', 'processing',
        'currency', 'USD', 'total', '30', 'refunds', '[]'::jsonb,
        'payment_processor', 'clover', 'processor_payment_id', 'cap-084',
        'lines', jsonb_build_array(jsonb_build_object(
            'line_id', '1', 'name', 'Dried Mushroom 1 oz', 'ecommerce_id', v_ec, 'erp_item_code', 'ERP-084', 'quantity', 3
        ))
    ));
    PERFORM public.mp_commerce_match_payment(v_scope || '{"processor":"clover","verification":"verified_adapter","state":"captured","payment_id":"cap-084","currency":"USD","captured_amount":"30","refunded_amount":"0"}');
    PERFORM public.mp_commerce_link_erp(v_scope || '{"erp_site":"synthetic","sales_order":"SO-084","sales_invoice":"SI-084","payment_entry":"PE-084"}');
    PERFORM public.mp_commerce_confirm_reservation('woocommerce', 'synthetic-084', '998401');

    PERFORM public.mp_commerce_assign_inventory(v_scope || '{"line_id":"1","product_code":"PROD-SIZE-G-1OZ"}');
    PERFORM public.mp_commerce_assign_inventory(v_scope || '{"line_id":"1","product_code":"PROD-SIZE-OZ-2OZ"}');
    PERFORM public.mp_commerce_assign_inventory(v_scope || '{"line_id":"1","product_code":"PROD-SIZE-PKG-5G"}');

    v_res := public.mp_shipping_list(v_scope);
    SELECT jsonb_object_agg(x->>'product_code', x->>'size') INTO v_sizes
    FROM jsonb_array_elements(v_res->'assignments') x;

    IF v_sizes->>'PROD-SIZE-G-1OZ' IS DISTINCT FROM '1 oz' THEN
        RAISE EXCEPTION 'Expected 1 oz fallback from net_weight_g, got %', v_sizes;
    END IF;
    IF v_sizes->>'PROD-SIZE-OZ-2OZ' IS DISTINCT FROM '2 oz' THEN
        RAISE EXCEPTION 'Expected 2 oz fallback from net_weight_oz, got %', v_sizes;
    END IF;
    IF v_sizes->>'PROD-SIZE-PKG-5G' IS DISTINCT FROM '5 g' THEN
        RAISE EXCEPTION 'Expected explicit package_size 5 g, got %', v_sizes;
    END IF;
END $$;
ROLLBACK;
