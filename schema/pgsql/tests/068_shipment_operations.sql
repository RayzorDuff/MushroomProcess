\set ON_ERROR_STOP on
BEGIN;
DO $$
DECLARE item bigint; loc bigint; terminal_count bigint; ec bigint; ref1 text; ref2 text; before_stock bigint; after_stock bigint;
 packet jsonb; assignment jsonb; b1 uuid; claim jsonb; receipt jsonb; first_attempt bigint; artifact_hash text; snapshot jsonb;
BEGIN
 INSERT INTO public.items(item_id,name,category,active) VALUES('SHIP-066','Synthetic shipping','grain',true) RETURNING nocopk INTO item;
 INSERT INTO public.locations(name,active,type) VALUES('Shipping synthetic storage',true,'Storage') RETURNING nocopk INTO loc;
 -- Match the canonical lookup in mp_commerce_ship_products.
 SELECT count(*) INTO terminal_count FROM public.locations
 WHERE active AND regexp_replace(lower(name),'[^a-z0-9]','','g')='shipped';
 IF terminal_count=0 THEN
  INSERT INTO public.locations(name,active,type) VALUES('Shipped',true,'Terminal');
 ELSIF terminal_count<>1 THEN
  RAISE EXCEPTION 'Expected at most one active Shipped location before fixture setup';
 END IF;
 INSERT INTO public.products(product_id,item_id,storage_location_id,use_by) VALUES('PROD-SHIP-A',item,loc,CURRENT_DATE+10),('PROD-SHIP-B',item,loc,CURRENT_DATE+10),('PROD-SHIP-C',item,loc,CURRENT_DATE+10),('PROD-SHIP-D',item,loc,CURRENT_DATE+10);
 INSERT INTO public.ecommerce(name,item_id,provider,site_key,external_sku,erp_item_code,sync_enabled,status)
 VALUES('Shipping',item,'woocommerce','synthetic-shipping','SKU-066','ERP-066',true,'Sterilized') RETURNING nocopk INTO ec;
 packet:=jsonb_build_object('schema_version',1,'provider','woocommerce','site_key','synthetic-shipping','external_order_id','660',
 'event_id','shipping-new','revision',1,'status','processing','currency','USD','total','12','refunds','[]'::jsonb,
 'payment_processor','clover','processor_payment_id','capture-066',
 'lines',jsonb_build_array(jsonb_build_object('line_id','1','name','Synthetic purchased grain','ecommerce_id',ec,'erp_item_code','ERP-066','quantity',4)));
 PERFORM public.mp_commerce_ingest(packet);
 PERFORM public.mp_commerce_match_payment('{"provider":"woocommerce","site_key":"synthetic-shipping","external_order_id":"660","processor":"clover","verification":"verified_adapter","state":"captured","payment_id":"capture-066","currency":"USD","captured_amount":"12","refunded_amount":"0"}');
 PERFORM public.mp_commerce_link_erp('{"provider":"woocommerce","site_key":"synthetic-shipping","external_order_id":"660","erp_site":"synthetic","sales_order":"SO-066","sales_invoice":"SI-066","payment_entry":"PE-066"}');
 PERFORM public.mp_commerce_confirm_reservation('woocommerce','synthetic-shipping','660');
 SELECT available_quantity INTO before_stock FROM public.mp_commerce_inventory() WHERE ecommerce_id=ec;
 assignment:='{"provider":"woocommerce","site_key":"synthetic-shipping","external_order_id":"660","line_id":"1","method":"shipping","product_code":"PROD-SHIP-A","operator":"synthetic"}';
 ref1:=public.mp_commerce_assign_inventory(assignment)->>'reference';
 ref2:=public.mp_commerce_assign_inventory(assignment||'{"product_code":"PROD-SHIP-B"}')->>'reference';
 packet:='{"site_key":"synthetic-shipping","provider":"woocommerce","external_order_id":"660","operator":"synthetic","method":"shipping"}';
 SELECT o.snapshot INTO snapshot FROM public.mp_commerce_orders o WHERE o.site_key='synthetic-shipping';
 b1:=(public.mp_shipping_action(packet||jsonb_build_object('action','create','reference','ops-box',
       'references',jsonb_build_array(ref1)))->>'id')::uuid;
 packet:=packet||jsonb_build_object('id',b1);
 PERFORM public.mp_shipping_action(packet||jsonb_build_object('action','add_units','references',jsonb_build_array(ref2,ref2)));
 IF (SELECT count(*) FROM public.mp_shipping_box_units WHERE box_id=b1)<>2 THEN
  RAISE EXCEPTION 'Atomic create and additive membership failed'; END IF;
 BEGIN
  PERFORM public.mp_shipping_action(packet||jsonb_build_object('action','create','reference','duplicate-box',
   'references',jsonb_build_array(ref1)));
  RAISE data_exception USING MESSAGE='Expected duplicate membership refusal';
 EXCEPTION WHEN raise_exception THEN
  IF SQLERRM NOT LIKE '%already belongs%' THEN RAISE; END IF;
 END;
 IF EXISTS (SELECT FROM public.mp_shipping_boxes WHERE reference='duplicate-box') THEN
   RAISE EXCEPTION 'Failed create left an empty box'; END IF;
 IF public.mp_shipping_list(packet)->'assignments'->0->>'item_name' IS DISTINCT FROM 'Synthetic purchased grain' THEN
  RAISE EXCEPTION 'Purchased item name not in assignment response'; END IF;
 BEGIN
  PERFORM public.mp_shipping_validate_package('shipping',
    '{"pounds":1,"ounces":16,"weight_oz":32,"length":1,"width":2,"height":3,
      "mailing_date":"2026-11-01","to_address":{"firstName":"Test","lastName":"Recipient",
      "streetAddress":"100 Example St","city":"Example","state":"CO","ZIPCode":"80000"}}');
  RAISE data_exception USING MESSAGE='Expected ounces refusal';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE '%fewer than 16%' THEN RAISE; END IF;
 END;
 BEGIN
  PERFORM public.mp_shipping_validate_package('shipping',
    '{"pounds":1,"ounces":0,"weight_oz":16,"length":1,"width":2,"height":3,
      "mailing_date":"2026-02-30","to_address":{"firstName":"Test","lastName":"Recipient",
      "streetAddress":"100 Example St","city":"Example","state":"CO","ZIPCode":"80000"}}');
  RAISE data_exception USING MESSAGE='Expected invalid date refusal';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE '%valid calendar date%' THEN RAISE; END IF;
 END;
 PERFORM public.mp_shipping_action(packet||'{"action":"change_method","method":"local_delivery","reason":"Operator selected local delivery"}');
 IF EXISTS (SELECT FROM public.mp_commerce_inventory_assignments WHERE reference IN (ref1,ref2) AND delivery_method<>'local_delivery')
 OR NOT EXISTS (SELECT FROM public.mp_shipping_audit WHERE box_id=b1 AND action='change_method' AND detail->>'previous_method'='shipping') THEN
  RAISE EXCEPTION 'Method change or audit missing'; END IF;
 packet:=packet||'{"contract":"shipping-operations","details":{"pounds":1,"ounces":4.25,"weight_oz":20.25,
   "length":9,"width":6.25,"height":3,"service":"MANUAL","checkout_charge":"5.00",
   "checkout_service":"Woo standard","address_source":"synthetic","mailing_date":"2026-12-01",
   "to_address":{"firstName":"Test","lastName":"Recipient","streetAddress":"100 Example (Unit A)","city":"Example","state":"CO","ZIPCode":"01234-0056"}}}';
 -- Local delivery saves a complete address without carrier-only inputs.
 PERFORM public.mp_shipping_action(packet||jsonb_build_object('action','prepare',
   'details',jsonb_build_object('to_address',packet->'details'->'to_address')));
 IF NOT EXISTS (SELECT FROM public.mp_shipping_boxes WHERE id=b1 AND preparation='ready'
   AND details->'to_address'->>'ZIPCode'='01234-0056' AND NOT (details ? 'weight_oz' OR details ? 'mailing_date'))
 THEN RAISE EXCEPTION 'Local delivery did not save the full ZIP without measurements'; END IF;
 PERFORM public.mp_shipping_action(packet||'{"action":"reopen"}');
 PERFORM public.mp_shipping_action(packet||'{"action":"change_method","method":"shipping","reason":"Operator selected shipping"}');
 PERFORM public.mp_shipping_action(packet||'{"action":"prepare"}');
 PERFORM public.mp_shipping_action(packet||jsonb_build_object('action','prepare','details',packet->'details'||'{"checkout_charge":"999.00"}'));
 IF (SELECT details->>'checkout_charge' FROM public.mp_shipping_boxes WHERE id=b1) IS DISTINCT FROM '5.00' THEN
  RAISE EXCEPTION 'Checkout charge changed'; END IF;
 receipt:=public.mp_shipping_action(packet||'{"action":"internal_label","kind":"local_delivery"}');
 first_attempt:=(receipt->>'queue_id')::bigint;
 IF NOT EXISTS (SELECT FROM public.vc_print_queue WHERE nocopk=first_attempt AND print_target='SHIPPING')
 THEN RAISE EXCEPTION 'Shipping attempt missing from the dedicated target filter'; END IF;
 IF NOT (public.mp_shipping_action(packet||'{"action":"internal_label","kind":"local_delivery"}')->>'duplicate')::boolean THEN
  RAISE EXCEPTION 'Initial label retry created another job'; END IF;
 claim:=public.mp_shipping_print('{"action":"claim","daemon":"synthetic-068"}');
 artifact_hash:=claim->>'sha256';
 IF first_attempt IS NULL OR (claim->>'queue_id')::bigint IS DISTINCT FROM first_attempt
   OR artifact_hash IS DISTINCT FROM encode(sha256(decode(claim->>'pdf_base64','base64')),'hex')
   OR position('01234-0056' IN convert_from(decode(claim->>'pdf_base64','base64'),'UTF8'))=0
   OR position('NOT VALID FOR POSTAGE' IN convert_from(decode(claim->>'pdf_base64','base64'),'UTF8'))=0
   OR public.mp_shipping_print('{"action":"claim","daemon":"duplicate"}')<>'{}' THEN
   RAISE EXCEPTION 'Artifact checksum, marking or claim isolation failed'; END IF;
 -- Claim without acknowledgement remains in flight until an operator inspects it.
 PERFORM public.mp_shipping_action(packet||jsonb_build_object('action','recover_internal','queue_id',first_attempt,
  'reason','Idle printer inspected','operator_confirmed_idle',true));
 receipt:=public.mp_shipping_action(packet||jsonb_build_object('action','reprint_internal','queue_id',first_attempt,
  'reason','Confirmed no physical output'));
 claim:=public.mp_shipping_print('{"action":"claim","daemon":"synthetic-068"}');
 IF claim->>'queue_id' IS DISTINCT FROM receipt->>'queue_id' OR claim->>'sha256' IS DISTINCT FROM artifact_hash THEN
  RAISE EXCEPTION 'Reprint changed artifact identity'; END IF;
 PERFORM public.mp_shipping_print(claim||'{"action":"result","daemon":"synthetic-068","result":"submitted"}');
 PERFORM public.mp_shipping_action(packet||jsonb_build_object('action','confirm_internal','queue_id',claim->>'queue_id','operator_confirmed_idle',true));
 PERFORM public.mp_shipping_action(packet||'{"action":"internal_label","kind":"test"}');
 claim:=public.mp_shipping_print('{"action":"claim","daemon":"synthetic-068"}');
 IF position('TEST LABEL - DO NOT MAIL' IN convert_from(decode(claim->>'pdf_base64','base64'),'UTF8'))=0 THEN
  RAISE EXCEPTION 'Test label watermark missing'; END IF;
 PERFORM public.mp_shipping_print(claim||'{"action":"result","daemon":"synthetic-068","result":"failed"}');
 BEGIN
  PERFORM public.mp_shipping_action(packet||'{"action":"handover","reason":"Synthetic handover"}');
  RAISE data_exception USING MESSAGE='Internal label bypassed carrier gate';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'Ready package%' THEN RAISE; END IF;
 END;
 BEGIN
  PERFORM public.mp_print_queue_set_status(ARRAY[first_attempt],'Queued','acceptance',true,'Synthetic generic retry');
  RAISE data_exception USING MESSAGE='Generic queue action accepted shipping job';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'Use shipping attempt controls%' THEN RAISE; END IF;
 END;
 SELECT available_quantity INTO after_stock FROM public.mp_commerce_inventory() WHERE ecommerce_id=ec;
 IF after_stock<>before_stock OR EXISTS (SELECT FROM public.mp_shipping_cost_events WHERE box_id=b1)
 OR EXISTS (SELECT FROM public.mp_commerce_shipment_delivery WHERE site_key='synthetic-shipping')
 OR EXISTS (SELECT FROM public.mp_shipping_boxes WHERE id=b1 AND (postage<>'none' OR tracking IS NOT NULL OR print_state<>'unqueued' OR method<>'shipping'))
 OR (SELECT o.snapshot FROM public.mp_commerce_orders o WHERE o.site_key='synthetic-shipping') IS DISTINCT FROM snapshot THEN
  RAISE EXCEPTION 'Preparation or internal print changed stock, postage, or storefront data'; END IF;
END $$;
-- Emit only the synthetic PDF when asked so CI can run the Windows daemon's validator.
\if :{?export_shipping_pdf}
SELECT replace(encode(label_pdf,'base64'),chr(10),'')
FROM public.mp_shipping_internal_labels WHERE kind='test';
\endif
ROLLBACK;
