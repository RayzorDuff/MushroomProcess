\set ON_ERROR_STOP on
-- Cash orders: deferral, receipts, posting progress and the unpaid-delivery guards. Synthetic orders only.
CREATE ROLE mp_109_worker; CREATE ROLE mp_109_page; CREATE ROLE mp_109_other;
GRANT EXECUTE ON FUNCTION public.mp_commerce_ingest(jsonb) TO mp_109_worker;
GRANT EXECUTE ON FUNCTION public.mp_commerce_assign_inventory(jsonb) TO mp_109_page;
-- Installing the migration again grants the roles that exist now, and is otherwise harmless.
\ir ../migrations/archive/v1.5.0/109_cash_orders.sql
DO $$ BEGIN
 IF NOT has_function_privilege('mp_109_worker','public.mp_commerce_defer_cash(jsonb)','EXECUTE')
    OR NOT has_function_privilege('mp_109_worker','public.mp_commerce_cash_progress(jsonb)','EXECUTE')
    OR has_function_privilege('mp_109_worker','public.mp_commerce_receive_cash(jsonb)','EXECUTE')
    OR NOT has_function_privilege('mp_109_page','public.mp_commerce_receive_cash(jsonb)','EXECUTE')
    OR has_function_privilege('mp_109_page','public.mp_commerce_cash_progress(jsonb)','EXECUTE')
    OR has_function_privilege('mp_109_other','public.mp_commerce_cash_state(text,text)','EXECUTE') THEN
  RAISE EXCEPTION 'Cash order grants'; END IF;
