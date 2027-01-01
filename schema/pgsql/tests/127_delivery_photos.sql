\set ON_ERROR_STOP on
-- Delivery photos (#182). The pictures are generated gradients; the first carries made-up GPS, maker and comment data. Rolled back.
BEGIN;
CREATE FUNCTION pg_temp.refused(command text, expected text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
 BEGIN
  EXECUTE command;
 EXCEPTION WHEN raise_exception OR check_violation THEN
  IF SQLERRM NOT LIKE expected THEN RAISE EXCEPTION 'Wrong refusal: % (expected %)', SQLERRM, expected; END IF;
  RETURN;
 END;
 RAISE EXCEPTION 'Accepted: %', command;
END $$;
CREATE FUNCTION pg_temp.is(actual anyelement, expected anyelement, label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
 IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION '%: % (expected %)', label, actual, expected; END IF;
END $$;
CREATE FUNCTION pg_temp.photo(ord text, box uuid, more jsonb) RETURNS jsonb LANGUAGE sql AS $$
 SELECT public.mp_delivery_photo(jsonb_build_object('site_key', 'danks.store', 'operator', 'op@test', 'external_order_id', ord, 'box_id', box) || more)
$$;
CREATE TEMP TABLE pictures(name text, data text) ON COMMIT DROP;
INSERT INTO pictures VALUES ('phone', '/9j/4AAQSkZJRgABAQAAAQABAAD/4QCsRXhpZgAATU0AKgAAAAgAAwEPAAIAAAAMAAAAMgESAAMAAAABAAYAAIglAAQAAAABAAAAPgAAAABTZWNyZXRQaG9uZQAABAABAAIAAAACTgAAAAACAAUAAAADAAAAdAADAAIAAAACVwAAAAAEAAUAAAADAAAAjAAAAAAAAAAnAAAAAQAAACwAAAABAAAAFQAAAAEAAABoAAAAAQAAADsAAAABAAAABQAAAAH//gARcHJpdmF0ZSBjb21tZW50/9sAQwAUDg8SDw0UEhASFxUUGB4yIR4cHB49LC4kMklATEtHQEZFUFpzYlBVbVZFRmSIZW13e4GCgU5gjZeMfZZzfoF8/9sAQwEVFxceGh47ISE7fFNGU3x8fHx8fHx8fHx8fHx8fHx8fHx8fHx8fHx8fHx8fHx8fHx8fHx8fHx8fHx8fHx8fHx8/8AAEQgADAAQAwEiAAIRAQMRAf/EAB8AAAEFAQEBAQEBAAAAAAAAAAABAgMEBQYHCAkKC//EALUQAAIBAwMCBAMFBQQEAAABfQECAwAEEQUSITFBBhNRYQcicRQygZGhCCNCscEVUtHwJDNicoIJChYXGBkaJSYnKCkqNDU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6g4SFhoeIiYqSk5SVlpeYmZqio6Slpqeoqaqys7S1tre4ubrCw8TFxsfIycrS09TV1tfY2drh4uPk5ebn6Onq8fLz9PX29/j5+v/EAB8BAAMBAQEBAQEBAQEAAAAAAAABAgMEBQYHCAkKC//EALURAAIBAgQEAwQHBQQEAAECdwABAgMRBAUhMQYSQVEHYXETIjKBCBRCkaGxwQkjM1LwFWJy0QoWJDThJfEXGBkaJicoKSo1Njc4OTpDREVGR0hJSlNUVVZXWFlaY2RlZmdoaWpzdHV2d3h5eoKDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uLj5OXm5+jp6vLz9PX29/j5+v/aAAwDAQACEQMRAD8AyodP7Y+lX4dP+7kVowRIEBxWhbwR7AcVNTFN6JGeCxcj/9l0cmFpbGluZyBwcmV2aWV3'),
 ('second', '/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDABQODxIPDRQSEBIXFRQYHjIhHhwcHj0sLiQySUBMS0dARkVQWnNiUFVtVkVGZIhlbXd7gYKBTmCNl4x9lnN+gXz/2wBDARUXFx4aHjshITt8U0ZTfHx8fHx8fHx8fHx8fHx8fHx8fHx8fHx8fHx8fHx8fHx8fHx8fHx8fHx8fHx8fHx8fHz/wAARCAAKABQDASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9oADAMBAAIRAxEAPwDMi0wcjGauRab/ALJ7VrW6jjgdBVmEDJ4HSlVxEkk11OXC4qZlLphCjAI/CiugQfKKK51Vm1v+J7axc7H/2Q==');

DO $$
DECLARE
 v_item bigint; v_loc bigint; v_ec bigint; r jsonb; first jsonb; second jsonb; box uuid; other uuid; pickup uuid; raw bytea; clean bytea; ord text; refs text[] := '{}';
 base jsonb := '{"provider":"woocommerce","site_key":"danks.store","operator":"op@test"}';
BEGIN
 IF NOT EXISTS (SELECT FROM public.locations WHERE active AND regexp_replace(lower(name),'[^a-z0-9]','','g')='shipped') THEN
  INSERT INTO public.locations(name, active, type) VALUES ('Shipped', true, 'Terminal');
 END IF;
 INSERT INTO public.items(item_id, name, category, active) VALUES ('PHOTO-KIT', 'Synthetic kit', 'grain', true) RETURNING nocopk INTO v_item;
 INSERT INTO public.locations(name, active, type) VALUES ('PHOTO-LOC', true, 'Storage') RETURNING nocopk INTO v_loc;
 INSERT INTO public.products(product_id, item_id, storage_location_id, package_size, use_by) SELECT 'PROD-PHOTO-' || g, v_item, v_loc, '5 lb', CURRENT_DATE + 30 FROM generate_series(1, 3) g;
 INSERT INTO public.ecommerce(name, item_id, provider, site_key, external_sku, erp_item_code, sync_enabled, status)
  VALUES ('Kit', v_item, 'woocommerce', 'danks.store', 'SKU-PHOTO', 'ERP-PHOTO', true, 'Sterilized') RETURNING nocopk INTO v_ec;
 FOREACH ord IN ARRAY ARRAY['992701', '992702', '992703'] LOOP
  PERFORM public.mp_commerce_ingest((base - 'operator') || jsonb_build_object('schema_version',1,'external_order_id',ord,'event_id','ev-'||ord,'revision',1,'status','processing','currency','USD','total','20.00','refunds','[]'::jsonb,
   'payment_processor','clover','processor_payment_id','cap-'||ord,'lines',jsonb_build_array(jsonb_build_object('line_id','1','name','x','ecommerce_id',v_ec,'erp_item_code','ERP-PHOTO','quantity',1))));
  PERFORM public.mp_commerce_match_payment(base || jsonb_build_object('external_order_id',ord,'processor','clover','verification','verified_adapter','state','captured','payment_id','cap-'||ord,'currency','USD','captured_amount','20.00','refunded_amount','0'));
  PERFORM public.mp_commerce_link_erp(base || jsonb_build_object('external_order_id',ord,'erp_site','synthetic','sales_order','SO-'||ord,'sales_invoice','SI-'||ord,'payment_entry','PE-'||ord));
  PERFORM public.mp_commerce_confirm_reservation('woocommerce','danks.store',ord);
  refs := refs || (public.mp_commerce_assign_inventory(base || jsonb_build_object('external_order_id',ord,'method',CASE WHEN ord='992703' THEN 'pickup' ELSE 'local_delivery' END,'line_id','1','product_code','PROD-PHOTO-'||right(ord,1)))->>'reference');
 END LOOP;
 box := (public.mp_shipping_action(base || jsonb_build_object('external_order_id','992701','action','create','method','local_delivery','reference','PHOTO-1','references',to_jsonb(refs[1:1])))->>'id')::uuid;
 other := (public.mp_shipping_action(base || jsonb_build_object('external_order_id','992702','action','create','method','local_delivery','reference','PHOTO-2','references',to_jsonb(refs[2:2])))->>'id')::uuid;
 pickup := (public.mp_shipping_action(base || jsonb_build_object('external_order_id','992703','action','create','method','pickup','reference','PHOTO-3','references',to_jsonb(refs[3:3])))->>'id')::uuid;
 first := jsonb_build_object('action','upload','reference','upload-0001','jpeg_base64',(SELECT data FROM pictures WHERE name='phone'),'send_to_customer',true,'customer_note','Front porch');
 second := jsonb_build_object('action','upload','reference','upload-0002','jpeg_base64',(SELECT data FROM pictures WHERE name='second'));

 -- Only on the way: not before departure, not for pickup, not through another order, not anonymously.
 PERFORM pg_temp.refused(format('SELECT pg_temp.photo(%L,%L,%L)','992701',box,first), 'Start the local delivery%');
 PERFORM pg_temp.refused(format('SELECT pg_temp.photo(%L,%L,%L)','992703',pickup,first), '%only for local delivery');
 PERFORM public.mp_shipping_action(base || jsonb_build_object('action','prepare','id',b.id,'external_order_id',b.external_order_id,'version',b.version,
   'details','{"to_address":{"firstName":"Local","lastName":"Buyer","streetAddress":"200 Oak St","secondaryAddress":"","city":"Johnstown","state":"CO","ZIPCode":"80534"}}'::jsonb)) FROM public.mp_shipping_boxes b WHERE b.id IN (box, other);
 PERFORM public.mp_shipping_action(base || jsonb_build_object('action','start_local_delivery','id',b,'reason','Synthetic departure')) FROM unnest(ARRAY[box, other]) b;
 PERFORM pg_temp.refused(format('SELECT pg_temp.photo(%L,%L,%L)','992702',box,first), '%does not belong%');
 PERFORM pg_temp.refused(format('SELECT pg_temp.photo(%L,%L,%L)','992701',box,first || '{"operator":" "}'), 'Authenticated operator%');
 PERFORM pg_temp.refused(format('SELECT pg_temp.photo(%L,%L,%L)','992701',box,first || '{"jpeg_base64":"iVBORw0KGgo="}'), '%must be a JPEG');
 PERFORM pg_temp.refused(format('SELECT pg_temp.photo(%L,%L,%L)','992701',box,first || '{"jpeg_base64":"%%%"}'), 'The photo was not received%');
 PERFORM pg_temp.refused(format('SELECT pg_temp.photo(%L,%L,jsonb_build_object(''action'',''upload'',''reference'',''upload-big'',''jpeg_base64'',repeat(''A'',8400001)))','992701',box), '%larger than 6 MB');
 PERFORM pg_temp.refused(format('SELECT pg_temp.photo(%L,%L,%L)','992701',box,first || '{"reference":"x"}'), '%reference%');
 PERFORM pg_temp.is(pg_temp.photo('992701',box,'{"action":"status"}')->'photo', 'null'::jsonb, 'Refused uploads leave nothing');

 -- Stored without location, maker, comment or trailing data. The orientation stays.
 r := pg_temp.photo('992701',box,first);
 PERFORM pg_temp.is(r->'photo'->>'width' || 'x' || (r->'photo'->>'height'), '16x12', 'Size');
 SELECT decode(data,'base64') INTO raw FROM pictures WHERE name='phone';
 SELECT jpeg INTO clean FROM public.mp_delivery_photos WHERE id=(r->'photo'->>'id')::uuid;
 PERFORM pg_temp.is(position('SecretPhone'::bytea IN raw) > 0 AND position('private comment'::bytea IN raw) > 0 AND position('trailing preview'::bytea IN raw) > 0, true, 'The fixture has private data');
 PERFORM pg_temp.is(position('SecretPhone'::bytea IN clean) + position('private comment'::bytea IN clean) + position('trailing preview'::bytea IN clean), 0, 'Private data is gone');
 PERFORM pg_temp.is(get_byte(clean, 31), 6, 'Orientation');
 PERFORM pg_temp.is((public.mp_jpeg_clean(clean)).jpeg, clean, 'Cleaning twice changes nothing');
 PERFORM pg_temp.refused(format('SELECT public.mp_jpeg_clean(%L::bytea)', substr(raw, 1, 400)), 'The photo is %');

 -- The same upload after a lost answer is one photo; the same reference for another picture is refused.
 PERFORM pg_temp.is(pg_temp.photo('992701',box,first)->'photo'->>'id', r->'photo'->>'id', 'Repeated upload');
 PERFORM pg_temp.refused(format('SELECT pg_temp.photo(%L,%L,%L)','992701',box,second || '{"reference":"upload-0001"}'), '%already used%');
 PERFORM pg_temp.is((SELECT count(*) FROM public.mp_delivery_photos WHERE box_id=box), 1::bigint, 'One photo');
 PERFORM pg_temp.is((SELECT delivered_at IS NULL FROM public.mp_shipping_boxes WHERE id=box), true, 'An upload does not complete the delivery');

 -- Replace, remove what was seen, and view. Every access is in the audit, without the picture.
 second := pg_temp.photo('992701',box,second);
 PERFORM pg_temp.is((second->'photo'->>'send_to_customer')::boolean, false, 'Not for the customer unless chosen');
 PERFORM pg_temp.refused(format('SELECT pg_temp.photo(%L,%L,%L)','992701',box,jsonb_build_object('action','remove','photo_id',r->'photo'->>'id')), 'The photo changed%');
 PERFORM pg_temp.refused(format('SELECT pg_temp.photo(%L,%L,%L)','992701',box,first), '%already used%');
 PERFORM pg_temp.photo('992701',box,jsonb_build_object('action','remove','photo_id',second->'photo'->>'id'));
 PERFORM pg_temp.refused(format('SELECT pg_temp.photo(%L,%L,%L)','992701',box,'{"action":"view"}'), 'There is no photo%');
 r := pg_temp.photo('992701',box,first || '{"reference":"upload-0003"}');
 second := pg_temp.photo('992701',box,'{"action":"view"}');
 PERFORM pg_temp.is(encode(sha256(decode(second->>'jpeg_base64','base64')),'hex'), r->'photo'->>'sha256', 'Same picture');
 PERFORM pg_temp.is((SELECT string_agg(replace(action,'delivery_photo_',''),' ' ORDER BY id) FROM public.mp_shipping_audit WHERE box_id=box AND action LIKE 'delivery_photo%'), 'upload upload remove upload view', 'Audit');
 PERFORM pg_temp.is((SELECT max(length(detail::text)) < 250 FROM public.mp_shipping_audit WHERE box_id=box AND action LIKE 'delivery_photo%'), true, 'No picture in the audit');

 -- The delivery makes it final. A lost upload answer can still be repeated. No photo is also a valid delivery.
 PERFORM public.mp_shipping_action(base || jsonb_build_object('action','delivered','id',b,'reason','Synthetic handover')) FROM unnest(ARRAY[box, other]) b;
 r := pg_temp.photo('992701',box,'{"action":"status"}');
 PERFORM pg_temp.is((r->'photo'->>'final')::boolean AND NOT (r->>'can_change')::boolean, true, 'Final');
 PERFORM pg_temp.is(pg_temp.photo('992701',box,first || '{"reference":"upload-0003"}')->'photo'->>'id', r->'photo'->>'id', 'Repeat after delivery');
 PERFORM pg_temp.refused(format('SELECT pg_temp.photo(%L,%L,%L)','992701',box,first || '{"reference":"upload-0004"}'), '%already completed%');
 PERFORM pg_temp.refused(format('SELECT pg_temp.photo(%L,%L,%L)','992701',box,jsonb_build_object('action','remove','photo_id',r->'photo'->>'id')), '%already completed%');
 PERFORM pg_temp.is((SELECT delivered_at IS NOT NULL FROM public.mp_shipping_boxes WHERE id=other) AND pg_temp.photo('992702',other,'{"action":"status"}')->'photo' = 'null', true, 'Delivery without a photo');
 PERFORM pg_temp.refused('UPDATE public.mp_delivery_photos SET customer_note = ''changed''', '%cannot be changed');
 PERFORM pg_temp.refused('DELETE FROM public.mp_delivery_photos', '%cannot be changed');

 -- Retention: the picture goes, the record stays.
 PERFORM pg_temp.is(public.mp_delivery_photo_purge(30), 0::bigint, 'Recent photos stay');
 ALTER TABLE public.mp_delivery_photos DISABLE TRIGGER mp_delivery_photo_immutable;
 UPDATE public.mp_delivery_photos SET delivered_at = now() - interval '31 days' WHERE box_id=box AND delivered_at IS NOT NULL;
 ALTER TABLE public.mp_delivery_photos ENABLE TRIGGER mp_delivery_photo_immutable;
 PERFORM pg_temp.is(public.mp_delivery_photo_purge(30), 1::bigint, 'Old photo');
 PERFORM pg_temp.is((pg_temp.photo('992701',box,'{"action":"status"}')->'photo'->>'purged')::boolean, true, 'Erased, still recorded');
 PERFORM pg_temp.refused('SELECT public.mp_delivery_photo_purge(0)', 'Keep photos%');
END $$;
SELECT pg_temp.is(has_table_privilege('public', 'public.mp_delivery_photos', 'SELECT') OR has_function_privilege('public', 'public.mp_delivery_photo(jsonb)', 'EXECUTE')
 OR has_function_privilege('public', 'public.mp_delivery_photo_purge(integer)', 'EXECUTE'), false, 'Private');
ROLLBACK;
