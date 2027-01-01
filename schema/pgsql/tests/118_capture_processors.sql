\set ON_ERROR_STOP on
-- Card payments of a second processor, unchanged Clover and cash, and changed tenders. Synthetic orders only.
CREATE ROLE mp_118_worker; CREATE ROLE mp_118_page;
GRANT EXECUTE ON FUNCTION public.mp_commerce_ingest(jsonb) TO mp_118_worker;
-- Installing the migration again grants the roles that exist now, and is otherwise harmless.
\ir ../migrations/118_capture_processors.sql
DO $$ BEGIN
 IF NOT has_function_privilege('mp_118_worker', 'public.mp_commerce_capture_processors()', 'EXECUTE')
    OR has_function_privilege('mp_118_page', 'public.mp_commerce_capture_processors()', 'EXECUTE')
    OR has_table_privilege('mp_118_worker', 'public.mp_commerce_capture_accounts', 'INSERT,UPDATE,DELETE') THEN
  RAISE EXCEPTION 'Capture processor grants'; END IF;
 IF public.mp_commerce_capture_processors() <> ARRAY['clover'] THEN RAISE EXCEPTION 'A processor is enabled by default'; END IF;
END $$;
BEGIN;
CREATE FUNCTION pg_temp.refused(command text, expected text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
 BEGIN EXECUTE command;
 EXCEPTION WHEN raise_exception OR check_violation OR unique_violation THEN
  IF SQLERRM NOT LIKE expected THEN RAISE EXCEPTION 'Wrong refusal: % (expected %)', SQLERRM, expected; END IF;
  RETURN;
 END;
 RAISE EXCEPTION 'Accepted: %', command;
END $$;
CREATE FUNCTION pg_temp.expect(actual text, wanted text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF actual IS DISTINCT FROM wanted THEN RAISE EXCEPTION 'Expected %, got %', wanted, actual; END IF; END $$;
CREATE FUNCTION pg_temp.id(o text) RETURNS jsonb LANGUAGE sql AS $$
 SELECT jsonb_build_object('provider','woocommerce','site_key','danks.store','external_order_id',o) $$;
CREATE FUNCTION pg_temp.snap(o text, rev integer, processor text, payment text DEFAULT NULL, st text DEFAULT 'processing', refund text DEFAULT NULL)
RETURNS jsonb LANGUAGE sql AS $$
 SELECT pg_temp.id(o) || jsonb_build_object('schema_version',1,'event_id',o||'-'||rev||'-'||coalesce(processor,''),'revision',rev,'status',st,
  'currency','USD','total','20.00','payment_processor',processor,'processor_payment_id',payment,
  'refunds',CASE WHEN refund IS NULL THEN '[]'::jsonb ELSE jsonb_build_array(jsonb_build_object('external_refund_id','R'||o,'amount',refund)) END,
  'lines',jsonb_build_array(jsonb_build_object('line_id','1','name','Card item','ecommerce_id',e.nocopk,'erp_item_code','ERP-118','quantity',1)))
 FROM public.ecommerce e WHERE e.external_sku = 'SKU-118' $$;
CREATE FUNCTION pg_temp.proof(o text, processor text, payment text, changes jsonb DEFAULT '{}') RETURNS jsonb LANGUAGE sql AS $$
 SELECT pg_temp.id(o) || jsonb_build_object('processor',processor,'provider_environment','sandbox','merchant_id','acct_second',
  'verification','verified_adapter','state','captured','payment_id',payment,'currency','USD','captured_amount','20.00','refunded_amount','0.00') || changes $$;
CREATE FUNCTION pg_temp.erp(o text, paid boolean DEFAULT true) RETURNS jsonb LANGUAGE sql AS $$
 SELECT pg_temp.id(o) || jsonb_build_object('erp_site','synthetic','sales_order','SO-'||o)
  || CASE WHEN paid THEN jsonb_build_object('sales_invoice','SI-'||o,'payment_entry','PE-'||o) ELSE '{}' END $$;
CREATE FUNCTION pg_temp.stock() RETURNS text LANGUAGE sql AS $$
 SELECT available_quantity::text FROM public.mp_commerce_inventory() i JOIN public.ecommerce e ON e.nocopk = i.ecommerce_id WHERE e.external_sku = 'SKU-118' $$;
CREATE FUNCTION pg_temp.matches(o text) RETURNS text LANGUAGE sql AS $$
 SELECT coalesce(string_agg(processor || ':' || payment_id, ',' ORDER BY processor), '') FROM public.mp_commerce_payment_matches WHERE external_order_id = o $$;
CREATE FUNCTION pg_temp.collect(o text) RETURNS jsonb LANGUAGE sql AS $$
 SELECT public.mp_commerce_collect_cash(pg_temp.id(o) || '{"operator":"op@example.invalid","cash_received":true,"expected_due":"20.00","tendered":"20.00"}') $$;
DO $$
DECLARE v_item bigint; v_loc bigint; v_receipt uuid; r jsonb; o text;
 ingest text := 'SELECT public.mp_commerce_ingest(%L)'; match text := 'SELECT public.mp_commerce_match_payment(%L)';
BEGIN
 INSERT INTO public.items(item_id, name, category, active) VALUES ('CARD-118', 'Synthetic card item', 'grain', true) RETURNING nocopk INTO v_item;
 INSERT INTO public.locations(name, active, type) VALUES ('CARD-LOC-118', true, 'Storage') RETURNING nocopk INTO v_loc;
 INSERT INTO public.products(product_id, item_id, storage_location_id, package_size, use_by)
  SELECT 'PROD-118-' || n, v_item, v_loc, '1 lb', CURRENT_DATE + 30 FROM generate_series(1, 20) n;
 INSERT INTO public.ecommerce(name, item_id, provider, site_key, external_sku, erp_item_code, sync_enabled, status)
  VALUES ('Card item', v_item, 'woocommerce', 'danks.store', 'SKU-118', 'ERP-118', true, 'Sterilized');

 -- 1. Nothing is accepted from a processor that is not enabled, and nothing is reserved for it.
 PERFORM pg_temp.refused(format(ingest, pg_temp.snap('118001', 1, 'simulated', 'sim-1')), 'Payments of processor simulated are not accepted%');
 PERFORM pg_temp.expect(pg_temp.stock(), '20');
 PERFORM pg_temp.refused($q$INSERT INTO public.mp_commerce_capture_accounts VALUES ('clover','sandbox','m',true,'synthetic')$q$, '%check constraint%');
 PERFORM pg_temp.refused($q$INSERT INTO public.mp_commerce_capture_accounts VALUES ('cash','sandbox','m',true,'synthetic')$q$, '%check constraint%');
 INSERT INTO public.mp_commerce_capture_accounts VALUES ('simulated', 'sandbox', 'acct_second', false, 'SYNTHETIC-118');
 PERFORM pg_temp.expect(public.mp_commerce_capture_processors()::text, '{clover}');
 UPDATE public.mp_commerce_capture_accounts SET enabled = true;
 PERFORM pg_temp.expect(public.mp_commerce_capture_processors()::text, '{clover,simulated}');
 PERFORM pg_temp.refused($q$INSERT INTO public.mp_commerce_capture_accounts VALUES ('simulated','sandbox','acct_third',true,'synthetic')$q$, '%one_enabled%');

 -- 2. A verified payment of the second processor is matched once, linked and confirmed. Repeats change nothing.
 PERFORM public.mp_commerce_ingest(pg_temp.snap('118001', 1, 'simulated', 'sim-1'));
 PERFORM pg_temp.expect(pg_temp.stock(), '19');
 FOREACH r IN ARRAY ARRAY['{"merchant_id":"acct_other"}', '{"merchant_id":null}', '{"provider_environment":"production"}']::jsonb[] LOOP
  PERFORM pg_temp.refused(format(match, pg_temp.proof('118001', 'simulated', 'sim-1', r)), '%reviewed processor account');
 END LOOP;
 FOREACH r IN ARRAY ARRAY['{"processor":"clover"}', '{"processor":null}', '{"state":"authorized"}', '{"verification":"reported"}',
   '{"payment_id":"sim-2"}', '{"payment_id":""}', '{"currency":"CAD"}', '{"captured_amount":"x"}']::jsonb[] LOOP
  PERFORM pg_temp.refused(format(match, pg_temp.proof('118001', 'simulated', 'sim-1', r)), 'Invalid verified payment evidence');
 END LOOP;
 PERFORM pg_temp.refused(format(match, pg_temp.proof('118001', 'simulated', 'sim-1', '{"captured_amount":"19.99"}')), 'Capture/refund%');
 PERFORM pg_temp.refused(format(match, pg_temp.proof('118001', 'simulated', 'sim-1', '{"refunded_amount":"5.00"}')), 'Capture/refund%');
 PERFORM pg_temp.expect(pg_temp.matches('118001'), '');
 FOR n IN 1..2 LOOP
  PERFORM public.mp_commerce_match_payment(pg_temp.proof('118001', 'simulated', 'sim-1'));
  PERFORM public.mp_commerce_link_erp(pg_temp.erp('118001'));
  PERFORM public.mp_commerce_confirm_reservation('woocommerce', 'danks.store', '118001');
 END LOOP;
 PERFORM pg_temp.expect(pg_temp.matches('118001'), 'simulated:sim-1');
 PERFORM pg_temp.expect(pg_temp.stock(), '19');
 PERFORM public.mp_commerce_ingest(pg_temp.snap('118002', 1, 'simulated', 'sim-1'));
 PERFORM pg_temp.refused(format(match, pg_temp.proof('118002', 'simulated', 'sim-1')), 'Payment already belongs%');
 PERFORM pg_temp.expect(pg_temp.collect('118001')->>'code', 'not_cash_order');

 -- 3. Refunds behave as for Clover: recorded from the order, compared with the processor, never confirmed as unrefunded.
 PERFORM public.mp_commerce_ingest(pg_temp.snap('118001', 2, 'simulated', 'sim-1', 'processing', '5.00'));
 PERFORM pg_temp.refused(format(match, pg_temp.proof('118001', 'simulated', 'sim-1')), 'Capture/refund%');
 PERFORM public.mp_commerce_match_payment(pg_temp.proof('118001', 'simulated', 'sim-1', '{"refunded_amount":"5.00"}'));
 PERFORM pg_temp.refused($q$SELECT public.mp_commerce_confirm_reservation('woocommerce','danks.store','118001')$q$, 'Unrefunded verified capture%');

 -- 4. Clover needs no account entry or new field. Its first match, repeat and refund are as before.
 PERFORM public.mp_commerce_ingest(pg_temp.snap('118003', 1, 'clover', 'clv-1'));
 r := pg_temp.proof('118003', 'clover', 'clv-1') - 'merchant_id' - 'provider_environment';
 FOR n IN 1..2 LOOP
  PERFORM public.mp_commerce_match_payment(r);
  PERFORM public.mp_commerce_link_erp(pg_temp.erp('118003'));
  PERFORM public.mp_commerce_confirm_reservation('woocommerce', 'danks.store', '118003');
 END LOOP;
 PERFORM public.mp_commerce_ingest(pg_temp.snap('118003', 2, 'clover', 'clv-1', 'refunded', '20.00'));
 PERFORM public.mp_commerce_match_payment(r || '{"refunded_amount":"20.00"}');
 PERFORM pg_temp.expect(pg_temp.matches('118003'), 'clover:clv-1');

 -- 5. A changed tender stops before anything changes, in every direction, paid or not.
 PERFORM public.mp_commerce_ingest(pg_temp.snap('118004', 1, 'cash'));
 PERFORM public.mp_commerce_link_erp(pg_temp.erp('118004', false));
 PERFORM public.mp_commerce_ingest(pg_temp.snap('118005', 1, 'clover', 'clv-5'));
 PERFORM public.mp_commerce_ingest(pg_temp.snap('118006', 1, 'simulated', 'sim-6'));
 FOREACH r IN ARRAY ARRAY['["118004","simulated","sim-4"]', '["118004","clover","clv-4"]', '["118004","manual_unpaid",null]', '["118004",null,null]',
   '["118005","simulated","clv-5"]', '["118005","cash","clv-5"]', '["118006","clover","sim-6"]', '["118006","cash","sim-6"]']::jsonb[] LOOP
  PERFORM pg_temp.refused(format(ingest, pg_temp.snap(r->>0, 2, r->>1, r->>2)), 'The payment method changed from%');
  PERFORM pg_temp.refused(format(ingest, pg_temp.snap(r->>0, 2, r->>1, r->>2, 'cancelled')), 'The payment method changed from%');
 END LOOP;
 PERFORM pg_temp.expect((SELECT string_agg((snapshot->>'payment_processor') || revision, ',' ORDER BY external_order_id)
  FROM public.mp_commerce_orders WHERE external_order_id IN ('118004','118005','118006')), 'cash1,clover1,simulated1');
 -- The cash order is still due and is collected and accounted for once.
 PERFORM pg_temp.expect(pg_temp.collect('118004')->>'status', 'cash_received');
 PERFORM pg_temp.expect(pg_temp.collect('118004')->>'status', 'duplicate');
 SELECT receipt_id INTO v_receipt FROM public.mp_commerce_cash_receipts WHERE external_order_id = '118004';
 UPDATE public.mp_commerce_cash_receipts SET erp_references = pg_temp.erp('118004') - 'provider' - 'site_key' - 'external_order_id' WHERE receipt_id = v_receipt;
 PERFORM pg_temp.expect(public.mp_commerce_confirm_cash(v_receipt), 'confirmed');
 PERFORM pg_temp.expect(public.mp_commerce_confirm_cash(v_receipt), 'confirmed');
 PERFORM pg_temp.expect(pg_temp.matches('118004'), 'cash:' || v_receipt);

 -- 6. An order without a tender yet may still be paid by either processor or in cash.
 FOREACH r IN ARRAY ARRAY['["118010","clover","clv-10"]', '["118011","simulated","sim-11"]', '["118012","cash",null]']::jsonb[] LOOP
  PERFORM public.mp_commerce_ingest(pg_temp.snap(r->>0, 1, 'manual_unpaid', NULL, 'pending'));
  PERFORM public.mp_commerce_ingest(pg_temp.snap(r->>0, 2, r->>1, r->>2));
 END LOOP;

 -- 7. Orders whose tender had changed before this migration: a second payment of the other kind is refused.
 ALTER TABLE public.mp_commerce_orders DISABLE TRIGGER mp_commerce_tender_guard;
 PERFORM public.mp_commerce_ingest(pg_temp.snap('118020', 1, 'cash'));
 PERFORM pg_temp.expect(pg_temp.collect('118020')->>'status', 'cash_received');
 PERFORM public.mp_commerce_ingest(pg_temp.snap('118020', 2, 'clover', 'clv-20'));
 PERFORM pg_temp.refused(format(match, pg_temp.proof('118020', 'clover', 'clv-20')), 'Cash was already received%');
 PERFORM public.mp_commerce_ingest(pg_temp.snap('118021', 1, 'clover', 'clv-21'));
 PERFORM public.mp_commerce_match_payment(pg_temp.proof('118021', 'clover', 'clv-21'));
 UPDATE public.mp_commerce_orders SET snapshot = snapshot || '{"payment_processor":"cash"}' WHERE external_order_id = '118021';
 r := pg_temp.collect('118021');
 PERFORM pg_temp.expect(r->>'code', 'refused');
 IF r->>'message' NOT LIKE 'A card payment is already recorded%' THEN RAISE EXCEPTION 'Cash message: %', r; END IF;
 PERFORM pg_temp.expect((SELECT count(*)::text FROM public.mp_commerce_cash_receipts WHERE external_order_id = '118021'), '0');
 ALTER TABLE public.mp_commerce_orders ENABLE TRIGGER mp_commerce_tender_guard;

 -- 8. Turning the account off stops new orders. Admitted ones are still matched, refunded and cancelled.
 UPDATE public.mp_commerce_capture_accounts SET enabled = false;
 PERFORM pg_temp.refused(format(ingest, pg_temp.snap('118030', 1, 'simulated', 'sim-30')), 'Payments of processor simulated are not accepted%');
 PERFORM public.mp_commerce_match_payment(pg_temp.proof('118006', 'simulated', 'sim-6'));
 o := pg_temp.stock();
 PERFORM public.mp_commerce_ingest(pg_temp.snap('118011', 3, 'simulated', 'sim-11', 'cancelled'));
 PERFORM pg_temp.expect(pg_temp.stock(), (o::int + 1)::text);
END $$;
ROLLBACK;
DROP OWNED BY mp_118_worker, mp_118_page; DROP ROLE mp_118_worker; DROP ROLE mp_118_page;
SELECT 'second card processor, Clover, cash, refunds, repeats and changed tenders verified';
