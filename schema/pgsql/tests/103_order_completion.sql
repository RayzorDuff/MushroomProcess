\set ON_ERROR_STOP on
-- Completion evidence, its refusals, and the audited completion record. Synthetic orders only.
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
CREATE FUNCTION pg_temp.expect(wanted text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE r jsonb := public.mp_commerce_completion_evidence('danks.store', '993001');
BEGIN
 IF r->>'reason' IS DISTINCT FROM wanted OR (r->>'ready')::boolean IS DISTINCT FROM (wanted IS NULL) THEN
  RAISE EXCEPTION 'Expected %, got %', wanted, r; END IF;
END $$;
-- Change one fact, check the reason, and put it back.
CREATE FUNCTION pg_temp.with_change(command text, wanted text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
 BEGIN
  EXECUTE command;
  PERFORM pg_temp.expect(wanted);
  RAISE EXCEPTION USING ERRCODE = 'P9103';
 EXCEPTION WHEN SQLSTATE 'P9103' THEN NULL; END;
END $$;
DO $$
DECLARE
 v_item bigint; v_loc bigint; v_ec bigint; refs text[]; ids uuid[]; i integer; r jsonb; sha text := repeat('a', 64);
 base jsonb := '{"provider":"woocommerce","site_key":"danks.store","external_order_id":"993001","operator":"op@test"}';
 snap jsonb; policy jsonb;
BEGIN
 PERFORM pg_temp.expect('order_not_admitted');
 INSERT INTO public.items(item_id, name, category, active) VALUES ('COMP-103', 'Synthetic completion item', 'grain', true) RETURNING nocopk INTO v_item;
 INSERT INTO public.locations(name, active, type) VALUES ('COMP-LOC-103', true, 'Storage') RETURNING nocopk INTO v_loc;
 IF NOT EXISTS (SELECT FROM public.locations WHERE active AND regexp_replace(lower(name),'[^a-z0-9]','','g')='shipped') THEN
  INSERT INTO public.locations(name, active, type) VALUES ('Shipped', true, 'Terminal');
 END IF;
 INSERT INTO public.products(product_id, item_id, storage_location_id, package_size, use_by)
  SELECT 'PROD-COMP-' || n, v_item, v_loc, '1 lb', CURRENT_DATE + 30 FROM generate_series(1, 2) n;
 INSERT INTO public.ecommerce(name, item_id, provider, site_key, external_sku, erp_item_code, sync_enabled, status)
  VALUES ('Completion item', v_item, 'woocommerce', 'danks.store', 'SKU-103', 'ERP-103', true, 'Sterilized') RETURNING nocopk INTO v_ec;
 snap := base || jsonb_build_object('schema_version',1,'event_id','ev-103','revision',1,'status','processing','currency','USD',
  'total','0.00','refunds','[]'::jsonb,'payment_processor','no_payment_required','processor_payment_id',NULL,'commercial_sha256',sha,
  'commercial','{"tax":"0.00","shipping":"0.00"}'::jsonb,
  'lines',jsonb_build_array(jsonb_build_object('line_id','1','name','Completion item','ecommerce_id',v_ec,'erp_item_code','ERP-103','quantity',2)));
 PERFORM public.mp_commerce_ingest(snap);
 PERFORM pg_temp.expect('erp_financial_evidence');
 PERFORM public.mp_commerce_link_erp(base || '{"erp_site":"synthetic","sales_order":"SO-103"}');
 PERFORM public.mp_commerce_confirm_zero_balance(base || jsonb_build_object('revision',1,'classification','verified_no_payment_required',
  'commercial_sha256',sha,'treatment','promotional_expense','review_reference','synthetic','erp_receipt','R-103','erp_site','synthetic',
  'sales_order','SO-103','sales_invoice','SI-103'));
 PERFORM pg_temp.expect('delivery_or_collection');

 -- Two packages collected separately: a partial collection never completes the order.
 FOR i IN 1..2 LOOP
  refs[i] := public.mp_commerce_assign_inventory(base || jsonb_build_object('method','pickup','line_id','1','product_code','PROD-COMP-' || i))->>'reference';
  ids[i] := (public.mp_shipping_action(base || jsonb_build_object('action','create','method','pickup','reference','COMP-BOX-' || i,'references',jsonb_build_array(refs[i])))->>'id')::uuid;
  PERFORM public.mp_shipping_action(base || jsonb_build_object('action','prepare','id',ids[i],'details','{}'::jsonb));
 END LOOP;
 PERFORM public.mp_shipping_action(base || jsonb_build_object('action','confirm_customer_collection','id',ids[1],'reason','Collected by customer'));
 PERFORM pg_temp.expect('delivery_or_collection');
 PERFORM public.mp_shipping_action(base || jsonb_build_object('action','confirm_customer_collection','id',ids[2],'reason','Collected by customer'));
 PERFORM pg_temp.expect('erp_shipment_acknowledgment');
 UPDATE public.mp_commerce_shipment_delivery SET delivered_at = now() WHERE target = 'erp' AND movement_reference = ANY(refs);
 PERFORM pg_temp.expect('woo_shipment_acknowledgment');
 UPDATE public.mp_commerce_shipment_delivery SET delivered_at = now() WHERE target = 'woo' AND movement_reference = ANY(refs);
 PERFORM pg_temp.expect(NULL);

 -- Each fact on its own stops completion.
 PERFORM pg_temp.with_change('UPDATE public.mp_commerce_orders SET status = ''cancelled'' WHERE external_order_id = ''993001''', 'order_status_review');
 PERFORM pg_temp.with_change('UPDATE public.mp_commerce_erp_links SET payment_entry = ''PE-X'' WHERE external_order_id = ''993001''', 'unexpected_payment_evidence');
 PERFORM pg_temp.with_change('UPDATE public.mp_commerce_erp_links SET sales_invoice = ''SI-X'' WHERE external_order_id = ''993001''', 'erp_financial_mismatch');
 PERFORM pg_temp.with_change('UPDATE public.mp_commerce_erp_links SET erp_site = ''other'' WHERE external_order_id = ''993001''', 'erp_financial_mismatch');
 PERFORM pg_temp.with_change('UPDATE public.mp_commerce_orders SET reservation_confirmed = false WHERE external_order_id = ''993001''', 'reservation_confirmation');
 PERFORM pg_temp.with_change('UPDATE public.mp_commerce_orders SET snapshot = snapshot || ''{"disputed":"true"}'' WHERE external_order_id = ''993001''', 'refund_or_dispute_review');
 PERFORM pg_temp.with_change('UPDATE public.mp_commerce_orders SET snapshot = snapshot || ''{"total":"0.01"}'' WHERE external_order_id = ''993001''', 'order_totals_review');
 PERFORM pg_temp.with_change('UPDATE public.mp_commerce_orders SET snapshot = snapshot || ''{"currency":"CAD"}'' WHERE external_order_id = ''993001''', 'order_totals_review');
 PERFORM pg_temp.with_change('UPDATE public.mp_commerce_orders SET snapshot = jsonb_set(snapshot, ''{commercial,tax}'', ''"0.10"'') WHERE external_order_id = ''993001''', 'order_totals_review');
 PERFORM pg_temp.with_change('DELETE FROM public.mp_commerce_zero_balance_receipts WHERE external_order_id = ''993001''', 'erp_financial_evidence');
 PERFORM pg_temp.with_change('UPDATE public.mp_commerce_shipment_delivery SET last_error = ''target_error'' WHERE target = ''erp'' AND movement_reference = ' || quote_literal(refs[2]), 'erp_shipment_acknowledgment');
 PERFORM pg_temp.with_change('DELETE FROM public.mp_commerce_shipment_delivery WHERE target = ''woo'' AND movement_reference = ' || quote_literal(refs[2]), 'woo_shipment_acknowledgment');

 -- The record: no completion without authorization, no authorization without evidence, one completion.
 policy := base || jsonb_build_object('policy_id','synthetic-policy','policy_sha256',repeat('b',64),'evidence_sha256',repeat('c',64));
 PERFORM pg_temp.refused(format('SELECT public.mp_commerce_record_completion(%L)', policy || '{"state":"completed"}'), 'Completion was not authorized%');
 IF public.mp_commerce_record_completion(base || '{"state":"waiting","reason":"delivery_or_collection"}') <> 'recorded'
    OR public.mp_commerce_record_completion(base || '{"state":"waiting","reason":"delivery_or_collection"}') <> 'unchanged' THEN RAISE EXCEPTION 'Waiting record'; END IF;
 IF public.mp_commerce_completion_status('danks.store') @> '[{"order_id":"993001","state":"waiting"}]' IS NOT TRUE THEN RAISE EXCEPTION 'Open list'; END IF;
 PERFORM pg_temp.refused(format('SELECT public.mp_commerce_record_completion(%L)', base || '{"state":"authorized"}'), '%check constraint%');
 UPDATE public.mp_commerce_shipment_delivery SET delivered_at = NULL WHERE target = 'woo' AND movement_reference = refs[1];
 PERFORM pg_temp.refused(format('SELECT public.mp_commerce_record_completion(%L)', policy || '{"state":"authorized"}'), 'Completion evidence is not complete: woo_shipment_acknowledgment');
 UPDATE public.mp_commerce_shipment_delivery SET delivered_at = now() WHERE target = 'woo' AND movement_reference = refs[1];
 PERFORM public.mp_commerce_record_completion(policy || '{"state":"authorized"}');
 PERFORM pg_temp.refused(format('SELECT public.mp_commerce_record_completion(%L)', policy || jsonb_build_object('state','completed','evidence_sha256',repeat('d',64))), 'Completion was not authorized%');
 PERFORM public.mp_commerce_record_completion(policy || '{"state":"completed"}');
 IF public.mp_commerce_record_completion(policy || '{"state":"completed"}') <> 'unchanged' THEN RAISE EXCEPTION 'Repeat'; END IF;
 PERFORM pg_temp.refused(format('SELECT public.mp_commerce_record_completion(%L)', base || '{"state":"review","reason":"woo_refused"}'), 'Order completion is already recorded');
 SELECT jsonb_agg(state ORDER BY id) INTO r FROM public.mp_commerce_order_completion_audit WHERE external_order_id = '993001';
 IF r <> '["waiting","authorized","completed"]' THEN RAISE EXCEPTION 'Audit %', r; END IF;
 IF public.mp_commerce_completion_status('danks.store') @> '[{"order_id":"993001"}]'
    OR public.mp_commerce_completion_status('danks.store','993001')->0->>'state' <> 'completed' THEN RAISE EXCEPTION 'Status'; END IF;
END $$;
-- Only the granted login can check and record; the shipping operator can read the status only.
CREATE ROLE mp_103_notifications; CREATE ROLE mp_103_other;
\set notifications_role mp_103_notifications
SELECT format('GRANT EXECUTE ON FUNCTION public.mp_commerce_completion_evidence(text, text), public.mp_commerce_record_completion(jsonb) TO %I', :'notifications_role') \gexec
DO $$ BEGIN
 IF NOT has_function_privilege('mp_103_notifications','public.mp_commerce_record_completion(jsonb)','EXECUTE')
    OR has_function_privilege('mp_103_other','public.mp_commerce_record_completion(jsonb)','EXECUTE')
    OR has_function_privilege('mp_103_other','public.mp_commerce_completion_status(text,text)','EXECUTE')
    OR has_table_privilege('mp_103_notifications','public.mp_commerce_order_completions','INSERT') THEN RAISE EXCEPTION 'Privileges'; END IF;
END $$;
ROLLBACK;
SELECT '103 completion evidence, refusals and audit passed';
