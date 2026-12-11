\set ON_ERROR_STOP on
BEGIN;
DO $$
DECLARE
 item bigint; loc bigint; ec bigint; packet jsonb; proof jsonb;
 assignment jsonb; available_before bigint; available_after bigint;
BEGIN
 INSERT INTO items(item_id,name,category,active)
 VALUES ('FREE-071','Synthetic free order','grain',true) RETURNING nocopk INTO item;
 INSERT INTO locations(name,active,type) VALUES ('Free order storage',true,'Storage') RETURNING nocopk INTO loc;
 IF NOT EXISTS(SELECT 1 FROM public.locations WHERE active AND regexp_replace(lower(name),'[^a-z0-9]','','g')='shipped') THEN
  INSERT INTO public.locations(name,active,type) VALUES ('Shipped',true,'Terminal');
 END IF;
 INSERT INTO products(product_id,item_id,storage_location_id,use_by) VALUES
 ('PROD-FREE-071-A',item,loc,current_date+10),('PROD-FREE-071-B',item,loc,current_date+10);
 INSERT INTO ecommerce(name,item_id,provider,site_key,external_sku,erp_item_code,sync_enabled,status)
 VALUES('Free order',item,'woocommerce','free-071','SKU-071','ERP-071',true,'Sterilized')
 RETURNING nocopk INTO ec;
 packet := jsonb_build_object('schema_version',1,'provider','woocommerce','site_key','free-071',
   'external_order_id','710','event_id','free-open','revision',1,'status','processing','currency','USD',
   'total','0.00','refunds','[]'::jsonb,'payment_processor','no_payment_required',
   'commercial_sha256',repeat('a',64),
   'lines',jsonb_build_array(jsonb_build_object('line_id','1','ecommerce_id',ec,'erp_item_code','ERP-071','quantity',2)));
 proof := jsonb_build_object('provider','woocommerce','site_key','free-071','external_order_id','710','revision',1,
   'erp_site','synthetic','sales_order','SO-071','sales_invoice','SI-071','erp_receipt','ERP-RECEIPT-071',
   'classification','verified_no_payment_required','commercial_sha256',repeat('a',64),
   'treatment','owner_distribution','review_reference','SYNTHETIC-REVIEW');
 PERFORM mp_commerce_ingest(packet);
 IF mp_commerce_ingest(packet)<>'duplicate' THEN RAISE EXCEPTION 'Duplicate checkout was not deduplicated'; END IF;
 PERFORM mp_commerce_link_erp(proof-'sales_invoice');
 assignment := '{"provider":"woocommerce","site_key":"free-071","external_order_id":"710","line_id":"1",
    "method":"shipping","product_code":"PROD-FREE-071-A","operator":"synthetic"}';
 BEGIN
  PERFORM mp_commerce_assign_inventory(assignment);
  RAISE EXCEPTION 'Unexpected assignment before accounting approval';
 EXCEPTION WHEN raise_exception THEN
  IF SQLERRM NOT LIKE 'Confirmed%' THEN RAISE; END IF;
 END;
 BEGIN
  PERFORM mp_commerce_confirm_zero_balance(proof || jsonb_build_object('commercial_sha256',repeat('b',64)));
  RAISE EXCEPTION 'Unexpected approval with commercial mismatch';
 EXCEPTION WHEN raise_exception THEN
  IF SQLERRM NOT LIKE 'Current active%' THEN RAISE; END IF;
 END;
 PERFORM mp_commerce_confirm_zero_balance(proof);
 PERFORM mp_commerce_confirm_zero_balance(proof);
 IF (SELECT count(*) FROM mp_commerce_zero_balance_receipts WHERE site_key='free-071')<>1
    OR EXISTS (SELECT 1 FROM mp_commerce_payment_matches WHERE site_key='free-071')
    OR NOT EXISTS (SELECT 1 FROM mp_commerce_erp_links WHERE site_key='free-071'
                   AND sales_invoice='SI-071' AND payment_entry IS NULL)
 THEN RAISE EXCEPTION 'Incorrect accounting evidence'; END IF;
 SELECT available_quantity INTO STRICT available_before FROM mp_commerce_inventory() WHERE ecommerce_id=ec;
 PERFORM mp_commerce_assign_inventory(assignment);
 IF mp_commerce_assign_inventory(assignment)->>'status'<>'duplicate' THEN RAISE EXCEPTION 'Assignment replay failed'; END IF;
 IF (SELECT quantity FROM mp_commerce_reservations WHERE site_key='free-071') IS DISTINCT FROM 1
    OR (SELECT fulfilled FROM mp_commerce_orders WHERE site_key='free-071')
 THEN RAISE EXCEPTION 'Partial assignment did not retain one outstanding unit'; END IF;
 SELECT available_quantity INTO STRICT available_after FROM mp_commerce_inventory() WHERE ecommerce_id=ec;
 IF available_after IS DISTINCT FROM available_before THEN RAISE EXCEPTION 'Inventory was deducted twice'; END IF;
 PERFORM mp_commerce_ingest(packet || '{"event_id":"free-cancel","revision":2,"status":"cancelled"}');
 IF EXISTS (SELECT 1 FROM mp_commerce_reservations WHERE site_key='free-071')
    OR (SELECT count(*) FROM mp_commerce_inventory_assignments WHERE site_key='free-071')<>1
 THEN RAISE EXCEPTION 'Cancellation lost assignment or kept remaining hold'; END IF;
 IF mp_commerce_ingest(packet || '{"event_id":"free-late","revision":0}')<>'stale' THEN
  RAISE EXCEPTION 'Older snapshot was not ignored';
 END IF;
 BEGIN
  PERFORM mp_commerce_confirm_zero_balance(proof);
  RAISE EXCEPTION 'Unexpected approval after cancellation';
 EXCEPTION WHEN raise_exception THEN
  IF SQLERRM NOT LIKE 'Current active%' THEN RAISE; END IF;
 END;
END $$;
ROLLBACK;
