\set ON_ERROR_STOP on
-- Carton catalog, stock, packed sizes and suggestions (#196). Synthetic data, rolled back.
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
CREATE FUNCTION pg_temp.is(actual anyelement, expected anyelement, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
 IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION '%: % (expected %)', label, actual, expected; END IF;
END $$;

-- The fit check alone.
DO $$ DECLARE cube jsonb := '{"l":4,"w":4,"h":4}'; eight jsonb; BEGIN
 SELECT jsonb_agg(cube) INTO eight FROM generate_series(1, 8);
 PERFORM pg_temp.is(public.mp_shipping_carton_fits(eight, 8, 8, 8), true, 'Exact stack');
 PERFORM pg_temp.is(public.mp_shipping_carton_fits(eight, 8, 8, 7.9), false, 'One side short');
 PERFORM pg_temp.is(public.mp_shipping_carton_fits('[]', 8, 8, 8), false, 'Nothing to pack');
 PERFORM pg_temp.is(public.mp_shipping_carton_fits('[{"l":4,"w":4,"h":10}]', 12, 6, 6), true, 'May lie down');
 PERFORM pg_temp.is(public.mp_shipping_carton_fits('[{"l":4,"w":4,"h":10,"upright":true}]', 12, 6, 6), false, 'Must stand');
 -- Enough volume is not enough: two 5-inch cubes never fit a 9-inch square.
 PERFORM pg_temp.is(public.mp_shipping_carton_fits('[{"l":5,"w":5,"h":5},{"l":5,"w":5,"h":5}]', 9, 9, 9), false, 'Volume only');
 PERFORM pg_temp.is(public.mp_shipping_carton_fits('[{"l":5,"w":5,"h":5},{"l":5,"w":5,"h":5}]', 10, 5, 5), true, 'Side by side');
END $$;

DO $$
DECLARE
 kit bigint; jar bigint; v_loc bigint; ec_kit bigint; ec_jar bigint; refs text[]; box uuid; r jsonb; i integer; before jsonb;
 base jsonb := '{"provider":"woocommerce","site_key":"danks.store","external_order_id":"992120","operator":"op@test"}';
 op jsonb; small uuid; medium uuid; large uuid; spec jsonb;
 details jsonb := '{"pounds":9,"ounces":8,"weight_oz":152,"length":14.5,"width":12.5,"height":10.5,"service":"USPS_GROUND_ADVANTAGE",
   "mailing_date":"2026-12-14","checkout_charge":"0.00","checkout_service":"Free","address_source":"operator:test",
   "to_address":{"firstName":"Synthetic","lastName":"Recipient","streetAddress":"100 Main St","secondaryAddress":"","city":"Denver","state":"CO","ZIPCode":"80202"}}';
BEGIN
 INSERT INTO public.items(item_id, name, category, active) VALUES ('KIT-120', 'Synthetic grow kit', 'grain', true) RETURNING nocopk INTO kit;
 INSERT INTO public.items(item_id, name, category, active) VALUES ('JAR-120', 'Synthetic jar', 'grain', true) RETURNING nocopk INTO jar;
 INSERT INTO public.locations(name, active, type) VALUES ('CARTON-LOC-120', true, 'Storage') RETURNING nocopk INTO v_loc;
 IF NOT EXISTS (SELECT FROM public.locations WHERE active AND regexp_replace(lower(name),'[^a-z0-9]','','g')='shipped') THEN
  INSERT INTO public.locations(name, active, type) VALUES ('Shipped', true, 'Terminal');
 END IF;
 INSERT INTO public.products(product_id, item_id, storage_location_id, package_size, use_by) VALUES
  ('PROD-KIT-120', kit, v_loc, '5 lb', CURRENT_DATE + 30), ('PROD-JAR-120-1', jar, v_loc, '1 pt', CURRENT_DATE + 30),
  ('PROD-JAR-120-2', jar, v_loc, '1 pt', CURRENT_DATE + 30);
 INSERT INTO public.ecommerce(name, item_id, provider, site_key, external_sku, erp_item_code, sync_enabled, status)
  VALUES ('Kit', kit, 'woocommerce', 'danks.store', 'SKU-KIT-120', 'ERP-KIT-120', true, 'Sterilized') RETURNING nocopk INTO ec_kit;
 INSERT INTO public.ecommerce(name, item_id, provider, site_key, external_sku, erp_item_code, sync_enabled, status)
  VALUES ('Jar', jar, 'woocommerce', 'danks.store', 'SKU-JAR-120', 'ERP-JAR-120', true, 'Sterilized') RETURNING nocopk INTO ec_jar;
 PERFORM public.mp_commerce_ingest(base || jsonb_build_object('schema_version',1,'event_id','ev-120','revision',1,'status','processing',
  'currency','USD','total','60','refunds','[]'::jsonb,'payment_processor','clover','processor_payment_id','cap-120',
  'lines',jsonb_build_array(jsonb_build_object('line_id','1','name','Synthetic grow kit','ecommerce_id',ec_kit,'erp_item_code','ERP-KIT-120','quantity',1),
   jsonb_build_object('line_id','2','name','Synthetic jar','ecommerce_id',ec_jar,'erp_item_code','ERP-JAR-120','quantity',2))));
 PERFORM public.mp_commerce_match_payment(base || '{"processor":"clover","verification":"verified_adapter","state":"captured","payment_id":"cap-120","currency":"USD","captured_amount":"60","refunded_amount":"0"}');
 PERFORM public.mp_commerce_link_erp(base || '{"erp_site":"synthetic","sales_order":"SO-120","sales_invoice":"SI-120","payment_entry":"PE-120"}');
 PERFORM public.mp_commerce_confirm_reservation('woocommerce', 'danks.store', '992120');
 refs[1] := public.mp_commerce_assign_inventory(base || '{"method":"shipping","line_id":"1","product_code":"PROD-KIT-120"}')->>'reference';
 FOR i IN 1..2 LOOP
  refs[i+1] := public.mp_commerce_assign_inventory(base || jsonb_build_object('method','shipping','line_id','2','product_code','PROD-JAR-120-' || i))->>'reference';
 END LOOP;
 box := (public.mp_shipping_action(base || jsonb_build_object('action','create','method','shipping','reference','CARTON-BOX-120','references',to_jsonb(refs)))->>'id')::uuid;
 op := jsonb_build_object('site_key','danks.store','operator','op@test','id',box);
 SELECT to_jsonb(b) INTO before FROM public.mp_shipping_boxes b WHERE id = box;

 -- Nothing measured yet: an explanation, one row per product, and no carton.
 r := public.mp_shipping_carton(op || '{"action":"list"}')->'suggestion';
 PERFORM pg_temp.is(r->>'reason', 'missing_sizes', 'Unmeasured products');
 PERFORM pg_temp.is(r ? 'carton_id', false, 'No guess without sizes');
 PERFORM pg_temp.is((SELECT jsonb_object_agg(v->>'item_name', v->'quantity') FROM jsonb_array_elements(r->'units') v),
  '{"Synthetic grow kit":1,"Synthetic jar":2}'::jsonb, 'Units by product');

 -- Kit 11 x 7 x 8 standing, jars 3.5 x 3.5 x 5.5 standing with 0.25 padding: needs about 11 x 11 x 8.
 PERFORM public.mp_shipping_carton(op || jsonb_build_object('action','packed_size','item_id',kit,'package_size','5 lb','length','11','width','7','height','8','padding','0','keep_upright',true));
 PERFORM public.mp_shipping_carton(op || jsonb_build_object('action','packed_size','item_id',jar,'package_size','1 pt','length','3.5','width','3.5','height','5.5','padding','0.25','keep_upright',true));
 PERFORM pg_temp.refused(format('SELECT public.mp_shipping_carton(%L)', op || jsonb_build_object('action','packed_size','item_id',kit,'package_size','5 lb','length','11','width','0','height','8','padding','0')), 'Enter the packed width%');
 PERFORM pg_temp.refused(format('SELECT public.mp_shipping_carton(%L)', op || jsonb_build_object('action','packed_size','item_id',kit,'package_size','other','length','1','width','1','height','1','padding','0')), 'Choose a product of this box');
 PERFORM pg_temp.is(public.mp_shipping_carton(op || '{"action":"list"}')->'suggestion'->>'reason', 'no_stock', 'Empty catalog');

 spec := op || '{"action":"save","inner_length":"8","inner_width":"6","inner_height":"4","outer_length":"8.25","outer_width":"6.25","outer_height":"4.5","empty_weight_oz":"4"}';
 small := (public.mp_shipping_carton(spec || '{"stock_code":" s-864 "}')->>'carton_id')::uuid;
 spec := op || '{"action":"save","inner_length":"12","inner_width":"12","inner_height":"8","outer_length":"12.25","outer_width":"12.25","outer_height":"8.5","empty_weight_oz":"11.5"}';
 medium := (public.mp_shipping_carton(spec || '{"stock_code":"M-12128"}')->>'carton_id')::uuid;
 spec := op || '{"action":"save","inner_length":"18","inner_width":"14","inner_height":"12","outer_length":"18.25","outer_width":"14.25","outer_height":"12.5","empty_weight_oz":"20"}';
 large := (public.mp_shipping_carton(spec || '{"stock_code":"L-181412"}')->>'carton_id')::uuid;
 PERFORM pg_temp.is((SELECT stock_code FROM public.mp_shipping_cartons WHERE id = small), 'S-864', 'Stock code is normalised');
 PERFORM pg_temp.refused(format('SELECT public.mp_shipping_carton(%L)', spec || '{"stock_code":"l-181412"}'), 'Stock code L-181412 already exists%');
 PERFORM pg_temp.refused(format('SELECT public.mp_shipping_carton(%L)', spec || '{"stock_code":"X","outer_width":"13"}'), 'Each outside measurement%');
 PERFORM pg_temp.refused(format('SELECT public.mp_shipping_carton(%L)', spec || '{"stock_code":"X","empty_weight_oz":""}'), 'Enter the empty weight%');
 PERFORM pg_temp.refused(format('SELECT public.mp_shipping_carton(%L)', spec || '{"stock_code":""}'), 'Enter a stock code%');
 PERFORM pg_temp.refused(format('SELECT public.mp_shipping_carton(%L)', spec || '{"stock_code":"X","operator":" "}'), 'Authenticated operator%');
 PERFORM pg_temp.refused(format('SELECT public.mp_shipping_carton(%L)', spec || jsonb_build_object('carton_id',large,'version',99,'stock_code','L-181412')), 'This carton changed%');
 PERFORM pg_temp.refused(format('SELECT public.mp_shipping_carton(%L)', spec || jsonb_build_object('carton_id',large,'version',1,'stock_code','RENAMED')), 'A stock code cannot%');
 PERFORM public.mp_shipping_carton(spec || jsonb_build_object('carton_id',large,'version',1,'stock_code','L-181412','description','Large'));

 -- A carton without stock is never suggested. A repeated receipt counts once.
 PERFORM pg_temp.is(public.mp_shipping_carton(op || '{"action":"list"}')->'suggestion'->>'reason', 'no_stock', 'Catalog without stock');
 PERFORM public.mp_shipping_carton(op || jsonb_build_object('action','receive','carton_id',small,'quantity','25','reference','rcv-small'));
 PERFORM pg_temp.is(public.mp_shipping_carton(op || '{"action":"list"}')->'suggestion'->>'reason', 'no_fit', 'Only a small carton in stock');
 PERFORM public.mp_shipping_carton(op || jsonb_build_object('action','receive','carton_id',large,'quantity','5','reference','rcv-large'));
 PERFORM pg_temp.is(public.mp_shipping_carton(op || '{"action":"list"}')->'suggestion'->>'carton_id', large::text, 'Larger one when that is all there is');
 PERFORM public.mp_shipping_carton(op || jsonb_build_object('action','receive','carton_id',medium,'quantity','10','reference','rcv-medium'));
 PERFORM pg_temp.is(public.mp_shipping_carton(op || jsonb_build_object('action','receive','carton_id',medium,'quantity','10','reference','rcv-medium'))->>'duplicate', 'true', 'Receipt retry');
 PERFORM pg_temp.refused(format('SELECT public.mp_shipping_carton(%L)', op || jsonb_build_object('action','receive','carton_id',medium,'quantity','11','reference','rcv-medium')), 'This entry was already saved%');
 PERFORM pg_temp.refused(format('SELECT public.mp_shipping_carton(%L)', op || jsonb_build_object('action','receive','carton_id',medium,'quantity','1.5','reference','x')), 'Enter a whole number%');
 PERFORM pg_temp.is((SELECT on_hand FROM public.mp_shipping_cartons WHERE id = medium), 10, 'Stock after one receipt');
 r := public.mp_shipping_carton(op || '{"action":"list"}');
 PERFORM pg_temp.is(r->'suggestion'->>'carton_id', medium::text, 'Smallest stocked carton that holds the order');
 PERFORM pg_temp.is(jsonb_array_length(r->'cartons'), 3, 'Every carton can be chosen');

 -- Reading and measuring never touch the box.
 PERFORM pg_temp.is((SELECT to_jsonb(b) FROM public.mp_shipping_boxes b WHERE id = box), before, 'The box is unchanged');

 -- Accept, repeat, then override. Stock follows the carton that is really used.
 PERFORM public.mp_shipping_carton(op || jsonb_build_object('action','use','carton_id',medium));
 PERFORM pg_temp.is(public.mp_shipping_carton(op || jsonb_build_object('action','use','carton_id',medium))->>'duplicate', 'true', 'Repeat');
 PERFORM pg_temp.is((SELECT on_hand FROM public.mp_shipping_cartons WHERE id = medium), 9, 'One carton used');
 PERFORM public.mp_shipping_carton(op || jsonb_build_object('action','use','carton_id',large));
 PERFORM pg_temp.is((SELECT jsonb_object_agg(stock_code, on_hand) FROM public.mp_shipping_cartons), '{"S-864":25,"M-12128":10,"L-181412":4}'::jsonb, 'Stock after the override');
 PERFORM pg_temp.is((SELECT (carton_id, suggested_carton_id) = (large, medium) FROM public.mp_shipping_box_cartons WHERE box_id = box), true, 'Override evidence');

 -- The measured package still goes through the existing prepare step; then the carton is fixed.
 PERFORM public.mp_shipping_action(op || jsonb_build_object('action','prepare','details',details));
 PERFORM pg_temp.is((SELECT b.details->>'length' FROM public.mp_shipping_boxes b WHERE id = box), '14.5', 'Measured, not catalog, dimensions');
 PERFORM pg_temp.refused(format('SELECT public.mp_shipping_carton(%L)', op || jsonb_build_object('action','use','carton_id',medium)), 'Reopen the package%');
 PERFORM pg_temp.refused(format('SELECT public.mp_shipping_carton(%L)', op || '{"action":"return"}'), 'Reopen the package%');
 PERFORM public.mp_shipping_action(op || '{"action":"reopen"}');
 PERFORM public.mp_shipping_carton(op || '{"action":"return"}');
 PERFORM pg_temp.is(public.mp_shipping_carton(op || '{"action":"return"}')->>'duplicate', 'true', 'Return once');
 PERFORM pg_temp.is((SELECT on_hand FROM public.mp_shipping_cartons WHERE id = large), 5, 'Returned carton');
 -- No carton recorded: preparing works as before.
 PERFORM public.mp_shipping_action(op || jsonb_build_object('action','prepare','details',details));
 PERFORM public.mp_shipping_action(op || '{"action":"reopen"}');

 -- Counting needs the number that was on the screen and a reason.
 PERFORM pg_temp.refused(format('SELECT public.mp_shipping_carton(%L)', op || jsonb_build_object('action','count','carton_id',medium,'quantity','0','expected_on_hand','9','reference','cnt-1','reason','x')), 'The stock changed%');
 PERFORM pg_temp.refused(format('SELECT public.mp_shipping_carton(%L)', op || jsonb_build_object('action','count','carton_id',medium,'quantity','0','expected_on_hand','10','reference','cnt-1')), 'Enter a reason%');
 PERFORM public.mp_shipping_carton(op || jsonb_build_object('action','count','carton_id',medium,'quantity','0','expected_on_hand','10','reference','cnt-1','reason','Shelf count'));
 PERFORM pg_temp.is(public.mp_shipping_carton(op || '{"action":"list"}')->'suggestion'->>'carton_id', large::text, 'Next carton when the first runs out');
 -- The packer may still use a carton that the count says is gone. The count then needs attention.
 PERFORM public.mp_shipping_carton(op || jsonb_build_object('action','use','carton_id',medium));
 PERFORM pg_temp.is((SELECT on_hand FROM public.mp_shipping_cartons WHERE id = medium), -1, 'Uncounted carton');
 PERFORM public.mp_shipping_carton(op || '{"action":"return"}');

 -- A retired carton is neither suggested nor accepted.
 PERFORM public.mp_shipping_carton(spec || jsonb_build_object('carton_id',large,'version',2,'stock_code','L-181412','active',false));
 PERFORM pg_temp.is(public.mp_shipping_carton(op || '{"action":"list"}')->'suggestion'->>'reason', 'no_fit', 'Retired carton');
 PERFORM pg_temp.refused(format('SELECT public.mp_shipping_carton(%L)', op || jsonb_build_object('action','use','carton_id',large)), 'Choose an active carton');

 -- Stock equals the sum of its history, and history stays.
 PERFORM pg_temp.is((SELECT bool_and(c.on_hand = (SELECT coalesce(sum(quantity), 0) FROM public.mp_shipping_carton_events e WHERE e.carton_id = c.id)) FROM public.mp_shipping_cartons c), true, 'Ledger');
 PERFORM pg_temp.refused('DELETE FROM public.mp_shipping_carton_events', 'Carton history%');
 PERFORM pg_temp.refused(format('SELECT public.mp_shipping_carton(%L)', op || '{"action":"buy_postage"}'), 'Unsupported carton action');
 IF has_function_privilege('public', 'public.mp_shipping_carton(jsonb)', 'EXECUTE') THEN RAISE EXCEPTION 'Public access'; END IF;
END $$;
ROLLBACK;
