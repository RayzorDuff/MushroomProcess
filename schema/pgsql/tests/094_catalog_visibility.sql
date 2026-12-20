-- Isolated PostgreSQL regression test for 094_catalog_visibility.sql (#145).
-- Synthetic identities only. Requires 074..093 and the 074 catalog roles.
\set ON_ERROR_STOP on
BEGIN;

DO $$
DECLARE
  loc bigint;
  item_simple bigint;
  item_var_a bigint;
  item_var_b bigint;
  item_variable bigint;
  ec_simple bigint;
  ec_var_a bigint;
  ec_var_b bigint;
  ec_variable bigint;
  ec_ecwid bigint;
  res jsonb;
  st jsonb;
  claimed jsonb;
  req_id uuid;
  cohort_before text;
  cohort_after text;
  inv_before jsonb;
  inv_after jsonb;
  rev_before bigint;
  audit_count int;
  payload jsonb;
BEGIN
  INSERT INTO public.locations(name, active, type) VALUES ('Visibility Test Storage', true, 'Storage') RETURNING nocopk INTO loc;
  INSERT INTO public.items(item_id, name, category, active, default_unit_size) VALUES
    ('VIS-SIMPLE', 'Visibility Simple Bag', 'grain', true, '3 lb') RETURNING nocopk INTO item_simple;
  INSERT INTO public.items(item_id, name, category, active, default_unit_size) VALUES
    ('VIS-VAR-A', 'Visibility Variation A', 'grain', true, '3 lb') RETURNING nocopk INTO item_var_a;
  INSERT INTO public.items(item_id, name, category, active, default_unit_size) VALUES
    ('VIS-VAR-B', 'Visibility Variation B', 'grain', true, '3 lb') RETURNING nocopk INTO item_var_b;
  INSERT INTO public.items(item_id, name, category, active, default_unit_size) VALUES
    ('VIS-VARIABLE', 'Visibility Variable Parent', 'grain', true, '3 lb') RETURNING nocopk INTO item_variable;
  INSERT INTO public.lots(lot_id, item_id, location_id, status, use_by, qty, unit_size) VALUES
    ('VIS-L1', item_simple, loc, 'Sterilized', CURRENT_DATE + 30, 1, 3),
    ('VIS-L2', item_simple, loc, 'Sterilized', CURRENT_DATE + 30, 1, 3),
    ('VIS-L3', item_var_a, loc, 'Sterilized', CURRENT_DATE + 30, 1, 3),
    ('VIS-L4', item_var_b, loc, 'Sterilized', CURRENT_DATE + 30, 1, 3);

  res := public.mp_catalog_operator(jsonb_build_object(
    'action', 'create_draft', 'operator', 'vis-op', 'reason', 'Hidden direct-link product',
    'name', 'Visibility Simple', 'item_id', item_simple, 'status', 'Sterilized',
    'provider', 'woocommerce', 'site_key', 'danks.store', 'external_sku', 'VIS-SKU-1',
    'external_product_id', '3001', 'erp_item_code', 'VIS-ERP-1', 'source_key', 'src:vis:1'));
  ec_simple := (res->>'ecommerce_id')::bigint;
  res := public.mp_catalog_operator(jsonb_build_object(
    'action', 'create_draft', 'operator', 'vis-op', 'name', 'Visibility Var A', 'item_id', item_var_a,
    'status', 'Sterilized', 'provider', 'woocommerce', 'site_key', 'danks.store', 'external_sku', 'VIS-SKU-A',
    'external_product_id', '3100', 'external_variation_id', '3101', 'erp_item_code', 'VIS-ERP-A', 'source_key', 'src:vis:a'));
  ec_var_a := (res->>'ecommerce_id')::bigint;
  res := public.mp_catalog_operator(jsonb_build_object(
    'action', 'create_draft', 'operator', 'vis-op', 'name', 'Visibility Var B', 'item_id', item_var_b,
    'status', 'Sterilized', 'provider', 'woocommerce', 'site_key', 'danks.store', 'external_sku', 'VIS-SKU-B',
    'external_product_id', '3100', 'external_variation_id', '3102', 'erp_item_code', 'VIS-ERP-B', 'source_key', 'src:vis:b'));
  ec_var_b := (res->>'ecommerce_id')::bigint;
  res := public.mp_catalog_operator(jsonb_build_object(
    'action', 'create_draft', 'operator', 'vis-op', 'name', 'Visibility Variable', 'item_id', item_variable,
    'status', 'Sterilized', 'provider', 'woocommerce', 'site_key', 'danks.store', 'external_sku', 'VIS-SKU-V',
    'external_product_id', '3200', 'erp_item_code', 'VIS-ERP-V', 'source_key', 'src:vis:v'));
  ec_variable := (res->>'ecommerce_id')::bigint;
  res := public.mp_catalog_operator(jsonb_build_object(
    'action', 'create_draft', 'operator', 'vis-op', 'name', 'Visibility Ecwid', 'item_id', item_variable,
    'status', 'Pasteurized', 'provider', 'ecwid', 'site_key', 'dank_mushrooms'));
  ec_ecwid := (res->>'ecommerce_id')::bigint;

  -- 1. Undeclared mappings report state but never drift; legacy activation is unaffected.
  st := public.mp_catalog_visibility(jsonb_build_object('action', 'get', 'ecommerce_id', ec_simple));
  IF st->>'visibility_status' <> 'undeclared' OR (st->>'visibility_revision')::int <> 0 THEN
    RAISE EXCEPTION 'Undeclared state wrong: %', st;
  END IF;

  -- 2. Setting requires identity, reason, a valid value and the loaded revision.
  BEGIN
    PERFORM public.mp_catalog_visibility(jsonb_build_object('action', 'set', 'ecommerce_id', ec_simple,
      'visibility', 'hidden', 'reason', 'x', 'expected_visibility_revision', 0));
    RAISE data_exception USING MESSAGE = 'operator identity not enforced';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'Authenticated operator identity%' THEN RAISE; END IF;
  END;
  BEGIN
    PERFORM public.mp_catalog_visibility(jsonb_build_object('action', 'set', 'ecommerce_id', ec_simple,
      'visibility', 'private', 'operator', 'vis-op', 'reason', 'x', 'expected_visibility_revision', 0));
    RAISE data_exception USING MESSAGE = 'invalid visibility accepted';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'Choose visible, catalog, search or hidden%' THEN RAISE; END IF;
  END;
  BEGIN
    PERFORM public.mp_catalog_visibility(jsonb_build_object('action', 'set', 'ecommerce_id', ec_ecwid,
      'visibility', 'hidden', 'operator', 'vis-op', 'reason', 'x', 'expected_visibility_revision', 0));
    RAISE data_exception USING MESSAGE = 'ecwid visibility accepted';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'Catalog visibility applies only to WooCommerce%' THEN RAISE; END IF;
  END;

  SELECT revision INTO rev_before FROM public.mp_catalog_mappings WHERE ecommerce_id = ec_simple;
  res := public.mp_catalog_visibility(jsonb_build_object('action', 'set', 'ecommerce_id', ec_simple,
    'visibility', 'hidden', 'operator', 'vis-op', 'reason', 'Direct link only', 'expected_visibility_revision', 0));
  IF res->'state'->>'intended_visibility' <> 'hidden' OR (res->'state'->>'visibility_revision')::int <> 1
     OR res->'state'->>'visibility_status' <> 'unverified' THEN
    RAISE EXCEPTION 'Set hidden failed: %', res;
  END IF;
  IF (SELECT revision FROM public.mp_catalog_mappings WHERE ecommerce_id = ec_simple) <> rev_before THEN
    RAISE EXCEPTION 'Visibility changed the mapping revision';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.mp_catalog_mapping_revisions
                 WHERE ecommerce_id = ec_simple AND action = 'set_catalog_visibility'
                   AND after_state->>'intended_visibility' = 'hidden' AND actor = 'vis-op') THEN
    RAISE EXCEPTION 'Visibility change was not audited';
  END IF;
  BEGIN
    PERFORM public.mp_catalog_visibility(jsonb_build_object('action', 'set', 'ecommerce_id', ec_simple,
      'visibility', 'visible', 'operator', 'vis-op', 'reason', 'stale', 'expected_visibility_revision', 0));
    RAISE data_exception USING MESSAGE = 'stale visibility edit accepted';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'Catalog visibility changed since it was loaded%' THEN RAISE; END IF;
  END;

  -- 3. A declared intent must be verified before activation.
  BEGIN
    PERFORM public.mp_catalog_operator(jsonb_build_object('action', 'activate', 'acknowledged_warnings', '["tax_unverified", "tax_not_enforced", "visibility_undeclared", "woo_not_published", "erp_content_draft"]'::jsonb, 'operator', 'vis-op',
      'reason', 'Go live', 'ecommerce_id', ec_simple, 'expected_revision', rev_before, 'confirmed_live_impact', true));
    RAISE data_exception USING MESSAGE = 'unverified visibility activated';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'Verify the intended WooCommerce catalog visibility%' THEN RAISE; END IF;
  END;

  -- 4. Reviewed apply request: confirmation, idempotency, single open request per product.
  BEGIN
    PERFORM public.mp_catalog_visibility(jsonb_build_object('action', 'request_apply', 'ecommerce_id', ec_simple,
      'operator', 'vis-op', 'reason', 'Apply', 'expected_visibility_revision', 1));
    RAISE data_exception USING MESSAGE = 'unconfirmed remote change queued';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'Confirm the WooCommerce storefront visibility change%' THEN RAISE; END IF;
  END;
  res := public.mp_catalog_visibility(jsonb_build_object('action', 'request_apply', 'ecommerce_id', ec_simple,
    'operator', 'vis-op', 'reason', 'Apply hidden', 'expected_visibility_revision', 1, 'confirmed_remote_change', true));
  req_id := (res->>'request_id')::uuid;
  IF (res->>'duplicate')::boolean OR res->'state'->>'visibility_status' <> 'apply_pending' THEN
    RAISE EXCEPTION 'Apply request not queued: %', res;
  END IF;
  res := public.mp_catalog_visibility(jsonb_build_object('action', 'request_apply', 'ecommerce_id', ec_simple,
    'operator', 'vis-op', 'reason', 'Apply hidden', 'expected_visibility_revision', 1, 'confirmed_remote_change', true));
  IF NOT (res->>'duplicate')::boolean OR (res->>'request_id')::uuid <> req_id THEN
    RAISE EXCEPTION 'Apply request replay was not idempotent: %', res;
  END IF;
  -- A newer intent supersedes the pending write; the old one cannot be claimed.
  PERFORM public.mp_catalog_visibility(jsonb_build_object('action', 'set', 'ecommerce_id', ec_simple,
    'visibility', 'search', 'operator', 'vis-op', 'reason', 'Changed mind', 'expected_visibility_revision', 1));
  IF (SELECT status FROM public.mp_catalog_visibility_requests WHERE request_id = req_id) <> 'superseded' THEN
    RAISE EXCEPTION 'Pending request was not superseded';
  END IF;
  PERFORM public.mp_catalog_visibility(jsonb_build_object('action', 'set', 'ecommerce_id', ec_simple,
    'visibility', 'hidden', 'operator', 'vis-op', 'reason', 'Direct link only', 'expected_visibility_revision', 2));
  res := public.mp_catalog_visibility(jsonb_build_object('action', 'request_apply', 'ecommerce_id', ec_simple,
    'operator', 'vis-op', 'reason', 'Apply hidden', 'expected_visibility_revision', 3, 'confirmed_remote_change', true));
  req_id := (res->>'request_id')::uuid;

  -- 5. Worker claim and a mismatching readback fail the request without false success.
  claimed := public.mp_catalog_visibility_worker('{"action":"claim","provider":"woocommerce","site_key":"danks.store"}'::jsonb);
  IF (claimed->>'request_id')::uuid <> req_id OR claimed->>'visibility' <> 'hidden'
     OR claimed->>'target_product_id' <> '3001' OR claimed->>'source_key' <> 'src:vis:1' THEN
    RAISE EXCEPTION 'Claim returned wrong request: %', claimed;
  END IF;
  BEGIN
    PERFORM public.mp_catalog_visibility_worker(jsonb_build_object('action', 'complete',
      'request_id', req_id, 'claim_token', gen_random_uuid(), 'readback', '{}'::jsonb));
    RAISE data_exception USING MESSAGE = 'wrong claim token accepted';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'Invalid claim_token%' THEN RAISE; END IF;
  END;
  res := public.mp_catalog_visibility_worker(jsonb_build_object('action', 'complete',
    'request_id', req_id, 'claim_token', claimed->>'claim_token', 'actor', 'vis-worker',
    'readback', jsonb_build_object('ecommerce_id', ec_simple, 'woo_product_id', '3001',
      'catalog_visibility', 'visible', 'product_type', 'simple', 'status', 'publish', 'purchasable', true)));
  IF res->>'status' <> 'failed' OR res->'state'->>'visibility_status' <> 'drift_detected' THEN
    RAISE EXCEPTION 'Mismatched readback did not fail: %', res;
  END IF;

  -- Retry the same revision explicitly and verify success.
  res := public.mp_catalog_visibility(jsonb_build_object('action', 'request_apply', 'ecommerce_id', ec_simple,
    'operator', 'vis-op', 'reason', 'Retry hidden', 'expected_visibility_revision', 3, 'confirmed_remote_change', true));
  req_id := (res->>'request_id')::uuid;
  claimed := public.mp_catalog_visibility_worker('{"action":"claim"}'::jsonb);
  PERFORM public.mp_catalog_visibility_worker(jsonb_build_object('action', 'uncertain',
    'request_id', req_id, 'claim_token', claimed->>'claim_token', 'error', 'timeout'));
  IF public.mp_catalog_visibility(jsonb_build_object('action', 'get', 'ecommerce_id', ec_simple))->>'visibility_status' <> 'apply_uncertain' THEN
    RAISE EXCEPTION 'Uncertain apply not reported';
  END IF;
  -- An unresolved (uncertain) write blocks any second write to the same product.
  BEGIN
    PERFORM public.mp_catalog_visibility(jsonb_build_object('action', 'request_apply', 'ecommerce_id', ec_simple,
      'operator', 'vis-op', 'reason', 'Again', 'expected_visibility_revision', 3, 'confirmed_remote_change', true));
    RAISE data_exception USING MESSAGE = 'second write queued while uncertain';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'A visibility change for Woo product 3001 is already uncertain%' THEN RAISE; END IF;
  END;
  IF (SELECT count(*) FROM public.mp_catalog_visibility_requests
      WHERE target_product_id = '3001' AND status IN ('pending', 'claimed', 'uncertain')) <> 1 THEN
    RAISE EXCEPTION 'More than one unresolved write for one Woo product';
  END IF;
  res := public.mp_catalog_visibility_worker(jsonb_build_object('action', 'complete',
    'request_id', req_id, 'claim_token', claimed->>'claim_token', 'actor', 'vis-worker',
    'readback', jsonb_build_object('ecommerce_id', ec_simple, 'woo_product_id', '3001',
      'catalog_visibility', 'hidden', 'product_type', 'simple', 'status', 'publish', 'purchasable', true)));
  IF res->>'status' <> 'completed' OR res->'state'->>'visibility_status' <> 'in_sync' THEN
    RAISE EXCEPTION 'Verified apply did not complete: %', res;
  END IF;

  -- 6. No link before activation; activation now passes; link uses trusted origin and id.
  st := public.mp_catalog_visibility(jsonb_build_object('action', 'get', 'ecommerce_id', ec_simple));
  IF st->>'purchase_url' IS NOT NULL OR st->>'purchase_url_issue' NOT LIKE 'Activate the reviewed mapping%' THEN
    RAISE EXCEPTION 'Draft mapping produced a purchase link: %', st;
  END IF;
  res := public.mp_catalog_operator(jsonb_build_object('action', 'activate', 'acknowledged_warnings', '["tax_unverified", "tax_not_enforced", "visibility_undeclared", "woo_not_published", "erp_content_draft"]'::jsonb, 'operator', 'vis-op',
    'reason', 'Hidden go live', 'ecommerce_id', ec_simple, 'expected_revision', rev_before, 'confirmed_live_impact', true));
  IF res->>'lifecycle_state' <> 'active' THEN RAISE EXCEPTION 'Activation failed: %', res; END IF;
  st := public.mp_catalog_visibility(jsonb_build_object('action', 'get', 'ecommerce_id', ec_simple));
  IF st->>'purchase_url' IS DISTINCT FROM 'https://dankmushrooms.net/?add-to-cart=3001&quantity=1'
     OR st->>'purchase_url_warning' NOT LIKE 'Woo currently reports zero stock%' THEN
    RAISE EXCEPTION 'Purchase link wrong: %', st;
  END IF;

  -- 7. Hidden is invisible to stock, cohort and admission: identical before/after a change.
  cohort_before := public.mp_catalog_worker('{"action":"active_cohort","provider":"woocommerce","site_key":"danks.store"}'::jsonb)->>'cohort_revision';
  SELECT coalesce(jsonb_agg(to_jsonb(i) ORDER BY i.ecommerce_id), '[]'::jsonb) INTO inv_before
  FROM public.mp_commerce_inventory() i WHERE i.ecommerce_id = ec_simple;
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(
      public.mp_catalog_worker('{"action":"active_cohort","provider":"woocommerce","site_key":"danks.store"}'::jsonb)->'active_mappings') a
      WHERE (a->>'ecommerce_id')::bigint = ec_simple) THEN
    RAISE EXCEPTION 'Hidden active mapping missing from the stock/admission cohort';
  END IF;
  PERFORM public.mp_catalog_visibility(jsonb_build_object('action', 'set', 'ecommerce_id', ec_simple,
    'visibility', 'catalog', 'operator', 'vis-op', 'reason', 'Catalog only', 'expected_visibility_revision', 3));
  cohort_after := public.mp_catalog_worker('{"action":"active_cohort","provider":"woocommerce","site_key":"danks.store"}'::jsonb)->>'cohort_revision';
  SELECT coalesce(jsonb_agg(to_jsonb(i) ORDER BY i.ecommerce_id), '[]'::jsonb) INTO inv_after
  FROM public.mp_commerce_inventory() i WHERE i.ecommerce_id = ec_simple;
  IF cohort_before IS DISTINCT FROM cohort_after OR inv_before IS DISTINCT FROM inv_after THEN
    RAISE EXCEPTION 'Visibility changed cohort digest or inventory';
  END IF;
  PERFORM public.mp_catalog_visibility(jsonb_build_object('action', 'set', 'ecommerce_id', ec_simple,
    'visibility', 'hidden', 'operator', 'vis-op', 'reason', 'Direct link only', 'expected_visibility_revision', 4));

  -- 8. Stock-publication readback detects an unintended remote change once.
  PERFORM public.mp_catalog_visibility_worker(jsonb_build_object('action', 'record_readback',
    'source', 'stock_publication', 'actor', 'stock-publisher', 'results', jsonb_build_array(
      jsonb_build_object('ecommerce_id', ec_simple, 'woo_product_id', '3001', 'catalog_visibility', 'visible',
        'product_type', 'simple', 'status', 'publish', 'purchasable', true))));
  PERFORM public.mp_catalog_visibility_worker(jsonb_build_object('action', 'record_readback',
    'source', 'stock_publication', 'actor', 'stock-publisher', 'results', jsonb_build_array(
      jsonb_build_object('ecommerce_id', ec_simple, 'woo_product_id', '3001', 'catalog_visibility', 'visible',
        'product_type', 'simple', 'status', 'publish', 'purchasable', true))));
  SELECT count(*) INTO audit_count FROM public.mp_catalog_mapping_revisions
  WHERE ecommerce_id = ec_simple AND action = 'catalog_visibility_drift_detected';
  -- One from the failed apply readback (step 5) and one from this remote change.
  IF audit_count <> 2 THEN
    RAISE EXCEPTION 'Expected exactly two drift reports, got %', audit_count;
  END IF;
  st := public.mp_catalog_visibility(jsonb_build_object('action', 'get', 'ecommerce_id', ec_simple));
  IF st->>'visibility_status' <> 'drift_detected' OR st->>'remote_visibility' <> 'visible' THEN
    RAISE EXCEPTION 'Drift not reported: %', st;
  END IF;
  -- Readback for the wrong identity is refused.
  BEGIN
    PERFORM public.mp_catalog_visibility_worker(jsonb_build_object('action', 'record_readback', 'results',
      jsonb_build_array(jsonb_build_object('ecommerce_id', ec_simple, 'woo_product_id', '9999',
        'catalog_visibility', 'hidden', 'product_type', 'simple', 'status', 'publish', 'purchasable', true))));
    RAISE data_exception USING MESSAGE = 'foreign identity readback accepted';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'Visibility readback identity differs%' THEN RAISE; END IF;
  END;
  -- A failed readback suppresses the link instead of reusing stale evidence.
  PERFORM public.mp_catalog_visibility_worker(jsonb_build_object('action', 'record_readback', 'results',
    jsonb_build_array(jsonb_build_object('ecommerce_id', ec_simple, 'woo_product_id', '3001', 'error', 'HTTP 503'))));
  st := public.mp_catalog_visibility(jsonb_build_object('action', 'get', 'ecommerce_id', ec_simple));
  IF st->>'visibility_status' <> 'readback_error' OR st->>'purchase_url' IS NOT NULL THEN
    RAISE EXCEPTION 'Failed readback still produced a link: %', st;
  END IF;

  -- 9. Variations share the parent product's visibility scope.
  PERFORM public.mp_catalog_visibility(jsonb_build_object('action', 'set', 'ecommerce_id', ec_var_b,
    'visibility', 'visible', 'operator', 'vis-op', 'reason', 'Sibling visible', 'expected_visibility_revision', 0,
    'confirm_parent_scope', true));
  BEGIN
    PERFORM public.mp_catalog_visibility(jsonb_build_object('action', 'set', 'ecommerce_id', ec_var_a,
      'visibility', 'hidden', 'operator', 'vis-op', 'reason', 'Hide parent', 'expected_visibility_revision', 1));
    RAISE data_exception USING MESSAGE = 'parent scope not confirmed';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'Visibility belongs to Woo parent product 3100%' THEN RAISE; END IF;
  END;
  res := public.mp_catalog_visibility(jsonb_build_object('action', 'set', 'ecommerce_id', ec_var_a,
    'visibility', 'hidden', 'operator', 'vis-op', 'reason', 'Hide parent', 'expected_visibility_revision', 1,
    'confirm_parent_scope', true));
  IF jsonb_array_length(res->'changed_ecommerce_ids') <> 2
     OR (SELECT intended_visibility FROM public.mp_catalog_visibility WHERE ecommerce_id = ec_var_b) <> 'hidden' THEN
    RAISE EXCEPTION 'Parent-scoped visibility not applied to siblings: %', res;
  END IF;
  -- Variation with an "Any" attribute never yields a link; a complete one does.
  PERFORM public.mp_catalog_visibility_worker(jsonb_build_object('action', 'record_readback', 'results',
    jsonb_build_array(jsonb_build_object('ecommerce_id', ec_var_a, 'woo_product_id', '3100', 'woo_variation_id', '3101',
      'catalog_visibility', 'hidden', 'product_type', 'variation', 'status', 'publish', 'parent_status', 'publish',
      'purchasable', true, 'attributes_complete', false))));
  res := public.mp_catalog_operator(jsonb_build_object('action', 'activate', 'acknowledged_warnings', '["tax_unverified", "tax_not_enforced", "visibility_undeclared", "woo_not_published", "erp_content_draft"]'::jsonb, 'operator', 'vis-op',
    'reason', 'Variation go live', 'ecommerce_id', ec_var_a,
    'expected_revision', (SELECT revision FROM public.mp_catalog_mappings WHERE ecommerce_id = ec_var_a),
    'confirmed_live_impact', true));
  st := public.mp_catalog_visibility(jsonb_build_object('action', 'get', 'ecommerce_id', ec_var_a));
  IF st->>'purchase_url' IS NOT NULL OR st->>'purchase_url_issue' NOT LIKE '%"Any"%' THEN
    RAISE EXCEPTION 'Incomplete variation produced a link: %', st;
  END IF;
  PERFORM public.mp_catalog_visibility_worker(jsonb_build_object('action', 'record_readback', 'results',
    jsonb_build_array(jsonb_build_object('ecommerce_id', ec_var_a, 'woo_product_id', '3100', 'woo_variation_id', '3101',
      'catalog_visibility', 'hidden', 'product_type', 'variation', 'status', 'publish', 'parent_status', 'publish',
      'purchasable', true, 'attributes_complete', true))));
  st := public.mp_catalog_visibility(jsonb_build_object('action', 'get', 'ecommerce_id', ec_var_a));
  IF st->>'purchase_url' IS DISTINCT FROM 'https://dankmushrooms.net/?add-to-cart=3101&quantity=1'
     OR st->>'visibility_scope' <> 'parent_product'
     OR NOT (st->'parent_scope_ecommerce_ids') @> to_jsonb(ARRAY[ec_var_b]) THEN
    RAISE EXCEPTION 'Variation purchase link wrong: %', st;
  END IF;
  -- Draft variation readback requires parent status.
  BEGIN
    PERFORM public.mp_catalog_visibility_worker(jsonb_build_object('action', 'record_readback', 'results',
      jsonb_build_array(jsonb_build_object('ecommerce_id', ec_var_b, 'woo_product_id', '3100', 'woo_variation_id', '3102',
        'catalog_visibility', 'hidden', 'product_type', 'variation', 'status', 'publish', 'purchasable', true,
        'attributes_complete', true))));
    RAISE data_exception USING MESSAGE = 'variation readback without parent status accepted';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'Incomplete visibility readback%' THEN RAISE; END IF;
  END;

  -- 10. A variable parent never yields a link; relinking invalidates readback.
  PERFORM public.mp_catalog_visibility_worker(jsonb_build_object('action', 'record_readback', 'results',
    jsonb_build_array(jsonb_build_object('ecommerce_id', ec_variable, 'woo_product_id', '3200',
      'catalog_visibility', 'visible', 'product_type', 'variable', 'status', 'publish', 'purchasable', false))));
  UPDATE public.mp_catalog_mappings SET lifecycle_state = 'active' WHERE ecommerce_id = ec_variable;
  st := public.mp_catalog_visibility(jsonb_build_object('action', 'get', 'ecommerce_id', ec_variable));
  IF st->>'purchase_url' IS NOT NULL OR st->>'purchase_url_issue' NOT LIKE '%variable parent%'
     OR st->>'visibility_status' <> 'undeclared' THEN
    RAISE EXCEPTION 'Variable parent produced a link: %', st;
  END IF;
  UPDATE public.mp_catalog_mappings SET lifecycle_state = 'disabled' WHERE ecommerce_id = ec_variable;
  UPDATE public.ecommerce SET external_variation_id = '3201' WHERE nocopk = ec_variable;
  st := public.mp_catalog_visibility(jsonb_build_object('action', 'get', 'ecommerce_id', ec_variable));
  IF st->>'remote_visibility' IS NOT NULL OR st->>'remote_verified_at' IS NOT NULL THEN
    RAISE EXCEPTION 'Relinked identity reused stale readback: %', st;
  END IF;

  -- 11. Product creation carries the declared intent; undeclared keeps the hidden draft default.
  UPDATE public.ecommerce SET external_variation_id = NULL WHERE nocopk = ec_variable;
  PERFORM public.mp_catalog_visibility(jsonb_build_object('action', 'set', 'ecommerce_id', ec_var_b,
    'visibility', 'search', 'operator', 'vis-op', 'reason', 'Search only', 'expected_visibility_revision', 2,
    'confirm_parent_scope', true));
  payload := jsonb_build_object('public_title', 'Vis', 'sku', 'VIS-NEW', 'uom', 'Nos', 'category', 'Grain',
    'currency', 'USD', 'tax_class', 'pending_erp_review', 'price', '12.00');
  res := public.mp_catalog_operator(jsonb_build_object('action', 'request_new_product', 'operator', 'vis-op',
    'ecommerce_id', ec_var_b, 'idempotency_key', 'vis:create:b',
    'expected_revision', (SELECT revision FROM public.mp_catalog_mappings WHERE ecommerce_id = ec_var_b), 'product', payload));
  IF (SELECT q.payload->>'catalog_visibility' FROM public.mp_catalog_requests q WHERE request_id = (res->>'request_id')::uuid) <> 'search' THEN
    RAISE EXCEPTION 'Declared visibility not carried into product creation';
  END IF;
  res := public.mp_catalog_operator(jsonb_build_object('action', 'request_new_product', 'operator', 'vis-op',
    'ecommerce_id', ec_variable, 'idempotency_key', 'vis:create:v',
    'expected_revision', (SELECT revision FROM public.mp_catalog_mappings WHERE ecommerce_id = ec_variable), 'product', payload));
  IF (SELECT q.payload->>'catalog_visibility' FROM public.mp_catalog_requests q WHERE request_id = (res->>'request_id')::uuid) <> 'hidden' THEN
    RAISE EXCEPTION 'Undeclared creation lost the hidden draft default';
  END IF;
  BEGIN
    PERFORM public.mp_catalog_operator(jsonb_build_object('action', 'request_new_product', 'operator', 'vis-op',
      'ecommerce_id', ec_var_b, 'idempotency_key', 'vis:create:b2',
    'expected_revision', (SELECT revision FROM public.mp_catalog_mappings WHERE ecommerce_id = ec_var_b),
      'product', payload || '{"catalog_visibility":"visible"}'::jsonb));
    RAISE data_exception USING MESSAGE = 'conflicting creation visibility accepted';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'Product creation visibility visible differs%' THEN RAISE; END IF;
  END;

  -- 12. Operator list exposes every Woo mapping and recent requests only.
  res := public.mp_catalog_visibility('{"action":"list"}'::jsonb);
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(res->'visibility') x WHERE (x->>'ecommerce_id')::bigint = ec_ecwid)
     OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(res->'visibility') x WHERE (x->>'ecommerce_id')::bigint = ec_simple)
     OR jsonb_array_length(res->'requests') < 3 THEN
    RAISE EXCEPTION 'Visibility list wrong: %', res;
  END IF;

  RAISE NOTICE '094 catalog visibility regression passed';
END;
$$;

-- Restricted roles: operator and worker capabilities do not cross.
DO $$
BEGIN
  IF NOT has_function_privilege('mp_catalog_operator', 'public.mp_catalog_visibility(jsonb)', 'EXECUTE')
     OR has_function_privilege('mp_catalog_operator', 'public.mp_catalog_visibility_worker(jsonb)', 'EXECUTE')
     OR NOT has_function_privilege('mp_catalog_worker', 'public.mp_catalog_visibility_worker(jsonb)', 'EXECUTE')
     OR has_function_privilege('mp_catalog_worker', 'public.mp_catalog_visibility(jsonb)', 'EXECUTE')
     OR has_function_privilege('mp_catalog_operator', 'public.mp_catalog_visibility_record(jsonb,text,text,text,text)', 'EXECUTE')
     OR has_table_privilege('mp_catalog_operator', 'public.mp_catalog_visibility', 'SELECT')
     OR has_table_privilege('mp_catalog_worker', 'public.mp_catalog_visibility_requests', 'UPDATE') THEN
    RAISE EXCEPTION 'Catalog visibility role boundary violated';
  END IF;
END;
$$;

ROLLBACK;
