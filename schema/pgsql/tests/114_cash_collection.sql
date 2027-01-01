\set ON_ERROR_STOP on
-- Cash collection by employees: tendered and change, refusals, earlier payments, resume and one operator state. Synthetic only.
CREATE ROLE mp_114_worker; CREATE ROLE mp_114_page; CREATE ROLE mp_114_shipping; CREATE ROLE mp_114_other;
GRANT EXECUTE ON FUNCTION public.mp_commerce_ingest(jsonb) TO mp_114_worker;
GRANT EXECUTE ON FUNCTION public.mp_commerce_assign_inventory(jsonb) TO mp_114_page;
GRANT EXECUTE ON FUNCTION public.mp_shipping_action(jsonb) TO mp_114_shipping;
-- Installing the migration again grants the roles that exist now, and is otherwise harmless.
\ir ../migrations/archive/v1.5.0/114_cash_collection.sql
DO $$ BEGIN
 IF NOT has_function_privilege('mp_114_shipping','public.mp_commerce_collect_cash(jsonb)','EXECUTE')
    OR NOT has_function_privilege('mp_114_shipping','public.mp_commerce_cash_state(text,text)','EXECUTE')
    OR NOT has_function_privilege('mp_114_shipping','public.mp_commerce_operator_state(text,text)','EXECUTE')
    OR NOT has_function_privilege('mp_114_page','public.mp_commerce_collect_cash(jsonb)','EXECUTE')
    OR NOT has_function_privilege('mp_114_page','public.mp_commerce_cash_resume(jsonb)','EXECUTE')
    OR NOT has_function_privilege('mp_114_worker','public.mp_commerce_cash_resume(jsonb)','EXECUTE')
    OR has_function_privilege('mp_114_worker','public.mp_commerce_collect_cash(jsonb)','EXECUTE')
    OR has_function_privilege('mp_114_shipping','public.mp_commerce_cash_progress(jsonb)','EXECUTE')
    OR has_function_privilege('mp_114_other','public.mp_commerce_collect_cash(jsonb)','EXECUTE')
    OR has_table_privilege('mp_114_shipping','public.mp_commerce_cash_receipts','INSERT,UPDATE') THEN
  RAISE EXCEPTION 'Cash collection grants'; END IF;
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
  'lines',jsonb_build_array(jsonb_build_object('line_id','1','name','Cash item','ecommerce_id',e.nocopk,'erp_item_code','ERP-114','quantity',qty)))
 FROM public.ecommerce e WHERE e.external_sku = 'SKU-114' $$;
CREATE FUNCTION pg_temp.admit(o text, qty integer DEFAULT 1) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
 PERFORM public.mp_commerce_ingest(pg_temp.snap(o, 1, 'processing', qty));
 PERFORM public.mp_commerce_link_erp(pg_temp.id(o) || jsonb_build_object('erp_site','synthetic','sales_order','SO-'||o));
END $$;
CREATE FUNCTION pg_temp.defer(o text, method text) RETURNS text LANGUAGE sql AS $$
 SELECT public.mp_commerce_defer_cash(pg_temp.id(o) || jsonb_build_object('erp_site','synthetic','sales_order','SO-'||o,'shipping_method',method,'policy_id','synthetic-policy')) $$;
CREATE FUNCTION pg_temp.box(o text, n integer, method text) RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE ref text; box uuid;
BEGIN
 ref := public.mp_commerce_assign_inventory(pg_temp.id(o) || jsonb_build_object('method',method,'line_id','1','product_code','PROD-114-'||n))->>'reference';
 box := (public.mp_shipping_action(pg_temp.id(o) || jsonb_build_object('action','create','method',method,'reference','BOX-114-'||n,'references',jsonb_build_array(ref)))->>'id')::uuid;
 IF method = 'pickup' THEN PERFORM public.mp_shipping_action(pg_temp.id(o) || jsonb_build_object('action','prepare','id',box,'details','{}'::jsonb));
 ELSE UPDATE public.mp_shipping_boxes SET preparation = 'ready' WHERE id = box; END IF; -- address checks are covered elsewhere
 RETURN box;
END $$;
CREATE FUNCTION pg_temp.collect(o text, more jsonb DEFAULT '{}') RETURNS jsonb LANGUAGE sql AS $$
 SELECT public.mp_commerce_collect_cash(pg_temp.id(o) || '{"expected_due":"20.00","tendered":"20.00","cash_received":true}' || more) $$;
