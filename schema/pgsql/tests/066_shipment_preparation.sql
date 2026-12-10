\set ON_ERROR_STOP on
BEGIN;
DO $$
DECLARE item bigint; loc bigint; terminal_count bigint; ec bigint; ref1 text; ref2 text; before_stock bigint; after_stock bigint;
 packet jsonb; assignment jsonb; b1 uuid; b2 uuid; v int; claim jsonb; receipt jsonb;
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
 'lines',jsonb_build_array(jsonb_build_object('line_id','1','ecommerce_id',ec,'erp_item_code','ERP-066','quantity',4)));
 PERFORM public.mp_commerce_ingest(packet);
 PERFORM public.mp_commerce_match_payment('{"provider":"woocommerce","site_key":"synthetic-shipping","external_order_id":"660","processor":"clover","verification":"verified_adapter","state":"captured","payment_id":"capture-066","currency":"USD","captured_amount":"12","refunded_amount":"0"}');
 PERFORM public.mp_commerce_link_erp('{"provider":"woocommerce","site_key":"synthetic-shipping","external_order_id":"660","erp_site":"synthetic","sales_order":"SO-066","sales_invoice":"SI-066","payment_entry":"PE-066"}');
 PERFORM public.mp_commerce_confirm_reservation('woocommerce','synthetic-shipping','660');
 SELECT available_quantity INTO before_stock FROM public.mp_commerce_inventory() WHERE ecommerce_id=ec;
 assignment:='{"provider":"woocommerce","site_key":"synthetic-shipping","external_order_id":"660","line_id":"1","method":"shipping","product_code":"PROD-SHIP-A","operator":"synthetic"}';
 ref1:=public.mp_commerce_assign_inventory(assignment)->>'reference';
 ref2:=public.mp_commerce_assign_inventory(assignment||'{"product_code":"PROD-SHIP-B"}')->>'reference';
 packet:='{"site_key":"synthetic-shipping","provider":"woocommerce","external_order_id":"660","operator":"synthetic","method":"shipping"}';
 b1:=(public.mp_shipping_action(packet||'{"action":"create","reference":"box-one"}')->>'id')::uuid;
 b2:=(public.mp_shipping_action(packet||'{"action":"create","reference":"box-two"}')->>'id')::uuid;
 IF (public.mp_shipping_action(packet||'{"action":"create","reference":"box-one"}')->>'id')::uuid<>b1 THEN RAISE EXCEPTION 'Create retry changed identity'; END IF;
 packet:=packet||jsonb_build_object('id',b1);
 PERFORM public.mp_shipping_action(packet||jsonb_build_object('action','units','references',jsonb_build_array(ref1)));
 BEGIN
  PERFORM public.mp_shipping_action(packet||jsonb_build_object('action','units','id',b2,'references',jsonb_build_array(ref1)));
  RAISE EXCEPTION 'Expected duplicate box membership refusal';
 EXCEPTION WHEN unique_violation THEN NULL; END;
 PERFORM public.mp_shipping_action(packet||jsonb_build_object('action','units','id',b2,'references',jsonb_build_array(ref2)));
 packet:=packet||'{"details":{"weight_oz":20,"length":9,"width":6,"height":3,"service":"USPS_GROUND_ADVANTAGE","checkout_charge":"5.00","checkout_service":"Priority Mail","address_source":"synthetic","mailing_date":"2026-12-01","to_address":{"firstName":"Synthetic","lastName":"Recipient","streetAddress":"45 L St SW","city":"Washington","state":"DC","ZIPCode":"20024"}}}';
 PERFORM public.mp_shipping_action(packet||'{"action":"prepare"}');
 PERFORM public.mp_shipping_action(packet||jsonb_build_object('action','prepare','id',b2));
 PERFORM public.mp_shipping_action(packet||'{"action":"quote"}');
 claim:=public.mp_shipping_worker('{"action":"next"}');
 IF claim->>'id'<>b1::text THEN RAISE EXCEPTION 'Quote claim missing'; END IF;
 v:=(claim->>'version')::int;
 PERFORM public.mp_shipping_worker(jsonb_build_object('action','quote','id',b1,'version',v,'quote','{"id":"q1","amount":"7.50","service":"USPS_GROUND_ADVANTAGE","payload":{}}'::jsonb));
 BEGIN
  PERFORM public.mp_shipping_action(packet||'{"action":"approve","quote_id":"q1","amount":"5.00","service":"USPS_GROUND_ADVANTAGE","reviewed_rate_difference":true}');
  RAISE EXCEPTION 'Expected quote amount refusal';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'Review fresh quote%' THEN RAISE; END IF; END;
 PERFORM public.mp_shipping_action(packet||'{"action":"approve","quote_id":"q1","amount":"7.50","service":"USPS_GROUND_ADVANTAGE","reviewed_rate_difference":true}');
 claim:=public.mp_shipping_worker('{"action":"next"}');
 IF claim->>'postage'<>'approved' THEN RAISE EXCEPTION 'Purchase claim missing'; END IF;
 IF public.mp_shipping_worker('{"action":"next"}')<>'{}'::jsonb THEN RAISE EXCEPTION 'Concurrent worker could repurchase'; END IF;
 PERFORM public.mp_shipping_worker(jsonb_build_object('action','error','id',b1,'error','Synthetic timeout'));
 IF public.mp_shipping_worker('{"action":"next"}')<>'{}'::jsonb THEN RAISE EXCEPTION 'Uncertain purchase retried'; END IF;
 receipt:=jsonb_build_object('action','purchased','id',b1,'purchase_id',claim->>'purchase_id','tracking','SYNTHETIC-TRACK-1','carrier_reference','synthetic-receipt','amount','7.50','pdf_base64',encode(convert_to('%PDF-synthetic-test-only','UTF8'),'base64'));
 PERFORM public.mp_shipping_worker(receipt);
 PERFORM public.mp_shipping_worker(receipt);
 PERFORM public.mp_shipping_action(packet||'{"action":"print"}');
 claim:=public.mp_shipping_print('{"action":"claim","daemon":"synthetic-printer"}');
 IF claim->>'queue_id' IS NULL THEN RAISE EXCEPTION 'Shipping print claim missing'; END IF;
 IF public.mp_shipping_print('{"action":"claim","daemon":"other-printer"}')<>'{}'::jsonb THEN RAISE EXCEPTION 'Print double claimed'; END IF;
 PERFORM public.mp_shipping_print(claim||'{"action":"result","daemon":"synthetic-printer","result":"failed","error":"synthetic printer failure"}');
 PERFORM public.mp_shipping_action(packet||'{"action":"reprint","reason":"Printer repaired; original not printed"}');
 claim:=public.mp_shipping_print('{"action":"claim","daemon":"synthetic-printer"}');
 PERFORM public.mp_shipping_print(claim||'{"action":"result","daemon":"synthetic-printer","result":"submitted"}');
 BEGIN
  PERFORM public.mp_shipping_action(packet||'{"action":"handover","reason":"Synthetic drop-off"}');
  RAISE EXCEPTION 'Expected physical print confirmation refusal';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'Ready package%' THEN RAISE; END IF; END;
 PERFORM public.mp_shipping_action(packet||'{"action":"confirm_print"}');
 IF EXISTS(SELECT 1 FROM public.mp_commerce_shipment_delivery WHERE site_key='synthetic-shipping') THEN RAISE EXCEPTION 'Printing dispatched inventory'; END IF;
 PERFORM public.mp_shipping_action(packet||'{"action":"handover","reason":"Synthetic drop-off"}');
 PERFORM public.mp_shipping_action(packet||'{"action":"handover","reason":"Synthetic repeat"}');
 PERFORM public.mp_shipping_action(packet||'{"action":"delivered","reason":"Synthetic delivery proof"}');
 IF (SELECT count(*) FROM public.mp_commerce_shipment_delivery WHERE site_key='synthetic-shipping')<>2 THEN RAISE EXCEPTION 'Partial handover receipt count wrong'; END IF;
 IF (SELECT count(*) FROM public.mp_shipping_cost_events WHERE box_id=b1)<>1 THEN RAISE EXCEPTION 'Print retry duplicated postage'; END IF;
 PERFORM public.mp_shipping_action(packet||jsonb_build_object('id',b2,'action','manual','carrier','USPS','tracking','SYNTHETIC-MANUAL','amount','8.00','purchase_reference','website-receipt'));
 IF (SELECT fulfilled FROM public.mp_commerce_orders WHERE site_key='synthetic-shipping') THEN RAISE EXCEPTION 'Outstanding inventory completed prematurely'; END IF;
 SELECT available_quantity INTO after_stock FROM public.mp_commerce_inventory() WHERE ecommerce_id=ec;
 IF before_stock<>after_stock THEN RAISE EXCEPTION 'Shipping decremented inventory again'; END IF;
 -- Local delivery and collection use the same assignments, without carrier auth/postage.
 FOR receipt IN SELECT value FROM jsonb_array_elements('[{"method":"local_delivery","product_code":"PROD-SHIP-C","reference":"local-box"},{"method":"pickup","product_code":"PROD-SHIP-D","reference":"pickup-box"}]'::jsonb) LOOP
  ref1:=public.mp_commerce_assign_inventory(assignment||receipt)->>'reference';
  claim:=public.mp_shipping_action(packet||receipt||'{"action":"create"}');
  PERFORM public.mp_shipping_action(packet||jsonb_build_object('id',claim->>'id','action','units','references',jsonb_build_array(ref1)));
  PERFORM public.mp_shipping_action(packet||jsonb_build_object('id',claim->>'id','action','prepare','details',packet->'details'));
  PERFORM public.mp_shipping_action(packet||jsonb_build_object('id',claim->>'id','action','handover','reason','Synthetic local handover'));
  PERFORM public.mp_shipping_action(packet||jsonb_build_object('id',claim->>'id','action','delivered','reason','Synthetic collection/delivery confirmed'));
 END LOOP;
 -- Carrier cancellation is independent of pickup/print; refund proof is separate.
 claim:=public.mp_shipping_action(packet||'{"action":"create","reference":"cancel-unused"}');
 UPDATE public.mp_shipping_boxes SET postage='purchased',postage_amount=7.50,carrier='USPS',preparation='ready' WHERE id=(claim->>'id')::uuid;
 PERFORM public.mp_shipping_action(packet||jsonb_build_object('id',claim->>'id','action','cancel','reason','Synthetic unused label'));
 receipt:=public.mp_shipping_worker('{"action":"next"}');
 IF receipt->>'postage'<>'cancel_requested' THEN RAISE EXCEPTION 'Cancellation was not independent'; END IF;
 PERFORM public.mp_shipping_worker(jsonb_build_object('id',claim->>'id','action','cancelled','status','CANCELED'));
 PERFORM public.mp_shipping_worker(jsonb_build_object('id',claim->>'id','action','refund_confirmed','amount','7.50','carrier_reference','SYNTHETIC-REFUND'));
 PERFORM public.mp_shipping_worker(jsonb_build_object('id',claim->>'id','action','refund_confirmed','amount','7.50','carrier_reference','SYNTHETIC-REFUND'));
 IF (SELECT count(*) FROM public.mp_shipping_cost_events WHERE box_id=(claim->>'id')::uuid AND kind='refund')<>1 THEN RAISE EXCEPTION 'Refund replay duplicated cost'; END IF;
 IF (SELECT count(*) FROM public.mp_shipping_audit WHERE box_id=b1)<10 THEN RAISE EXCEPTION 'Audit history missing'; END IF;
 IF public.mp_shipping_list('{"site_key":"synthetic-shipping","external_order_id":"660"}')::text LIKE '%pdf_base64%' THEN RAISE EXCEPTION 'Operator response leaked label bytes'; END IF;
 IF has_function_privilege('public','public.mp_shipping_worker(jsonb)','EXECUTE') THEN RAISE EXCEPTION 'Public carrier mutation access'; END IF;
END $$;
ROLLBACK;
