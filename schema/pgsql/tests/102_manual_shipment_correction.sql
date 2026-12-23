\set ON_ERROR_STOP on
-- $0 manual postage, supported carriers only, and audited correction before and after handover.
BEGIN;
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
DO $$
DECLARE
 v_item bigint; v_loc bigint; v_ec bigint; refs text[]; ids uuid[]; i integer; r jsonb;
 base jsonb := '{"provider":"woocommerce","site_key":"danks.store","external_order_id":"992001","operator":"op@test"}';
 details jsonb := '{"pounds":0,"ounces":8,"weight_oz":8,"length":8,"width":6,"height":4,"service":"MANUAL",
   "mailing_date":"2026-12-14","checkout_charge":"0.00","checkout_service":"Free","address_source":"operator:test",
   "to_address":{"firstName":"Gift","lastName":"Recipient","streetAddress":"100 Main St","secondaryAddress":"","city":"Denver","state":"CO","ZIPCode":"80202"}}';
 fix jsonb; before_cost jsonb; before_erp timestamptz; b public.mp_shipping_boxes%ROWTYPE; stock integer;
BEGIN
 INSERT INTO public.items(item_id, name, category, active) VALUES ('CORR-102', 'Synthetic correction item', 'grain', true) RETURNING nocopk INTO v_item;
 INSERT INTO public.locations(name, active, type) VALUES ('CORR-LOC-102', true, 'Storage') RETURNING nocopk INTO v_loc;
 IF NOT EXISTS (SELECT FROM public.locations WHERE active AND regexp_replace(lower(name),'[^a-z0-9]','','g')='shipped') THEN
  INSERT INTO public.locations(name, active, type) VALUES ('Shipped', true, 'Terminal');
 END IF;
 INSERT INTO public.products(product_id, item_id, storage_location_id, package_size, use_by)
  SELECT 'PROD-CORR-' || n, v_item, v_loc, '1 lb', CURRENT_DATE + 30 FROM generate_series(1, 3) n;
 INSERT INTO public.ecommerce(name, item_id, provider, site_key, external_sku, erp_item_code, sync_enabled, status)
  VALUES ('Correction item', v_item, 'woocommerce', 'danks.store', 'SKU-102', 'ERP-102', true, 'Sterilized') RETURNING nocopk INTO v_ec;
 PERFORM public.mp_commerce_ingest(base || jsonb_build_object('schema_version',1,'event_id','ev-102','revision',1,'status','processing',
  'currency','USD','total','25','refunds','[]'::jsonb,'payment_processor','clover','processor_payment_id','cap-102',
  'lines',jsonb_build_array(jsonb_build_object('line_id','1','name','Correction item','ecommerce_id',v_ec,'erp_item_code','ERP-102','quantity',3))));
 PERFORM public.mp_commerce_match_payment(base || '{"processor":"clover","verification":"verified_adapter","state":"captured","payment_id":"cap-102","currency":"USD","captured_amount":"25","refunded_amount":"0"}');
 PERFORM public.mp_commerce_link_erp(base || '{"erp_site":"synthetic","sales_order":"SO-102","sales_invoice":"SI-102","payment_entry":"PE-102"}');
 PERFORM public.mp_commerce_confirm_reservation('woocommerce', 'danks.store', '992001');
 FOR i IN 1..3 LOOP
  refs[i] := public.mp_commerce_assign_inventory(base || jsonb_build_object('method','shipping','line_id','1','product_code','PROD-CORR-' || i))->>'reference';
  ids[i] := (public.mp_shipping_action(base || jsonb_build_object('action','create','method','shipping','reference','CORR-BOX-' || i,'references',jsonb_build_array(refs[i])))->>'id')::uuid;
  PERFORM public.mp_shipping_action(base || jsonb_build_object('action','prepare','id',ids[i],'details',details));
 END LOOP;
 base := base - 'provider' - 'external_order_id';

 -- Unsupported or malformed entries are refused at entry, before anything is saved.
 FOR r IN SELECT * FROM (VALUES ('{"carrier":"Local courier","tracking":"ABC1234567890"}'::jsonb), ('{"carrier":"USPS","tracking":"SHORT"}'),
   ('{"carrier":"UPS","tracking":"9400100000000000000102"}'), ('{"carrier":"FEDEX","tracking":"1Z999AA10123456784"}')) v(x) LOOP
  PERFORM pg_temp.refused(format('SELECT public.mp_shipping_action(%L)', base || r || jsonb_build_object('action','manual','id',ids[1],'amount','0','purchase_reference','x')),
   CASE WHEN r->>'carrier' = 'Local courier' THEN 'Choose USPS, UPS or FedEx%' ELSE '% tracking must be%' END);
 END LOOP;
 PERFORM pg_temp.refused(format('SELECT public.mp_shipping_action(%L)', base || jsonb_build_object('action','manual','id',ids[1],
  'carrier','USPS','tracking','9400100000000000000102','amount','','purchase_reference','x')), 'Prepared box and manual purchase receipt required');
 IF EXISTS (SELECT 1 FROM public.mp_shipping_cost_events WHERE box_id = ids[1]) THEN RAISE EXCEPTION 'Refused entry left a cost'; END IF;

 -- $0 is a real amount. Spacing and case are normalised.
 PERFORM public.mp_shipping_action(base || jsonb_build_object('action','manual','id',ids[1],'carrier','usps','tracking','9400 1000 0000 0000 0001 02',
  'amount','0','purchase_reference','PREPAID-102','reason','Recipient supplied a prepaid label'));
 SELECT * INTO b FROM public.mp_shipping_boxes WHERE id = ids[1];
 IF (b.postage, b.carrier, b.tracking, b.postage_amount, b.carrier_environment)
    IS DISTINCT FROM ('manual', 'USPS', '9400100000000000000102', 0.00::numeric(12,2), 'manual_actual') THEN RAISE EXCEPTION 'Zero manual entry: %', b; END IF;
 IF NOT EXISTS (SELECT 1 FROM public.mp_shipping_actual_cost_events WHERE box_id = ids[1] AND amount = 0 AND acknowledged_at IS NULL) THEN
  RAISE EXCEPTION 'Zero cost must reach accounting reconciliation'; END IF;

 -- Refusals of the correction itself.
 fix := base || jsonb_build_object('id',ids[1],'expected_carrier','USPS','expected_tracking','9400100000000000000102',
  'carrier','UPS','tracking','1Z999AA10123456784','reason','Wrong carrier selected');
 PERFORM pg_temp.refused(format('SELECT public.mp_shipping_correct_manual(%L)', fix || '{"reason":" "}'), 'Enter the reason%');
 PERFORM pg_temp.refused(format('SELECT public.mp_shipping_correct_manual(%L)', fix || '{"operator":""}'), 'Authenticated operator%');
 PERFORM pg_temp.refused(format('SELECT public.mp_shipping_correct_manual(%L)', fix || '{"expected_tracking":"stale"}'), 'Shipment changed%');
 PERFORM pg_temp.refused(format('SELECT public.mp_shipping_correct_manual(%L)', fix - 'expected_carrier'), 'Shipment changed%');
 PERFORM pg_temp.refused(format('SELECT public.mp_shipping_correct_manual(%L)', fix || '{"carrier":"DHL"}'), 'Choose USPS%');
 PERFORM pg_temp.refused(format('SELECT public.mp_shipping_correct_manual(%L)', fix || jsonb_build_object('id',ids[2])), 'Only manually recorded%');

 -- Before handover: only the box changes. Cost evidence is untouched.
 SELECT to_jsonb(c) INTO before_cost FROM public.mp_shipping_cost_events c WHERE box_id = ids[1];
 r := public.mp_shipping_correct_manual(fix);
 IF (r->>'woo_updates_queued')::int <> 0 THEN RAISE EXCEPTION 'Nothing to synchronize before handover: %', r; END IF;
 IF public.mp_shipping_correct_manual(fix)->>'duplicate' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'Repeat must be a duplicate'; END IF;
 IF (SELECT count(*) FROM public.mp_shipping_audit WHERE box_id = ids[1] AND action = 'correct_manual') <> 1
  OR NOT EXISTS (SELECT 1 FROM public.mp_shipping_audit WHERE box_id = ids[1] AND action = 'correct_manual' AND operator = 'op@test'
    AND detail->'before'->>'tracking' = '9400100000000000000102' AND detail->'after'->>'carrier' = 'UPS'
    AND detail->>'reason' = 'Wrong carrier selected') THEN RAISE EXCEPTION 'Correction audit wrong'; END IF;

 -- An entry saved before 102 with an unsupported carrier can still move, and be corrected after delivery.
 ALTER TABLE public.mp_shipping_boxes DISABLE TRIGGER mp_shipping_guard_manual_carrier;
 PERFORM public.mp_shipping_action(base || jsonb_build_object('action','manual','id',ids[2],'carrier','Local courier','tracking','LC-1','amount','0','purchase_reference','old'));
 ALTER TABLE public.mp_shipping_boxes ENABLE TRIGGER mp_shipping_guard_manual_carrier;
 PERFORM public.mp_shipping_action(base || jsonb_build_object('action','handover','id',ids[2],'reason','Synthetic handover'));
 PERFORM public.mp_shipping_action(base || jsonb_build_object('action','delivered','id',ids[2],'reason','Synthetic delivery proof'));
 UPDATE public.mp_commerce_shipment_delivery SET delivered_at = now(), attempts = 1 WHERE movement_reference = refs[2];
 SELECT delivered_at INTO before_erp FROM public.mp_commerce_shipment_delivery WHERE movement_reference = refs[2] AND target = 'erp';
 SELECT available_quantity INTO stock FROM public.mp_commerce_inventory() WHERE ecommerce_id = v_ec;
 PERFORM pg_temp.refused(format('SELECT public.mp_shipping_correct_manual(%L)', base || jsonb_build_object('id',ids[2],'expected_carrier','Local courier',
  'expected_tracking','LC-1','carrier','UPS','tracking','1Z999AA10123456784','reason','Duplicate number')), 'Another box already uses%');
 r := public.mp_shipping_correct_manual(base || jsonb_build_object('id',ids[2],'expected_carrier','Local courier','expected_tracking','LC-1',
  'carrier','FEDEX','tracking','123456789012','reason','Carrier was FedEx'));
 IF (r->>'woo_updates_queued')::int <> 1 OR r->>'milestone' <> 'carrier_delivered' THEN RAISE EXCEPTION 'Delivered correction: %', r; END IF;
 IF NOT EXISTS (SELECT 1 FROM public.mp_commerce_shipment_delivery WHERE movement_reference = refs[2] AND target = 'woo' AND delivered_at IS NULL)
  OR (SELECT delivered_at FROM public.mp_commerce_shipment_delivery WHERE movement_reference = refs[2] AND target = 'erp') IS DISTINCT FROM before_erp THEN
  RAISE EXCEPTION 'Only the WooCommerce shipment update may be queued again'; END IF;
 IF NOT EXISTS (SELECT 1 FROM public.mp_commerce_packages WHERE reference = refs[2] AND tracking->>'carrier' = 'FEDEX'
    AND tracking->>'tracking_number' = '123456789012' AND tracking->>'tracking_url' LIKE 'https://www.fedex.com/%' AND tracking->>'label_status' = 'manual')
  OR NOT EXISTS (SELECT 1 FROM public.mp_commerce_inventory_assignments WHERE reference = refs[2] AND carrier = 'FEDEX' AND tracking_number = '123456789012') THEN
  RAISE EXCEPTION 'Package or assignment tracking stale'; END IF;
 IF (SELECT available_quantity FROM public.mp_commerce_inventory() WHERE ecommerce_id = v_ec) IS DISTINCT FROM stock THEN RAISE EXCEPTION 'Correction moved stock'; END IF;
 IF (SELECT to_jsonb(c) FROM public.mp_shipping_cost_events c WHERE box_id = ids[1]) IS DISTINCT FROM before_cost THEN RAISE EXCEPTION 'Cost evidence changed'; END IF;

 -- Carrier scans make the number evidence.
 PERFORM public.mp_shipping_action(base || jsonb_build_object('action','manual','id',ids[3],'carrier','USPS','tracking','9400100000000000000103','amount','4.10','purchase_reference','r3'));
 INSERT INTO public.mp_shipping_tracking_events(box_id, carrier, tracking_number, carrier_event_id, normalized_status, time_precision, source)
  VALUES (ids[3], 'USPS', '9400100000000000000103', 'ev-1', 'carrier_accepted', 'unknown', 'usps_tracking_synthetic');
 PERFORM pg_temp.refused(format('SELECT public.mp_shipping_correct_manual(%L)', base || jsonb_build_object('id',ids[3],'expected_carrier','USPS',
  'expected_tracking','9400100000000000000103','carrier','USPS','tracking','9400100000000000000104','reason','typo')), 'The carrier has already reported%');
END $$;

-- Only roles that can record manual postage can correct it.
DO $$ BEGIN
 IF EXISTS (SELECT 1 FROM pg_proc f, aclexplode(f.proacl) a WHERE f.oid = 'public.mp_shipping_correct_manual(jsonb)'::regprocedure AND a.grantee = 0) THEN
  RAISE EXCEPTION 'PUBLIC can correct shipments'; END IF;
 IF EXISTS (SELECT 1 FROM pg_roles WHERE NOT rolsuper AND has_function_privilege(oid, 'public.mp_shipping_action(jsonb)', 'EXECUTE')
   IS DISTINCT FROM has_function_privilege(oid, 'public.mp_shipping_correct_manual(jsonb)', 'EXECUTE')) THEN
  RAISE EXCEPTION 'Correction access differs from shipping action access'; END IF;
END $$;
ROLLBACK;
