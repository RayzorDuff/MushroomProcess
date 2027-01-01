\set ON_ERROR_STOP on
-- 125 material transformations (#98-#101). Synthetic placeholder material only; rolled back.
BEGIN;

CREATE TEMP TABLE t125(name text PRIMARY KEY, id bigint) ON COMMIT DROP;
CREATE FUNCTION pg_temp.id(text) RETURNS bigint LANGUAGE sql AS $$ SELECT id FROM t125 WHERE name = $1 $$;
CREATE FUNCTION pg_temp.ok(boolean, text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF $1 IS NOT TRUE THEN RAISE EXCEPTION 'FAILED: %', $2; END IF; END $$;
-- Everything the operation may touch, so a refusal can be proven to change nothing.
CREATE FUNCTION pg_temp.fingerprint() RETURNS text LANGUAGE sql AS $$
  SELECT md5(concat_ws('|', (SELECT string_agg(l::text, ',' ORDER BY l.nocopk) FROM public.lots l),
    (SELECT string_agg(p::text, ',' ORDER BY p.nocopk) FROM public.products p), (SELECT count(*) FROM public.events),
    (SELECT count(*) FROM public.mp_material_transformations), (SELECT count(*) FROM public.mp_material_transformation_inputs),
    (SELECT count(*) FROM public.mp_material_transformation_outputs))) $$;
CREATE FUNCTION pg_temp.refused(p_call text, p jsonb, p_expected text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE before text := pg_temp.fingerprint();
BEGIN
  BEGIN
    EXECUTE format('SELECT public.%I($1)', p_call) USING p;
  EXCEPTION WHEN OTHERS THEN
    IF position(p_expected IN SQLERRM) = 0 THEN RAISE EXCEPTION 'Expected "%", got "%"', p_expected, SQLERRM; END IF;
    PERFORM pg_temp.ok(pg_temp.fingerprint() = before, 'refusal changed data: ' || p_expected);
    RETURN;
  END;
  RAISE EXCEPTION 'Not refused: %', p_expected;
END $$;
CREATE FUNCTION pg_temp.req(p_type text, p_key text, p jsonb) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('type', p_type, 'idempotency_key', p_key, 'operator', 'Tester <T125@example.test>') || p $$;
CREATE FUNCTION pg_temp.lot(p_name text, p_qty numeric) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('lot_nocopk', pg_temp.id(p_name), 'quantity', p_qty) $$;
CREATE FUNCTION pg_temp.keep(p_result jsonb, VARIADIC p_names text[]) RETURNS void LANGUAGE sql AS $$
  INSERT INTO t125 SELECT p_names[n::int], coalesce((o->>'lot_nocopk')::bigint, (o->>'product_nocopk')::bigint)
  FROM jsonb_array_elements(p_result->'outputs') WITH ORDINALITY x(o, n) WHERE p_names[n::int] IS NOT NULL $$;
CREATE FUNCTION pg_temp.left_of(p_name text) RETURNS numeric LANGUAGE sql AS $$
  SELECT remaining_quantity FROM public.v_material_lots WHERE lot_nocopk = pg_temp.id(p_name) $$;

INSERT INTO public.locations(name, active, type)
SELECT n, true, 'Storage' FROM unnest(ARRAY['Products Storage','Consumed','Freeze Dryer']) n
WHERE NOT EXISTS (SELECT 1 FROM public.locations l WHERE l.name = n);
INSERT INTO public.items(item_id, name, category, active) SELECT 'TRAY-FREEZE', 'Synthetic tray', 'freezer_tray', true
WHERE NOT EXISTS (SELECT 1 FROM public.items WHERE item_id = 'TRAY-FREEZE');
INSERT INTO public.strains(strain_id, species_strain, active, regulated) VALUES
  ('T125-A', 'Synthetic gourmet A', true, false), ('T125-B', 'Synthetic gourmet B', true, false), ('T125-R', 'Synthetic regulated', true, true);
INSERT INTO t125 SELECT 'strain' || right(strain_id, 1), nocopk FROM public.strains WHERE strain_id LIKE 'T125-%';
INSERT INTO t125 SELECT 'storage', min(nocopk) FROM public.locations WHERE name = 'Products Storage';
INSERT INTO t125 SELECT 'consumed', min(nocopk) FROM public.locations WHERE name = 'Consumed';
INSERT INTO t125 SELECT 'dryer', min(nocopk) FROM public.locations WHERE name = 'Freeze Dryer';
INSERT INTO t125 SELECT item_id, nocopk FROM public.items WHERE item_id LIKE 'PKG-%' OR item_id = 'TRAY-FREEZE';

INSERT INTO public.lots(lot_id, strain_id, item_category_mat, status, vendor_name, vendor_batch, qty)
SELECT 'T125-ORIGIN-' || s, pg_temp.id('strain' || s), 'fruiting_block', 'Consumed', 'Synthetic Vendor', 'B-' || s, 1
FROM unnest(ARRAY['A','B','R']) s;
INSERT INTO t125 SELECT 'origin' || right(lot_id, 1), nocopk FROM public.lots WHERE lot_id LIKE 'T125-ORIGIN-%';
WITH made AS (
  INSERT INTO public.products(product_id, item_id, name_mat, item_category_mat, net_weight_g, net_weight_oz, tray_state,
                              storage_location_id, origin_lot_ids_json, strain_id, use_by)
  SELECT 'T125-TRAY-' || n, pg_temp.id('TRAY-FREEZE'), 'Tray', 'freezer_tray', w, w / 28.349523125, 'freezer_tray', pg_temp.id('storage'),
         jsonb_build_array('T125-ORIGIN-' || s)::text, pg_temp.id('strain' || s), current_date + 365
  FROM (VALUES ('1','A',100), ('2','A',60), ('3','B',50), ('4','R',40), ('5','A',30), ('6','A',25)) v(n, s, w) RETURNING nocopk, product_id, origin_lot_ids_json)
INSERT INTO t125 SELECT 'tray' || right(product_id, 1), nocopk FROM made;
INSERT INTO public._m2m_products_lots_origin_lots(products_id, lots_id)
SELECT p.nocopk, l.nocopk FROM public.products p JOIN public.lots l ON p.origin_lot_ids_json::jsonb ? l.lot_id WHERE p.product_id LIKE 'T125-TRAY-%';

-- === #98: phases, units, branch and rejoin, residuals ===
INSERT INTO t125 SELECT 'batch', public.mp_products_start_extraction_batch(pg_temp.id('tray1'), 100, 'Placeholder liquid', 500, 'test');
SELECT pg_temp.ok(pg_temp.left_of('batch') = 100, 'an existing extraction batch starts with its measured weight');

SELECT pg_temp.refused('mp_material_transform', pg_temp.req('separation', 'x1', jsonb_build_object('inputs', jsonb_build_array(pg_temp.lot('batch', 101)),
  'outputs', '[{"class":"marc","quantity":1}]'::jsonb)), 'has 100 g left');
SELECT pg_temp.refused('mp_material_transform', pg_temp.req('separation', 'x1', jsonb_build_object('inputs', jsonb_build_array(pg_temp.lot('batch', 100)),
  'outputs', '[{"class":"liquid_extract","quantity":400,"unit":"g"}]'::jsonb)), 'is measured in ml');
SELECT pg_temp.refused('mp_material_transform', pg_temp.req('separation', 'x1', jsonb_build_object('inputs', jsonb_build_array(pg_temp.lot('batch', 100)),
  'outputs', '[{"class":"extract_powder","quantity":4}]'::jsonb)), 'does not produce');
SELECT pg_temp.refused('mp_material_transform', pg_temp.req('drying', 'x1', jsonb_build_object('inputs', jsonb_build_array(pg_temp.lot('batch', 100)),
  'outputs', '[{"class":"extract_powder","quantity":4}]'::jsonb)), 'does not accept');
SELECT pg_temp.refused('mp_material_transform', pg_temp.req('separation', 'x1', jsonb_build_object('inputs', jsonb_build_array(pg_temp.lot('batch', 100)))), 'At least one measured output');
SELECT pg_temp.refused('mp_material_transform', pg_temp.req('separation', 'x1', jsonb_build_object('inputs',
  jsonb_build_array(pg_temp.lot('batch', 50), pg_temp.lot('batch', 50)), 'outputs', '[{"class":"marc","quantity":1}]'::jsonb)), 'only once');
SELECT pg_temp.refused('mp_material_transform', pg_temp.req('separation', 'x1', jsonb_build_object('inputs', jsonb_build_array(pg_temp.lot('batch', 100)),
  'outputs', '[{"class":"marc","quantity":"NaN"}]'::jsonb)), 'greater than zero');
SELECT pg_temp.refused('mp_material_transform', pg_temp.req('separation', NULL, '{}'), 'idempotency key');
SELECT pg_temp.refused('mp_material_transform', pg_temp.req('separation', 'x1', '{"operator":" "}'), 'operator is required');
SELECT pg_temp.refused('mp_material_transform', pg_temp.req('separation', 'x1', jsonb_build_object('occurred_at', now() + interval '1 day')), 'in the future');
SELECT pg_temp.refused('mp_material_transform', pg_temp.req('separation', 'x1', jsonb_build_object('inputs',
  jsonb_build_array(pg_temp.lot('batch', 100) || '{"expected_remaining":90}'), 'outputs', '[{"class":"marc","quantity":1}]'::jsonb)), 'Refresh and try again');

CREATE TEMP TABLE first ON COMMIT DROP AS SELECT pg_temp.req('separation', 'sep-1', jsonb_build_object(
  'inputs', jsonb_build_array(pg_temp.lot('batch', 100) || '{"expected_remaining":100}'),
  'outputs', '[{"class":"liquid_extract","quantity":420},{"class":"marc","quantity":130},{"class":"spent_material","quantity":5,"disposition":"disposed"}]'::jsonb)) AS body;
SELECT pg_temp.keep(public.mp_material_transform(body), 'liquid1', 'marc1') FROM first;
DO $$
DECLARE r jsonb; f text := pg_temp.fingerprint(); l public.lots%ROWTYPE;
BEGIN
  SELECT public.mp_material_transform(body) INTO r FROM first;
  PERFORM pg_temp.ok((r->>'replayed')::boolean AND f = pg_temp.fingerprint(), 'a repeated request returns the first result');
  PERFORM pg_temp.ok(r->'outputs'->2->>'disposition' = 'disposed' AND r->'outputs'->2->'lot_nocopk' = 'null', 'disposed residue has no Lot but is recorded');
  PERFORM pg_temp.refused('mp_material_transform', (SELECT body || '{"notes":"other"}' FROM first), 'different request');
  SELECT * INTO l FROM public.lots WHERE nocopk = pg_temp.id('batch');
  PERFORM pg_temp.ok(l.status = 'Consumed' AND l.location_id = pg_temp.id('consumed') AND l.remaining_weight_g = 0
    AND l.material_weight_g = 100 AND l.solvent_volume_ml = 500, 'the batch is consumed and keeps its original measurements');
  SELECT * INTO l FROM public.lots WHERE nocopk = pg_temp.id('liquid1');
  PERFORM pg_temp.ok(l.total_volume_ml = 420 AND l.remaining_volume_ml = 420 AND l.material_weight_g IS NULL AND l.unit_size IS NULL
    AND l.lot_id ~ '^LOT-' AND l.status = 'Extraction' AND l.source_lot_id = pg_temp.id('batch')
    AND l.inoculated_at IS NULL AND l.firstharvested_at IS NULL, 'a liquid fraction has volume, its own Lot ID and no borrowed dates');
  PERFORM pg_temp.ok(l.strain_id = pg_temp.id('strainA') AND l.vendor_name = 'Synthetic Vendor' AND l.vendor_batch = 'B-A'
    AND l.parents_json::jsonb ? 'T125-ORIGIN-A', 'strain, vendor and origin are inherited');
  PERFORM pg_temp.ok((SELECT count(*) = 1 FROM public.events e WHERE e.type = 'MaterialTransformation' AND e.operator = 't125@example.test')
    AND (SELECT count(*) = 3 FROM public._m2m_lots_events_events m JOIN public.events e ON e.nocopk = m.events_id
         WHERE e.type = 'MaterialTransformation'), 'one event links the source and both new Lots');
END $$;

-- One marc Lot feeds two sequential phases; the fractions rejoin.
SELECT pg_temp.keep(public.mp_material_transform(pg_temp.req('aqueous_extraction', 'aq-1', jsonb_build_object(
  'inputs', jsonb_build_array(pg_temp.lot('marc1', 80)), 'additions', '[{"description":"Placeholder liquid","quantity":300,"unit":"ml"}]'::jsonb,
  'outputs', '[{"class":"aqueous_extract","quantity":250},{"class":"marc","quantity":90}]'::jsonb))), 'aqueous1', 'marc2');
SELECT pg_temp.ok(pg_temp.left_of('marc1') = 50 AND (SELECT status FROM public.lots WHERE nocopk = pg_temp.id('marc1')) = 'Extraction', 'a partly used Lot stays active');
SELECT pg_temp.keep(public.mp_material_transform(pg_temp.req('ultrasound_assisted_extraction', 'uae-1', jsonb_build_object(
  'inputs', jsonb_build_array(pg_temp.lot('marc1', 50)), 'outputs', '[{"class":"liquid_extract","quantity":70}]'::jsonb))), 'liquid2');
SELECT pg_temp.refused('mp_material_transform', pg_temp.req('combination', 'x2', jsonb_build_object(
  'inputs', jsonb_build_array(pg_temp.lot('liquid1', 420), pg_temp.lot('aqueous1', 250)), 'outputs', '[{"class":"combined_extract","quantity":671}]'::jsonb)), 'do not balance');
SELECT pg_temp.keep(public.mp_material_transform(pg_temp.req('combination', 'comb-1', jsonb_build_object(
  'inputs', jsonb_build_array(pg_temp.lot('liquid1', 420), pg_temp.lot('aqueous1', 250), pg_temp.lot('liquid2', 70)),
  'loss', '{"quantity":2,"reason":"Held in vessel"}'::jsonb, 'outputs', '[{"class":"combined_extract","quantity":735}]'::jsonb))), 'combined');
SELECT pg_temp.ok((SELECT removed_quantity = 3 AND loss_quantity = 2 AND input_total = 740 FROM public.mp_material_transformations WHERE idempotency_key = 'comb-1')
  AND (SELECT source_lot_id IS NULL FROM public.lots WHERE nocopk = pg_temp.id('combined')), 'a merge keeps every parent in the ledger and accounts for the difference');
SELECT pg_temp.keep(public.mp_material_transform(pg_temp.req('concentration', 'conc-1', jsonb_build_object(
  'inputs', jsonb_build_array(pg_temp.lot('combined', 735)), 'outputs', '[{"class":"concentrated_extract","quantity":120}]'::jsonb))), 'concentrate');

-- Retained and disposed residue are both auditable.
SELECT pg_temp.refused('mp_material_transform', pg_temp.req('disposal', 'x3', jsonb_build_object('inputs', jsonb_build_array(pg_temp.lot('marc2', 90)))), 'reason in notes');
SELECT public.mp_material_transform(pg_temp.req('disposal', 'disp-1', jsonb_build_object('notes', 'Composted', 'inputs', jsonb_build_array(pg_temp.lot('marc2', 90)))));
SELECT pg_temp.ok((SELECT status = 'Retired' AND retired_at IS NOT NULL AND remaining_weight_g = 0 FROM public.lots WHERE nocopk = pg_temp.id('marc2'))
  AND (SELECT sum(o.quantity) = 90 FROM public.mp_material_transformation_outputs o JOIN public.mp_material_transformations t USING (transformation_id)
       WHERE t.idempotency_key = 'disp-1' AND o.disposition = 'disposed'), 'disposal retires the Lot and records the quantity');

-- === #99: freeze dryer, extract powder ===
SELECT pg_temp.refused('mp_material_move_to_freeze_dryer', jsonb_build_object('lot_nocopk', pg_temp.id('concentrate'), 'location_id', pg_temp.id('storage'), 'operator', 'a'), 'not an active Freeze Dryer');
SELECT pg_temp.refused('mp_material_move_to_freeze_dryer', jsonb_build_object('lot_nocopk', pg_temp.id('batch'), 'location_id', pg_temp.id('dryer'), 'operator', 'a'), 'not a liquid extract');
SELECT public.mp_material_move_to_freeze_dryer(jsonb_build_object('lot_nocopk', pg_temp.id('concentrate'), 'location_id', pg_temp.id('dryer'), 'operator', 'a'));
SELECT pg_temp.ok((public.mp_material_move_to_freeze_dryer(jsonb_build_object('lot_nocopk', pg_temp.id('concentrate'), 'location_id', pg_temp.id('dryer'), 'operator', 'a'))->>'replayed')::boolean
  AND (SELECT count(*) = 1 FROM public.events WHERE type = 'MovedToFreezeDryer' AND lot_id = pg_temp.id('concentrate')), 'a repeated freeze dryer move adds no event');
SELECT pg_temp.refused('mp_material_transform', pg_temp.req('drying', 'x4', jsonb_build_object('inputs', jsonb_build_array(pg_temp.lot('concentrate', 120)),
  'outputs', jsonb_build_array(jsonb_build_object('class', 'extract_powder', 'quantity', 20, 'use_by', current_date + 999)))), 'later than the input material allows');
SELECT pg_temp.keep(public.mp_material_transform(pg_temp.req('drying', 'dry-1', jsonb_build_object(
  'inputs', jsonb_build_array(pg_temp.lot('concentrate', 120)), 'outputs', '[{"class":"extract_powder","quantity":20}]'::jsonb))), 'xpowder');
SELECT pg_temp.ok((SELECT item_category_mat = 'extract_powder' AND status = 'Stored' AND material_weight_g = 20 AND total_volume_ml IS NULL
  FROM public.lots WHERE nocopk = pg_temp.id('xpowder')), 'dry extract is a powder Lot in grams');

-- === #100: mushroom powder is a different material ===
SELECT pg_temp.refused('mp_material_transform', pg_temp.req('milling', 'x5', jsonb_build_object('inputs', jsonb_build_array(
  jsonb_build_object('product_nocopk', pg_temp.id('tray2'), 'quantity', 59)), 'outputs', '[{"class":"mushroom_powder","quantity":50}]'::jsonb)), 'used whole');
SELECT pg_temp.refused('mp_material_transform', pg_temp.req('milling', 'x5', jsonb_build_object('inputs', jsonb_build_array(
  jsonb_build_object('product_nocopk', pg_temp.id('tray2'), 'quantity', 60)), 'outputs', '[{"class":"extract_powder","quantity":50}]'::jsonb)), 'does not produce');
SELECT pg_temp.refused('mp_material_transform', pg_temp.req('milling', 'x5', jsonb_build_object('inputs', jsonb_build_array(
  jsonb_build_object('product_nocopk', pg_temp.id('tray2'), 'quantity', 60), jsonb_build_object('product_nocopk', pg_temp.id('tray3'), 'quantity', 50)),
  'outputs', '[{"class":"mushroom_powder","quantity":100}]'::jsonb)), 'different strains');
SELECT pg_temp.refused('mp_material_transform', pg_temp.req('milling', 'x5', jsonb_build_object('inputs', jsonb_build_array(
  jsonb_build_object('product_nocopk', pg_temp.id('tray4'), 'quantity', 40)), 'outputs', '[{"class":"mushroom_powder","quantity":30}]'::jsonb)), 'regulated material');
SELECT pg_temp.keep(public.mp_material_transform(pg_temp.req('milling', 'mill-1', jsonb_build_object('inputs', jsonb_build_array(
  jsonb_build_object('product_nocopk', pg_temp.id('tray2'), 'quantity', 60)), 'loss', '{"quantity":1,"reason":"Mill residue"}'::jsonb,
  'outputs', '[{"class":"mushroom_powder","quantity":59}]'::jsonb))), 'mpowder');
SELECT pg_temp.ok((SELECT net_weight_g = 0 AND tray_state = 'empty_tray' AND storage_location_id = pg_temp.id('consumed') FROM public.products WHERE nocopk = pg_temp.id('tray2'))
  AND (SELECT parents_json::jsonb ? 'T125-ORIGIN-A' AND source_lot_id IS NULL FROM public.lots WHERE nocopk = pg_temp.id('mpowder')), 'the tray is emptied and its harvest origin is kept');

SELECT pg_temp.refused('mp_material_transform', pg_temp.req('transfer', 'x6', jsonb_build_object('inputs', jsonb_build_array(pg_temp.lot('mpowder', 9), pg_temp.lot('xpowder', 9)),
  'outputs', '[{"class":"mushroom_powder","quantity":18}]'::jsonb)), 'blending is not supported');
SELECT pg_temp.refused('mp_material_transform', pg_temp.req('transfer', 'x6', jsonb_build_object('inputs', jsonb_build_array(pg_temp.lot('mpowder', 9)),
  'outputs', '[{"class":"extract_powder","quantity":9}]'::jsonb)), 'keeps the material class');
SELECT pg_temp.refused('mp_material_transform', pg_temp.req('transfer', 'x6', jsonb_build_object('inputs', jsonb_build_array(pg_temp.lot('mpowder', 9)),
  'outputs', '[{"class":"mushroom_powder","quantity":8}]'::jsonb)), 'do not balance');
SELECT pg_temp.refused('mp_material_transform', pg_temp.req('transfer', 'x6', jsonb_build_object('inputs', jsonb_build_array(pg_temp.lot('mpowder', 9)),
  'additions', '[{"description":"Filler","quantity":1,"unit":"g"}]'::jsonb, 'outputs', '[{"class":"mushroom_powder","quantity":10}]'::jsonb)), 'does not take added material');

-- === Packaging: powder and capsules ===
SELECT pg_temp.refused('mp_material_transform', pg_temp.req('packaging', 'x7', jsonb_build_object('inputs', jsonb_build_array(pg_temp.lot('xpowder', 10)), 'outputs',
  jsonb_build_array(jsonb_build_object('package_item_id', pg_temp.id('PKG-MUSHROOM-POWDER'), 'net_weight_g', 10, 'use_by', current_date + 90)))), 'cannot be filled from');
SELECT pg_temp.refused('mp_material_transform', pg_temp.req('packaging', 'x7', jsonb_build_object('inputs', jsonb_build_array(pg_temp.lot('xpowder', 10)), 'outputs',
  jsonb_build_array(jsonb_build_object('package_item_id', pg_temp.id('PKG-EXTRACT-CAPSULE'), 'net_weight_g', 10, 'use_by', current_date + 90)))), 'number of capsules');
SELECT pg_temp.refused('mp_material_transform', pg_temp.req('packaging', 'x7', jsonb_build_object('inputs', jsonb_build_array(pg_temp.lot('xpowder', 10)), 'outputs',
  jsonb_build_array(jsonb_build_object('package_item_id', pg_temp.id('PKG-EXTRACT-POWDER'), 'net_weight_g', 3, 'package_count', 3, 'use_by', current_date + 90)))), 'do not balance');
SELECT pg_temp.refused('mp_material_transform', pg_temp.req('packaging', 'x7', jsonb_build_object('inputs', jsonb_build_array(pg_temp.lot('xpowder', 10)), 'outputs',
  jsonb_build_array(jsonb_build_object('package_item_id', pg_temp.id('PKG-EXTRACT-POWDER'), 'net_weight_g', 10)))), 'needs a use-by date');
SELECT pg_temp.refused('mp_material_transform', pg_temp.req('packaging', 'x7', jsonb_build_object('inputs', jsonb_build_array(pg_temp.lot('xpowder', 10)), 'outputs',
  jsonb_build_array(jsonb_build_object('package_item_id', pg_temp.id('TRAY-FREEZE'), 'net_weight_g', 10, 'use_by', current_date + 90)))), 'powder or capsule package Item');
SELECT pg_temp.keep(public.mp_material_transform(pg_temp.req('packaging', 'pack-1', jsonb_build_object('inputs', jsonb_build_array(pg_temp.lot('xpowder', 20)),
  'loss', '{"quantity":0.5,"reason":"Filling loss"}'::jsonb, 'outputs', jsonb_build_array(
    jsonb_build_object('package_item_id', pg_temp.id('PKG-EXTRACT-POWDER'), 'net_weight_g', 5, 'package_count', 2, 'use_by', current_date + 90),
    jsonb_build_object('package_item_id', pg_temp.id('PKG-EXTRACT-CAPSULE'), 'net_weight_g', 9.5, 'unit_count', 30, 'use_by', current_date + 90))))), 'pack1', 'pack2', 'caps1');
SELECT pg_temp.keep(public.mp_material_transform(pg_temp.req('packaging', 'pack-2', jsonb_build_object('inputs', jsonb_build_array(pg_temp.lot('mpowder', 10)),
  'outputs', jsonb_build_array(jsonb_build_object('package_item_id', pg_temp.id('PKG-MUSHROOM-CAPSULE'), 'net_weight_g', 10, 'unit_count', 20, 'use_by', current_date + 90))))), 'caps2');
DO $$
DECLARE p public.products%ROWTYPE;
BEGIN
  SELECT * INTO p FROM public.products WHERE nocopk = pg_temp.id('caps1');
  PERFORM pg_temp.ok(p.product_id ~ '^PROD-' AND p.net_weight_g = 9.5 AND p.package_size = '30 capsules' AND p.item_category_mat = 'powder_package'
    AND p.strain_id = pg_temp.id('strainA') AND p.storage_location_id = pg_temp.id('storage'), 'a capsule package is an ordinary Product');
  PERFORM pg_temp.ok((SELECT bool_and(EXISTS (SELECT 1 FROM public._m2m_products_lots_origin_lots m WHERE m.products_id = p.nocopk AND m.lots_id = pg_temp.id(n)))
    FROM unnest(ARRAY['xpowder','concentrate','combined','liquid1','liquid2','aqueous1','marc1','batch','originA']) n), 'the package lists every upstream Lot');
  PERFORM pg_temp.ok((SELECT array_agg(DISTINCT source_code) @> ARRAY['T125-TRAY-1','T125-ORIGIN-A'] AND count(*) FILTER (WHERE relationship = 'combination') = 3
    FROM public.mp_material_trace('product', p.nocopk)), 'the trace passes the merge and reaches the harvest origin');
  PERFORM pg_temp.ok((SELECT bool_or(target_kind = 'product' AND target_id = p.nocopk) FROM public.mp_material_trace('lot', pg_temp.id('originA'), 'downstream')),
    'the origin Lot finds the package');
  PERFORM pg_temp.ok((SELECT array_agg(DISTINCT class_key) = ARRAY['mushroom_powder'] FROM public.mp_material_transformation_outputs WHERE product_id = pg_temp.id('caps2')),
    'capsules know which powder they hold');
  PERFORM pg_temp.ok((SELECT count(*) = 3 FROM public.vc_products WHERE nocopk IN (pg_temp.id('pack1'), pg_temp.id('caps1'), pg_temp.id('caps2'))), 'packages appear in the Products view');
END $$;
SELECT pg_temp.refused('mp_material_reverse', jsonb_build_object('idempotency_key', 'r0', 'operator', 'a', 'reason', 'x', 'transformation_id',
  (SELECT transformation_id FROM public.mp_material_transformations WHERE idempotency_key = 'pack-1')), 'not by reversal');

-- === Existing freezer-tray packaging is unchanged and cannot take powder Items ===
DO $$
DECLARE dried bigint;
BEGIN
  BEGIN
    PERFORM public.mp_products_package_freeze_dried_basic(ARRAY[pg_temp.id('tray5')], pg_temp.id('PKG-EXTRACT-POWDER'), 5, 1, pg_temp.id('storage'), NULL, 'a');
    RAISE EXCEPTION 'tray packaged as extract powder';
  EXCEPTION WHEN raise_exception THEN
    IF position('not a freeze-dried product item' IN SQLERRM) = 0 THEN RAISE; END IF;
  END;
  INSERT INTO public.items(item_id, name, category, active) VALUES ('T125-DRIED', 'Synthetic dried', 'freezedriedmushrooms', true) RETURNING nocopk INTO dried;
  PERFORM pg_temp.ok(public.mp_products_package_freeze_dried_basic(ARRAY[pg_temp.id('tray5')], dried, 10, 2, pg_temp.id('storage'), NULL, 'a') = 2, 'freeze-dried packaging still works');
  PERFORM pg_temp.ok((SELECT count(*) >= 2 FROM public.mp_material_trace('product', pg_temp.id('tray5'), 'downstream') WHERE relationship = 'packaged_from'), 'and is part of the trace');
END $$;

-- === Corrections ===
SELECT pg_temp.keep(public.mp_material_transform(pg_temp.req('milling', 'mill-2', jsonb_build_object('inputs', jsonb_build_array(
  jsonb_build_object('product_nocopk', pg_temp.id('tray6'), 'quantity', 25)), 'outputs', '[{"class":"mushroom_powder","quantity":24}]'::jsonb))), 'wrong');
SELECT pg_temp.keep(public.mp_material_transform(pg_temp.req('transfer', 'split-1', jsonb_build_object('inputs', jsonb_build_array(pg_temp.lot('wrong', 24)),
  'outputs', '[{"class":"mushroom_powder","quantity":14},{"class":"mushroom_powder","quantity":10}]'::jsonb))), 'part1', 'part2');
CREATE FUNCTION pg_temp.undo(p_key text, p_new text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('idempotency_key', p_new, 'operator', 'a', 'reason', 'Wrong entry', 'transformation_id',
    (SELECT transformation_id FROM public.mp_material_transformations WHERE idempotency_key = p_key)) $$;
SELECT pg_temp.refused('mp_material_reverse', pg_temp.undo('mill-2', 'r1'), 'reverse the later steps first');
SELECT public.mp_material_reverse(pg_temp.undo('split-1', 'r2'));
SELECT pg_temp.ok((public.mp_material_reverse(pg_temp.undo('split-1', 'r2'))->>'replayed')::boolean, 'a repeated reversal is a replay');
SELECT pg_temp.refused('mp_material_reverse', pg_temp.undo('split-1', 'r3'), 'already reversed');
SELECT pg_temp.refused('mp_material_reverse', pg_temp.undo('r2', 'r3'), 'cannot be reversed');
SELECT public.mp_material_reverse(pg_temp.undo('mill-2', 'r4'));
SELECT pg_temp.ok((SELECT net_weight_g = 25 AND tray_state = 'freezer_tray' AND storage_location_id = pg_temp.id('storage') FROM public.products WHERE nocopk = pg_temp.id('tray6'))
  AND (SELECT count(*) = 3 FROM public.lots WHERE nocopk IN (pg_temp.id('wrong'), pg_temp.id('part1'), pg_temp.id('part2')) AND status = 'Retired' AND remaining_weight_g = 0)
  AND NOT EXISTS (SELECT 1 FROM public.mp_material_trace('product', pg_temp.id('tray6'), 'downstream')), 'reversal restores the tray and removes the edge, not the history');
SELECT pg_temp.refused('mp_material_transform', pg_temp.req('transfer', 'x8', jsonb_build_object('inputs', jsonb_build_array(pg_temp.lot('part1', 1)),
  'outputs', '[{"class":"mushroom_powder","quantity":1}]'::jsonb)), 'no longer active');

-- Two draws on one Lot; undoing the first after the second restores an active Lot.
SELECT public.mp_material_transform(pg_temp.req('disposal', 'd-a', jsonb_build_object('notes', 'a', 'inputs', jsonb_build_array(pg_temp.lot('mpowder', 9)))));
SELECT public.mp_material_transform(pg_temp.req('disposal', 'd-b', jsonb_build_object('notes', 'b', 'inputs', jsonb_build_array(pg_temp.lot('mpowder', 40)))));
SELECT public.mp_material_reverse(pg_temp.undo('d-a', 'r5'));
SELECT pg_temp.ok((SELECT status = 'Stored' AND retired_at IS NULL AND remaining_weight_g = 9 AND location_id = pg_temp.id('storage') FROM public.lots WHERE nocopk = pg_temp.id('mpowder')), 'the undone draw is available again');

-- === Missing strain is reported, never guessed; expired material only leaves by disposal ===
DO $$
DECLARE a bigint; b bigint; r jsonb; item bigint := (SELECT item_id FROM public.mp_material_classes WHERE class_key = 'mushroom_powder');
BEGIN
  INSERT INTO public.lots(lot_id, item_id, item_category_mat, status, location_id, qty, material_weight_g, strain_id)
    VALUES ('T125-KNOWN', item, 'mushroom_powder', 'Stored', pg_temp.id('storage'), 1, 5, pg_temp.id('strainA')) RETURNING nocopk INTO a;
  INSERT INTO public.lots(lot_id, item_id, item_category_mat, status, location_id, qty, material_weight_g)
    VALUES ('T125-UNKNOWN', item, 'mushroom_powder', 'Stored', pg_temp.id('storage'), 1, 5) RETURNING nocopk INTO b;
  r := public.mp_material_transform(pg_temp.req('transfer', 'amb', jsonb_build_object('inputs', jsonb_build_array(
    jsonb_build_object('lot_nocopk', a, 'quantity', 5), jsonb_build_object('lot_nocopk', b, 'quantity', 5)), 'outputs', '[{"class":"mushroom_powder","quantity":10}]'::jsonb)));
  PERFORM pg_temp.ok((r->>'provenance_ambiguous')::boolean AND (SELECT strain_id IS NULL FROM public.lots WHERE nocopk = (r->'outputs'->0->>'lot_nocopk')::bigint), 'an unknown strain is not filled in');
  INSERT INTO public.lots(lot_id, item_id, item_category_mat, status, location_id, qty, material_weight_g, use_by)
    VALUES ('T125-OLD', item, 'mushroom_powder', 'Stored', pg_temp.id('storage'), 1, 5, current_date - 1) RETURNING nocopk INTO a;
  PERFORM pg_temp.refused('mp_material_transform', pg_temp.req('transfer', 'x9', jsonb_build_object('inputs', jsonb_build_array(jsonb_build_object('lot_nocopk', a, 'quantity', 5)),
    'outputs', '[{"class":"mushroom_powder","quantity":5}]'::jsonb)), 'past its use-by');
  PERFORM public.mp_material_transform(pg_temp.req('disposal', 'old', jsonb_build_object('notes', 'Expired', 'inputs', jsonb_build_array(jsonb_build_object('lot_nocopk', a, 'quantity', 5)))));
END $$;

-- === A new phase is data, not a schema change ===
INSERT INTO public.mp_transformation_types(type_key, display_name, balance_rule, sort_order) VALUES ('t125_phase', 'Synthetic phase', 'reducing', 999);
INSERT INTO public.mp_transformation_type_classes VALUES ('t125_phase','input','mushroom_powder'), ('t125_phase','output','mushroom_powder');
SELECT pg_temp.ok((public.mp_material_transform(pg_temp.req('t125_phase', 'new-phase', jsonb_build_object('inputs', jsonb_build_array(pg_temp.lot('mpowder', 9)),
  'outputs', '[{"class":"mushroom_powder","quantity":8}]'::jsonb)))->>'removed_quantity')::numeric = 1, 'a phase added as rows works');

-- === Guards, invariants and the page read model ===
DO $$
DECLARE s text; d jsonb;
BEGIN
  FOREACH s IN ARRAY ARRAY['UPDATE public.mp_material_transformations SET notes = ''x''', 'DELETE FROM public.mp_material_transformation_inputs',
      'TRUNCATE public.mp_material_transformation_outputs', 'UPDATE public.lots SET remaining_volume_ml = 9 WHERE nocopk = ' || pg_temp.id('liquid1'),
      'UPDATE public.lots SET item_category_mat = ''extract_powder'' WHERE nocopk = ' || pg_temp.id('mpowder')] LOOP
    BEGIN
      EXECUTE s;
      RAISE EXCEPTION 'not refused: %', s;
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM !~ 'append-only|only through a material transformation' THEN RAISE; END IF;
    END;
  END LOOP;
  PERFORM pg_temp.ok(NOT EXISTS (SELECT 1 FROM public.v_material_lots WHERE NOT balanced), 'every Lot agrees with the ledger');
  PERFORM pg_temp.ok(NOT EXISTS (SELECT 1 FROM public.v_material_transformations_active t JOIN public.mp_transformation_types y USING (type_key)
    CROSS JOIN LATERAL (SELECT coalesce(sum(quantity), 0) q FROM public.mp_material_transformation_outputs o WHERE o.transformation_id = t.transformation_id AND o.unit = t.input_unit) o
    WHERE y.balance_rule <> 'measured' AND t.input_total <> o.q + t.loss_quantity + coalesce(t.removed_quantity, 0)), 'every conserving step balances');
  d := public.mp_material_lot_detail((SELECT lot_id FROM public.lots WHERE nocopk = pg_temp.id('marc1')));
  PERFORM pg_temp.ok(jsonb_array_length(d->'transformations') = 3 AND d->'next_types' = '[]' AND jsonb_array_length(d->'downstream') > 0
    AND jsonb_array_length(d->'upstream') > 0, 'a Lot opens with its history and lineage');
  PERFORM pg_temp.ok(public.mp_material_lot_detail('T125-ORIGIN-A') IS NULL, 'a cultivation Lot is not a material Lot');
END $$;

SELECT '125_material_transformations passed' AS result;
ROLLBACK;
