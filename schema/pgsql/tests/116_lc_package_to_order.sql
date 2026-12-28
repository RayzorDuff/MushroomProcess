-- Package-to-order availability, holds, packaging and fulfillment. Synthetic lawful culinary fixtures only.
-- Needs migrations through 116 and the synthetic CI seed. Rolled back at the end.
\set ON_ERROR_STOP on
BEGIN;
INSERT INTO public.locations(name, active, type) VALUES ('LC-FRIDGE', true, 'Storage'), ('LC-Quarantine', true, 'Storage')
 ON CONFLICT DO NOTHING;
INSERT INTO public.locations(name, active, type) SELECT 'Shipped', true, 'Terminal'
 WHERE NOT EXISTS (SELECT 1 FROM public.locations
                   WHERE active AND regexp_replace(lower(name), '[^a-z0-9]', '', 'g') = 'shipped');
INSERT INTO public.strains(strain_id, species_strain, active) VALUES
 ('LC-TEST-OYSTER', 'Synthetic Blue Oyster', true), ('LC-TEST-LION', 'Synthetic Lion''s Mane', true);

CREATE FUNCTION pg_temp.op(p jsonb) RETURNS jsonb LANGUAGE sql AS $$
 SELECT public.mp_catalog_operator(p || '{"operator":"lc-op","reason":"Synthetic"}'::jsonb) $$;
CREATE FUNCTION pg_temp.lc(p jsonb) RETURNS jsonb LANGUAGE sql AS $$
 SELECT public.mp_lc_admin(p || '{"operator":"lc-op"}'::jsonb) $$;
CREATE FUNCTION pg_temp.ff(p jsonb) RETURNS jsonb LANGUAGE sql AS $$
 SELECT public.mp_lc_fulfillment(p || '{"operator":"lc-packer","site_key":"danks.store"}'::jsonb) $$;
CREATE FUNCTION pg_temp.available(p_ec bigint) RETURNS bigint LANGUAGE sql AS $$
 SELECT available_quantity FROM public.mp_commerce_inventory() WHERE ecommerce_id = p_ec $$;
CREATE FUNCTION pg_temp.held(p_order text) RETURNS bigint LANGUAGE sql AS $$
 SELECT coalesce(sum(syringes), 0)::bigint FROM public.mp_lc_allocations WHERE external_order_id = p_order $$;
CREATE FUNCTION pg_temp.expect(label text, got anyelement, want anyelement) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
 IF got IS DISTINCT FROM want THEN RAISE EXCEPTION '%: expected %, got %', label, want, got; END IF;
