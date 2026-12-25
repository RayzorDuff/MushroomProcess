\set ON_ERROR_STOP on
BEGIN;
CREATE FUNCTION pg_temp.id(o text) RETURNS jsonb LANGUAGE sql AS $$ SELECT jsonb_build_object('provider','woocommerce','site_key','danks.store','external_order_id',o,'operator','seed@example.com') $$;
CREATE FUNCTION pg_temp.admit(o text, processor text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
 PERFORM public.mp_commerce_ingest((SELECT pg_temp.id(o) - 'operator' || jsonb_build_object('schema_version',1,'event_id',o||'-1','revision',1,'status','processing','currency','USD',
  'total','20.00','refunds','[]'::jsonb,'payment_processor',processor,'processor_payment_id',NULL,
  'lines',jsonb_build_array(jsonb_build_object('line_id','1','name','Cash item','ecommerce_id',e.nocopk,'erp_item_code','ERP-320','quantity',1))) FROM public.ecommerce e WHERE external_sku='SKU-320'));
 PERFORM public.mp_commerce_link_erp(pg_temp.id(o) || jsonb_build_object('erp_site','synthetic','sales_order','SO-'||o));
END $$;
DO $$
DECLARE v_item bigint; v_loc bigint; ref text; b uuid;
BEGIN
 INSERT INTO public.items(item_id, name, category, active) VALUES ('CASH-320', 'Synthetic gourmet item', 'grain', true) RETURNING nocopk INTO v_item;
 INSERT INTO public.locations(name, active, type) VALUES ('CASH-LOC-320', true, 'Storage') RETURNING nocopk INTO v_loc;
 IF NOT EXISTS (SELECT FROM public.locations WHERE active AND regexp_replace(lower(name),'[^a-z0-9]','','g')='shipped') THEN INSERT INTO public.locations(name, active, type) VALUES ('Shipped', true, 'Terminal'); END IF;
 INSERT INTO public.products(product_id, item_id, storage_location_id, package_size, use_by) SELECT 'PROD-320-' || n, v_item, v_loc, '1 lb', CURRENT_DATE + 30 FROM generate_series(1, 5) n;
 INSERT INTO public.ecommerce(name, item_id, provider, site_key, external_sku, erp_item_code, sync_enabled, status) VALUES ('Cash item', v_item, 'woocommerce', 'danks.store', 'SKU-320', 'ERP-320', true, 'Sterilized');
 PERFORM pg_temp.admit('320001','cash'); PERFORM pg_temp.admit('320002','cash'); PERFORM pg_temp.admit('320003','clover');
 PERFORM public.mp_commerce_defer_cash(pg_temp.id('320001') || '{"erp_site":"synthetic","sales_order":"SO-320001","shipping_method":"pickup_location","policy_id":"synthetic-policy"}');
 -- The unpaid pickup order is prepared and packed; its collection must be refused until the page records the cash.
 ref := public.mp_commerce_assign_inventory(pg_temp.id('320001') || '{"method":"pickup","line_id":"1","product_code":"PROD-320-1"}')->>'reference';
 b := (public.mp_shipping_action(pg_temp.id('320001') || jsonb_build_object('action','create','method','pickup','reference','BOX-320-1','references',jsonb_build_array(ref)))->>'id')::uuid;
 PERFORM public.mp_shipping_action(pg_temp.id('320001') || jsonb_build_object('action','prepare','id',b,'details','{}'::jsonb));
 BEGIN
  PERFORM public.mp_shipping_action(pg_temp.id('320001') || jsonb_build_object('action','confirm_customer_collection','id',b,'reason','Collected'));
  RAISE EXCEPTION 'Unpaid collection was accepted';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'Record the full cash payment%' THEN RAISE; END IF; END;
END $$;
COMMIT;
\echo unpaid collection refused before the receipt
