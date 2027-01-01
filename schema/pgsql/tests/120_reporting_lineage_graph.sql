\set ON_ERROR_STOP on

-- Isolated rollback-only regression for Issue #88 (120_reporting_lineage_graph.sql).
-- Synthetic lawful gourmet cultivation fixtures only; every row is rolled back.
-- Covers:
--  1. Canonical edge interface: explicit grain/substrate/source/product edges only.
--  2. No inferred lineage from a shared strain, Item or date, and no self-links.
--  3. Duplicate semantic edges collapse to one row.
--  4. Downstream tree from a grain lot: its blocks, their Products.
--  5. Upstream traversal from a Product back to the originating culture.
--  6. Depth, node-count and per-parent fan-out limits, each reported explicitly.
--  7. Hidden descendants are counted rather than silently dropped.
--  8. Historical cycles and reciprocal artifacts terminate.
--  9. Substrate and Product visibility toggles.
-- 10. Administrator policy is a ceiling a caller cannot raise.
-- 11. Argument validation and the not-found contract.
-- 12. The traversal writes nothing.

BEGIN;

DO $$
DECLARE
  v_strain bigint;
  v_other_strain bigint;
  v_item_lc bigint;
  v_item_grain bigint;
  v_item_sub bigint;
  v_item_block bigint;
  v_item_tray bigint;
  v_loc bigint;

  v_lc bigint;
  v_grain bigint;
  v_grain_b bigint;
  v_sub bigint;
  v_unrelated bigint;
  v_block bigint[] := '{}'::bigint[];
  v_block_one bigint;
  v_product_a bigint;
  v_product_b bigint;
  v_merged bigint;
  v_returned bigint;
  v_id bigint;
  v_i integer;

  v_graph jsonb;
  v_nodes_before bigint;
  v_edges_before bigint;
  v_count bigint;
  v_ts timestamp without time zone := timestamp '2026-03-01 09:00';
