-- Isolated PostgreSQL regression test for 074_inventory_commerce_mapping.sql (#145).
\set ON_ERROR_STOP on
BEGIN;

DO $$
DECLARE
  item_prod bigint;
  item_lot bigint;
  item_comb bigint;
  item_zero bigint;
  strain_a bigint;
  strain_b bigint;
  rec_a bigint;
  loc_ok bigint;
  loc_shipped bigint;
  loc_retired bigint;
  ec_24 bigint;
  ec_25 bigint;
  ec_var bigint;
  ec_dup bigint;
  res jsonb;
  drill jsonb;
  prev jsonb;
  cohort jsonb;
  req jsonb;
  claimed jsonb;
  bs_arr jsonb := '[]'::jsonb;
  i int;
BEGIN
  INSERT INTO public.locations(name, active, type) VALUES ('Catalog Test Storage', true, 'Storage') RETURNING nocopk INTO loc_ok;
  IF NOT EXISTS (SELECT 1 FROM public.locations WHERE active AND regexp_replace(lower(name), '[^a-z0-9]', '', 'g') = 'shipped') THEN
    INSERT INTO public.locations(name, active, type) VALUES ('Shipped', true, 'Terminal') RETURNING nocopk INTO loc_shipped;
  ELSE
    SELECT nocopk INTO loc_shipped FROM public.locations WHERE active AND regexp_replace(lower(name), '[^a-z0-9]', '', 'g') = 'shipped' LIMIT 1;
  END IF;
  INSERT INTO public.locations(name, active, type) VALUES ('Retired Compost', true, 'Terminal') RETURNING nocopk INTO loc_retired;

  INSERT INTO public.strains(strain_id, species_strain, active) VALUES ('STR-CAT-A', 'Blue Oyster', true) RETURNING nocopk INTO strain_a;
  INSERT INTO public.strains(strain_id, species_strain, active) VALUES ('STR-CAT-B', 'Lions Mane', true) RETURNING nocopk INTO strain_b;
  INSERT INTO public.recipes(recipe_id, name, category, active) VALUES ('REC-CAT-A', 'Catalog Grain Recipe', 'grain', true) RETURNING nocopk INTO rec_a;

  INSERT INTO public.items(item_id, name, category, active, default_unit_size) VALUES
    ('CAT-PROD-ONLY', 'Catalog Dried Bag', 'dried', true, '1 oz') RETURNING nocopk INTO item_prod;
  INSERT INTO public.items(item_id, name, category, active, default_unit_size) VALUES
    ('CAT-LOT-ONLY', 'Catalog Grain Bag', 'grain', true, '3 lb') RETURNING nocopk INTO item_lot;
  INSERT INTO public.items(item_id, name, category, active, default_unit_size) VALUES
    ('CAT-COMBINED', 'Catalog Combined Item', 'substrate', true, '5 lb') RETURNING nocopk INTO item_comb;
  INSERT INTO public.items(item_id, name, category, active, default_unit_size) VALUES
    ('CAT-ZERO', 'Catalog Zero Stock Item', 'dried', true, '2 oz') RETURNING nocopk INTO item_zero;

  -- Products-only: 2 eligible, 1 expired, 1 shipped
  INSERT INTO public.products(product_id, item_id, strain_id, storage_location_id, use_by, net_weight_oz) VALUES
    ('CP-ELIG-1', item_prod, strain_a, loc_ok, CURRENT_DATE + 20, 1),
    ('CP-ELIG-2', item_prod, strain_a, loc_ok, CURRENT_DATE + 20, 1),
    ('CP-EXP-1',  item_prod, strain_a, loc_ok, CURRENT_DATE - 2, 1),
    ('CP-SHIP-1', item_prod, strain_a, loc_shipped, CURRENT_DATE + 20, 1);

  -- Lots-only: 2 eligible sterilized, 1 retired, 1 wrong stage
  INSERT INTO public.lots(lot_id, item_id, strain_id, location_id, recipe_id, status, use_by, qty, unit_size) VALUES
    ('CL-ELIG-1', item_lot, strain_b, loc_ok, rec_a, 'Sterilized', CURRENT_DATE + 30, 1, 3),
    ('CL-ELIG-2', item_lot, strain_b, loc_ok, rec_a, 'Sterilized', CURRENT_DATE + 30, 1, 3),
    ('CL-RET-1',  item_lot, strain_b, loc_retired, rec_a, 'Sterilized', CURRENT_DATE + 30, 1, 3),
    ('CL-INOC-1', item_lot, strain_b, loc_ok, rec_a, 'Inoculated', CURRENT_DATE + 30, 1, 3);

  -- Combined products + lots
  INSERT INTO public.products(product_id, item_id, storage_location_id, use_by) VALUES
    ('CC-P1', item_comb, loc_ok, CURRENT_DATE + 20);
  INSERT INTO public.lots(lot_id, item_id, location_id, status, use_by, qty) VALUES
    ('CC-L1', item_comb, loc_ok, 'Sterilized', CURRENT_DATE + 20, 1);

  -- Zero-stock item has only 1 expired product (0 eligible)
  INSERT INTO public.products(product_id, item_id, storage_location_id, use_by) VALUES
    ('CZ-EXP-1', item_zero, loc_ok, CURRENT_DATE - 5);

  -- 1. Bootstrap a synthetic 24-product reviewed cohort
  FOR i IN 1..24 LOOP
    INSERT INTO public.ecommerce(name, item_id, strain_id, status, provider, site_key,
      external_sku, external_product_id, erp_item_code, sync_enabled, is_primary_public_listing)
    VALUES (
      'Cohort Item ' || i,
      CASE WHEN i = 1 THEN item_prod ELSE item_comb END,
      CASE WHEN i = 1 THEN strain_a ELSE NULL END,
      'Sterilized', 'woocommerce', 'danks.store',
      'SKU-COHORT-' || i, (1000 + i)::text, 'ERP-COHORT-' || i, true, true
    ) RETURNING nocopk INTO ec_24;
    bs_arr := bs_arr || jsonb_build_array(jsonb_build_object(
      'ecommerce_id', ec_24, 'woo_id', (1000 + i)::text, 'sku', 'SKU-COHORT-' || i,
      'source_key', 'src:cohort:' || i, 'erp_public_title', 'Canonical Title ' || i,
      'woo_title', 'Canonical Title ' || i, 'woo_status', 'publish', 'last_verified_stock', 2
    ));
  END LOOP;

  res := public.mp_catalog_worker(jsonb_build_object(
    'action', 'bootstrap_cohort', 'provider', 'woocommerce', 'site_key', 'danks.store',
    'actor', 'bootstrap-op', 'reason', 'Test 24-product bootstrap', 'mappings', bs_arr
  ));
  IF (res->>'bootstrapped')::int <> 24 THEN
    RAISE EXCEPTION 'Expected 24 bootstrapped rows, got %', res;
  END IF;
  -- Idempotent replay bootstraps 0 new rows
  res := public.mp_catalog_worker(jsonb_build_object(
    'action', 'bootstrap_cohort', 'provider', 'woocommerce', 'site_key', 'danks.store',
    'actor', 'bootstrap-op', 'mappings', bs_arr
  ));
  IF (res->>'bootstrapped')::int <> 0 THEN
    RAISE EXCEPTION 'Bootstrap was not idempotent: %', res;
  END IF;

  -- 2. Unmapped discovery distinguishes unmapped stock and optional zero-stock specs
  res := public.mp_catalog_operator('{"action":"list","include_zero_stock":false}'::jsonb);
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(res->'unmapped') u WHERE u->>'item_code' = 'CAT-LOT-ONLY' AND u->>'discovery_status' = 'unmapped') THEN
    RAISE EXCEPTION 'Unmapped lots-only spec missing from discovery';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(res->'unmapped') u WHERE u->>'item_code' = 'CAT-ZERO') THEN
    RAISE EXCEPTION 'Zero-stock spec should be excluded when include_zero_stock=false';
  END IF;
  res := public.mp_catalog_operator('{"action":"list","include_zero_stock":true}'::jsonb);
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(res->'unmapped') u WHERE u->>'item_code' = 'CAT-ZERO') THEN
    RAISE EXCEPTION 'Zero-stock spec missing when include_zero_stock=true';
  END IF;

  -- 3. Create 25th mapping as draft, preview, link variation identity, reject duplicate SKU/target, and activate!
  prev := public.mp_catalog_operator(jsonb_build_object(
    'action', 'preview', 'item_id', item_lot, 'strain_id', strain_b, 'status', 'Sterilized', 'recipe_id', rec_a,
    'provider', 'woocommerce', 'site_key', 'danks.store', 'external_sku', 'SKU-COHORT-1'
  ));
  IF (prev->>'eligible_lots')::int <> 2 OR jsonb_array_length(prev->'duplicate_sku_ids') <> 1 THEN
    RAISE EXCEPTION 'Preview counts or duplicate SKU warning failed: %', prev;
  END IF;

  res := public.mp_catalog_operator(jsonb_build_object(
    'action', 'create_draft', 'operator', 'op-1', 'reason', 'Add 25th mapping',
    'name', 'Lions Mane Grain Bag', 'item_id', item_lot, 'strain_id', strain_b,
    'status', 'Sterilized', 'recipe_id', rec_a, 'provider', 'woocommerce', 'site_key', 'danks.store'
  ));
  ec_25 := (res->>'ecommerce_id')::bigint;

  -- Reject stale revision
  BEGIN
    PERFORM public.mp_catalog_operator(jsonb_build_object(
      'action', 'link_existing', 'operator', 'op-1', 'ecommerce_id', ec_25, 'expected_revision', 99,
      'external_sku', 'SKU-25', 'external_product_id', '2025', 'erp_item_code', 'ERP-25', 'source_key', 'src:25'
    ));
    RAISE data_exception USING MESSAGE = 'Expected stale revision rejection';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'Stale mapping revision%' THEN RAISE; END IF;
  END;

  -- Reject duplicate Woo target (1001 already mapped)
  BEGIN
    PERFORM public.mp_catalog_operator(jsonb_build_object(
      'action', 'link_existing', 'operator', 'op-1', 'ecommerce_id', ec_25, 'expected_revision', 1,
      'external_sku', 'SKU-25', 'external_product_id', '1001', 'erp_item_code', 'ERP-25', 'source_key', 'src:25'
    ));
    RAISE data_exception USING MESSAGE = 'Expected duplicate target rejection';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'Duplicate channel target%' THEN RAISE; END IF;
  END;

  -- Link valid variation identity (parent #2000, variation #2025)
  res := public.mp_catalog_operator(jsonb_build_object(
    'action', 'link_existing', 'operator', 'op-1', 'reason', 'Link variation',
    'ecommerce_id', ec_25, 'expected_revision', 1,
    'external_sku', 'SKU-25-VAR', 'external_product_id', '2000', 'external_variation_id', '2025',
    'erp_item_code', 'ERP-25', 'erp_content_name', 'ERP-25', 'erp_channel_mapping_name', 'CCM-25',
    'source_key', 'src:25'
  ));
  IF (res->>'revision')::int <> 2 THEN RAISE EXCEPTION 'Expected revision 2'; END IF;

  -- Verify trusted admin links for variation (parent product edit URL + variation note + ERP links)
  res := public.mp_catalog_operator('{"action":"list","provider":"woocommerce","site_key":"danks.store"}'::jsonb);
  IF NOT EXISTS (
    SELECT 1 FROM jsonb_array_elements(res->'mappings') m
    WHERE (m->>'ecommerce_id')::bigint = ec_25
      AND m->'links'->>'woo_admin_edit_url' = 'https://dankmushrooms.net/wp-admin/post.php?post=2000&action=edit'
      AND m->'links'->>'woo_variation_note' = 'Parent product #2000 · Variation #2025'
      AND m->'links'->>'erp_item_url' = 'https://erp.danks.store/app/item/ERP-25'
      AND m->'links'->>'erp_content_url' = 'https://erp.danks.store/app/commercial-product-content/ERP-25'
      AND m->'links'->>'erp_channel_mapping_url' = 'https://erp.danks.store/app/commerce-channel-mapping/CCM-25'
  ) THEN
    RAISE EXCEPTION 'Trusted variation or ERP admin links missing/wrong';
  END IF;

  -- Activate 25th mapping (requires confirmed_live_impact=true)
  BEGIN
    PERFORM public.mp_catalog_operator(jsonb_build_object(
      'action', 'activate', 'acknowledged_warnings', '["tax_unverified", "tax_not_enforced", "visibility_undeclared", "woo_not_published", "erp_content_draft"]'::jsonb, 'operator', 'op-1', 'reason', 'Go live',
      'ecommerce_id', ec_25, 'expected_revision', 2, 'confirmed_live_impact', false
    ));
    RAISE data_exception USING MESSAGE = 'Expected live impact confirmation guard';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'Explicit confirmation%' THEN RAISE; END IF;
  END;

  res := public.mp_catalog_operator(jsonb_build_object(
    'action', 'activate', 'acknowledged_warnings', '["tax_unverified", "tax_not_enforced", "visibility_undeclared", "woo_not_published", "erp_content_draft"]'::jsonb, 'operator', 'op-1', 'reason', 'Reviewed 25th mapping activation',
    'ecommerce_id', ec_25, 'expected_revision', 2, 'confirmed_live_impact', true
  ));
  IF (res->>'revision')::int <> 3 OR res->>'lifecycle_state' <> 'active' THEN
    RAISE EXCEPTION 'Activation failed: %', res;
  END IF;

  -- Overlapping active pool rejection
  res := public.mp_catalog_operator(jsonb_build_object(
    'action', 'create_draft', 'operator', 'op-1', 'name', 'Overlapping Grain',
    'item_id', item_lot, 'strain_id', strain_b, 'status', 'Sterilized',
    'provider', 'woocommerce', 'site_key', 'danks.store',
    'external_sku', 'SKU-OVERLAP', 'external_product_id', '2099', 'erp_item_code', 'ERP-OV', 'source_key', 'src:ov'
  ));
  ec_dup := (res->>'ecommerce_id')::bigint;
  BEGIN
    PERFORM public.mp_catalog_operator(jsonb_build_object(
      'action', 'activate', 'acknowledged_warnings', '["tax_unverified", "tax_not_enforced", "visibility_undeclared", "woo_not_published", "erp_content_draft"]'::jsonb, 'operator', 'op-1', 'reason', 'Try overlap',
      'ecommerce_id', ec_dup, 'expected_revision', 1, 'confirmed_live_impact', true
    ));
    RAISE data_exception USING MESSAGE = 'Expected overlapping active pool rejection';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'Overlapping active inventory pool%' THEN RAISE; END IF;
  END;

  -- 4. Drill-down shows eligible & excluded physical units with exact reasons
  drill := public.mp_catalog_operator(jsonb_build_object('action', 'drilldown', 'ecommerce_id', ec_25));
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(drill->'units') u WHERE u->>'code' = 'CL-ELIG-1' AND (u->>'eligible')::boolean)
     OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(drill->'units') u WHERE u->>'code' = 'CL-RET-1' AND u->>'exclusion_reason' = 'excluded_location')
     OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(drill->'units') u WHERE u->>'code' = 'CL-INOC-1' AND u->>'exclusion_reason' = 'wrong_lot_stage') THEN
    RAISE EXCEPTION 'Drilldown exclusion reasons mismatch: %', drill;
  END IF;

  -- 5. Active cohort returns 25 active mappings; pause removes from active_mappings without disabling sellability
  cohort := public.mp_catalog_worker('{"action":"active_cohort","provider":"woocommerce","site_key":"danks.store"}'::jsonb);
  IF jsonb_array_length(cohort->'active_mappings') <> 25 THEN
    RAISE EXCEPTION 'Expected 25 active mappings, got %', jsonb_array_length(cohort->'active_mappings');
  END IF;

  PERFORM public.mp_catalog_operator(jsonb_build_object(
    'action', 'pause_sync', 'operator', 'op-1', 'reason', 'Temporary pause',
    'ecommerce_id', ec_25, 'expected_revision', 3
  ));
  cohort := public.mp_catalog_worker('{"action":"active_cohort","provider":"woocommerce","site_key":"danks.store"}'::jsonb);
  IF jsonb_array_length(cohort->'active_mappings') <> 24 OR jsonb_array_length(cohort->'paused_mappings') <> 1 THEN
    RAISE EXCEPTION 'Pause sync did not separate from active_mappings';
  END IF;

  -- 6. Create open order on ec_25, disable ec_25 -> disable_pending=true, open order preserved, zero-stock readback confirms disable, identity immutable!
  PERFORM public.mp_commerce_ingest(jsonb_build_object(
    'schema_version', 1, 'provider', 'woocommerce', 'site_key', 'danks.store', 'external_order_id', '9901',
    'event_id', 'ev-9901', 'revision', 1, 'status', 'processing', 'currency', 'USD', 'total', '15.00',
    'refunds', '[]'::jsonb, 'payment_processor', 'clover', 'processor_payment_id', 'cap-9901',
    'lines', jsonb_build_array(jsonb_build_object('line_id', '1', 'ecommerce_id', ec_25, 'erp_item_code', 'ERP-25', 'quantity', 1))
  ));

  res := public.mp_catalog_operator(jsonb_build_object(
    'action', 'disable', 'operator', 'op-1', 'reason', 'Stop new sales',
    'ecommerce_id', ec_25, 'expected_revision', 4, 'confirmed_live_impact', true
  ));
  IF NOT (res->>'disable_pending')::boolean OR (res->>'open_order_count')::int <> 1 THEN
    RAISE EXCEPTION 'Disable state or open order count wrong: %', res;
  END IF;

  -- Existing reservation preserved after disablement
  IF public.mp_inventory_reserved(ec_25) <> 1 THEN
    RAISE EXCEPTION 'Disablement discarded existing reservation!';
  END IF;

  -- An unchanged status progression must retain the hold even when the listing
  -- has disappeared from publishable inventory. A fresh sale must fail.
  PERFORM public.mp_commerce_ingest(snapshot || '{"event_id":"ev-later","revision":2,"status":"completed"}'::jsonb)
    FROM public.mp_commerce_orders WHERE external_order_id='9901' AND site_key='danks.store';
  IF public.mp_inventory_reserved(ec_25) <> 1 OR public.mp_catalog_open_order_count(ec_25) <> 1 THEN
    RAISE EXCEPTION 'Status update lost disabled commitment';
  END IF;
  BEGIN
    PERFORM public.mp_commerce_ingest(snapshot || '{"external_order_id":"9902","event_id":"ev-blocked"}'::jsonb)
      FROM public.mp_commerce_orders WHERE external_order_id='9901' AND site_key='danks.store';
    RAISE data_exception USING MESSAGE='Disabled listing accepted new sale';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'Unapproved operational mapping%' THEN RAISE; END IF;
  END;
  BEGIN
    PERFORM public.mp_catalog_worker(jsonb_build_object('action','record_sync_readback','revision','41',
      'results',jsonb_build_array(jsonb_build_object('ecommerce_id',ec_25,'mapping_revision',4,'woo_stock',0))));
    RAISE data_exception USING MESSAGE='Stale mapping accepted';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'Missing or stale%' THEN RAISE; END IF;
  END;

  -- Identity cannot be altered once order history exists
  BEGIN
    PERFORM public.mp_catalog_operator(jsonb_build_object(
      'action', 'link_existing', 'operator', 'op-1', 'ecommerce_id', ec_25, 'expected_revision', 5,
      'external_sku', 'SKU-DIFFERENT'
    ));
    RAISE data_exception USING MESSAGE = 'Expected immutable identity guard for historical orders';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'Cannot alter channel or ERP identity%' THEN RAISE; END IF;
  END;

  -- Worker records readback confirming Woo stock=0 and editorial drift detection
  PERFORM public.mp_catalog_worker(jsonb_build_object(
    'action', 'record_sync_readback', 'provider', 'woocommerce', 'site_key', 'danks.store',
    'actor', 'stock-worker', 'revision', '42',
    'results', jsonb_build_array(jsonb_build_object(
      'ecommerce_id', ec_25, 'mapping_revision', 5, 'woo_stock', 0, 'woo_status', 'publish',
      'erp_editorial_hash', 'hash-erp', 'woo_editorial_hash', 'hash-woo-diff'
    ))
  ));
  IF EXISTS (SELECT 1 FROM public.mp_catalog_mappings WHERE ecommerce_id = ec_25 AND (disable_pending OR editorial_drift_status <> 'drift_detected')) THEN
    RAISE EXCEPTION 'Readback did not confirm disable or detect editorial drift';
  END IF;
  cohort := public.mp_catalog_worker('{"action":"active_cohort","provider":"woocommerce","site_key":"danks.store"}'::jsonb);
  IF NOT (cohort->'disabled_ecommerce_ids' @> to_jsonb(ec_25)) THEN
    RAISE EXCEPTION 'Expected disabled_ecommerce_ids to include %, got %', ec_25, cohort->'disabled_ecommerce_ids';
  END IF;

  -- Re-enable after disablement
  res := public.mp_catalog_operator(jsonb_build_object(
    'action', 'reenable', 'acknowledged_warnings', '["tax_unverified", "tax_not_enforced", "visibility_undeclared", "woo_not_published", "erp_content_draft"]'::jsonb, 'operator', 'op-1', 'reason', 'Restocked and approved',
    'ecommerce_id', ec_25, 'expected_revision', 6, 'confirmed_live_impact', true
  ));
  IF res->>'lifecycle_state' <> 'active' THEN RAISE EXCEPTION 'Re-enable failed'; END IF;

  -- 7. Durable idempotent new product creation request + uncertain recovery + completion
  req := public.mp_catalog_operator(jsonb_build_object(
    'action', 'request_new_product', 'operator', 'op-1', 'reason', 'Create new draft product',
    'ecommerce_id', ec_dup, 'expected_revision', 1, 'idempotency_key', 'create-dup-001',
    'product', jsonb_build_object(
      'public_title', 'New Reviewed Substrate Bag', 'sku', 'SKU-NEW-001',
      'uom', 'Nos', 'category', 'Substrates', 'price', '18.50', 'currency', 'USD',
      'tax_class', 'taxable_physical', 'product_type', 'simple', 'weight_oz', 48
    )
  ));
  IF (req->>'duplicate')::boolean THEN RAISE EXCEPTION 'First request marked duplicate'; END IF;
  IF NOT ((public.mp_catalog_operator(jsonb_build_object(
    'action', 'request_new_product', 'operator', 'op-1', 'ecommerce_id', ec_dup, 'expected_revision', 1,
    'idempotency_key', 'create-dup-001', 'product', jsonb_build_object('public_title','x','sku','x','uom','Nos','category','c','price','1','currency','USD','tax_class','t')
  )))->>'duplicate')::boolean THEN RAISE EXCEPTION 'Replay not deduplicated'; END IF;

  claimed := public.mp_catalog_worker('{"action":"claim_request","provider":"woocommerce","site_key":"danks.store","request_kind":"create_new_product"}'::jsonb);
  PERFORM public.mp_catalog_worker(jsonb_build_object(
    'action', 'mark_uncertain', 'request_id', claimed->>'request_id', 'claim_token', claimed->>'claim_token',
    'error', 'Synthetic HTTP timeout after POST'
  ));
  PERFORM public.mp_catalog_worker(jsonb_build_object(
    'action', 'complete_request', 'request_id', claimed->>'request_id', 'actor', 'catalog-worker',
    'result', jsonb_build_object(
      'erp_item_code', 'ERP-NEW-001', 'erp_content_name', 'ERP-NEW-001',
      'erp_channel_mapping_name', 'CCM-NEW-001', 'erp_public_title', 'New Reviewed Substrate Bag',
      'erp_publication_status', 'Draft', 'sku', 'SKU-NEW-001', 'external_product_id', '3001',
      'woo_title', 'New Reviewed Substrate Bag', 'woo_status', 'draft',
      'source_key', 'src:new:001', 'editorial_drift_status', 'pending_projection'
    )
  ));

  -- 8. Immutable revision history and delete protection on ecommerce
  BEGIN
    DELETE FROM public.mp_catalog_mapping_revisions WHERE ecommerce_id = ec_25;
    RAISE data_exception USING MESSAGE = 'Expected revision history immutability';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'Catalog mapping revision history is immutable%' THEN RAISE; END IF;
  END;
  BEGIN
    DELETE FROM public.ecommerce WHERE nocopk = ec_25;
    RAISE data_exception USING MESSAGE = 'Expected ecommerce delete protection';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'Cannot delete ecommerce mapping%' THEN RAISE; END IF;
  END;

  RAISE NOTICE '074: 24-cohort bootstrap, 25th mapping, variation links, drilldown, overlap/duplicate guards, pause vs disable, open order preservation, editorial drift, idempotent request recovery, and history immutability passed.';
END $$;

ROLLBACK;
