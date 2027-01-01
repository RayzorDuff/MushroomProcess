\set ON_ERROR_STOP on
-- Packing slips (#181). Synthetic data, rolled back. With -v export_slips=1 the last line is a JSON object of sample PDFs.
BEGIN;
CREATE TEMP TABLE samples(name text, pdf text) ON COMMIT DROP;
CREATE FUNCTION pg_temp.refused(command text, expected text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
 BEGIN
  EXECUTE command;
 EXCEPTION WHEN raise_exception THEN
  IF SQLERRM NOT LIKE expected THEN RAISE EXCEPTION 'Wrong refusal: % (expected %)', SQLERRM, expected; END IF;
  RETURN;
 END;
 RAISE EXCEPTION 'Accepted: %', command;
END $$;
CREATE FUNCTION pg_temp.is(actual anyelement, expected anyelement, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
 IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION '%: % (expected %)', label, actual, expected; END IF;
END $$;
CREATE FUNCTION pg_temp.op(ord text, more jsonb) RETURNS jsonb LANGUAGE sql AS $$
 SELECT public.mp_packing_slip('{"site_key":"danks.store","operator":"op@test"}'::jsonb || jsonb_build_object('external_order_id', ord) || more)
$$;
CREATE FUNCTION pg_temp.worker(ord text, more jsonb) RETURNS jsonb LANGUAGE sql AS $$
 SELECT public.mp_packing_slip_worker('{"provider":"woocommerce","site_key":"danks.store"}'::jsonb || jsonb_build_object('external_order_id', ord) || more)
$$;
CREATE FUNCTION pg_temp.text_of(slip uuid) RETURNS text LANGUAGE sql AS $$ SELECT replace(encode(pdf, 'escape'), '\\', '\') FROM public.mp_packing_slips WHERE id = slip $$;

DO $$
DECLARE
 v_item bigint; v_loc bigint; v_ec bigint; i integer; r jsonb; f jsonb; f2 jsonb; slip uuid; slip2 uuid; boxed uuid; box uuid; box2 uuid; refs text[]; job jsonb; before bigint; t text;
 base jsonb := '{"provider":"woocommerce","site_key":"danks.store","operator":"op@test"}'; ord jsonb; lines jsonb;
BEGIN
 IF NOT EXISTS (SELECT FROM public.locations WHERE active AND regexp_replace(lower(name),'[^a-z0-9]','','g')='shipped') THEN
  INSERT INTO public.locations(name, active, type) VALUES ('Shipped', true, 'Terminal');
 END IF;
 INSERT INTO public.items(item_id, name, category, active) VALUES ('SLIP-125', 'Synthetic kit', 'grain', true) RETURNING nocopk INTO v_item;
 INSERT INTO public.locations(name, active, type) VALUES ('SLIP-LOC-125', true, 'Storage') RETURNING nocopk INTO v_loc;
 INSERT INTO public.products(product_id, item_id, storage_location_id, package_size, use_by)
  SELECT 'PROD-SLIP-125-' || g, v_item, v_loc, '5 lb', CURRENT_DATE + 30 FROM generate_series(1, 200) g;
 INSERT INTO public.ecommerce(name, item_id, provider, site_key, external_sku, erp_item_code, sync_enabled, status)
  VALUES ('Kit', v_item, 'woocommerce', 'danks.store', 'SKU-SLIP-125', 'ERP-SLIP-125', true, 'Sterilized') RETURNING nocopk INTO v_ec;

 -- Orders: paid+discount+freight, zero balance, cash at pickup, unconfirmed, long. All synthetic.
 CREATE TEMP TABLE o(ord text, total text, n integer, processor text) ON COMMIT DROP;
 INSERT INTO o VALUES ('992501','57.16',2,'clover'),('992502','0.00',1,'no_payment_required'),('992503','20.00',1,'cash'),('992504','20.00',1,'clover'),('992505','600.00',60,'clover');
 FOR ord IN SELECT to_jsonb(o) FROM o LOOP
  SELECT jsonb_agg(jsonb_build_object('line_id', g::text, 'name', 'x', 'ecommerce_id', v_ec, 'erp_item_code', 'ERP-SLIP-125', 'quantity', CASE WHEN ord->>'ord' = '992501' AND g = 1 THEN 3 ELSE 1 END)) INTO lines FROM generate_series(1, (ord->>'n')::integer) g;
  PERFORM public.mp_commerce_ingest((base - 'operator') || jsonb_build_object('schema_version',1,'external_order_id',ord->>'ord','event_id','ev-'||(ord->>'ord'),'revision',1,'status','processing',
   'currency','USD','total',ord->>'total','refunds','[]'::jsonb,'payment_processor',ord->>'processor','processor_payment_id',CASE WHEN ord->>'processor'='clover' THEN 'cap-'||(ord->>'ord') END,'lines',lines));
  IF ord->>'processor' = 'clover' THEN
   PERFORM public.mp_commerce_match_payment(base || jsonb_build_object('external_order_id',ord->>'ord','processor','clover','verification','verified_adapter','state','captured','payment_id','cap-'||(ord->>'ord'),'currency','USD','captured_amount',ord->>'total','refunded_amount','0'));
   PERFORM public.mp_commerce_link_erp(base || jsonb_build_object('external_order_id',ord->>'ord','erp_site','synthetic','sales_order','SO-'||(ord->>'ord'),'sales_invoice','SI-'||(ord->>'ord'),'payment_entry','PE-'||(ord->>'ord')));
  END IF;
 END LOOP;
 INSERT INTO public.mp_commerce_erp_links(provider, site_key, external_order_id, erp_site, sales_order) VALUES ('woocommerce','danks.store','992503','synthetic','SO-992503');

 -- Not set up: nothing is queued, and asking for a print is refused. This is also the state of old orders.
 PERFORM public.mp_commerce_confirm_reservation('woocommerce','danks.store','992504');
 PERFORM pg_temp.is((SELECT count(*) FROM public.mp_packing_slip_requests), 0::bigint, 'Nothing before set-up');

 PERFORM public.mp_packing_slip_configure('{"merchant":"Synthetic Merchant","contact":["hello@example.test","100 Main St, Denver"],"automatic":true}');
 PERFORM pg_temp.is((SELECT count(*) FROM public.mp_packing_slip_requests), 0::bigint, 'Older orders stay out');
 PERFORM pg_temp.refused('SELECT public.mp_packing_slip_configure(''{"merchant":"x","logo_base64":"AAAA"}'')', 'The logo must be a JPEG');

 -- Ready orders are requested once each: paid, free, and approved cash.
 PERFORM public.mp_commerce_confirm_reservation('woocommerce','danks.store','992501');
 PERFORM public.mp_commerce_confirm_reservation('woocommerce','danks.store','992501');
 UPDATE public.mp_commerce_orders SET reservation_confirmed = true WHERE external_order_id = '992502';
 PERFORM public.mp_commerce_defer_cash('{"site_key":"danks.store","external_order_id":"992503","shipping_method":"pickup_location:0","policy_id":"synthetic","erp_site":"synthetic","sales_order":"SO-992503"}');
 PERFORM pg_temp.is((SELECT jsonb_agg(v->>'external_order_id' ORDER BY v->>'external_order_id') FROM jsonb_array_elements(public.mp_packing_slip_worker('{"action":"pending","provider":"woocommerce"}')) v), '["992501","992502","992503"]'::jsonb, 'Ready orders');

 f := '{"order_number":"992501","ordered_at":"2026-12-20T18:00:00Z","paid_at":"2026-12-20T18:01:00Z","currency":"USD","method":"shipping","method_title":"USPS Ground Advantage (freight, discounted)",
   "recipient":"Zoë Synthetic-Recipient (Test)","address":["Example \\ Farm","100 Main Street, Unit 7","Denver, CO 80202","US"],"subtotal":"60.00","shipping":"12.50","tax":"4.66","total":"57.16",
   "discounts":[{"label":"WELCOME","amount":"20.00"}],"fees":[],
   "lines":[{"line_id":"1","name":"Synthetic “All-in-One” Grow Kit — gourmet blue oyster, five pounds, ready to fruit","sku":"SKU-SLIP-125","quantity":3,"subtotal":"40.00"},{"line_id":"2","name":"Synthetic spawn","sku":"","quantity":1,"subtotal":"20.00"}]}';
 -- Facts that do not describe the admitted order are refused and explained.
 FOR r IN SELECT jsonb_build_array(k, v) FROM (VALUES ('total_differs','{"total":"57.17"}'::jsonb),('sum_differs','{"tax":"4.67"}'),('currency_differs','{"currency":"EUR"}'),('unexpected_field','{"payment_token":"x"}'),
   ('incomplete','{"recipient":""}'),('invalid_amount','{"tax":"-1"}'),('lines_differ', jsonb_build_object('lines', jsonb_set(f->'lines','{0,quantity}','2'))),('invalid_facts','{"ordered_at":"yesterday-ish"}')) x(k, v) LOOP
  PERFORM pg_temp.is(pg_temp.worker('992501', jsonb_build_object('action','store','facts', f || (r->1)))->>'error', r->>0, 'Refused facts');
 END LOOP;
 PERFORM pg_temp.is((SELECT last_error FROM public.mp_packing_slip_requests WHERE external_order_id='992501'), 'invalid_facts', 'Visible reason');
 PERFORM pg_temp.is((SELECT count(*) FROM public.mp_packing_slips), 0::bigint, 'No document from wrong facts');

 slip := (pg_temp.worker('992501', jsonb_build_object('action','store','facts',f))->>'slip_id')::uuid;
 PERFORM pg_temp.is(pg_temp.worker('992501', jsonb_build_object('action','store','facts',f))->>'duplicate', 'true', 'Repeated delivery');
 PERFORM pg_temp.is((SELECT count(*) FROM public.mp_packing_slip_jobs), 1::bigint, 'One automatic copy');
 t := pg_temp.text_of(slip);
 IF strpos(t, 'Zo\353 Synthetic-Recipient \050Test\051') = 0 OR strpos(t, '(No SKU)') = 0 OR strpos(t, '(Paid in full)') = 0 OR strpos(t, '(-20.00)') = 0 OR t NOT LIKE '%(Discount WELCOME)%'
    OR strpos(t, '(2026-12-20 11:00 America/Denver)') = 0 OR strpos(t, 'what was ordered, not what was packed') = 0 OR strpos(t, '(57.16)') = 0 THEN RAISE EXCEPTION 'Document text: %', t; END IF;
 IF strpos(t, 'cap-992501') > 0 OR strpos(t, 'SI-992501') > 0 OR strpos(t, 'ERP-SLIP') > 0 THEN RAISE EXCEPTION 'Internal identifiers on the slip'; END IF;

 -- Same facts: same revision. Changed facts: a new revision, without another print.
 PERFORM pg_temp.op('992501','{"action":"prepare"}');
 PERFORM pg_temp.is(pg_temp.worker('992501', jsonb_build_object('action','store','facts',f))->>'slip_id', slip::text, 'Unchanged order');
 PERFORM pg_temp.op('992501','{"action":"prepare"}');
 slip2 := (pg_temp.worker('992501', jsonb_build_object('action','store','facts',f || '{"address":["200 Other Street","Denver, CO 80203","US"]}'))->>'slip_id')::uuid;
 PERFORM pg_temp.is((SELECT revision FROM public.mp_packing_slips WHERE id=slip2), 2, 'Revision');
 PERFORM pg_temp.is((SELECT count(*) FROM public.mp_packing_slip_jobs), 1::bigint, 'No silent reprint');
 PERFORM pg_temp.refused('UPDATE public.mp_packing_slips SET revision = 9', 'A packing slip revision cannot be changed');

 -- Free order, cash due, and an order on several pages.
 f2 := f || '{"order_number":"992502","method":"local_delivery","method_title":"Local delivery","paid_at":null,"subtotal":"20.00","discounts":[{"label":"GIFT","amount":"20.00"}],"shipping":"0.00","tax":"0.00","total":"0.00","lines":[{"line_id":"1","name":"Synthetic gift","sku":"S","quantity":1,"subtotal":"20.00"}]}';
 IF pg_temp.text_of((pg_temp.worker('992502', jsonb_build_object('action','store','facts',f2))->>'slip_id')::uuid) NOT LIKE '%(No payment required)%' THEN RAISE EXCEPTION 'Free order'; END IF;
 f2 := f2 || '{"order_number":"992503","method":"pickup","method_title":"Farm pickup","address":[],"discounts":[],"total":"20.00"}';
 slip2 := (pg_temp.worker('992503', jsonb_build_object('action','store','facts',f2))->>'slip_id')::uuid;
 t := pg_temp.text_of(slip2);
 IF strpos(t, '(Cash due at handover)') = 0 OR strpos(t, '(Balance due)') = 0 OR strpos(t, '(PICKUP BY)') = 0 THEN RAISE EXCEPTION 'Cash pickup'; END IF;
 INSERT INTO samples SELECT 'pickup', encode(pdf,'base64') FROM public.mp_packing_slips WHERE id=slip2;
 PERFORM pg_temp.op('992505','{"action":"prepare"}');
 SELECT f || jsonb_build_object('order_number','992505','subtotal','600.00','discounts','[]'::jsonb,'shipping','0.00','tax','0.00','total','600.00','lines',
   jsonb_agg(jsonb_build_object('line_id',g::text,'name','Synthetic product ' || g || repeat(' with a long name', g % 5),'sku','SKU-' || g || repeat('-LONG', g % 6),'quantity',1,'subtotal','10.00'))) INTO f2 FROM generate_series(1,60) g;
 slip2 := (pg_temp.worker('992505', jsonb_build_object('action','store','facts',f2))->>'slip_id')::uuid;
 t := pg_temp.text_of(slip2);
 IF t !~ 'page 1 of [3-6]\)' OR strpos(t, 'Synthetic product 60') = 0 THEN RAISE EXCEPTION 'Multi-page slip'; END IF;
 PERFORM pg_temp.is((SELECT count(*) FROM public.mp_packing_slip_jobs j JOIN public.mp_packing_slips s ON s.id=j.slip_id WHERE s.external_order_id='992505'), 0::bigint, 'Prepare alone never prints');
 INSERT INTO samples SELECT 'multipage', encode(pdf,'base64') FROM public.mp_packing_slips WHERE id=slip2;
 INSERT INTO samples SELECT 'order', encode(pdf,'base64') FROM public.mp_packing_slips WHERE id=slip;

 -- Two packages: each slip says what is inside, what is elsewhere and what is still to follow.
 FOR i IN 1..3 LOOP
  refs[i] := public.mp_commerce_assign_inventory(base || jsonb_build_object('external_order_id','992501','method','shipping','line_id',CASE WHEN i=3 THEN '2' ELSE '1' END,'product_code','PROD-SLIP-125-'||i))->>'reference';
 END LOOP;
 box := (public.mp_shipping_action(base || jsonb_build_object('external_order_id','992501','action','create','method','shipping','reference','SLIP-A','references',to_jsonb(refs[1:1])))->>'id')::uuid;
 box2 := (public.mp_shipping_action(base || jsonb_build_object('external_order_id','992501','action','create','method','shipping','reference','SLIP-B','references',to_jsonb(refs[2:3])))->>'id')::uuid;
 boxed := (pg_temp.op('992501', jsonb_build_object('action','package','box_id',box2))->>'slip_id')::uuid;
 PERFORM pg_temp.is((SELECT jsonb_agg(jsonb_build_array(v->'packed',v->'elsewhere',v->'outstanding')) FROM public.mp_packing_slips, jsonb_array_elements(content->'lines') v WHERE id=boxed), '[[1,1,1],[1,0,0]]'::jsonb, 'Package quantities');
 t := pg_temp.text_of(boxed);
 IF strpos(t, 'does not complete the order') = 0 OR strpos(t, '(Total USD)') > 0 OR strpos(t, '(Paid in full)') > 0 THEN RAISE EXCEPTION 'Package slip'; END IF;
 INSERT INTO samples SELECT 'package', encode(pdf,'base64') FROM public.mp_packing_slips WHERE id=boxed;
 PERFORM pg_temp.refused(format('SELECT pg_temp.op(%L,%L)','992502',jsonb_build_object('action','package','box_id',box)), 'Choose a package of this order%');

 -- Viewing never queues. Another order cannot read it.
 before := (SELECT count(*) FROM public.mp_packing_slip_jobs);
 r := pg_temp.op('992501', jsonb_build_object('action','pdf','slip_id',boxed));
 PERFORM pg_temp.is(r->>'name', 'packing-slip-992501-SLIP-B-r1.pdf', 'File name');
 PERFORM pg_temp.is(encode(sha256(decode(r->>'pdf_base64','base64')),'hex'), r->>'sha256', 'Same bytes');
 PERFORM pg_temp.is((SELECT count(*) FROM public.mp_packing_slip_jobs), before, 'Viewing does not print');
 PERFORM pg_temp.refused(format('SELECT pg_temp.op(%L,%L)','992502',jsonb_build_object('action','pdf','slip_id',boxed)), 'Choose a packing slip of this order');

 -- Cancelled before printing: the automatic copy is voided. The daemon sees the other ones in order.
 UPDATE public.mp_commerce_orders SET status='cancelled' WHERE external_order_id='992502';
 job := public.mp_packing_slip_print('{"action":"claim","daemon":"d1"}');
 PERFORM pg_temp.is(job->>'sha256', (SELECT pdf_sha256 FROM public.mp_packing_slips WHERE id=slip), 'Saved original');
 PERFORM pg_temp.is((SELECT j.state FROM public.mp_packing_slip_jobs j JOIN public.mp_packing_slips s ON s.id=j.slip_id WHERE s.external_order_id='992502'), 'void', 'Cancelled order');
 PERFORM pg_temp.refused(format('SELECT pg_temp.op(%L,%L)','992501',jsonb_build_object('action','print','slip_id',slip,'reference','again')), 'A copy of this packing slip is already waiting%');
 PERFORM pg_temp.refused(format('SELECT pg_temp.op(%L,%L)','992501',jsonb_build_object('action','recover','job_id',job->'job_id','reason','nothing came out')), 'Only a print without an answer%');
 PERFORM public.mp_packing_slip_print(jsonb_build_object('action','result','daemon','d1','job_id',job->'job_id','token',job->'token','result','failed','error','Printer offline'));
 PERFORM pg_temp.is(public.mp_packing_slip_print(jsonb_build_object('action','result','daemon','d1','job_id',job->'job_id','token',job->'token','result','submitted'))->>'duplicate', 'true', 'Late answer');
 PERFORM pg_temp.is(pg_temp.op('992501','{"action":"status"}')->'jobs'->0->>'error', 'Printer offline', 'Failure is visible');
 -- After the outage the operator asks for another copy. A repeated click is the same copy.
 PERFORM pg_temp.op('992501', jsonb_build_object('action','print','slip_id',slip,'reference','retry-1'));
 PERFORM pg_temp.is(pg_temp.op('992501', jsonb_build_object('action','print','slip_id',slip,'reference','retry-1'))->>'duplicate', 'true', 'Repeated click');
 UPDATE public.mp_packing_slip_jobs SET state='void' WHERE state='queued' AND automatic_order IS NOT NULL;
 job := public.mp_packing_slip_print('{"action":"claim","daemon":"d1"}');
 UPDATE public.mp_packing_slip_jobs SET claimed_at = now() - interval '5 minutes' WHERE id=(job->>'job_id')::bigint;
 PERFORM pg_temp.refused(format('SELECT pg_temp.op(%L,%L)','992501',jsonb_build_object('action','recover','job_id',job->'job_id')), 'Enter what you found%');
 PERFORM pg_temp.op('992501', jsonb_build_object('action','confirm','job_id',job->'job_id'));
 PERFORM pg_temp.is((SELECT state FROM public.mp_packing_slip_jobs WHERE id=(job->>'job_id')::bigint), 'confirmed', 'Paper in hand');

 -- A restored copy has another identity: no automatic request, no claim, no print. Viewing still works.
 PERFORM pg_temp.op('992505', jsonb_build_object('action','print','slip_id',slip2,'reference','queued-before-backup'));
 UPDATE public.mp_packing_slip_settings SET installation = 'another/server';
 PERFORM pg_temp.is(public.mp_packing_slip_print('{"action":"claim","daemon":"d2"}'), '{}'::jsonb, 'Restored copy does not print');
 PERFORM pg_temp.refused(format('SELECT pg_temp.op(%L,%L)','992501',jsonb_build_object('action','print','slip_id',slip,'reference','x')), 'Printing is not set up%');
 PERFORM public.mp_commerce_confirm_reservation('woocommerce','danks.store','992505');
 PERFORM pg_temp.is((SELECT count(*) FROM public.mp_packing_slip_requests), 0::bigint, 'Restored copy does not request');
 PERFORM pg_temp.op('992501', jsonb_build_object('action','pdf','slip_id',slip));

 -- A broken slip set-up cannot stop admission.
 UPDATE public.mp_commerce_orders SET reservation_confirmed=false WHERE external_order_id='992505';
 UPDATE public.mp_packing_slip_settings SET installation = public.mp_packing_slip_installation();
 ALTER TABLE public.mp_packing_slip_requests ADD CONSTRAINT broken CHECK (false) NOT VALID;
 PERFORM public.mp_commerce_confirm_reservation('woocommerce','danks.store','992505');
 PERFORM pg_temp.is((SELECT reservation_confirmed FROM public.mp_commerce_orders WHERE external_order_id='992505'), true, 'Admission continues');
 IF EXISTS (SELECT FROM pg_proc WHERE (proname LIKE 'mp\_packing\_slip%' OR proname LIKE 'mp\_pdf\_%') AND has_function_privilege('public', oid, 'EXECUTE')) THEN RAISE EXCEPTION 'Public access'; END IF;
END $$;
\if :{?export_slips}
SELECT jsonb_object_agg(name, translate(pdf, E'\n', '')) FROM samples;
\endif
ROLLBACK;