BEGIN
  SELECT count(*) INTO v_edges_before FROM public.v_reporting_lineage_edges;

  INSERT INTO public.strains(strain_id, species_strain, active)
  VALUES ('TEST120-STRAIN', 'Test 120 gourmet strain', true) RETURNING nocopk INTO v_strain;
  INSERT INTO public.strains(strain_id, species_strain, active)
  VALUES ('TEST120-OTHER', 'Test 120 unrelated strain', true) RETURNING nocopk INTO v_other_strain;

  INSERT INTO public.items(item_id, name, category, active) VALUES
   ('TEST120-LC', 'Test 120 LC syringe', 'lc_syringe', true) RETURNING nocopk INTO v_item_lc;
  INSERT INTO public.items(item_id, name, category, active) VALUES
   ('TEST120-GRAIN', 'Test 120 grain', 'grain', true) RETURNING nocopk INTO v_item_grain;
  INSERT INTO public.items(item_id, name, category, active) VALUES
   ('TEST120-SUB', 'Test 120 substrate', 'substrate', true) RETURNING nocopk INTO v_item_sub;
  INSERT INTO public.items(item_id, name, category, active) VALUES
   ('TEST120-BLOCK', 'Test 120 fruiting block', 'fruiting_block', true) RETURNING nocopk INTO v_item_block;
  INSERT INTO public.items(item_id, name, category, active) VALUES
   ('TEST120-TRAY', 'Test 120 freezer tray', 'freezer_tray', true) RETURNING nocopk INTO v_item_tray;

  INSERT INTO public.locations(name, active, type)
  VALUES ('Test 120 storage', true, 'Storage') RETURNING nocopk INTO v_loc;

  -- culture -> grain -> blocks, with one shared substrate input.
  INSERT INTO public.lots(lot_id, item_id, strain_id, status, location_id, item_category_mat, created_at)
  VALUES ('LOT-T120-LC01', v_item_lc, v_strain, 'Stored', v_loc, 'lc_syringe', v_ts)
  RETURNING nocopk INTO v_lc;

  INSERT INTO public.lots(lot_id, item_id, strain_id, status, location_id, item_category_mat, created_at, source_lot_id, inoculated_at)
  VALUES ('LOT-T120-GR01', v_item_grain, v_strain, 'Consumed', v_loc, 'grain', v_ts, v_lc, v_ts)
  RETURNING nocopk INTO v_grain;

  INSERT INTO public.lots(lot_id, item_id, strain_id, status, location_id, item_category_mat, created_at, source_lot_id, inoculated_at)
  VALUES ('LOT-T120-GR02', v_item_grain, v_strain, 'Consumed', v_loc, 'grain', v_ts, v_lc, v_ts)
  RETURNING nocopk INTO v_grain_b;

  INSERT INTO public.lots(lot_id, item_id, strain_id, status, location_id, item_category_mat, created_at)
  VALUES ('LOT-T120-SUB1', v_item_sub, v_strain, 'Consumed', v_loc, 'substrate', v_ts)
  RETURNING nocopk INTO v_sub;

  -- Same strain, same Item, same day, but no explicit relationship at all.
  INSERT INTO public.lots(lot_id, item_id, strain_id, status, location_id, item_category_mat, created_at)
  VALUES ('LOT-T120-GR99', v_item_grain, v_strain, 'Stored', v_loc, 'grain', v_ts)
  RETURNING nocopk INTO v_unrelated;

  -- Three fruiting blocks from the first grain lot (the bounded fixture shape
  -- of the #87 historical example), plus substrate lineage on the first.
  FOR v_i IN 1..3 LOOP
    INSERT INTO public.lots(lot_id, item_id, strain_id, status, location_id, item_category_mat, created_at, spawned_at)
    VALUES (format('LOT-T120-BL%s', lpad(v_i::text, 2, '0')), v_item_block, v_strain, 'Fruiting', v_loc,
            'fruiting_block', v_ts + (v_i || ' days')::interval, v_ts + (v_i || ' days')::interval)
    RETURNING nocopk INTO v_id;
    v_block := v_block || v_id;
    INSERT INTO public._m2m_lots_lots_grain_inputs(lots_id, lots1_id) VALUES (v_id, v_grain);
  END LOOP;
  v_block_one := v_block[1];
  INSERT INTO public._m2m_lots_lots_substrate_inputs(lots_id, lots1_id) VALUES (v_block_one, v_sub);

  -- A duplicate explicit grain link must not become a second edge.
  INSERT INTO public._m2m_lots_lots_grain_inputs(lots_id, lots1_id)
  VALUES (v_block_one, v_grain) ON CONFLICT DO NOTHING;

  -- Historical artifacts the traversal has to survive: a self-link and a
  -- reciprocal pair between two grain lots.
  INSERT INTO public._m2m_lots_lots_grain_inputs(lots_id, lots1_id) VALUES (v_grain, v_grain) ON CONFLICT DO NOTHING;
  INSERT INTO public._m2m_lots_lots_grain_inputs(lots_id, lots1_id) VALUES (v_grain_b, v_grain) ON CONFLICT DO NOTHING;
  INSERT INTO public._m2m_lots_lots_grain_inputs(lots_id, lots1_id) VALUES (v_grain, v_grain_b) ON CONFLICT DO NOTHING;

  -- Two harvested tray Products from the first block, merged into one tray,
  -- and one of them returned to a Lot.
  INSERT INTO public.products(product_id, item_id, strain_id, item_category_mat, storage_location_id,
                              harvested_at, harvest_flush_no, harvest_weight_g, tray_state, pack_date)
  VALUES ('PROD-T120-0001', v_item_tray, v_strain, 'freezer_tray', v_loc, v_ts + interval '30 days', 1, 277.14, 'freezer_tray', (v_ts + interval '30 days')::date)
  RETURNING nocopk INTO v_product_a;
  INSERT INTO public.products(product_id, item_id, strain_id, item_category_mat, storage_location_id,
                              harvested_at, harvest_flush_no, harvest_weight_g, tray_state, pack_date)
  VALUES ('PROD-T120-0002', v_item_tray, v_strain, 'freezer_tray', v_loc, v_ts + interval '31 days', 2, 118.4, 'freezer_tray', (v_ts + interval '31 days')::date)
  RETURNING nocopk INTO v_product_b;
  INSERT INTO public._m2m_products_lots_origin_lots(products_id, lots_id) VALUES (v_product_a, v_block_one);
  INSERT INTO public._m2m_products_lots_origin_lots(products_id, lots_id) VALUES (v_product_b, v_block_one);

  INSERT INTO public.products(product_id, item_id, strain_id, item_category_mat, storage_location_id,
                              harvested_at, tray_state, pack_date)
  VALUES ('PROD-T120-0003', v_item_tray, v_strain, 'freezer_tray', v_loc, v_ts + interval '32 days', 'freezer_tray', (v_ts + interval '32 days')::date)
  RETURNING nocopk INTO v_merged;
  INSERT INTO public._m2m_products_products_merge_tray_products(products_id, products1_id) VALUES (v_merged, v_product_a);
  INSERT INTO public._m2m_products_products_merge_tray_products(products_id, products1_id) VALUES (v_merged, v_product_b);
  -- A historical self-reference must never become an edge.
  INSERT INTO public._m2m_products_products_merge_tray_products(products_id, products1_id)
  VALUES (v_merged, v_merged) ON CONFLICT DO NOTHING;

  INSERT INTO public.lots(lot_id, item_id, strain_id, status, location_id, item_category_mat, created_at, source_product_id)
  VALUES ('LOT-T120-RT01', v_item_block, v_strain, 'Stored', v_loc, 'fruiting_block', v_ts + interval '33 days', v_product_b)
  RETURNING nocopk INTO v_returned;

  -- 1. Edge orientation and vocabulary ------------------------------------
  IF EXISTS (
    SELECT 1 FROM public.v_reporting_lineage_edges
    WHERE source_entity_type NOT IN ('lot', 'product')
       OR target_entity_type NOT IN ('lot', 'product')
       OR relationship_type NOT IN ('grain_input', 'substrate_input', 'source_lot', 'parent_lot',
                                    'product_origin_lot', 'origin_product', 'returned_lot', 'merged_into_product')
  ) THEN
    RAISE EXCEPTION 'Lineage edge interface exposed an unexpected entity type or relationship';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.v_reporting_lineage_edges
    WHERE source_entity_type = target_entity_type AND source_nocopk = target_nocopk
  ) THEN
    RAISE EXCEPTION 'Lineage edge interface exposed a self-link';
  END IF;

  -- 2. No inferred lineage -------------------------------------------------
  IF EXISTS (
    SELECT 1 FROM public.v_reporting_lineage_edges
    WHERE source_nocopk = v_unrelated OR target_nocopk = v_unrelated
  ) THEN
    RAISE EXCEPTION 'A lot sharing only strain, Item and date gained an inferred lineage edge';
  END IF;

  -- 3. Explicit edges appear exactly once ----------------------------------
  SELECT count(*) INTO v_count
  FROM public.v_reporting_lineage_edges
  WHERE relationship_type = 'grain_input' AND source_nocopk = v_grain AND target_nocopk = v_block_one;
  IF v_count <> 1 THEN
    RAISE EXCEPTION 'Expected exactly one grain edge to the first block, found %', v_count;
  END IF;

  SELECT count(*) INTO v_count
  FROM public.v_reporting_lineage_edges
  WHERE relationship_type = 'grain_input' AND source_nocopk = v_grain
    AND target_nocopk = ANY(v_block);
  IF v_count <> 3 THEN
    RAISE EXCEPTION 'Expected three grain -> block edges, found %', v_count;
  END IF;

  SELECT count(*) INTO v_count FROM public.v_reporting_lineage_edges
  WHERE relationship_type = 'merged_into_product' AND target_nocopk = v_merged;
  IF v_count <> 2 THEN
    RAISE EXCEPTION 'Expected two merged-tray Product edges, found %', v_count;
  END IF;

  SELECT count(*) INTO v_count FROM public.v_reporting_lineage_edges
  WHERE relationship_type = 'returned_lot' AND source_nocopk = v_product_b AND target_nocopk = v_returned;
  IF v_count <> 1 THEN
    RAISE EXCEPTION 'The explicit Product -> returned Lot edge is missing';
  END IF;

  -- 4. Downstream tree from the grain lot ----------------------------------
  v_graph := public.mp_reporting_lineage_graph('lot', 'LOT-T120-GR01', 'downstream');
  IF v_graph ->> 'status' <> 'ok' THEN
    RAISE EXCEPTION 'Downstream graph failed: %', v_graph ->> 'message';
  END IF;
  FOR v_i IN 1..3 LOOP
    IF NOT EXISTS (
      SELECT 1 FROM jsonb_array_elements(v_graph -> 'nodes') n
      WHERE n ->> 'id' = format('LOT-T120-BL%s', lpad(v_i::text, 2, '0'))
    ) THEN
      RAISE EXCEPTION 'Downstream graph is missing fruiting block %', v_i;
    END IF;
  END LOOP;
  IF NOT EXISTS (
    SELECT 1 FROM jsonb_array_elements(v_graph -> 'nodes') n
    WHERE n ->> 'id' = 'PROD-T120-0001' AND n ->> 'node_type' = 'product'
  ) THEN
    RAISE EXCEPTION 'Downstream graph is missing the resulting Product';
  END IF;
  IF EXISTS (
    SELECT 1 FROM jsonb_array_elements(v_graph -> 'nodes') n WHERE n ->> 'id' = 'LOT-T120-LC01'
  ) THEN
    RAISE EXCEPTION 'A downstream-only graph reached an upstream culture';
  END IF;
  IF (SELECT n ->> 'node_type' FROM jsonb_array_elements(v_graph -> 'nodes') n WHERE n ->> 'id' = 'LOT-T120-GR01')
     <> 'grain' THEN
    RAISE EXCEPTION 'Grain node type was not classified from the Item category';
  END IF;
  -- Harvest evidence travels on the Product node; no Harvest node is invented.
  IF (SELECT (n ->> 'harvest_weight_g')::numeric FROM jsonb_array_elements(v_graph -> 'nodes') n
      WHERE n ->> 'id' = 'PROD-T120-0001') <> 277.14 THEN
    RAISE EXCEPTION 'Product node lost its harvest evidence';
  END IF;

  -- 5. Upstream traversal back to the culture -------------------------------
  v_graph := public.mp_reporting_lineage_graph('product', 'PROD-T120-0001', 'upstream');
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_graph -> 'nodes') n WHERE n ->> 'id' = 'LOT-T120-LC01') THEN
    RAISE EXCEPTION 'Upstream graph from a Product did not reach the originating culture';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_graph -> 'nodes') n WHERE n ->> 'id' = 'LOT-T120-GR01') THEN
    RAISE EXCEPTION 'Upstream graph from a Product did not reach the grain lot';
  END IF;

  -- 6. Depth limit ----------------------------------------------------------
  v_graph := public.mp_reporting_lineage_graph('lot', 'LOT-T120-LC01', 'downstream', 1);
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_graph -> 'nodes') n WHERE n ->> 'id' LIKE 'LOT-T120-BL%') THEN
    RAISE EXCEPTION 'Depth 1 returned a grandchild';
  END IF;
  IF (v_graph ->> 'truncated')::boolean IS NOT TRUE
     OR NOT (v_graph -> 'truncation_reasons') @> '["depth_limit"]'::jsonb THEN
    RAISE EXCEPTION 'Reaching the depth limit was not reported';
  END IF;
  IF (v_graph ->> 'limits')::jsonb ->> 'max_depth' <> '1' THEN
    RAISE EXCEPTION 'Requested depth was not honoured';
  END IF;

  -- 7. Fan-out limit and hidden descendants ---------------------------------
  v_graph := public.mp_reporting_lineage_graph('lot', 'LOT-T120-GR01', 'downstream', 2, NULL, 1);
  IF (v_graph ->> 'hidden_descendants')::bigint < 2 THEN
    RAISE EXCEPTION 'Hidden descendants were not counted when fan-out was limited (got %)',
      v_graph ->> 'hidden_descendants';
  END IF;
  IF NOT (v_graph -> 'truncation_reasons') @> '["fan_out_limit"]'::jsonb THEN
    RAISE EXCEPTION 'The fan-out limit was not reported';
  END IF;
  -- Four explicit children exist downstream of the grain lot: three fruiting
  -- blocks and the reciprocal historical grain artifact. One is expanded.
  IF (SELECT (n ->> 'hidden_children')::bigint FROM jsonb_array_elements(v_graph -> 'nodes') n
      WHERE n ->> 'id' = 'LOT-T120-GR01') <> 3 THEN
    RAISE EXCEPTION 'The grain node did not report its three hidden children (got %)',
      (SELECT n ->> 'hidden_children' FROM jsonb_array_elements(v_graph -> 'nodes') n WHERE n ->> 'id' = 'LOT-T120-GR01');
  END IF;

  -- 8. Node-count limit ------------------------------------------------------
  v_graph := public.mp_reporting_lineage_graph('lot', 'LOT-T120-LC01', 'downstream', 4, 2);
  IF (v_graph ->> 'node_count')::integer > 2 THEN
    RAISE EXCEPTION 'The node limit was exceeded: %', v_graph ->> 'node_count';
  END IF;
  IF NOT (v_graph -> 'truncation_reasons') @> '["node_limit"]'::jsonb THEN
    RAISE EXCEPTION 'The node limit was not reported';
  END IF;

  -- 9. Cycles and reciprocal historical artifacts terminate -------------------
  v_graph := public.mp_reporting_lineage_graph('lot', 'LOT-T120-GR02', 'both', 12, 500, 100);
  IF v_graph ->> 'status' <> 'ok' THEN
    RAISE EXCEPTION 'A reciprocal historical pair broke the traversal';
  END IF;
  IF (SELECT count(*) FROM jsonb_array_elements(v_graph -> 'nodes') n
      WHERE n ->> 'id' = 'LOT-T120-GR01') <> 1 THEN
    RAISE EXCEPTION 'A cycle produced a duplicated node';
  END IF;

  -- 10. Substrate and Product toggles -----------------------------------------
  v_graph := public.mp_reporting_lineage_graph('lot', format('LOT-T120-BL01'), 'upstream', 3, NULL, NULL, false);
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_graph -> 'nodes') n WHERE n ->> 'id' = 'LOT-T120-SUB1') THEN
    RAISE EXCEPTION 'Substrate lineage appeared while it was switched off';
  END IF;
  v_graph := public.mp_reporting_lineage_graph('lot', 'LOT-T120-BL01', 'upstream', 3, NULL, NULL, true);
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_graph -> 'nodes') n WHERE n ->> 'id' = 'LOT-T120-SUB1') THEN
    RAISE EXCEPTION 'Substrate lineage did not appear when it was switched on';
  END IF;
  v_graph := public.mp_reporting_lineage_graph('lot', 'LOT-T120-BL01', 'downstream', 3, NULL, NULL, false, false);
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_graph -> 'nodes') n WHERE n ->> 'entity_type' = 'product') THEN
    RAISE EXCEPTION 'Products appeared while they were switched off';
  END IF;

  -- 11. Administrator policy is a ceiling --------------------------------------
  PERFORM public.mp_setting_grant_admin('test120-admin@example.invalid', 'dba-test', 'Synthetic test grant');
  PERFORM public.mp_setting_set('reporting.lineage_graph_max_depth', '1'::jsonb, 'test120-admin@example.invalid', 'test 120');
  v_graph := public.mp_reporting_lineage_graph('lot', 'LOT-T120-LC01', 'downstream', 9);
  IF ((v_graph -> 'limits') ->> 'max_depth') <> '1' THEN
    RAISE EXCEPTION 'A caller raised the configured depth ceiling';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_graph -> 'nodes') n WHERE n ->> 'id' LIKE 'LOT-T120-BL%') THEN
    RAISE EXCEPTION 'The configured depth ceiling was not applied';
  END IF;
  PERFORM public.mp_setting_reset('reporting.lineage_graph_max_depth', 'test120-admin@example.invalid', 'test 120');

  -- 12. Argument validation and the not-found contract --------------------------
  BEGIN
    PERFORM public.mp_reporting_lineage_graph('batch', 'LOT-T120-GR01');
    RAISE EXCEPTION 'An unsupported root type was accepted';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
  BEGIN
    PERFORM public.mp_reporting_lineage_graph('lot', 'LOT-T120-GR01', 'sideways');
    RAISE EXCEPTION 'An unsupported direction was accepted';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
  BEGIN
    PERFORM public.mp_reporting_lineage_graph('lot', '   ');
    RAISE EXCEPTION 'A blank identifier was accepted';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
  BEGIN
    PERFORM public.mp_reporting_lineage_graph('lot', 'LOT-T120-GR01', 'both', 0);
    RAISE EXCEPTION 'A zero depth was accepted';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;

  v_graph := public.mp_reporting_lineage_graph('lot', 'LOT-T120-ABSENT');
  IF v_graph ->> 'status' <> 'not_found' OR jsonb_array_length(v_graph -> 'nodes') <> 0 THEN
    RAISE EXCEPTION 'The not-found contract changed';
  END IF;

  -- Identifier lookup is case-insensitive on the public identifier.
  IF public.mp_reporting_lineage_graph('lot', 'lot-t120-gr01') ->> 'status' <> 'ok' THEN
    RAISE EXCEPTION 'Root lookup is case sensitive';
  END IF;

  -- 13. The traversal writes nothing ---------------------------------------------
  SELECT count(*) INTO v_nodes_before FROM public.lots;
  PERFORM public.mp_reporting_lineage_graph('lot', 'LOT-T120-GR01', 'both');
  IF (SELECT count(*) FROM public.lots) <> v_nodes_before THEN
    RAISE EXCEPTION 'The lineage graph changed lot rows';
  END IF;

  RAISE NOTICE 'Issue #88 lineage graph regression passed (% pre-existing edges in this database)', v_edges_before;
END
$$;

ROLLBACK;