END $$;
CREATE FUNCTION pg_temp.refused(q text, pattern text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
 BEGIN EXECUTE q; EXCEPTION WHEN OTHERS THEN
  IF SQLERRM NOT LIKE pattern THEN RAISE EXCEPTION 'Expected "%", got "%"', pattern, SQLERRM; END IF;
  RETURN;
 END;
 RAISE EXCEPTION 'Not refused: %', q;
END $$;
-- Specifications need the existing administrator permission. Packaging (as lc-packer below) does not.
SELECT pg_temp.refused($q$SELECT pg_temp.lc('{"action":"save","ecommerce_id":"1"}')$q$, 'Only an administrator%');
SELECT pg_temp.refused($q$SELECT pg_temp.lc('{"action":"disable","ecommerce_id":"1"}')$q$, 'Only an administrator%');
SELECT pg_temp.expect('list without permission',
 (public.mp_lc_admin('{"action":"list","operator":"lc-packer"}')->>'ok'), 'true');
SELECT public.mp_setting_grant_admin('lc-op', 'synthetic-test');
-- Intake as it happens in production: the deferred holds are placed when the transaction ends.
CREATE FUNCTION pg_temp.ingest(p_order text, p_ec bigint, p_qty integer, p_status text, p_rev integer) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN
 r := public.mp_commerce_ingest(jsonb_build_object('schema_version', '1', 'provider', 'woocommerce',
  'site_key', 'danks.store', 'external_order_id', p_order, 'event_id', p_order || '-' || p_rev, 'revision', p_rev,
  'status', p_status, 'currency', 'USD', 'total', '30.00', 'refunds', '[]'::jsonb, 'lines', jsonb_build_array(
   jsonb_build_object('line_id', '1', 'quantity', p_qty, 'ecommerce_id', p_ec,
     'erp_item_code', (SELECT erp_item_code FROM public.ecommerce WHERE nocopk = p_ec)))));
 SET CONSTRAINTS ALL IMMEDIATE;
 SET CONSTRAINTS ALL DEFERRED;
 RETURN r;
END $$;

CREATE FUNCTION pg_temp.flask(p_code text, p_strain text, p_ml numeric, p_days integer) RETURNS bigint
LANGUAGE sql AS $$
 INSERT INTO public.lots(lot_id, item_id, strain_id, item_category_mat, status, location_id, remaining_volume_ml,
   total_volume_ml, use_by, qty, created_at)
 SELECT p_code, i.nocopk, s.nocopk, 'lc_flask', 'Fridge', l.nocopk, p_ml, p_ml, CURRENT_DATE + p_days, 1, now()
 FROM public.items i, public.strains s, public.locations l
 WHERE i.item_id = 'LC-FLASK' AND s.strain_id = p_strain AND l.name = 'LC-FRIDGE'
 RETURNING nocopk $$;

CREATE FUNCTION pg_temp.listing(p_name text, p_strain text, p_sku text, p_woo text, p_variation text) RETURNS bigint
LANGUAGE plpgsql AS $$
DECLARE ec bigint;
BEGIN
 ec := (pg_temp.op(jsonb_build_object('action', 'create_draft', 'name', p_name,
   'item_id', (SELECT nocopk FROM public.items WHERE item_id = 'LC-SYRINGE'),
   'strain_id', (SELECT nocopk FROM public.strains WHERE strain_id = p_strain),
   'status', '', 'provider', 'woocommerce', 'site_key', 'danks.store', 'external_sku', p_sku,
   'external_product_id', p_woo, 'external_variation_id', p_variation, 'erp_item_code', p_sku,
   'source_key', 'src:' || p_sku))->>'ecommerce_id')::bigint;
 UPDATE public.ecommerce SET sync_enabled = true WHERE nocopk = ec;
 RETURN ec;
END $$;

DO $$
DECLARE
 oyster bigint; lion bigint; f1 bigint; f2 bigint; f3 bigint; spec jsonb; r jsonb; q text;
 fridge bigint; code text; unit_code text; n bigint;
BEGIN
 SELECT nocopk INTO fridge FROM public.locations WHERE name = 'LC-FRIDGE';
 oyster := pg_temp.listing('Blue Oyster LC', 'LC-TEST-OYSTER', 'LC-OY', '9100', '9101');
 lion := pg_temp.listing('Lions Mane LC', 'LC-TEST-LION', 'LC-LM', '9200', '9201');
 f1 := pg_temp.flask('FLASK-OY-1', 'LC-TEST-OYSTER', 55, 40);
 f2 := pg_temp.flask('FLASK-OY-2', 'LC-TEST-OYSTER', 39, 80);
 f3 := pg_temp.flask('FLASK-LM-1', 'LC-TEST-LION', 100, 60);

 -- No finished syringe and no specification: flask volume alone sells nothing.
 PERFORM pg_temp.expect('no spec', pg_temp.available(oyster), 0::bigint);

 spec := jsonb_build_object('action', 'save', 'ecommerce_id', oyster, 'syringe_ml', '10', 'loss_ml', '0.5',
  'residual_ml', '2', 'reserve_ml', '10', 'shelf_life_days', '90', 'flask_stages', '["Fridge","Fully Colonized"]'::jsonb,
  'eligibility_category', 'gourmet', 'eligibility_note', 'Synthetic culinary oyster', 'eligibility_confirmed', 'true');
 -- Every policy value and the eligibility review are required.
 FOREACH code IN ARRAY ARRAY['syringe_ml', 'loss_ml', 'residual_ml', 'reserve_ml', 'shelf_life_days'] LOOP
  PERFORM pg_temp.refused(format('SELECT pg_temp.lc(%L)', spec - code), 'Enter the reviewed value%');
 END LOOP;
 PERFORM pg_temp.refused(format('SELECT pg_temp.lc(%L)', spec - 'eligibility_confirmed'), 'Confirm that this is a lawful%');
 PERFORM pg_temp.refused(format('SELECT pg_temp.lc(%L)', spec || '{"eligibility_category":"other"}'), 'Confirm that this is a lawful%');
 PERFORM pg_temp.refused(format('SELECT pg_temp.lc(%L)', spec || '{"flask_stages":["Inoculated"]}'), '%flask_stages%');
 PERFORM pg_temp.lc(spec);
 -- Per flask: floor((55-2-10)/10.5)=4 and floor((39-2-10)/10.5)=2; residuals are never pooled into a 7th.
 PERFORM pg_temp.expect('capacity', public.mp_lc_capacity(oyster), 6::bigint);
 PERFORM pg_temp.expect('available', pg_temp.available(oyster), 6::bigint);
 PERFORM pg_temp.expect('other strain unaffected', pg_temp.available(lion), 0::bigint);

 -- Unknown volume, quarantine, wrong stage and expiry each remove a flask.
 UPDATE public.lots SET remaining_volume_ml = NULL WHERE nocopk = f2;
 PERFORM pg_temp.expect('unknown volume', pg_temp.available(oyster), 4::bigint);
 UPDATE public.lots SET remaining_volume_ml = 39, status = 'Colonizing' WHERE nocopk = f2;
 PERFORM pg_temp.expect('stage', pg_temp.available(oyster), 4::bigint);
 UPDATE public.lots SET status = 'Fridge', location_id = (SELECT nocopk FROM public.locations WHERE name = 'LC-Quarantine')
  WHERE nocopk = f2;
 PERFORM pg_temp.expect('quarantine', pg_temp.available(oyster), 4::bigint);
 UPDATE public.lots SET location_id = fridge, use_by = CURRENT_DATE - 1 WHERE nocopk = f2;
 PERFORM pg_temp.expect('expired', pg_temp.available(oyster), 4::bigint);
 UPDATE public.lots SET use_by = CURRENT_DATE + 80 WHERE nocopk = f2;

 -- Intake holds specific flasks, earliest use-by first.
 PERFORM pg_temp.expect('admit', pg_temp.ingest('9001', oyster, 5, 'processing', 1), 'applied');
 PERFORM pg_temp.expect('held', pg_temp.held('9001'), 5::bigint);
 PERFORM pg_temp.expect('fefo', (SELECT syringes FROM public.mp_lc_allocations WHERE external_order_id = '9001' AND lot_id = f1), 4);
 PERFORM pg_temp.expect('net', pg_temp.available(oyster), 1::bigint);
 PERFORM pg_temp.expect('duplicate event', pg_temp.ingest('9001', oyster, 5, 'processing', 1), 'duplicate');
 PERFORM pg_temp.expect('stale event', pg_temp.ingest('9001', oyster, 5, 'pending', 0), 'stale');
 PERFORM pg_temp.expect('held once', pg_temp.held('9001'), 5::bigint);
 -- A later revision replaces the reservation rows without moving or doubling the hold.
 PERFORM pg_temp.ingest('9001', oyster, 5, 'processing', 2);
 PERFORM pg_temp.expect('held after revision', pg_temp.held('9001'), 5::bigint);
 -- A competing order cannot take the held syringes.
 PERFORM pg_temp.refused(format('SELECT pg_temp.ingest(''9002'', %s, 2, ''processing'', 1)', oyster),
                         'Insufficient sellable operational quantity');

 -- An internal draw may use the cultivation reserve but not held volume.
 PERFORM pg_temp.refused(format('UPDATE public.lots SET remaining_volume_ml = 43 WHERE nocopk = %s', f1),
                         'This flask holds%');
 UPDATE public.lots SET remaining_volume_ml = 44 WHERE nocopk = f1;  -- 4 x 10.5 + 2 residual
 PERFORM pg_temp.expect('reserve used by cultivation', pg_temp.available(oyster), 0::bigint);
 PERFORM pg_temp.refused(format(
  'SELECT public.mp_products_draw_syringes(%s, (SELECT nocopk FROM public.items WHERE item_id=''LC-SYRINGE''), 1, 10, %s, ''x'')',
  f1, fridge), 'This flask holds%');
 UPDATE public.lots SET remaining_volume_ml = 55 WHERE nocopk = f1;

 -- Packaging requires a confirmed order, a held count and an eligible flask of the same strain.
 r := pg_temp.ff('{"action":"queue"}');
 PERFORM pg_temp.expect('queue to prepare', (r->'lines'->0->>'to_prepare')::int, 5);
 PERFORM pg_temp.expect('queue shortage', (r->'lines'->0->>'shortage')::int, 0);
 q := jsonb_build_object('action', 'prepare', 'request_id', '11111111-1111-1111-1111-111111111111',
  'external_order_id', '9001', 'line_id', '1', 'lot_code', 'FLASK-OY-1', 'count', '2', 'location_id', fridge)::text;
 PERFORM pg_temp.refused(format('SELECT pg_temp.ff(%L)', q), 'Only a confirmed%');
 UPDATE public.mp_commerce_orders SET reservation_confirmed = true WHERE external_order_id = '9001';
 PERFORM pg_temp.refused(format('SELECT pg_temp.ff(%L)', q::jsonb || '{"count":"6"}'), 'Enter a count from 1 to 5%');
 PERFORM pg_temp.refused(format('SELECT pg_temp.ff(%L)', q::jsonb || '{"lot_code":"FLASK-LM-1"}'), 'That flask cannot be used%');

 r := pg_temp.ff(q::jsonb);
 PERFORM pg_temp.expect('prepared', r->>'status', 'prepared');
 PERFORM pg_temp.expect('units', jsonb_array_length(r->'products'), 2);
 PERFORM pg_temp.expect('volume and loss', (SELECT remaining_volume_ml FROM public.lots WHERE nocopk = f1), 34::numeric);
 PERFORM pg_temp.expect('still held', pg_temp.held('9001'), 3::bigint);
 PERFORM pg_temp.expect('availability unchanged by packaging', pg_temp.available(oyster), 1::bigint);
 PERFORM pg_temp.expect('expiry', (SELECT max(use_by) FROM public.mp_lc_preparations x
   JOIN public.products p ON p.nocopk = x.product_id), CURRENT_DATE + 90);
 PERFORM pg_temp.expect('labels', (SELECT count(*) FROM public.print_queue
   WHERE product_id IN (SELECT product_id FROM public.mp_lc_preparations))::int, 2);
 PERFORM pg_temp.expect('retry is a duplicate', pg_temp.ff(q::jsonb)->>'status', 'duplicate');
 PERFORM pg_temp.expect('retry drew nothing', (SELECT count(*) FROM public.mp_lc_preparations)::int, 2);

 -- The packaged units belong to this order line.
 PERFORM pg_temp.ingest('9003', oyster, 1, 'processing', 1);
 UPDATE public.mp_commerce_orders SET reservation_confirmed = true WHERE external_order_id = '9003';
 SELECT p.product_id INTO unit_code FROM public.mp_lc_preparations x JOIN public.products p ON p.nocopk = x.product_id
  ORDER BY p.nocopk LIMIT 1;
 PERFORM pg_temp.refused(format('SELECT public.mp_commerce_assign_inventory(%L)', jsonb_build_object(
  'provider', 'woocommerce', 'site_key', 'danks.store', 'external_order_id', '9003', 'line_id', '1',
  'product_code', unit_code, 'operator', 'lc-op', 'method', 'pickup')), 'This syringe was packaged for order 9001%');
 PERFORM pg_temp.ingest('9003', oyster, 1, 'cancelled', 2);
 PERFORM pg_temp.expect('cancel releases', pg_temp.held('9003'), 0::bigint);

 -- The existing fulfillment path assigns them; held counts and availability stay consistent.
 r := public.mp_commerce_assign_inventory(jsonb_build_object('provider', 'woocommerce', 'site_key', 'danks.store',
  'external_order_id', '9001', 'line_id', '1', 'product_code', unit_code, 'operator', 'lc-op', 'method', 'pickup'));
 SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
 PERFORM pg_temp.expect('assigned', r->>'status', 'assigned');
 PERFORM pg_temp.expect('held after assignment', pg_temp.held('9001'), 3::bigint);
 PERFORM pg_temp.expect('available after assignment', pg_temp.available(oyster), 1::bigint);
 PERFORM pg_temp.expect('partial', (SELECT sum(quantity)::int FROM public.mp_commerce_reservations
   WHERE external_order_id = '9001'), 4);

 -- Cancellation after partial packaging: the packaged unit is sellable stock again, volume is not restored.
 BEGIN  -- rolled back below by the raised marker
 PERFORM pg_temp.ingest('9001', oyster, 5, 'cancelled', 3);
 PERFORM pg_temp.expect('volume kept', (SELECT remaining_volume_ml FROM public.lots WHERE nocopk = f1), 34::numeric);
 PERFORM pg_temp.expect('holds released', pg_temp.held('9001'), 0::bigint);
 PERFORM pg_temp.expect('earmarks released', (SELECT count(*) FROM public.mp_lc_preparations WHERE released_at IS NULL)::int, 0);
 -- 1 finished unit still in stock + floor((34-12)/10.5)=2 + 2
 PERFORM pg_temp.expect('after cancel', pg_temp.available(oyster), 5::bigint);
 RAISE EXCEPTION 'undo' USING ERRCODE = 'ZZ999';
 EXCEPTION WHEN SQLSTATE 'ZZ999' THEN NULL;
 END;

 -- A measured loss removes capacity, keeps other strains apart and shows the shortage.
 r := pg_temp.ff('{"action":"record_loss","lot_code":"FLASK-OY-2","remaining_ml":"5","note":"Synthetic spill"}');
 PERFORM pg_temp.expect('loss recorded', (SELECT remaining_volume_ml FROM public.lots WHERE nocopk = f2), 5::numeric);
 PERFORM pg_temp.expect('loss event', (SELECT count(*) > 0 FROM public.events WHERE type = 'LcVolumeLoss'), true);
 PERFORM pg_temp.expect('no availability', pg_temp.available(oyster), 0::bigint);
 PERFORM pg_temp.expect('shortage visible',
   (SELECT (x->>'shortage')::int > 0 FROM jsonb_array_elements(r->'lines') x WHERE x->>'external_order_id' = '9001'), true);
 PERFORM pg_temp.refused(format('SELECT pg_temp.ff(%L)', '{"action":"record_loss","lot_code":"FLASK-OY-2","remaining_ml":"50","note":"x"}'::jsonb),
                         'A loss cannot increase%');

 -- Mixed mature culture: a second strain holds only its own flask.
 PERFORM pg_temp.lc(spec || jsonb_build_object('ecommerce_id', lion, 'eligibility_category', 'functional',
   'eligibility_note', 'Synthetic culinary lions mane'));
 PERFORM pg_temp.expect('functional capacity', pg_temp.available(lion), 8::bigint);
 PERFORM pg_temp.ingest('9004', lion, 2, 'processing', 1);
 PERFORM pg_temp.expect('functional held', pg_temp.held('9004'), 2::bigint);
 PERFORM pg_temp.expect('gourmet hold unchanged', (SELECT count(*) FROM public.mp_lc_allocations
   WHERE external_order_id = '9001' AND lot_id = f3)::int, 0);

 -- Disabling stops new sales and keeps commitments.
 PERFORM pg_temp.lc(jsonb_build_object('action', 'disable', 'ecommerce_id', lion, 'expected_revision', '1'));
 PERFORM pg_temp.expect('disabled', pg_temp.available(lion), 0::bigint);
 PERFORM pg_temp.expect('commitment kept', pg_temp.held('9004'), 2::bigint);
END $$;

-- The catalog operator may manage specifications but reads no table and cannot package.
DO $$ BEGIN
 IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'mp_catalog_operator') AND (
    NOT has_function_privilege('mp_catalog_operator', 'public.mp_lc_admin(jsonb)', 'EXECUTE')
    OR has_function_privilege('mp_catalog_operator', 'public.mp_lc_fulfillment(jsonb)', 'EXECUTE')
    OR has_table_privilege('mp_catalog_operator', 'public.mp_lc_specs', 'SELECT')) THEN
  RAISE EXCEPTION 'Privileges';
 END IF;
END $$;
ROLLBACK;
