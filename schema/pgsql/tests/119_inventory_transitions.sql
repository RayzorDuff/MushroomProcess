-- Isolated regression test for 119_inventory_transitions.sql (#82, #76, #148, #210).
-- Synthetic inventory only; every change is rolled back.
\set ON_ERROR_STOP on
BEGIN;

CREATE FUNCTION pg_temp.assert_fails(p_sql text, p_pattern text)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    EXECUTE p_sql;
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE p_pattern THEN
      RAISE EXCEPTION 'Expected error matching "%", got "%"', p_pattern, SQLERRM;
    END IF;
    RETURN;
  END;
  RAISE EXCEPTION 'Expected failure matching "%", but statement succeeded: %', p_pattern, p_sql;
END;
$$;
CREATE FUNCTION pg_temp.retire(p_ids bigint[], p_reason text, p_operator text DEFAULT 'operator119@example.test')
RETURNS jsonb LANGUAGE sql AS $$
  SELECT public.mp_products_retire(jsonb_build_object('product_ids', to_jsonb(p_ids), 'reason', p_reason,
    'operator', p_operator, 'notes', 'T119 note'));
$$;
CREATE FUNCTION pg_temp.retire_fails(p_ids bigint[], p_reason text, p_pattern text, p_operator text DEFAULT 'operator119@example.test')
RETURNS void LANGUAGE sql AS $$
  SELECT pg_temp.assert_fails(format('SELECT pg_temp.retire(%L::bigint[], %L, %L)', p_ids, p_reason, p_operator), p_pattern);
$$;

DO $test$
DECLARE
  loc_store bigint; loc_new bigint;
  it_pack bigint; it_tray bigint; it_block bigint; it_casing bigint; it_coir bigint; it_plain bigint; it_set bigint;
  st bigint; origin bigint; sale bigint;
  pr bigint[]; tray bigint; p bigint;
  b1 bigint; b2 bigint; c1 bigint; c2 bigint; c_used bigint; c_raw bigint;
  res jsonb; ev record; rec record; n int; units_before int; lots_before text;
  admin text := 'admin119@example.test';
  i int;
BEGIN
  INSERT INTO public.locations(name, active, type)
  SELECT x.name, true, x.type FROM (VALUES ('Expired', 'Terminal'), ('Compost', 'Terminal'), ('Consumed', 'Terminal')) x(name, type)
  WHERE NOT EXISTS (SELECT 1 FROM public.locations l WHERE lower(btrim(l.name)) = lower(x.name));
  INSERT INTO public.locations(name, active, type) VALUES ('T119 Storage', true, 'Storage') RETURNING nocopk INTO loc_store;
  INSERT INTO public.locations(name, active, type) VALUES ('T119 Shelf', true, 'Storage') RETURNING nocopk INTO loc_new;
  INSERT INTO public.strains(strain_id, species_strain, active) VALUES ('T119-OYSTER', 'Synthetic oyster', true) RETURNING nocopk INTO st;
  INSERT INTO public.items(item_id, name, category, active) VALUES ('T119-PACK', 'Dried oyster pack', 'freeze_dried_mushrooms', true) RETURNING nocopk INTO it_pack;
  INSERT INTO public.items(item_id, name, category, active) VALUES ('T119-TRAY', 'Fresh oyster tray', 'fresh_tray', true) RETURNING nocopk INTO it_tray;
  INSERT INTO public.items(item_id, name, category, active) VALUES ('T119-BLOCK', 'Oyster block', 'fruiting_block', true) RETURNING nocopk INTO it_block;
  INSERT INTO public.items(item_id, name, category, active) VALUES ('T119-CASING', 'Casing bag', 'casing', true) RETURNING nocopk INTO it_casing;

  -- ---- 1. Product retirement (#82) -------------------------------------------------
  INSERT INTO public.ecommerce(item_id, strain_id, name, provider, site_key, external_sku, sync_enabled, is_primary_public_listing)
  VALUES (it_pack, st, 'T119 listing', 'woocommerce', 't119', 'T119-SKU', true, true) RETURNING nocopk INTO sale;
  INSERT INTO public.lots(lot_id, item_id, item_name_mat, item_category_mat, strain_id, status, location_id, qty)
  VALUES ('LOT-T119-ORIGIN', it_block, 'Oyster block', 'fruiting_block', st, 'Fruiting', loc_store, 1) RETURNING nocopk INTO origin;
  FOR i IN 1..8 LOOP
    INSERT INTO public.products(product_id, item_id, name_mat, item_category_mat, strain_id, net_weight_g, storage_location_id, notes)
    VALUES ('PROD-T119-' || i, it_pack, 'Dried oyster pack', 'freeze_dried_mushrooms', st, 10, loc_store, 'original')
    RETURNING nocopk INTO p;
    pr[i] := p;
    INSERT INTO public._m2m_products_lots_origin_lots(products_id, lots_id) VALUES (p, origin);
  END LOOP;
  INSERT INTO public.products(product_id, item_id, name_mat, item_category_mat, strain_id, net_weight_g, storage_location_id, tray_state)
  VALUES ('PROD-T119-TRAY', it_tray, 'Fresh oyster tray', 'fresh_tray', st, 50, loc_store, 'Fresh') RETURNING nocopk INTO tray;
  SELECT md5(string_agg(to_jsonb(l)::text, '|' ORDER BY l.nocopk)) INTO lots_before FROM public.lots l;
  SELECT count(*) INTO units_before FROM public.mp_inventory_units() u WHERE u.kind = 'product' AND u.unit_id = ANY(pr) AND u.eligible;
  IF units_before <> 8 THEN RAISE EXCEPTION 'Fixture products must be sellable, got %', units_before; END IF;

  -- Authorization and input.
  PERFORM pg_temp.retire_fails(pr[1:1], 'spoiled', '%not authorized%', NULL);
  PERFORM pg_temp.retire_fails(pr[1:1], 'spoiled', '%not authorized%', 'system');
  INSERT INTO public.personnel_review_subjects(full_name, appsmith_email, active, can_login)
  VALUES ('Former 119', 'former119@example.test', false, false);
  PERFORM pg_temp.retire_fails(pr[1:1], 'spoiled', '%not authorized%', 'former119@example.test');
  PERFORM pg_temp.retire_fails(pr[1:1], 'sold', 'Reason must be%');
  PERFORM pg_temp.retire_fails(ARRAY[]::bigint[], 'spoiled', 'Select at least one product');
  PERFORM pg_temp.retire_fails(ARRAY[pr[1], -5], 'spoiled', 'No product was changed%-5 (not found)%');

  -- Order-held and shipped units stay; one refusal changes nothing in the selection.
  SET LOCAL session_replication_role = replica;  -- fixtures without a full synthetic order
  INSERT INTO public.mp_commerce_picks(product_id, provider, site_key, reference, line_id) VALUES (pr[5], 'woocommerce', 't119', 't119-pick', '1');
  INSERT INTO public.mp_commerce_inventory_assignments(provider, site_key, external_order_id, line_id, reference, kind, unit_id, product_code, operator, delivery_method)
  VALUES ('woocommerce', 't119', '119', '1', 't119-assign', 'product', pr[6], 'PROD-T119-6', 'op', 'pickup');
  INSERT INTO public.mp_fulfillment_allocations(product_id, order_id, line_id, pool_key, operator) VALUES (pr[7], -1, '1', 'x', 'op');
  INSERT INTO public.mp_commerce_shipped_products(product_id, provider, site_key, external_order_id, line_id, movement_reference)
  VALUES (pr[8], 'woocommerce', 't119', '119', '1', 't119-ship');
  SET LOCAL session_replication_role = origin;
  PERFORM pg_temp.retire_fails(ARRAY[pr[1], pr[5]], 'contaminated', 'No product was changed%PROD-T119-5 (held for an order%');
  PERFORM pg_temp.retire_fails(ARRAY[pr[1], pr[6]], 'contaminated', '%PROD-T119-6 (held for an order%');
  PERFORM pg_temp.retire_fails(ARRAY[pr[1], pr[7]], 'contaminated', '%PROD-T119-7 (held for an order%');
  PERFORM pg_temp.retire_fails(ARRAY[pr[1], pr[8]], 'contaminated', '%PROD-T119-8 (already shipped)%');
  IF EXISTS (SELECT 1 FROM public.products WHERE nocopk = ANY(pr) AND (storage_location_id <> loc_store OR notes <> 'original'))
     OR EXISTS (SELECT 1 FROM public.events WHERE operator = 'operator119@example.test') THEN
    RAISE EXCEPTION 'A refused retirement changed inventory or wrote an event';
  END IF;

  -- Every reason reaches its terminal location; duplicates in the request count once.
  res := pg_temp.retire(ARRAY[pr[1], pr[1]], 'contaminated');
  IF (res->>'retired_count')::int <> 1 OR res->>'storage_location' <> 'Compost' THEN RAISE EXCEPTION 'Contaminated: %', res; END IF;
  IF pg_temp.retire(pr[2:2], 'expired')->>'storage_location' <> 'Expired'
     OR pg_temp.retire(pr[3:3], 'spoiled')->>'storage_location' <> 'Expired'
     OR pg_temp.retire(pr[4:4], 'retired')->>'storage_location' NOT IN ('Retired', 'Consumed') THEN
    RAISE EXCEPTION 'A reason reached the wrong location';
  END IF;
  SELECT count(*) INTO n FROM public.mp_inventory_units() u WHERE u.kind = 'product' AND u.unit_id = ANY(pr[1:4]) AND u.eligible;
  IF n <> 0 THEN RAISE EXCEPTION '% retired products still count as sellable stock', n; END IF;
  SELECT * INTO rec FROM public.products WHERE nocopk = pr[1];
  IF rec.tray_state IS NOT NULL OR rec.notes <> E'original\nT119 note' OR rec.net_weight_g <> 10 THEN
    RAISE EXCEPTION 'Product fields: %', row_to_json(rec);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public._m2m_products_lots_origin_lots WHERE products_id = pr[1] AND lots_id = origin)
     OR lots_before <> (SELECT md5(string_agg(to_jsonb(l)::text, '|' ORDER BY l.nocopk)) FROM public.lots l) THEN
    RAISE EXCEPTION 'Retirement changed origin lineage or a lot';
  END IF;
  SELECT e.type, e.fields_json::jsonb AS f INTO ev FROM public.events e
  WHERE e.nocopk = (res->'products'->0->>'event_id')::bigint;
  IF ev.type <> 'ProductContaminated' OR ev.f->>'reason' <> 'contaminated' OR ev.f->>'previous_storage_location' <> 'T119 Storage'
     OR ev.f->>'product_code' <> 'PROD-T119-1' THEN RAISE EXCEPTION 'Retirement event: %', ev; END IF;
  PERFORM pg_temp.retire_fails(pr[1:1], 'spoiled', '%PROD-T119-1 (already in Compost)%');

  -- Trays keep a tray_state their readers know; the former tray entry point still works.
  PERFORM pg_temp.retire(ARRAY[tray], 'contaminated');
  IF (SELECT tray_state FROM public.products WHERE nocopk = tray) <> 'compost' THEN RAISE EXCEPTION 'Tray state'; END IF;
  PERFORM pg_temp.assert_fails(format('SELECT public.mp_products_retire_trays(ARRAY[%s]::bigint[], ''spoiled'', ''op'')', pr[5]), 'Only fresh_tray%');

  -- ---- 2. Casing source (#76) -------------------------------------------------------
  INSERT INTO public.lots(lot_id, item_id, item_category_mat, status, location_id, qty) VALUES
    ('LOT-T119-B1', it_block, 'fruiting_block', 'FullyColonized', loc_store, 1) RETURNING nocopk INTO b1;
  INSERT INTO public.lots(lot_id, item_id, item_category_mat, status, location_id, qty) VALUES
    ('LOT-T119-B2', it_block, 'fruiting_block', 'FullyColonized', loc_store, 1) RETURNING nocopk INTO b2;
  INSERT INTO public.lots(lot_id, item_id, item_category_mat, status, location_id, qty, unit_size) VALUES
    ('LOT-T119-C1', it_casing, 'casing', 'Pasteurized', loc_store, 1, 5) RETURNING nocopk INTO c1;
  INSERT INTO public.lots(lot_id, item_id, item_category_mat, status, location_id, qty) VALUES
    ('LOT-T119-C2', it_casing, 'casing', 'Sterilized', loc_store, 1) RETURNING nocopk INTO c2;
  INSERT INTO public.lots(lot_id, item_id, item_category_mat, status, location_id, qty, retired_at) VALUES
    ('LOT-T119-CU', it_casing, 'casing', 'Retired', loc_store, 1, now()) RETURNING nocopk INTO c_used;
  INSERT INTO public.lots(lot_id, item_id, item_category_mat, status, location_id, qty) VALUES
    ('LOT-T119-CR', it_casing, 'casing', 'Planned', loc_store, 1) RETURNING nocopk INTO c_raw;

  -- The former signature still applies casing without a source.
  n := public.mp_lots_modify(ARRAY[b1], ARRAY['ApplyCasing'], 'op119', p_note => 'plain');
  IF n <> 1 OR (SELECT casing_applied_at IS NULL OR casing_lot_id IS NOT NULL FROM public.lots WHERE nocopk = b1) THEN
    RAISE EXCEPTION 'Apply Casing without a source changed';
  END IF;
  -- One source may serve several blocks and is itself unchanged.
  SELECT to_jsonb(l) INTO res FROM public.lots l WHERE nocopk = c1;
  PERFORM public.mp_lots_modify_with_casing(ARRAY[b1, b2], ARRAY['ApplyCasing'], 'op119', p_casing_lot_id => c1);
  IF (SELECT count(*) FROM public.lots WHERE nocopk IN (b1, b2) AND casing_lot_id = c1) <> 2
     OR (SELECT count(*) FROM public._m2m_lots_lots_casing_lot_id WHERE lots1_id = c1) <> 2
     OR res <> (SELECT to_jsonb(l) FROM public.lots l WHERE nocopk = c1) THEN
    RAISE EXCEPTION 'Casing source provenance is wrong';
  END IF;
  SELECT count(*) INTO n FROM public.events e WHERE e.type = 'CasingApplied' AND (e.fields_json::jsonb->>'casing_lot_id')::bigint = c1
    AND (e.fields_json::jsonb->>'casing_item_id')::bigint = it_casing AND e.fields_json::jsonb->>'casing_lot_code' = 'LOT-T119-C1';
  IF n <> 2 THEN RAISE EXCEPTION 'Expected two casing events, got %', n; END IF;
  -- A later source is recorded with the previous one; none at all keeps lineage.
  PERFORM public.mp_lots_modify_with_casing(ARRAY[b2], ARRAY['ApplyCasing'], 'op119', p_casing_lot_id => c2);
  PERFORM public.mp_lots_modify(ARRAY[b2], ARRAY['ApplyCasing'], 'op119');
  IF (SELECT casing_lot_id FROM public.lots WHERE nocopk = b2) <> c2
     OR NOT EXISTS (SELECT 1 FROM public.events e WHERE e.type = 'CasingApplied'
       AND (e.fields_json::jsonb->>'previous_casing_lot_id')::bigint = c1 AND (e.fields_json::jsonb->>'casing_lot_id')::bigint = c2) THEN
    RAISE EXCEPTION 'Repeated casing lost provenance';
  END IF;
  FOR rec IN SELECT * FROM (VALUES (c_used, '%retired or consumed%'), (c_raw, '%status is Planned%'),
                                   (b1, '%not a casing lot%'), (-7::bigint, '%lot not found%')) x(id, msg) LOOP
    PERFORM pg_temp.assert_fails(format(
      'SELECT public.mp_lots_modify_with_casing(ARRAY[%s]::bigint[], ARRAY[''ApplyCasing''], ''op'', p_casing_lot_id => %s)', b1, rec.id), rec.msg);
  END LOOP;
  PERFORM pg_temp.assert_fails(format(
    'SELECT public.mp_lots_modify_with_casing(ARRAY[%s]::bigint[], ARRAY[''ModifyFAE''], ''op'', p_casing_lot_id => %s)', b1, c1), '%only with Apply Casing%');
  SET LOCAL session_replication_role = replica;
  INSERT INTO public.mp_commerce_lot_picks(lot_id, provider, site_key, reference, line_id) VALUES (c2, 'woocommerce', 't119', 't119-lot', '1');
  SET LOCAL session_replication_role = origin;
  IF public.mp_casing_source_issue(c2) NOT LIKE '%held for an order%' THEN RAISE EXCEPTION 'Order-held casing lot was offered'; END IF;

  -- ---- 3. Treatment defaults (#148) ---------------------------------------------------
  INSERT INTO public.items(item_id, name, category, active) VALUES ('T119-PLAIN', 'Unconfigured bag', 'substrate', true) RETURNING nocopk INTO it_plain;
  res := public.mp_heat_treatment_resolve(it_casing, NULL, 5, NULL);
  IF res->>'treatment' <> 'Pasteurize' OR res->>'source' <> 'fallback' THEN RAISE EXCEPTION 'Casing fallback: %', res; END IF;
  res := public.mp_heat_treatment_resolve(it_plain, NULL, 5, NULL);
  IF res->>'treatment' <> 'Sterilize' OR res->>'source' <> 'fallback' THEN RAISE EXCEPTION 'Substrate fallback: %', res; END IF;
  -- A configured exception still wins over the casing fallback.
  UPDATE public.items SET heat_treatment_default = 'Sterilize' WHERE nocopk = it_casing;
  res := public.mp_heat_treatment_resolve(it_casing, NULL, 5, NULL);
  IF res->>'treatment' <> 'Sterilize' OR res->>'source' <> 'item' THEN RAISE EXCEPTION 'Casing exception: %', res; END IF;

  -- ---- 4. Location policy creation (#210) ---------------------------------------------
  PERFORM public.mp_setting_grant_admin(admin, 'test 119', 'synthetic');
  PERFORM pg_temp.assert_fails(format('SELECT public.mp_reconciliation_location_state_admin_action(%L::jsonb)', jsonb_build_object(
    'action', 'upsert', 'location_id', loc_new, 'expected_status', 'Fridge', 'expected_version', 0, 'operator', 'reader119@example.test')),
    '%requires settings.write%');
  res := public.mp_reconciliation_location_state_admin_action(jsonb_build_object('action', 'upsert', 'location_id', loc_new,
    'expected_status', 'Fridge', 'expected_version', 0, 'operator', admin, 'reason', 'create'));
  IF (res->>'version')::int <> 1 THEN RAISE EXCEPTION 'Create: %', res; END IF;
  PERFORM pg_temp.assert_fails(format('SELECT public.mp_reconciliation_location_state_admin_action(%L::jsonb)', jsonb_build_object(
    'action', 'upsert', 'location_id', loc_new, 'expected_status', 'Fruiting', 'expected_version', 0, 'operator', admin)),
    '%created concurrently%');
  res := public.mp_reconciliation_location_state_admin_action(jsonb_build_object('action', 'upsert', 'location_id', loc_new,
    'expected_status', 'Fruiting', 'expected_version', 1, 'operator', admin));
  IF (res->>'version')::int <> 2 THEN RAISE EXCEPTION 'Update: %', res; END IF;
  IF jsonb_array_length(public.mp_reconciliation_location_state_history(loc_new, 10)->'history') <> 2 THEN
    RAISE EXCEPTION 'Refused policy changes must not be audited as changes';
  END IF;
  RAISE NOTICE '119 inventory transitions regression passed';
END;
$test$;
ROLLBACK;
