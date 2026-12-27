\set ON_ERROR_STOP on
-- Regression test for 111_cash_deferral_shipping_methods.sql (RootedOps #320 / PR #340).
-- Verifies hyphenated and underscore shipping method identifiers through mp_commerce_defer_cash,
-- malformed identifier rejection, unpaid parcel prohibition, and preservation of grants/triggers.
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
CREATE FUNCTION pg_temp.snap(o text, rev integer, st text, qty integer) RETURNS jsonb LANGUAGE sql AS $$
 SELECT pg_temp.id(o) - 'operator' || jsonb_build_object('schema_version',1,'event_id',o||'-'||rev,'revision',rev,'status',st,'currency','USD',
  'total','20.00','refunds','[]'::jsonb,'payment_processor','cash','processor_payment_id',NULL,
  'lines',jsonb_build_array(jsonb_build_object('line_id','1','name','Cash item','ecommerce_id',e.nocopk,'erp_item_code','ERP-111','quantity',qty)))
 FROM public.ecommerce e WHERE e.external_sku = 'SKU-111' $$;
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
 ref := public.mp_commerce_assign_inventory(pg_temp.id(o) || jsonb_build_object('method',method,'line_id','1','product_code','PROD-111-'||n))->>'reference';
 box := (public.mp_shipping_action(pg_temp.id(o) || jsonb_build_object('action','create','method',method,'reference','BOX-111-'||n,'references',jsonb_build_array(ref)))->>'id')::uuid;
 UPDATE public.mp_shipping_boxes SET preparation = 'ready' WHERE id = box;
 RETURN box;
END $$;

DO $$
DECLARE
 v_item bigint; v_loc bigint; b uuid; r jsonb; bad text;
 step text := 'SELECT public.mp_shipping_action(%L)';
 v_malformed text[] := ARRAY[
  '',
  ':0',
  'szbd-shipping-method:',
  '-szbd-shipping-method:5',
  '_pickup_location:0',
  'szbd-shipping-method-:5',
  'pickup_location_:0',
  'szbd--shipping-method:5',
  'pickup__location:0',
  'szbd-_shipping:5',
  'SZBD-shipping-method:5',
  '5szbd-shipping-method:5',
  'szbd-shipping-method:-5',
  'szbd-shipping-method:abc',
  'szbd-shipping-method:5:6',
  'szbd-shipping-method:*',
  'szbd-shipping-method:12345678901',
  repeat('a', 65) || ':0',
  repeat('a', 65),
  'szbd-shipping-method:5 ',
  ' szbd-shipping-method:5',
  'szbd shipping:5',
  E'szbd-shipping-method:5\n',
  'szbd/shipping:5',
  'szbd.shipping:5'
 ];
BEGIN
 -- Verify table permissions and cash-order guard triggers remain intact.
 IF has_table_privilege('public', 'public.mp_commerce_cash_deferrals', 'SELECT')
    OR has_table_privilege('public', 'public.mp_commerce_cash_deferrals', 'INSERT') THEN
  RAISE EXCEPTION 'mp_commerce_cash_deferrals must remain revoked from PUBLIC';
 END IF;
 IF (SELECT count(*) FROM pg_trigger WHERE tgenabled = 'O' AND (tgname, tgrelid) IN (
      ('mp_shipping_guard_cash', to_regclass('public.mp_shipping_boxes')),
      ('mp_commerce_guard_cash_dispatch', to_regclass('public.mp_commerce_shipment_delivery')))) <> 2 THEN
  RAISE EXCEPTION 'Cash guard triggers must remain enabled';
 END IF;

 INSERT INTO public.items(item_id, name, category, active) VALUES ('CASH-111', 'Synthetic cash item 111', 'grain', true) RETURNING nocopk INTO v_item;
 INSERT INTO public.locations(name, active, type) VALUES ('CASH-LOC-111', true, 'Storage') RETURNING nocopk INTO v_loc;
 IF NOT EXISTS (SELECT FROM public.locations WHERE active AND regexp_replace(lower(name),'[^a-z0-9]','','g')='shipped') THEN
  INSERT INTO public.locations(name, active, type) VALUES ('Shipped', true, 'Terminal');
 END IF;
 INSERT INTO public.products(product_id, item_id, storage_location_id, package_size, use_by)
  SELECT 'PROD-111-' || n, v_item, v_loc, '1 lb', CURRENT_DATE + 30 FROM generate_series(1, 4) n;
 INSERT INTO public.ecommerce(name, item_id, provider, site_key, external_sku, erp_item_code, sync_enabled, status)
  VALUES ('Cash item 111', v_item, 'woocommerce', 'danks.store', 'SKU-111', 'ERP-111', true, 'Sterilized');

 -- 1. Approved pickup identifier with instance ID works through mp_commerce_defer_cash.
 PERFORM pg_temp.admit('111001');
 PERFORM pg_temp.expect(pg_temp.defer('111001', 'pickup_location:0'), 'deferred');
 PERFORM pg_temp.expect(pg_temp.defer('111001', 'pickup_location:0'), 'duplicate');
 r := public.mp_commerce_cash_state('danks.store', '111001');
 PERFORM pg_temp.expect(r->>'preparation_released', 'true');
 PERFORM pg_temp.expect(r->'deferred'->>'shipping_method', 'pickup_location:0');

 -- 2. Approved hyphenated local delivery identifier works through mp_commerce_defer_cash.
 PERFORM pg_temp.admit('111002');
 PERFORM pg_temp.expect(pg_temp.defer('111002', 'szbd-shipping-method:5'), 'deferred');
 PERFORM pg_temp.expect(pg_temp.defer('111002', 'szbd-shipping-method:5'), 'duplicate');
 PERFORM pg_temp.refused($q$SELECT pg_temp.defer('111002', 'szbd-shipping-method:6')$q$, 'Deferred cash payment changed%');
 PERFORM pg_temp.refused($q$SELECT pg_temp.defer('111002', 'pickup_location:0')$q$, 'Deferred cash payment changed%');
 r := public.mp_commerce_cash_state('danks.store', '111002');
 PERFORM pg_temp.expect(r->>'preparation_released', 'true');
 PERFORM pg_temp.expect(r->'deferred'->>'shipping_method', 'szbd-shipping-method:5');

 -- Unpaid parcel shipping remains prohibited for a deferred szbd-shipping-method:5 order.
 b := pg_temp.box('111002', 1, 'local_delivery');
 PERFORM pg_temp.refused(format('UPDATE public.mp_shipping_boxes SET method = ''shipping'' WHERE id = %L', b),
  'An unpaid cash order cannot be shipped by carrier%');
 PERFORM public.mp_shipping_action(pg_temp.id('111002') || jsonb_build_object('action','start_local_delivery','id',b,'reason','Left with driver'));
 PERFORM pg_temp.refused(format(step, pg_temp.id('111002') || jsonb_build_object('action','confirm_local_delivery_completed','id',b,'reason','Delivered')),
  'Record the full cash payment%');
 PERFORM pg_temp.expect(public.mp_commerce_receive_cash(pg_temp.receipt('111002'))->>'status', 'cash_received');
 PERFORM public.mp_shipping_action(pg_temp.id('111002') || jsonb_build_object('action','confirm_local_delivery_completed','id',b,'reason','Delivered'));

 -- 3. Intentional support for identifiers without instance IDs and max boundary lengths.
 PERFORM pg_temp.admit('111003');
 PERFORM pg_temp.expect(pg_temp.defer('111003', 'szbd-shipping-method'), 'deferred');
 PERFORM pg_temp.admit('111004');
 PERFORM pg_temp.expect(pg_temp.defer('111004', 'pickup_location'), 'deferred');
 PERFORM pg_temp.admit('111005');
 PERFORM pg_temp.expect(pg_temp.defer('111005', repeat('a', 64) || ':1234567890'), 'deferred');
 PERFORM pg_temp.admit('111006');
 PERFORM pg_temp.expect(pg_temp.defer('111006', 'a:0'), 'deferred');

 -- 4. Malformed identifiers are rejected through mp_commerce_defer_cash.
 PERFORM pg_temp.admit('111007');
 FOREACH bad IN ARRAY v_malformed LOOP
  PERFORM pg_temp.refused(
   format('SELECT pg_temp.defer(%L, %L)', '111007', bad),
   '%mp_commerce_cash_deferrals_shipping_method_check%'
  );
 END LOOP;
 PERFORM pg_temp.expect(public.mp_commerce_cash_state('danks.store', '111007')->>'preparation_released', 'false');
END $$;
ROLLBACK;
