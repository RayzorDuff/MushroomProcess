\set ON_ERROR_STOP on
BEGIN;
DO $$
DECLARE wrong_item bigint;item bigint;loc bigint;shipped bigint;ec bigint;p1 bigint;p2 bigint;lot bigint;
 packet jsonb;assignment jsonb;result jsonb;before_qty bigint;after_qty bigint;code text;
BEGIN
 INSERT INTO items(item_id,name,category,active) VALUES('ASSIGN-064','Synthetic assignment','grain',true) RETURNING nocopk INTO item;
 INSERT INTO locations(name,active,type) VALUES('Assignment storage',true,'Storage') RETURNING nocopk INTO loc;
 INSERT INTO locations(name,active,type) VALUES('Shipped',true,'Terminal') RETURNING nocopk INTO shipped;
 INSERT INTO products(product_id,item_id,storage_location_id,use_by) VALUES('PROD-ASSIGN-A',item,loc,CURRENT_DATE+10) RETURNING nocopk INTO p1;
 INSERT INTO products(product_id,item_id,storage_location_id,use_by) VALUES('PROD-ASSIGN-B',item,loc,CURRENT_DATE+10) RETURNING nocopk INTO p2;
 INSERT INTO lots(lot_id,item_id,location_id,status,use_by) VALUES('LOT-ASSIGN-A',item,loc,'Sterilized',CURRENT_DATE+10) RETURNING nocopk INTO lot;
 INSERT INTO ecommerce(name,item_id,provider,site_key,external_sku,erp_item_code,sync_enabled,status)
 VALUES('Assignment',item,'woocommerce','assign-064','SKU-064','ERP-064',true,'Sterilized') RETURNING nocopk INTO ec;
 packet:=jsonb_build_object('schema_version',1,'provider','woocommerce','site_key','assign-064','external_order_id','640',
 'event_id','assignment-new','revision',1,'status','processing','currency','USD','total','12','refunds','[]'::jsonb,
 'payment_processor','clover','processor_payment_id','capture-064',
 'lines',jsonb_build_array(jsonb_build_object('line_id','1','ecommerce_id',ec,'erp_item_code','ERP-064','quantity',2)));
 PERFORM mp_commerce_ingest(packet);
 assignment:='{"provider":"woocommerce","site_key":"assign-064","external_order_id":"640","line_id":"1","method":"shipping","product_code":"PROD-ASSIGN-A","operator":"synthetic"}';
 BEGIN
  PERFORM mp_commerce_assign_inventory(assignment);RAISE EXCEPTION 'Expected unpaid refusal';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'Confirmed%' THEN RAISE; END IF; END;
 PERFORM mp_commerce_match_payment('{"provider":"woocommerce","site_key":"assign-064","external_order_id":"640","processor":"clover","verification":"verified_adapter","state":"captured","payment_id":"capture-064","currency":"USD","captured_amount":"12","refunded_amount":"0"}');
 PERFORM mp_commerce_link_erp('{"provider":"woocommerce","site_key":"assign-064","external_order_id":"640","erp_site":"synthetic","sales_order":"SO-064","sales_invoice":"SI-064","payment_entry":"PE-064"}');
 PERFORM mp_commerce_confirm_reservation('woocommerce','assign-064','640');
 SELECT available_quantity INTO before_qty FROM mp_commerce_inventory() WHERE ecommerce_id=ec;
 INSERT INTO items(item_id,name,category,active) VALUES('ASSIGN-WRONG-064','Other item','grain',true) RETURNING nocopk INTO wrong_item;
 INSERT INTO products(product_id,item_id,storage_location_id,use_by) VALUES('PROD-ASSIGN-WRONG',wrong_item,loc,CURRENT_DATE+10);
 BEGIN
  PERFORM mp_commerce_assign_inventory(assignment||'{"product_code":"PROD-ASSIGN-WRONG"}');RAISE EXCEPTION 'Expected mismatch refusal';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'Product is unavailable%' THEN RAISE; END IF; END;
 result:=mp_commerce_assign_inventory(assignment);
 IF result->>'status'<>'assigned' OR mp_commerce_assign_inventory(assignment)->>'status'<>'duplicate' THEN RAISE EXCEPTION 'Assignment retry failed'; END IF;
 IF (SELECT storage_location_id FROM products WHERE nocopk=p1)<>shipped THEN RAISE EXCEPTION 'Product was not removed from stock'; END IF;
 IF (SELECT quantity FROM mp_commerce_reservations WHERE site_key='assign-064')<>1 THEN RAISE EXCEPTION 'Reservation not converted'; END IF;
 SELECT available_quantity INTO after_qty FROM mp_commerce_inventory() WHERE ecommerce_id=ec;
 IF after_qty<>before_qty THEN RAISE EXCEPTION 'Double deduction: before %, after %',before_qty,after_qty; END IF;
 IF EXISTS(SELECT 1 FROM mp_commerce_shipment_delivery WHERE site_key='assign-064') THEN RAISE EXCEPTION 'Assignment queued delivery'; END IF;
 BEGIN
  PERFORM mp_commerce_assign_inventory(assignment||'{"line_id":"2"}');RAISE EXCEPTION 'Expected identity refusal';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'Unit already assigned%' THEN RAISE; END IF; END;
 BEGIN
  PERFORM mp_commerce_assign_inventory(assignment||'{"allow_unlike":true}');RAISE EXCEPTION 'Expected override refusal';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'Reviewed Woo%' THEN RAISE; END IF; END;
 result:=mp_commerce_assignment_search(assignment||'{"query":"ASSIGN"}');
 IF EXISTS(SELECT 1 FROM jsonb_array_elements(result->'products') r WHERE r->>'product_code'='PROD-ASSIGN-A') THEN RAISE EXCEPTION 'Search returned assigned unit'; END IF;
 -- Whole Lot uses the same flow without tracking, even for a shipping method.
 PERFORM mp_commerce_assign_inventory(assignment||'{"product_code":"LOT-ASSIGN-A"}');
 IF (SELECT location_id FROM lots WHERE nocopk=lot)<>shipped OR (SELECT status FROM lots WHERE nocopk=lot)<>'Shipped' THEN RAISE EXCEPTION 'Lot not assigned'; END IF;
 IF EXISTS(SELECT 1 FROM mp_commerce_reservations WHERE site_key='assign-064') THEN RAISE EXCEPTION 'Reservation retained'; END IF;
 IF NOT (SELECT fulfilled AND inventory_committed FROM mp_commerce_orders WHERE site_key='assign-064') THEN RAISE EXCEPTION 'Assignment completion missing'; END IF;
 IF (SELECT count(*) FROM mp_commerce_inventory_assignments WHERE site_key='assign-064' AND handoff_at IS NULL)<>2 THEN RAISE EXCEPTION 'Handoff should be pending'; END IF;
 IF EXISTS(SELECT 1 FROM mp_commerce_shipment_delivery WHERE site_key='assign-064') THEN RAISE EXCEPTION 'Lot assignment queued delivery'; END IF;
 SELECT available_quantity INTO after_qty FROM mp_commerce_inventory() WHERE ecommerce_id=ec;
 IF after_qty<>before_qty THEN RAISE EXCEPTION 'Lot assignment double deducted'; END IF;
END $$;
ROLLBACK;
