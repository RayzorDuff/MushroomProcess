\set ON_ERROR_STOP on
BEGIN;
DO $$
DECLARE
 item bigint; loc bigint; terminal_count integer; ec bigint; ref1 text; ref2 text; b1 uuid; b2 uuid;
 packet jsonb; assignment jsonb; picked uuid; job jsonb;
 scope jsonb:='{"site_key":"synthetic-pickup","origin":"synthetic-only","operator":"synthetic"}';
 dates jsonb:='["2099-01-02","2099-01-03"]';
 selected jsonb; box_id uuid; service_name text; carrier_scope jsonb:='{"environment":"tem"}';
 box_claim jsonb; postage_receipt jsonb; box_packet jsonb; tracking_number text;
BEGIN
 INSERT INTO public.items(item_id,name,category,active) VALUES('SHIP-072','Synthetic shipping','grain',true) RETURNING nocopk INTO item;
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
 VALUES('Shipping',item,'woocommerce','synthetic-pickup','SKU-066','ERP-066',true,'Sterilized') RETURNING nocopk INTO ec;
 packet:=jsonb_build_object('schema_version',1,'provider','woocommerce','site_key','synthetic-pickup','external_order_id','660',
 'event_id','shipping-new','revision',1,'status','processing','currency','USD','total','12','refunds','[]'::jsonb,
 'payment_processor','clover','processor_payment_id','capture-066',
 'lines',jsonb_build_array(jsonb_build_object('line_id','1','name','Synthetic purchased grain','ecommerce_id',ec,'erp_item_code','ERP-066','quantity',4)));
 PERFORM public.mp_commerce_ingest(packet);
 PERFORM public.mp_commerce_match_payment('{"provider":"woocommerce","site_key":"synthetic-pickup","external_order_id":"660","processor":"clover","verification":"verified_adapter","state":"captured","payment_id":"capture-066","currency":"USD","captured_amount":"12","refunded_amount":"0"}');
 PERFORM public.mp_commerce_link_erp('{"provider":"woocommerce","site_key":"synthetic-pickup","external_order_id":"660","erp_site":"synthetic","sales_order":"SO-066","sales_invoice":"SI-066","payment_entry":"PE-066"}');
 PERFORM public.mp_commerce_confirm_reservation('woocommerce','synthetic-pickup','660');
 assignment:='{"provider":"woocommerce","site_key":"synthetic-pickup","external_order_id":"660","line_id":"1","method":"shipping","product_code":"PROD-SHIP-A","operator":"synthetic"}';
 ref1:=public.mp_commerce_assign_inventory(assignment)->>'reference';
 ref2:=public.mp_commerce_assign_inventory(assignment||'{"product_code":"PROD-SHIP-B"}')->>'reference';
 packet:='{"site_key":"synthetic-pickup","provider":"woocommerce","external_order_id":"660","operator":"synthetic","method":"shipping"}';
 b1:=(public.mp_shipping_action(packet||jsonb_build_object('action','create','reference','ops-box',
       'references',jsonb_build_array(ref1)))->>'id')::uuid;
 b2:=(public.mp_shipping_action(packet||jsonb_build_object('action','create','reference','pickup-box-two',
       'references',jsonb_build_array(ref2)))->>'id')::uuid;
 INSERT INTO public.mp_shipping_carrier_config(singleton,enabled,environment,production_box_id,heartbeat_at)
 VALUES(true,true,'tem',NULL,NULL) ON CONFLICT(singleton) DO UPDATE
 SET enabled=true,environment='tem',production_box_id=NULL,heartbeat_at=NULL;
 PERFORM public.mp_shipping_worker(carrier_scope||'{"action":"heartbeat"}');
 FOREACH box_id IN ARRAY ARRAY[b1,b2] LOOP
  service_name:=CASE WHEN box_id=b1 THEN 'USPS_GROUND_ADVANTAGE' ELSE 'PRIORITY_MAIL' END;
  UPDATE public.mp_shipping_boxes SET preparation='ready',service=service_name,quote_requested=true,
   details=CASE WHEN box_id=b1 THEN '{"weight_oz":16.5}'::jsonb ELSE '{"weight_oz":16}'::jsonb END
   WHERE id=box_id;
  box_claim:=public.mp_shipping_worker(carrier_scope||'{"action":"next"}');
  IF box_claim->>'id' IS DISTINCT FROM box_id::text THEN RAISE EXCEPTION 'Wrong box quote claimed'; END IF;
  box_packet:=carrier_scope||jsonb_build_object('id',box_id,'purchase_id',box_claim->'purchase_id',
    'quote_claim_id',box_claim->'quote_claim_id');
  PERFORM public.mp_shipping_worker(box_packet||jsonb_build_object('action','quote','version',box_claim->'version',
    'quote',jsonb_build_object('id','tem-test','amount','7.50','service',service_name,'payload','{}'::jsonb)));
  PERFORM public.mp_shipping_action(packet||jsonb_build_object('id',box_id,'action','approve','quote_id','tem-test',
    'amount','7.50','service',service_name,'reviewed_rate_difference',true));
  PERFORM public.mp_shipping_worker(carrier_scope||'{"action":"next"}');
  tracking_number:='synthetic-'||box_id::text;
  postage_receipt:=box_packet||jsonb_build_object('action','purchased','tracking',tracking_number,
    'carrier_reference',tracking_number,'amount','7.50','pdf_base64',
    (SELECT encode(public.mp_shipping_internal_pdf(b,'test'),'base64') FROM public.mp_shipping_boxes b WHERE b.id=box_id),
    'carrier_receipt',jsonb_build_object('trackingNumber',tracking_number,'postage',7.50));
  PERFORM public.mp_shipping_worker(postage_receipt);
  PERFORM public.mp_shipping_action(packet||jsonb_build_object('id',box_id,'action','print'));
  box_claim:=public.mp_shipping_print('{"action":"claim","daemon":"synthetic-jadens"}');
  PERFORM public.mp_shipping_print(box_claim||'{"action":"result","daemon":"synthetic-jadens","result":"submitted"}');
  PERFORM public.mp_shipping_action(packet||jsonb_build_object('id',box_id,'action','confirm_print'));
 END LOOP;
 PERFORM public.mp_pickup_worker(scope||'{"action":"heartbeat"}');
 PERFORM public.mp_pickup_worker(scope||'{"action":"eligibility","address":{"streetAddress":"1 Example St"}}');
 PERFORM public.mp_pickup_worker(scope||jsonb_build_object('action','next','dates',dates));
 selected:=scope||jsonb_build_object('action','schedule','date','2099-01-02','boxes',jsonb_build_array(b1,b2,b1));
 UPDATE public.mp_shipping_boxes SET print_state='submitted' WHERE id=b2;
 BEGIN
  PERFORM public.mp_pickup_operator(selected);
  RAISE data_exception USING MESSAGE='Unconfirmed print admitted';
 EXCEPTION WHEN raise_exception THEN
  IF SQLERRM NOT LIKE '%physical print confirmation%' THEN RAISE; END IF;
 END;
 UPDATE public.mp_shipping_boxes SET print_state='confirmed' WHERE id=b2;
 picked:=(public.mp_pickup_operator(selected)->>'id')::uuid;
 IF NOT (public.mp_pickup_operator(selected)->>'duplicate')::boolean THEN RAISE EXCEPTION 'Schedule replay duplicated'; END IF;
 BEGIN
  PERFORM public.mp_pickup_operator(selected||jsonb_build_object('boxes',jsonb_build_array(b1)));
  RAISE data_exception USING MESSAGE='Overlapping pickup admitted';
 EXCEPTION WHEN raise_exception THEN
  IF SQLERRM NOT LIKE '%active pickup%' THEN RAISE; END IF;
 END;
 job:=public.mp_pickup_worker(scope||jsonb_build_object('action','next','dates',dates));
 IF (job->>'weight_lb')::numeric<>3 OR jsonb_array_length(job->'packages')<>2 OR job->>'id'<>picked::text
   OR public.mp_pickup_worker(scope||jsonb_build_object('action','next','dates',dates)) IS NOT NULL
 THEN RAISE EXCEPTION 'Grouped data or durable claim failed'; END IF;
 PERFORM public.mp_pickup_worker('{"action":"finish","status":"uncertain"}'||jsonb_build_object('id',picked,'claim',job->'claim'));
 IF public.mp_pickup_worker(scope||jsonb_build_object('action','next','dates',dates)) IS NOT NULL
 THEN RAISE EXCEPTION 'Ambiguous request automatically replayed'; END IF;
 PERFORM public.mp_pickup_operator(scope||'{"action":"inquire","confirmation":"TEM-123","reason":"TEM confirmation recovered"}'||
  jsonb_build_object('id',picked));
 job:=public.mp_pickup_worker(scope||jsonb_build_object('action','next','dates',dates));
 PERFORM public.mp_pickup_worker('{"action":"finish","status":"scheduled","confirmation":"TEM-123",
  "confirmed_date":"2099-01-02","counts":{"USPS_GROUND_ADVANTAGE":1,"PRIORITY_MAIL":1}}'||
  jsonb_build_object('id',picked,'claim',job->'claim'));
 PERFORM public.mp_pickup_operator(scope||'{"action":"reschedule","date":"2099-01-03","next_available":true}'||
  jsonb_build_object('id',picked));
 job:=public.mp_pickup_worker(scope||jsonb_build_object('action','next','dates',dates));
 PERFORM public.mp_pickup_worker('{"action":"finish","status":"scheduled","confirmation":"TEM-123",
  "confirmed_date":"2099-01-04","counts":{"USPS_GROUND_ADVANTAGE":1,"PRIORITY_MAIL":1}}'||
  jsonb_build_object('id',picked,'claim',job->'claim'));
 IF NOT EXISTS(SELECT FROM public.mp_carrier_pickups WHERE id=picked AND status='scheduled'
   AND requested_date='2099-01-03' AND confirmed_date='2099-01-04') THEN RAISE EXCEPTION 'Reschedule date lost'; END IF;
 PERFORM public.mp_pickup_operator(scope||'{"action":"cancel"}'||jsonb_build_object('id',picked));
 job:=public.mp_pickup_worker(scope||jsonb_build_object('action','next','dates',dates));
 PERFORM public.mp_pickup_worker('{"action":"finish","status":"cancelled"}'||jsonb_build_object('id',picked,'claim',job->'claim'));
 IF EXISTS(SELECT FROM public.mp_carrier_pickup_boxes WHERE pickup_id=picked AND active)
    OR (SELECT count(*) FROM public.mp_carrier_pickup_boxes WHERE pickup_id=picked)<>2
    OR (SELECT count(*) FROM public.mp_carrier_pickup_audit WHERE pickup_id=picked)<10 THEN
  RAISE EXCEPTION 'Cancellation failed to release boxes or preserve history';
 END IF;
 IF EXISTS(SELECT FROM public.mp_shipping_boxes WHERE id IN (b1,b2) AND
  (handover_at IS NOT NULL OR delivered_at IS NOT NULL OR postage<>'purchased')) OR
  EXISTS(SELECT FROM public.mp_commerce_shipment_delivery WHERE site_key='synthetic-pickup') OR
  (SELECT count(*) FROM public.mp_shipping_cost_events c WHERE c.box_id IN (b1,b2) AND kind='postage')<>2 OR
  EXISTS(SELECT FROM public.mp_shipping_actual_cost_events c WHERE c.box_id IN (b1,b2)) THEN
  RAISE EXCEPTION 'Pickup altered dispatch, postage or completion';
 END IF;
 BEGIN
  PERFORM public.mp_shipping_action(packet||jsonb_build_object('action','handover','id',b1,'reason','synthetic'));
  RAISE data_exception USING MESSAGE='TEM handover admitted';
 EXCEPTION WHEN raise_exception THEN
  IF SQLERRM NOT LIKE '%Production postage or evidenced manual postage required%' THEN RAISE; END IF;
 END;
END;
$$;
ROLLBACK;
