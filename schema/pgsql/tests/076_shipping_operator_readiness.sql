\set ON_ERROR_STOP on
BEGIN;
DO $$
DECLARE
 item bigint; loc bigint; mapping bigint; first_box uuid; second_box uuid; final_box uuid;
 unit_a text; unit_b text; unit_c text; claim jsonb; response jsonb; displayed jsonb;
 scope jsonb := '{"provider":"woocommerce","site_key":"synthetic-076","external_order_id":"760","operator":"synthetic","method":"shipping"}';
 worker jsonb := '{"environment":"production"}';
 details jsonb := '{"pounds":1,"ounces":4.25,"weight_oz":20.25,"length":9,"width":6.25,"height":3,
  "service":"USPS_GROUND_ADVANTAGE","checkout_charge":"5.00","checkout_service":"Woo standard",
  "address_source":"synthetic","mailing_date":"2026-12-15","to_address":{"firstName":"Synthetic","lastName":"Recipient",
  "streetAddress":"100 Example Street","secondaryAddress":"","city":"Example","state":"CO","ZIPCode":"01234-0056"}}';
BEGIN
 INSERT INTO public.items(item_id,name,category,active) VALUES('SHIP-076','Synthetic shipping','grain',true) RETURNING nocopk INTO item;
 INSERT INTO public.locations(name,active,type) VALUES('Synthetic 076 storage',true,'Storage') RETURNING nocopk INTO loc;
 IF NOT EXISTS (SELECT FROM public.locations WHERE active AND regexp_replace(lower(name),'[^a-z0-9]','','g')='shipped') THEN
  INSERT INTO public.locations(name,active,type) VALUES('Shipped',true,'Terminal');
 END IF;
 INSERT INTO public.products(product_id,item_id,storage_location_id,use_by)
 SELECT 'PROD-OPS076-'||suffix,item,loc,CURRENT_DATE+10 FROM unnest(ARRAY['A','B','C']) suffix;
 INSERT INTO public.ecommerce(name,item_id,provider,site_key,external_sku,erp_item_code,sync_enabled,status)
 VALUES('Shipping',item,'woocommerce','synthetic-076','SKU-076','ERP-076',true,'Sterilized') RETURNING nocopk INTO mapping;
 PERFORM public.mp_commerce_ingest(scope||jsonb_build_object(
  'schema_version',1,'event_id','new-076','revision',1,'status','processing','currency','USD','total','12',
  'refunds','[]'::jsonb,'payment_processor','clover','processor_payment_id','capture-076',
  'lines',jsonb_build_array(jsonb_build_object('line_id','1','name','Synthetic grain','ecommerce_id',mapping,
    'erp_item_code','ERP-076','quantity',3))));
 PERFORM public.mp_commerce_match_payment(scope||'{"processor":"clover","verification":"verified_adapter","state":"captured",
  "payment_id":"capture-076","currency":"USD","captured_amount":"12","refunded_amount":"0"}');
 PERFORM public.mp_commerce_link_erp(scope||'{"erp_site":"synthetic","sales_order":"SO-076","sales_invoice":"SI-076","payment_entry":"PE-076"}');
 PERFORM public.mp_commerce_confirm_reservation('woocommerce','synthetic-076','760');

 unit_a := public.mp_commerce_assign_inventory(scope||'{"line_id":"1","product_code":"PROD-OPS076-A"}')->>'reference';
 unit_b := public.mp_commerce_assign_inventory(scope||'{"line_id":"1","product_code":"PROD-OPS076-B"}')->>'reference';
 first_box := (public.mp_shipping_action(scope||jsonb_build_object('action','create','reference','partial-one',
  'references',jsonb_build_array(unit_a)))->>'id')::uuid;
 PERFORM public.mp_shipping_action(scope||jsonb_build_object('action','add_units','id',first_box,'references',jsonb_build_array(unit_b)));
 unit_c := public.mp_commerce_assign_inventory(scope||'{"line_id":"1","product_code":"PROD-OPS076-C"}')->>'reference';
 second_box := (public.mp_shipping_action(scope||jsonb_build_object('action','create','reference','partial-two',
  'references',jsonb_build_array(unit_c)))->>'id')::uuid;
 response := public.mp_shipping_list(scope);
 IF (SELECT jsonb_array_length(b->'units') FROM jsonb_array_elements(response->'boxes') b WHERE b->>'id'=first_box::text) IS DISTINCT FROM 2
   OR (SELECT jsonb_array_length(b->'units') FROM jsonb_array_elements(response->'boxes') b WHERE b->>'id'=second_box::text) IS DISTINCT FROM 1 THEN
  RAISE EXCEPTION 'Partial boxes were not listed with their own assigned units';
 END IF;
 PERFORM public.mp_shipping_action(scope||jsonb_build_object('action','release_box','id',first_box,'reason','Synthetic repack'));
 PERFORM public.mp_shipping_action(scope||jsonb_build_object('action','release_box','id',second_box,'reason','Synthetic repack'));
 final_box := (public.mp_shipping_action(scope||jsonb_build_object('action','create','reference','consolidated',
  'references',jsonb_build_array(unit_a,unit_b,unit_c)))->>'id')::uuid;
 PERFORM public.mp_shipping_action(scope||jsonb_build_object('action','prepare','id',final_box,'details',details,'contract','shipping-operations'));
 response := public.mp_shipping_list(scope);
 SELECT b INTO displayed FROM jsonb_array_elements(response->'boxes') b WHERE b->>'id'=final_box::text;
 IF jsonb_array_length(displayed->'units') IS DISTINCT FROM 3 OR displayed->'details' IS DISTINCT FROM details
   OR displayed->>'carrier_artifact' IS DISTINCT FROM 'false' OR displayed->>'print_pending' IS DISTINCT FROM 'false' THEN
  RAISE EXCEPTION 'Consolidated box lost saved package details or label status';
 END IF;

 INSERT INTO public.mp_shipping_carrier_config(singleton,enabled,environment,production_box_id,heartbeat_at)
 VALUES(true,false,'production',final_box,NULL)
 ON CONFLICT(singleton) DO UPDATE SET enabled=false,environment='production',production_box_id=final_box,heartbeat_at=NULL;
 response := public.mp_shipping_list(scope);
 IF response#>>'{carrier_readiness,configured}' IS DISTINCT FROM 'false'
   OR response->>'carrier_enabled' IS DISTINCT FROM 'false' THEN RAISE EXCEPTION 'Disabled capability was marked ready'; END IF;
 UPDATE public.mp_shipping_carrier_config SET enabled=true,heartbeat_at=now()-interval '4 minutes';
 response := public.mp_shipping_list(scope);
 IF response#>>'{carrier_readiness,configured}' IS DISTINCT FROM 'true'
   OR response->>'carrier_enabled' IS DISTINCT FROM 'false' THEN RAISE EXCEPTION 'Stale worker was marked ready'; END IF;
 PERFORM public.mp_shipping_worker(worker||'{"action":"heartbeat"}');
 response := public.mp_shipping_list(scope);
 IF response->>'carrier_enabled' IS DISTINCT FROM 'true'
   OR (SELECT b->>'carrier_scope_allowed' FROM jsonb_array_elements(response->'boxes') b WHERE b->>'id'=first_box::text) IS DISTINCT FROM 'false'
   OR (SELECT b->>'carrier_scope_allowed' FROM jsonb_array_elements(response->'boxes') b WHERE b->>'id'=final_box::text) IS DISTINCT FROM 'true'
   OR response::text ~ 'production_box_id|quote_claim_id|carrier_receipt|label_pdf' THEN
  RAISE EXCEPTION 'Readiness scope mismatch or private fields exposed';
 END IF;

 scope := scope||jsonb_build_object('id',final_box);
 PERFORM public.mp_shipping_action(scope||'{"action":"quote"}');
 SELECT b INTO displayed FROM jsonb_array_elements(public.mp_shipping_list(scope)->'boxes') b WHERE b->>'id'=final_box::text;
 IF displayed->>'quote_requested' IS DISTINCT FROM 'true' OR displayed->>'quote_processing' IS DISTINCT FROM 'false' THEN
  RAISE EXCEPTION 'Queued quote status missing';
 END IF;
 claim := public.mp_shipping_worker(worker||'{"action":"next"}');
 SELECT b INTO displayed FROM jsonb_array_elements(public.mp_shipping_list(scope)->'boxes') b WHERE b->>'id'=final_box::text;
 IF displayed->>'quote_requested' IS DISTINCT FROM 'false' OR displayed->>'quote_processing' IS DISTINCT FROM 'true' THEN
  RAISE EXCEPTION 'Claimed quote status missing';
 END IF;
 PERFORM public.mp_shipping_action(scope||jsonb_build_object('action','prepare','details',details,'contract','shipping-operations'));
 SELECT b INTO displayed FROM jsonb_array_elements(public.mp_shipping_list(scope)->'boxes') b WHERE b->>'id'=final_box::text;
 IF displayed->>'quote_processing' IS DISTINCT FROM 'false' OR displayed->>'quote_requested' IS DISTINCT FROM 'false'
   OR (SELECT quote_claim_id FROM public.mp_shipping_boxes WHERE id=final_box) IS NOT NULL THEN
  RAISE EXCEPTION 'Saving failed to clear stale quote work';
 END IF;
 BEGIN
  PERFORM public.mp_shipping_worker(worker||claim||'{"action":"quote","quote":{"id":"old","amount":"7.50","service":"USPS_GROUND_ADVANTAGE"}}');
  RAISE data_exception USING MESSAGE='Late quote replaced edited package';
 EXCEPTION WHEN raise_exception THEN
  IF SQLERRM <> 'Stale quote' THEN RAISE; END IF;
 END;
END $$;
ROLLBACK;
