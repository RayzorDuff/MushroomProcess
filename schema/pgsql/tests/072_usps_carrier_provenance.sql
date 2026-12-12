\set ON_ERROR_STOP on
BEGIN;
\if :{?verify_confirmation_retry}
SET LOCAL mp_shipping_test.confirmation_retry = 'on';
\endif
DO $$
DECLARE env text; b uuid; claim jsonb; context jsonb; receipt jsonb; other uuid; operator_packet jsonb;
BEGIN
 INSERT INTO public.mp_commerce_orders(provider,site_key,external_order_id,revision,status,snapshot,reservation_confirmed)
 VALUES('woocommerce','synthetic-072','one',1,'processing','{"refunds":[]}',true);
 INSERT INTO public.mp_shipping_boxes(provider,site_key,external_order_id,reference,method,preparation,created_by,service,quote_requested)
 VALUES('woocommerce','synthetic-072','one','legacy','shipping','ready','synthetic','USPS_GROUND_ADVANTAGE',true)
 RETURNING id INTO other;
 FOR env IN SELECT unnest(ARRAY['production','tem']) LOOP
  INSERT INTO public.mp_shipping_boxes(provider,site_key,external_order_id,reference,method,preparation,created_by,service)
  VALUES('woocommerce','synthetic-072','one',env,'shipping','ready','synthetic','USPS_GROUND_ADVANTAGE')
  RETURNING id INTO b;
  INSERT INTO public.mp_shipping_carrier_config(singleton,enabled,environment,production_box_id,heartbeat_at)
  VALUES(true,true,env,b,NULL) ON CONFLICT(singleton) DO UPDATE
  SET enabled=true,environment=excluded.environment,production_box_id=b,heartbeat_at=NULL;
  IF public.mp_shipping_carrier_enabled() THEN RAISE EXCEPTION 'Missing heartbeat was accepted'; END IF;
  context:=jsonb_build_object('environment',env);
  PERFORM public.mp_shipping_worker(context||'{"action":"heartbeat"}');
  IF NOT public.mp_shipping_carrier_enabled() THEN RAISE EXCEPTION 'Fresh worker was unavailable'; END IF;
  IF env='tem' THEN UPDATE public.mp_shipping_boxes SET quote_requested=false WHERE id=other; END IF;
  UPDATE public.mp_shipping_boxes SET quote_requested=true WHERE id=b;
  claim:=public.mp_shipping_worker(context||'{"action":"next"}');
  IF claim->>'id' IS DISTINCT FROM b::text THEN RAISE EXCEPTION 'Quote claimed wrong box'; END IF;
  context:=context||jsonb_build_object('id',b,'purchase_id',claim->>'purchase_id','quote_claim_id',claim->>'quote_claim_id');
  PERFORM public.mp_shipping_worker(context||jsonb_build_object('action','quote','version',claim->'version',
   'quote','{"id":"synthetic-quote","amount":"7.50","service":"USPS_GROUND_ADVANTAGE","payload":{}}'::jsonb));
  PERFORM public.mp_shipping_action(jsonb_build_object('action','approve','operator','synthetic','site_key','synthetic-072',
   'id',b,'quote_id','synthetic-quote','amount','7.50','service','USPS_GROUND_ADVANTAGE','reviewed_rate_difference',true));
  claim:=public.mp_shipping_worker(context||'{"action":"next"}');
  IF claim->>'postage' IS DISTINCT FROM 'approved' THEN RAISE EXCEPTION 'Approved purchase not claimed'; END IF;
  PERFORM public.mp_shipping_worker(context||'{"action":"error","error":"synthetic timeout"}');
  IF public.mp_shipping_worker(context||'{"action":"next"}')<>'{}' THEN RAISE EXCEPTION 'Uncertain purchase was reclaimed'; END IF;
  receipt:=context||jsonb_build_object('action','purchased','tracking','synthetic-'||env,'carrier_reference','synthetic-'||env,
   'amount','7.50','pdf_base64',(SELECT encode(public.mp_shipping_internal_pdf(x,'test'),'base64') FROM public.mp_shipping_boxes x WHERE x.id=b),
   'carrier_receipt',jsonb_build_object('trackingNumber','synthetic-'||env,'postage',7.50));
  BEGIN
   PERFORM public.mp_shipping_worker(receipt||jsonb_build_object('purchase_id',gen_random_uuid()));
   RAISE EXCEPTION 'Expected identity rejection';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'Carrier operation identity mismatch' THEN RAISE; END IF; END;
  PERFORM public.mp_shipping_worker(receipt);
  IF (public.mp_shipping_worker(receipt)->>'duplicate') IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'Receipt replay failed'; END IF;
  IF (SELECT carrier_environment FROM public.mp_shipping_cost_events WHERE box_id=b) IS DISTINCT FROM env THEN
   RAISE EXCEPTION 'Postage provenance missing'; END IF;
  IF EXISTS (SELECT FROM public.mp_shipping_actual_cost_events WHERE box_id=b) IS DISTINCT FROM (env='production') THEN
   RAISE EXCEPTION 'Accounting filter failure'; END IF;
  operator_packet:=jsonb_build_object('id',b,'operator','synthetic','site_key','synthetic-072');
  PERFORM public.mp_shipping_action(operator_packet||'{"action":"print"}');
  claim:=public.mp_shipping_print('{"action":"claim","daemon":"synthetic-jadens"}');
  IF claim->>'pdf_base64' IS DISTINCT FROM receipt->>'pdf_base64' THEN RAISE EXCEPTION 'Queue lost persisted PDF'; END IF;
  PERFORM public.mp_shipping_action(operator_packet||'{"action":"recover_print","operator_confirmed_idle":true,"reason":"synthetic interrupted driver"}');
  PERFORM public.mp_shipping_action(operator_packet||'{"action":"reprint","reason":"synthetic deliberate reprint"}');
  claim:=public.mp_shipping_print('{"action":"claim","daemon":"synthetic-jadens"}');
  PERFORM public.mp_shipping_print(claim||'{"action":"result","daemon":"synthetic-jadens","result":"submitted"}');
  PERFORM public.mp_shipping_action(operator_packet||'{"action":"confirm_print"}');
  IF (SELECT print_state FROM public.mp_shipping_boxes WHERE id=b) <> 'confirmed' THEN RAISE EXCEPTION 'Print confirmation missing'; END IF;
  IF current_setting('mp_shipping_test.confirmation_retry',true)='on' THEN
   operator_packet:=operator_packet||jsonb_build_object('action','confirm_print','queue_id',claim->'queue_id');
   IF (public.mp_shipping_action(operator_packet)->>'duplicate') IS DISTINCT FROM 'true'
    OR (SELECT count(*) FROM public.mp_shipping_audit WHERE box_id=b AND action='confirm_print')<>1 THEN
    RAISE EXCEPTION 'Confirmation retry changed the existing receipt';
   END IF;
   BEGIN
    PERFORM public.mp_shipping_action(operator_packet||'{"queue_id":-1}');
    RAISE data_exception USING MESSAGE='Expected stale print attempt refusal';
   EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'Select the latest carrier attempt' THEN RAISE; END IF; END;
  END IF;
  IF env='tem' THEN
   BEGIN
    UPDATE public.mp_shipping_boxes SET handover_at=now() WHERE id=b;
    RAISE EXCEPTION 'Expected TEM handover rejection';
   EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'Production postage%' THEN RAISE; END IF; END;
  END IF;
  UPDATE public.mp_shipping_boxes SET postage='cancel_requested' WHERE id=b;
  claim:=public.mp_shipping_worker(context||'{"action":"next"}');
  IF claim->>'postage' IS DISTINCT FROM 'cancel_requested' THEN RAISE EXCEPTION 'Cancellation not claimed'; END IF;
  PERFORM public.mp_shipping_worker(context||'{"action":"cancelled","status":"CANCELED"}');
  PERFORM public.mp_shipping_worker(context||'{"action":"refund_confirmed","amount":"7.50","carrier_reference":"synthetic-refund"}');
  IF (SELECT count(*) FROM public.mp_shipping_cost_events WHERE box_id=b AND carrier_environment=env)<>2 THEN
   RAISE EXCEPTION 'Refund provenance missing'; END IF;
 END LOOP;
END $$;
ROLLBACK;