CREATE FUNCTION pg_temp.state(o text) RETURNS jsonb LANGUAGE sql AS $$ SELECT public.mp_commerce_operator_state('danks.store', o) $$;
CREATE FUNCTION pg_temp.act(o text, action text, box uuid, more jsonb DEFAULT '{}') RETURNS jsonb LANGUAGE sql AS $$
 SELECT public.mp_shipping_action(pg_temp.id(o) || jsonb_build_object('action',action,'id',box,'reason','Synthetic evidence') || more) $$;
DO $$
DECLARE v_item bigint; v_loc bigint; b uuid; r jsonb; receipt text; before integer; refs jsonb;
BEGIN
 INSERT INTO public.items(item_id, name, category, active) VALUES ('CASH-114', 'Synthetic cash item', 'grain', true) RETURNING nocopk INTO v_item;
 INSERT INTO public.locations(name, active, type) VALUES ('CASH-LOC-114', true, 'Storage') RETURNING nocopk INTO v_loc;
 IF NOT EXISTS (SELECT FROM public.locations WHERE active AND regexp_replace(lower(name),'[^a-z0-9]','','g')='shipped') THEN
  INSERT INTO public.locations(name, active, type) VALUES ('Shipped', true, 'Terminal');
 END IF;
 INSERT INTO public.products(product_id, item_id, storage_location_id, package_size, use_by)
  SELECT 'PROD-114-' || n, v_item, v_loc, '1 lb', CURRENT_DATE + 30 FROM generate_series(1, 9) n;
 INSERT INTO public.ecommerce(name, item_id, provider, site_key, external_sku, erp_item_code, sync_enabled, status)
  VALUES ('Cash item', v_item, 'woocommerce', 'danks.store', 'SKU-114', 'ERP-114', true, 'Sterilized');
 PERFORM pg_temp.expect(public.mp_commerce_method_of(m), w) FROM (VALUES ('szbd-shipping-method:5','local_delivery'),
  ('pickup_location:0','pickup'),('local_pickup:3','pickup'),('pickup','pickup'),('local_delivery','local_delivery'),('flat_rate:1',NULL)) v(m,w);

 -- 1. Local delivery: prepared and driven out unpaid, paid at the door with change, then delivered.
 PERFORM pg_temp.admit('114001');
 PERFORM pg_temp.expect(pg_temp.state('114001')->>'next_step', 'collect_cash_first');
 PERFORM pg_temp.defer('114001','szbd-shipping-method:5');
 PERFORM pg_temp.expect(pg_temp.state('114001')->>'delivery_method', 'local_delivery');
 PERFORM pg_temp.expect(pg_temp.state('114001')->>'next_step', 'assign');
 PERFORM public.mp_commerce_assign_inventory(pg_temp.id('114001') || '{"method":"local_delivery","line_id":"1","product_code":"PROD-114-9"}');
 PERFORM pg_temp.expect(pg_temp.state('114001')->>'next_step', 'pack');
 -- The facility queue offers the open unit without a selected order.
 IF NOT EXISTS (SELECT FROM jsonb_array_elements(public.mp_shipping_list('{"site_key":"danks.store"}')->'assignments') a
   WHERE a->>'external_order_id' = '114001') THEN RAISE EXCEPTION 'Facility queue hides an open unit'; END IF;
 IF EXISTS (SELECT FROM jsonb_array_elements(public.mp_shipping_list('{"site_key":"danks.store","external_order_id":"999"}')->'assignments')) THEN
  RAISE EXCEPTION 'Another order shows units'; END IF;
 b := (public.mp_shipping_action(pg_temp.id('114001') || jsonb_build_object('action','create','method','local_delivery','reference','BOX-114-9',
  'references',(SELECT jsonb_agg(reference) FROM public.mp_commerce_inventory_assignments WHERE external_order_id='114001')))->>'id')::uuid;
 PERFORM pg_temp.expect(pg_temp.state('114001')->>'next_step', 'prepare');
 UPDATE public.mp_shipping_boxes SET preparation = 'ready' WHERE id = b;
 PERFORM pg_temp.expect(pg_temp.state('114001')->>'next_step', 'start_delivery');
 PERFORM pg_temp.act('114001','start_local_delivery',b);
 PERFORM pg_temp.expect(pg_temp.state('114001')->>'next_step', 'collect_cash');
 PERFORM pg_temp.refused(format('SELECT pg_temp.act(''114001'',''delivered'',%L)', b), 'Record the full cash payment%');

 before := (SELECT count(*) FROM public.mp_commerce_cash_receipts);
 PERFORM pg_temp.expect(pg_temp.collect('114001', more)->>'code', code) FROM (VALUES
  ('{"tendered":"19.99"}'::jsonb,'insufficient'), ('{"tendered":"0"}','insufficient'), ('{"tendered":"-20"}','invalid_amount'),
  ('{"tendered":"20.001"}','invalid_amount'), ('{"tendered":"1e3"}','invalid_amount'), ('{"tendered":""}','invalid_amount'),
  ('{"cash_received":false}','not_confirmed'), ('{"cash_received":"true"}','not_confirmed'), ('{"tendered":"25.00"}','change_not_returned'),
  ('{"expected_due":"19.00"}','amount_changed'), ('{"expected_due":null}','amount_changed'), ('{"operator":"system"}','operator_required'),
  ('{"operator":" "}','operator_required'), ('{"entry_kind":"other"}','invalid_entry'), ('{"entry_kind":"historical"}','history_required'),
  ('{"entry_kind":"historical","occurred_on":"2026-02-31","evidence":"x"}','history_required'),
  ('{"entry_kind":"historical","occurred_on":"2999-01-01","evidence":"x"}','future_date')) v(more, code);
 PERFORM pg_temp.expect(pg_temp.collect('114999')->>'code', 'not_cash_order');
 PERFORM pg_temp.expect((SELECT count(*) FROM public.mp_commerce_cash_receipts)::text, before::text);

 r := pg_temp.collect('114001','{"tendered":"25.00","change_returned":true}');
 PERFORM pg_temp.expect(r->>'status', 'cash_received');
 PERFORM pg_temp.expect(r->'cash'->'receipt'->>'amount', '20.00');
 PERFORM pg_temp.expect(r->'cash'->'receipt'->>'tendered', '25.00');
 PERFORM pg_temp.expect(r->'cash'->'receipt'->>'change_given', '5.00');
 PERFORM pg_temp.expect(r->'cash'->'receipt'->>'operator', 'op@example.invalid');
 -- Collected at once, whatever the accounting does; collecting again changes nothing.
 PERFORM pg_temp.expect(r->'cash'->>'collection', 'collected');
 PERFORM pg_temp.expect(r->'cash'->>'accounting', 'pending');
 PERFORM pg_temp.expect(pg_temp.collect('114001','{"tendered":"40.00","change_returned":true}')->>'status', 'duplicate');
 PERFORM pg_temp.expect(public.mp_commerce_cash_state('danks.store','114001')->'receipt'->>'tendered', '25.00');
 PERFORM pg_temp.expect(pg_temp.state('114001')->>'next_step', 'confirm_delivery');
 PERFORM pg_temp.refused(format('SELECT pg_temp.act(''114001'',''delivered'',%L,''{"time_precision":"date_only","occurred_date":"2999-01-01"}'')', b), 'The day this happened cannot be in the future%');
 PERFORM pg_temp.act('114001','delivered',b);
 PERFORM pg_temp.expect(pg_temp.state('114001')->>'next_step', 'done');

 -- 2. ERPNext refuses for a missing permission: visible, resumable, and always the same receipt.
 receipt := public.mp_commerce_cash_state('danks.store','114001')->'receipt'->>'receipt_id';
 FOR i IN 1..3 LOOP PERFORM public.mp_commerce_cash_progress(jsonb_build_object('receipt_id',receipt,'step','retry','error','erp:permission:sales_invoice:submit')); END LOOP;
 PERFORM pg_temp.expect((SELECT count(*) FROM public.mp_commerce_cash_events WHERE receipt_id = receipt::uuid AND event = 'failed')::text, '1');
 r := public.mp_commerce_cash_state('danks.store','114001');
 PERFORM pg_temp.expect(r->>'accounting', 'needs_administrator');
 PERFORM pg_temp.expect(r->>'collection', 'collected');
 PERFORM pg_temp.expect(jsonb_array_length(public.mp_commerce_cash_due('danks.store'))::text, '0');
 r := public.mp_commerce_cash_resume(pg_temp.id('114001') || '{"reason":"Permission repaired"}');
 PERFORM pg_temp.expect(r->>'receipt_id', receipt);
 PERFORM pg_temp.expect(public.mp_commerce_cash_due('danks.store')->0->>'receipt_id', receipt);
 refs := '{"erp_site":"synthetic","sales_order":"SO-114001","sales_invoice":"SI-114001","payment_entry":"PE-114001"}';
 FOR i IN 1..2 LOOP PERFORM public.mp_commerce_cash_progress(jsonb_build_object('receipt_id',receipt,'step','erp','references',refs)); END LOOP;
 PERFORM pg_temp.expect(public.mp_commerce_cash_state('danks.store','114001')->>'accounting', 'erp_posted');
 PERFORM public.mp_commerce_cash_progress(jsonb_build_object('receipt_id',receipt,'step','retry','error','woo_error'));
 PERFORM pg_temp.expect(public.mp_commerce_cash_state('danks.store','114001')->>'accounting', 'retrying');
 PERFORM public.mp_commerce_cash_progress(jsonb_build_object('receipt_id',receipt,'step','woo'));
 PERFORM pg_temp.expect(public.mp_commerce_cash_state('danks.store','114001')->>'accounting', 'complete');
 PERFORM pg_temp.expect(public.mp_commerce_cash_resume(pg_temp.id('114001'))->>'status', 'complete');
 PERFORM pg_temp.expect((SELECT string_agg(event, ',' ORDER BY id) FROM public.mp_commerce_cash_events WHERE receipt_id = receipt::uuid),
  'recorded,failed,resumed,erp_posted,failed,woo_acknowledged');

 -- 3. Pickup: cash before the goods change hands. An earlier payment keeps its day as evidence and is not backdated.
 PERFORM pg_temp.admit('114002');
 PERFORM pg_temp.defer('114002','pickup_location:0');
 b := pg_temp.box('114002', 2, 'pickup');
 PERFORM pg_temp.expect(pg_temp.state('114002')->>'next_step', 'collect_cash');
 PERFORM pg_temp.refused(format('SELECT pg_temp.act(''114002'',''confirm_customer_collection'',%L)', b), 'Record the full cash payment%');
 r := pg_temp.collect('114002', jsonb_build_object('entry_kind','historical','occurred_on',CURRENT_DATE - 3,'evidence','Signed delivery sheet'))->'cash'->'receipt';
 PERFORM pg_temp.expect(r->>'entry_kind', 'historical');
 PERFORM pg_temp.expect(r->>'occurred_on', (CURRENT_DATE - 3)::text);
 IF (r->>'received_at')::timestamptz < now() - interval '1 minute' THEN RAISE EXCEPTION 'Receipt was backdated'; END IF;
 PERFORM pg_temp.act('114002','confirm_customer_collection',b,jsonb_build_object('time_precision','date_only','occurred_date',CURRENT_DATE - 3));
 IF (SELECT delivered_occurred_date <> CURRENT_DATE - 3 OR delivered_at < now() - interval '1 minute' FROM public.mp_shipping_boxes WHERE id = b) THEN
  RAISE EXCEPTION 'Occurrence and recording are mixed'; END IF;

 -- 4. A receipt from before this migration keeps its unknown facts, and is still recognised as collected.
 PERFORM pg_temp.admit('114003');
 PERFORM public.mp_commerce_receive_cash(pg_temp.id('114003') || '{"amount":"20.00","currency":"USD","cash_received":true}');
 r := public.mp_commerce_cash_state('danks.store','114003');
 PERFORM pg_temp.expect(r->'receipt'->>'tendered', NULL);
 PERFORM pg_temp.expect(pg_temp.collect('114003')->>'status', 'duplicate');

 -- 5. Cancelled orders are not collectable.
 PERFORM pg_temp.admit('114004');
 PERFORM public.mp_commerce_ingest(pg_temp.snap('114004', 2, 'cancelled', 1));
 PERFORM pg_temp.expect(pg_temp.collect('114004')->>'code', 'not_collectable');
 PERFORM pg_temp.expect(pg_temp.state('114004')->>'next_step', 'review');
END $$;
ROLLBACK;
DROP OWNED BY mp_114_worker, mp_114_page, mp_114_shipping, mp_114_other;
DROP ROLE mp_114_worker; DROP ROLE mp_114_page; DROP ROLE mp_114_shipping; DROP ROLE mp_114_other;
SELECT 'cash collection, change, earlier payments, resume and operator state verified';