END $$;
BEGIN;
CREATE FUNCTION pg_temp.refused(command text, expected text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
 BEGIN EXECUTE command;
 EXCEPTION WHEN raise_exception OR check_violation THEN
  IF SQLERRM NOT LIKE expected THEN RAISE EXCEPTION 'Wrong refusal: % (expected %)', SQLERRM, expected; END IF;
  RETURN;
 END;
 RAISE EXCEPTION 'Accepted: %', command;
END $$;
CREATE FUNCTION pg_temp.expect(actual text, wanted text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF actual IS DISTINCT FROM wanted THEN RAISE EXCEPTION 'Expected %, got %', wanted, actual; END IF; END $$;
CREATE FUNCTION pg_temp.id(o text) RETURNS jsonb LANGUAGE sql AS $$
 SELECT jsonb_build_object('provider','woocommerce','site_key','danks.store','external_order_id',o,'operator','op@example.invalid') $$;
CREATE FUNCTION pg_temp.snap(o text, rev integer, st text, qty integer, processor text DEFAULT 'cash') RETURNS jsonb LANGUAGE sql AS $$
 SELECT pg_temp.id(o) - 'operator' || jsonb_build_object('schema_version',1,'event_id',o||'-'||rev,'revision',rev,'status',st,'currency','USD',
  'total','20.00','refunds','[]'::jsonb,'payment_processor',processor,'processor_payment_id',NULL,
  'lines',jsonb_build_array(jsonb_build_object('line_id','1','name','Cash item','ecommerce_id',e.nocopk,'erp_item_code','ERP-109','quantity',qty)))
 FROM public.ecommerce e WHERE e.external_sku = 'SKU-109' $$;
CREATE FUNCTION pg_temp.admit(o text, qty integer DEFAULT 1) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
 PERFORM public.mp_commerce_ingest(pg_temp.snap(o, 1, 'processing', qty));
 PERFORM public.mp_commerce_link_erp(pg_temp.id(o) || jsonb_build_object('erp_site','synthetic','sales_order','SO-'||o));
END $$;
CREATE FUNCTION pg_temp.defer(o text, method text) RETURNS text LANGUAGE sql AS $$
 SELECT public.mp_commerce_defer_cash(pg_temp.id(o) || jsonb_build_object('erp_site','synthetic','sales_order','SO-'||o,'shipping_method',method,'policy_id','synthetic-policy')) $$;
CREATE FUNCTION pg_temp.receipt(o text, amount text DEFAULT '20.00') RETURNS jsonb LANGUAGE sql AS $$
 SELECT pg_temp.id(o) || jsonb_build_object('amount',amount,'currency','USD','cash_received',true) $$;
CREATE FUNCTION pg_temp.box(o text, n integer, method text) RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE ref text; box uuid;
BEGIN
 ref := public.mp_commerce_assign_inventory(pg_temp.id(o) || jsonb_build_object('method',method,'line_id','1','product_code','PROD-109-'||n))->>'reference';
 box := (public.mp_shipping_action(pg_temp.id(o) || jsonb_build_object('action','create','method',method,'reference','BOX-109-'||n,'references',jsonb_build_array(ref)))->>'id')::uuid;
 IF method = 'pickup' THEN PERFORM public.mp_shipping_action(pg_temp.id(o) || jsonb_build_object('action','prepare','id',box,'details','{}'::jsonb));
 ELSE UPDATE public.mp_shipping_boxes SET preparation = 'ready' WHERE id = box; END IF; -- address checks are covered elsewhere
 RETURN box;
END $$;
DO $$
DECLARE v_item bigint; v_loc bigint; b uuid; b2 uuid; r jsonb; receipt text; refs jsonb;
 step text := 'SELECT public.mp_shipping_action(%L)';
BEGIN
 INSERT INTO public.items(item_id, name, category, active) VALUES ('CASH-109', 'Synthetic cash item', 'grain', true) RETURNING nocopk INTO v_item;
 INSERT INTO public.locations(name, active, type) VALUES ('CASH-LOC-109', true, 'Storage') RETURNING nocopk INTO v_loc;
 IF NOT EXISTS (SELECT FROM public.locations WHERE active AND regexp_replace(lower(name),'[^a-z0-9]','','g')='shipped') THEN
  INSERT INTO public.locations(name, active, type) VALUES ('Shipped', true, 'Terminal');
 END IF;
 INSERT INTO public.products(product_id, item_id, storage_location_id, package_size, use_by)
  SELECT 'PROD-109-' || n, v_item, v_loc, '1 lb', CURRENT_DATE + 30 FROM generate_series(1, 9) n;
 INSERT INTO public.ecommerce(name, item_id, provider, site_key, external_sku, erp_item_code, sync_enabled, status)
  VALUES ('Cash item', v_item, 'woocommerce', 'danks.store', 'SKU-109', 'ERP-109', true, 'Sterilized');

 -- 1. Pay at pickup. Processing alone releases nothing.
 PERFORM pg_temp.admit('109001');
 PERFORM pg_temp.expect(public.mp_commerce_cash_state('danks.store','109001')->>'preparation_released', 'false');
 PERFORM pg_temp.refused($q$SELECT public.mp_commerce_defer_cash(pg_temp.id('109001') || '{"erp_site":"synthetic","sales_order":"SO-OTHER","shipping_method":"pickup_location","policy_id":"p"}')$q$, 'Staged ERP Sales Order required');
 PERFORM pg_temp.expect(pg_temp.defer('109001','pickup_location'), 'deferred');
 PERFORM pg_temp.expect(pg_temp.defer('109001','pickup_location'), 'duplicate');
 PERFORM pg_temp.refused($q$SELECT pg_temp.defer('109001','local_delivery')$q$, 'Deferred cash payment changed%');
 r := public.mp_commerce_cash_state('danks.store','109001');
 PERFORM pg_temp.expect(r->>'preparation_released', 'true');
 PERFORM pg_temp.expect(r->>'amount_due', '20.00');
 b := pg_temp.box('109001', 1, 'pickup');
 PERFORM pg_temp.refused(format(step, pg_temp.id('109001') || jsonb_build_object('action','confirm_customer_collection','id',b,'reason','Collected')), 'Record the full cash payment%');
 PERFORM pg_temp.refused(format('UPDATE public.mp_shipping_boxes SET method = ''shipping'' WHERE id = %L', b), 'An unpaid cash order cannot be shipped%');
 PERFORM pg_temp.refused($q$SELECT public.mp_commerce_receive_cash(pg_temp.receipt('109001','19.99'))$q$, 'Exact positive order amount%');
 PERFORM pg_temp.refused($q$SELECT public.mp_commerce_receive_cash(pg_temp.receipt('109001') || '{"cash_received":false}')$q$, 'Confirm actual cash receipt%');
 PERFORM pg_temp.expect(public.mp_commerce_receive_cash(pg_temp.receipt('109001'))->>'status', 'cash_received');
 PERFORM pg_temp.expect(public.mp_commerce_receive_cash(pg_temp.receipt('109001'))->>'status', 'duplicate');
 PERFORM public.mp_shipping_action(pg_temp.id('109001') || jsonb_build_object('action','confirm_customer_collection','id',b,'reason','Collected'));

 -- Posting: due once, ERPNext before WooCommerce, retried without losing the receipt.
 r := public.mp_commerce_cash_due('danks.store');
 PERFORM pg_temp.expect(jsonb_array_length(r)::text, '1');
 PERFORM pg_temp.expect(r->0->>'sales_order', 'SO-109001');
 PERFORM pg_temp.expect(r->0->>'amount', '20.00');
 receipt := r->0->>'receipt_id';
 PERFORM pg_temp.refused(format('SELECT public.mp_commerce_cash_progress(%L)', jsonb_build_object('receipt_id',receipt,'step','woo')), 'Posted cash receipt required');
 PERFORM public.mp_commerce_cash_progress(jsonb_build_object('receipt_id',receipt,'step','retry','error','erp_cash:transport'));
 PERFORM pg_temp.expect(jsonb_array_length(public.mp_commerce_cash_due('danks.store'))::text, '0');
 PERFORM pg_temp.expect(public.mp_commerce_cash_state('danks.store','109001')->'receipt'->>'last_error', 'erp_cash:transport');
 FOR i IN 1..12 LOOP PERFORM public.mp_commerce_cash_progress(jsonb_build_object('receipt_id',receipt,'step','retry','error','erp_cash:transport')); END LOOP;
 IF (SELECT next_attempt_at > now() + interval '1 hour' FROM public.mp_commerce_cash_receipts WHERE receipt_id = receipt::uuid) THEN RAISE EXCEPTION 'Retry delay is not capped'; END IF;
 refs := '{"erp_site":"synthetic","sales_order":"SO-109001","sales_invoice":"SI-109001","payment_entry":"PE-109001"}';
 PERFORM pg_temp.refused(format('SELECT public.mp_commerce_cash_progress(%L)', jsonb_build_object('receipt_id',receipt,'step','erp','references',refs || '{"sales_order":"SO-X"}')), 'ERP identity drift');
 PERFORM pg_temp.expect(public.mp_commerce_cash_progress(jsonb_build_object('receipt_id',receipt,'step','erp','references',refs)), 'confirmed');
 PERFORM pg_temp.expect(public.mp_commerce_cash_progress(jsonb_build_object('receipt_id',receipt,'step','erp','references',refs)), 'confirmed');
 PERFORM pg_temp.expect(jsonb_array_length(public.mp_commerce_cash_due('danks.store'))::text, '1');
 PERFORM pg_temp.expect(public.mp_commerce_cash_progress(jsonb_build_object('receipt_id',receipt,'step','woo')), 'acknowledged');
 PERFORM pg_temp.expect(jsonb_array_length(public.mp_commerce_cash_due('danks.store'))::text, '0');
 IF (SELECT payment_entry FROM public.mp_commerce_erp_links WHERE external_order_id = '109001') <> 'PE-109001'
    OR (SELECT count(*) FROM public.mp_commerce_payment_matches WHERE external_order_id = '109001' AND processor = 'cash') <> 1 THEN RAISE EXCEPTION 'Financial links'; END IF;

 -- 2. Cash on delivery, two packages: both can leave unpaid; neither can be delivered unpaid.
 PERFORM pg_temp.admit('109002', 2);
 PERFORM pg_temp.defer('109002','local_delivery');
 b := pg_temp.box('109002', 2, 'local_delivery'); b2 := pg_temp.box('109002', 3, 'local_delivery');
 PERFORM public.mp_shipping_action(pg_temp.id('109002') || jsonb_build_object('action','start_local_delivery','id',b,'reason','Left with driver'));
 PERFORM pg_temp.refused(format('UPDATE public.mp_shipping_boxes SET delivered_at = now() WHERE id = %L', b), 'Record the full cash payment%');
 PERFORM public.mp_commerce_receive_cash(pg_temp.receipt('109002'));
 UPDATE public.mp_shipping_boxes SET delivered_at = now() WHERE id = b;
 PERFORM pg_temp.expect((SELECT (delivered_at IS NULL)::text FROM public.mp_shipping_boxes WHERE id = b2), 'true');

 -- 3. Cash already received, no deferral: preparation waits for the receipt and its accounting.
 PERFORM pg_temp.admit('109003');
 PERFORM pg_temp.refused($q$SELECT pg_temp.box('109003', 4, 'shipping')$q$, 'Confirmed unrefunded active order required');
 PERFORM public.mp_commerce_receive_cash(pg_temp.receipt('109003'));
 PERFORM pg_temp.expect(public.mp_commerce_cash_state('danks.store','109003')->>'preparation_released', 'false');
 receipt := public.mp_commerce_cash_state('danks.store','109003')->'receipt'->>'receipt_id';
 PERFORM public.mp_commerce_cash_progress(jsonb_build_object('receipt_id',receipt,'step','erp','references',
  '{"erp_site":"synthetic","sales_order":"SO-109003","sales_invoice":"SI-109003","payment_entry":"PE-109003"}'::jsonb));
 b := pg_temp.box('109003', 5, 'shipping');

 -- 4. Cancelled: no new receipt, no deferral, stock released, nothing due.
 PERFORM pg_temp.admit('109004');
 PERFORM pg_temp.defer('109004','local_delivery');
 PERFORM public.mp_commerce_ingest(pg_temp.snap('109004', 2, 'cancelled', 1));
 IF EXISTS (SELECT 1 FROM public.mp_commerce_reservations WHERE external_order_id = '109004') THEN RAISE EXCEPTION 'Cancelled order keeps stock'; END IF;
 PERFORM pg_temp.refused($q$SELECT public.mp_commerce_receive_cash(pg_temp.receipt('109004'))$q$, 'The order must be admitted and Processing%');
 PERFORM pg_temp.refused($q$SELECT pg_temp.defer('109004','local_delivery')$q$, 'Active unrefunded cash order required');
 -- Cancelled after the receipt but before posting: kept, not due, and never confirmed.
 PERFORM pg_temp.admit('109005');
 PERFORM public.mp_commerce_receive_cash(pg_temp.receipt('109005'));
 receipt := public.mp_commerce_cash_state('danks.store','109005')->'receipt'->>'receipt_id';
 PERFORM public.mp_commerce_ingest(pg_temp.snap('109005', 2, 'cancelled', 1));
 IF public.mp_commerce_cash_due('danks.store') @> '[{"external_order_id":"109005"}]' THEN RAISE EXCEPTION 'Cancelled receipt is due'; END IF;
 PERFORM pg_temp.expect(public.mp_commerce_cash_progress(jsonb_build_object('receipt_id',receipt,'step','erp','references',
  '{"erp_site":"synthetic","sales_order":"SO-109005","sales_invoice":"SI-109005","payment_entry":"PE-109005"}'::jsonb)), 'review');
 PERFORM pg_temp.expect(public.mp_commerce_cash_state('danks.store','109005')->>'preparation_released', 'false');

 -- 5. The older package dispatch needs the receipt too.
 PERFORM pg_temp.admit('109006');
 PERFORM pg_temp.defer('109006','pickup_location');
 PERFORM public.mp_commerce_pick('{"provider":"woocommerce","site_key":"danks.store","external_order_id":"109006","reference":"pkg-109","method":"pickup","line_id":"1","product_code":"PROD-109-6"}');
 PERFORM pg_temp.refused($q$SELECT public.mp_commerce_dispatch('woocommerce','danks.store','pkg-109')$q$, 'Record the full cash payment before dispatching%');
 PERFORM public.mp_commerce_receive_cash(pg_temp.receipt('109006'));
 PERFORM public.mp_commerce_dispatch('woocommerce','danks.store','pkg-109');

 -- 6. Other tenders are not affected and cannot use the cash functions.
 PERFORM public.mp_commerce_ingest(pg_temp.snap('109007', 1, 'processing', 1, 'clover'));
 PERFORM public.mp_commerce_link_erp(pg_temp.id('109007') || '{"erp_site":"synthetic","sales_order":"SO-109007"}');
 PERFORM pg_temp.refused($q$SELECT pg_temp.defer('109007','pickup_location')$q$, 'Active unrefunded cash order required');
 PERFORM pg_temp.refused($q$SELECT public.mp_commerce_receive_cash(pg_temp.receipt('109007'))$q$, 'Active unrefunded cash order required');
 IF public.mp_commerce_cash_state('danks.store','109007') IS NOT NULL THEN RAISE EXCEPTION 'Cash state for a card order'; END IF;
 UPDATE public.mp_commerce_orders SET reservation_confirmed = true WHERE external_order_id = '109007';
 b := pg_temp.box('109007', 7, 'pickup');
 PERFORM public.mp_shipping_action(pg_temp.id('109007') || jsonb_build_object('action','confirm_customer_collection','id',b,'reason','Collected'));
END $$;
ROLLBACK;
DROP OWNED BY mp_109_worker, mp_109_page, mp_109_other; DROP ROLE mp_109_worker; DROP ROLE mp_109_page; DROP ROLE mp_109_other;
SELECT 'cash order deferral, receipts, posting progress and delivery guards verified';
