-- Isolated PostgreSQL regression test for 096_catalog_product_workflow.sql (#145).
-- Synthetic lawful gourmet fixtures only. Requires 074..095 and the 074 catalog roles.
\set ON_ERROR_STOP on
BEGIN;

-- From 097 a new product's Item Group must be a recorded ERPNext leaf group.
DO $$
BEGIN
  IF to_regclass('public.mp_catalog_erp_item_group_snapshots') IS NOT NULL THEN
    INSERT INTO public.mp_catalog_erp_item_group_snapshots (provider, site_key, item_groups, observed_by)
    VALUES ('woocommerce', 'danks.store', '[{"name": "Grain Spawn", "parent": "Products"}]'::jsonb, 'wf-test');
  END IF;
END $$;

CREATE FUNCTION pg_temp.expect_operator_error(p jsonb, pattern text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.mp_catalog_operator(p);
  RAISE EXCEPTION 'EXPECTED_ERROR_MISSING % for %', pattern, p;
EXCEPTION WHEN OTHERS THEN
  IF SQLERRM LIKE 'EXPECTED_ERROR_MISSING%' OR SQLERRM NOT LIKE pattern THEN
    RAISE EXCEPTION 'Expected error "%", got "%" for %', pattern, SQLERRM, p;
  END IF;
END;
$$;

CREATE FUNCTION pg_temp.expect_worker_error(p jsonb, pattern text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.mp_catalog_worker(p);
  RAISE EXCEPTION 'EXPECTED_ERROR_MISSING % for %', pattern, p;
EXCEPTION WHEN OTHERS THEN
  IF SQLERRM LIKE 'EXPECTED_ERROR_MISSING%' OR SQLERRM NOT LIKE pattern THEN
    RAISE EXCEPTION 'Expected error "%", got "%" for %', pattern, SQLERRM, p;
  END IF;
END;
$$;

CREATE FUNCTION pg_temp.rev(p_ec bigint) RETURNS bigint LANGUAGE sql AS $$
  SELECT revision FROM public.mp_catalog_mappings WHERE ecommerce_id = p_ec;
$$;

CREATE FUNCTION pg_temp.blocker_codes(r jsonb) RETURNS text[] LANGUAGE sql AS $$
  SELECT coalesce(array_agg(b->>'code' ORDER BY b->>'code'), ARRAY[]::text[]) FROM jsonb_array_elements(r->'blockers') b;
$$;

DO $$
DECLARE
  loc bigint;
  strain_lm bigint;
  item_lm bigint;
  ec_a bigint;
  ec_dup bigint;
  ec_b bigint;
  ec_c bigint;
  res jsonb;
  lst jsonb;
  row_ jsonb;
  prev jsonb;
  ready jsonb;
  claimed jsonb;
  req_a uuid;
  req_b uuid;
  req_c uuid;
  req_c2 uuid;
  sku_a text;
  mappings_before bigint;
  n bigint;
BEGIN
  INSERT INTO public.locations(name, active, type) VALUES ('Workflow Test Storage', true, 'Storage') RETURNING nocopk INTO loc;
  INSERT INTO public.strains(strain_id, species_strain, active) VALUES ('STR-LM-WF', 'Lions Mane (synthetic)', true)
    RETURNING nocopk INTO strain_lm;
  INSERT INTO public.items(item_id, name, category, active, default_unit_size)
    VALUES ('GOURMET-LM-GRAIN', 'Lions Mane Grain Spawn 3 lb', 'grain', true, '3 lb') RETURNING nocopk INTO item_lm;
  INSERT INTO public.products(product_id, item_id, strain_id, storage_location_id, use_by, net_weight_oz) VALUES
    ('WF-PROD-1', item_lm, strain_lm, loc, CURRENT_DATE + 30, 48),
    ('WF-PROD-2', item_lm, strain_lm, loc, CURRENT_DATE + 30, 48);
  INSERT INTO public.lots(lot_id, item_id, strain_id, location_id, status, use_by, qty, unit_size) VALUES
    ('WF-LOT-S1', item_lm, strain_lm, loc, 'Sterilized', CURRENT_DATE + 30, 1, 3),
    ('WF-LOT-S2', item_lm, strain_lm, loc, 'Sterilized', CURRENT_DATE + 30, 1, 3),
    ('WF-LOT-P1', item_lm, strain_lm, loc, 'Pasteurized', CURRENT_DATE + 30, 1, 3),
    ('WF-LOT-BLANK', item_lm, strain_lm, loc, NULL, CURRENT_DATE + 30, 1, 3);

  -- 1. Specification semantics match the 058 pool in discovery, preview and drilldown.
  lst := public.mp_catalog_operator('{"action":"list"}'::jsonb);
  SELECT r INTO row_ FROM jsonb_array_elements(lst->'unmapped') r
  WHERE (r->>'item_id')::bigint = item_lm AND r->>'lot_status' = '';
  IF row_ IS NULL OR (row_->>'elig_products')::int <> 2 OR (row_->>'elig_lots')::int <> 0
     OR row_->>'spec_semantics' <> 'products_only' THEN
    RAISE EXCEPTION 'Products-only specification row wrong: %', row_;
  END IF;
  SELECT r INTO row_ FROM jsonb_array_elements(lst->'unmapped') r
  WHERE (r->>'item_id')::bigint = item_lm AND r->>'lot_status' = 'Sterilized';
  IF row_ IS NULL OR (row_->>'elig_products')::int <> 2 OR (row_->>'elig_lots')::int <> 2
     OR row_->>'spec_semantics' <> 'lot_stage_and_products' THEN
    RAISE EXCEPTION 'Sterilized specification row wrong: %', row_;
  END IF;
  SELECT r INTO row_ FROM jsonb_array_elements(lst->'unmapped') r
  WHERE (r->>'item_id')::bigint = item_lm AND r->>'lot_status' LIKE 'Unsupported:%';
  IF row_ IS NULL OR row_->>'discovery_status' <> 'unsupported_lot_status' OR (row_->>'elig_products')::int <> 0
     OR (row_->>'elig_lots')::int <> 1 THEN
    RAISE EXCEPTION 'Blank-status lots must be reported as unsupported, not pooled with Products: %', row_;
  END IF;

  prev := public.mp_catalog_operator(jsonb_build_object('action', 'preview', 'item_id', item_lm, 'strain_id', strain_lm, 'status', ''));
  IF (prev->>'eligible_products')::int <> 2 OR (prev->>'eligible_lots')::int <> 0
     OR prev->'specification'->>'semantics' <> 'Products only (no lots)'
     OR (SELECT count(*) FROM jsonb_array_elements(prev->'units') u
         WHERE u->>'exclusion_reason' = 'products_only_specification') <> 4 THEN
    RAISE EXCEPTION 'Products-only preview must exclude every lot: %', prev;
  END IF;
  prev := public.mp_catalog_operator(jsonb_build_object('action', 'preview', 'item_id', item_lm, 'strain_id', strain_lm, 'status', 'Sterilized'));
  IF (prev->>'eligible_products')::int <> 2 OR (prev->>'eligible_lots')::int <> 2
     OR prev->'specification'->>'item_code' <> 'GOURMET-LM-GRAIN' THEN
    RAISE EXCEPTION 'Sterilized preview wrong: %', prev;
  END IF;
  res := public.mp_catalog_operator(jsonb_build_object('action', 'drilldown', 'item_id', item_lm, 'strain_id', strain_lm, 'status', ''));
  IF (SELECT count(*) FROM jsonb_array_elements(res->'units') u WHERE (u->>'eligible')::boolean) <> 2 THEN
    RAISE EXCEPTION 'Products-only drilldown differs from preview: %', res;
  END IF;

  -- 2. Draft creation is idempotent and refuses accidental duplicate drafts.
  SELECT count(*) INTO mappings_before FROM public.ecommerce;
  res := public.mp_catalog_operator(jsonb_build_object('action', 'create_draft', 'operator', 'wf-op',
    'request_key', 'draft-key-000001', 'item_id', item_lm, 'strain_id', strain_lm, 'status', 'Sterilized',
    'name', 'Lions Mane Grain Spawn 3 lb', 'provider', 'woocommerce', 'site_key', 'danks.store'));
  ec_a := (res->>'ecommerce_id')::bigint;
  IF (res->>'duplicate')::boolean THEN RAISE EXCEPTION 'First draft marked duplicate'; END IF;
  res := public.mp_catalog_operator(jsonb_build_object('action', 'create_draft', 'operator', 'wf-op',
    'request_key', 'draft-key-000001', 'item_id', item_lm, 'strain_id', strain_lm, 'status', 'Sterilized',
    'name', 'Lions Mane Grain Spawn 3 lb', 'provider', 'woocommerce', 'site_key', 'danks.store'));
  IF NOT (res->>'duplicate')::boolean OR (res->>'ecommerce_id')::bigint <> ec_a THEN
    RAISE EXCEPTION 'Repeated draft submission was not deduplicated: %', res;
  END IF;
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'create_draft', 'operator', 'wf-op',
    'request_key', 'draft-key-000001', 'item_id', item_lm, 'strain_id', strain_lm, 'status', 'Pasteurized'),
    'Draft request key was already used for a different specification%');
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'create_draft', 'operator', 'wf-op',
    'item_id', item_lm, 'strain_id', strain_lm, 'status', 'sterilized'),
    'Draft mapping(s) ' || ec_a || ' already cover this inventory specification%');
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'create_draft', 'operator', 'wf-op',
    'item_id', item_lm, 'strain_id', strain_lm, 'status', 'Sterilized', 'allow_duplicate_specification', true),
    'A reason is required to create another draft%');
  IF (SELECT count(*) FROM public.ecommerce) <> mappings_before + 1 THEN
    RAISE EXCEPTION 'Duplicate submissions created extra mappings';
  END IF;
  res := public.mp_catalog_operator(jsonb_build_object('action', 'create_draft', 'operator', 'wf-op',
    'item_id', item_lm, 'strain_id', strain_lm, 'status', 'Sterilized', 'allow_duplicate_specification', true,
    'reason', 'Synthetic reviewed second listing'));
  ec_dup := (res->>'ecommerce_id')::bigint;

  -- 3. Reviewed abandonment keeps history and removes the draft from discovery and pool overlap.
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'abandon_draft', 'operator', 'wf-op',
    'ecommerce_id', ec_dup, 'expected_revision', 1, 'reason', 'Duplicate draft of mapping'), 'Confirm that this draft%');
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'abandon_draft', 'operator', 'wf-op',
    'ecommerce_id', ec_dup, 'expected_revision', 1, 'reason', 'dup', 'confirm_abandon', true), 'A reason of at least 10%');
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'abandon_draft', 'operator', 'wf-op',
    'ecommerce_id', ec_dup, 'expected_revision', 9, 'reason', 'Duplicate draft of mapping', 'confirm_abandon', true),
    'Stale mapping revision%');
  res := public.mp_catalog_operator(jsonb_build_object('action', 'abandon_draft', 'operator', 'wf-op',
    'ecommerce_id', ec_dup, 'expected_revision', 1, 'reason', 'Duplicate draft of mapping ' || ec_a, 'confirm_abandon', true));
  IF NOT (res->>'abandoned')::boolean OR NOT EXISTS (
       SELECT 1 FROM public.mp_catalog_mapping_revisions WHERE ecommerce_id = ec_dup AND action = 'abandon_draft')
     OR NOT EXISTS (SELECT 1 FROM public.ecommerce WHERE nocopk = ec_dup) THEN
    RAISE EXCEPTION 'Abandonment did not keep the record and its audit: %', res;
  END IF;
  lst := public.mp_catalog_operator('{"action":"list"}'::jsonb);
  IF (SELECT r->>'display_status' FROM jsonb_array_elements(lst->'mappings') r WHERE (r->>'ecommerce_id')::bigint = ec_dup) <> 'abandoned'
     OR (lst->'summary'->>'abandoned_mappings')::int <> 1 THEN
    RAISE EXCEPTION 'Abandoned draft not reported: %', lst->'summary';
  END IF;
  prev := public.mp_catalog_operator(jsonb_build_object('action', 'preview', 'item_id', item_lm, 'strain_id', strain_lm,
    'status', 'Sterilized', 'provider', 'woocommerce', 'site_key', 'danks.store'));
  IF NOT (prev->'overlapping_draft_ids' @> to_jsonb(ec_a)) OR prev->'overlapping_pool_ids' @> to_jsonb(ec_dup)
     OR jsonb_array_length(prev->'overlapping_active_ids') <> 0 THEN
    RAISE EXCEPTION 'Preview overlap classification wrong: %', prev;
  END IF;
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'activate', 'acknowledged_warnings', '["tax_unverified", "tax_not_enforced", "visibility_undeclared", "woo_not_published", "erp_content_draft"]'::jsonb, 'operator', 'wf-op', 'reason', 'x',
    'ecommerce_id', ec_dup, 'expected_revision', 2, 'confirmed_live_impact', true), 'Mapping % was abandoned%');
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'update_draft', 'operator', 'wf-op',
    'ecommerce_id', ec_dup, 'expected_revision', 2), 'Mapping % was abandoned%');

  -- 4. Creation request: validated input, generated stable identities, idempotent replay.
  PERFORM public.mp_catalog_visibility(jsonb_build_object('action', 'set', 'ecommerce_id', ec_a,
    'visibility', 'hidden', 'operator', 'wf-op', 'reason', 'Direct link launch', 'expected_visibility_revision', 0));
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'request_creation', 'operator', 'wf-op',
    'ecommerce_id', ec_a, 'expected_revision', 1), 'Product information is required%');
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'request_creation', 'operator', 'wf-op',
    'ecommerce_id', ec_a, 'expected_revision', 1, 'product', jsonb_build_object('price', '24.00', 'category', 'Grain Spawn')),
    'A public title%');
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'request_creation', 'operator', 'wf-op',
    'ecommerce_id', ec_a, 'expected_revision', 1, 'product', jsonb_build_object('public_title', 'Lions Mane Grain Spawn',
    'price', '0', 'category', 'Grain Spawn')), 'A positive reviewed price%');
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'request_creation', 'operator', 'wf-op',
    'ecommerce_id', ec_a, 'expected_revision', 1, 'product', jsonb_build_object('public_title', 'Lions Mane Grain Spawn',
    'price', '24.005', 'category', 'Grain Spawn')), 'A positive reviewed price%');
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'request_creation', 'operator', 'wf-op',
    'ecommerce_id', ec_a, 'expected_revision', 1, 'product', jsonb_build_object('public_title', 'Lions Mane Grain Spawn',
    'price', '24.00')), 'An ERPNext Item Group%');
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'request_creation', 'operator', 'wf-op',
    'ecommerce_id', ec_a, 'expected_revision', 1, 'product', jsonb_build_object('public_title', 'Lions Mane Grain Spawn',
    'price', '24.00', 'category', 'Grain Spawn', 'product_type', 'variation', 'parent_woo_id', '4000')),
    'New products are created as simple products%');
  res := public.mp_catalog_operator(jsonb_build_object('action', 'request_creation', 'operator', 'wf-op',
    'reason', 'New gourmet grain spawn listing', 'ecommerce_id', ec_a, 'expected_revision', 1,
    'product', jsonb_build_object('public_title', 'Lions Mane Grain Spawn - 3 lb', 'price', '24.00',
      'category', 'Grain Spawn', 'weight_oz', '48')));
  req_a := (res->>'request_id')::uuid;
  sku_a := res->>'sku';
  IF sku_a <> 'MP-GOURMET-LM-GRAIN-STR-LM-WF-' || ec_a OR res->>'erp_item_code' <> sku_a
     OR res->>'source_key' <> 'mushroomprocess:danks.store:ecommerce:' || ec_a OR (res->>'revision')::int <> 2 THEN
    RAISE EXCEPTION 'Generated identities wrong: %', res;
  END IF;
  IF (SELECT payload->>'catalog_visibility' FROM public.mp_catalog_requests WHERE request_id = req_a) <> 'hidden'
     OR (SELECT payload->>'price' FROM public.mp_catalog_requests WHERE request_id = req_a) <> '24.00'
     OR (SELECT idempotency_key FROM public.mp_catalog_requests WHERE request_id = req_a) <> 'create_new_product:' || ec_a || ':attempt:1' THEN
    RAISE EXCEPTION 'Creation payload wrong';
  END IF;
  res := public.mp_catalog_operator(jsonb_build_object('action', 'request_creation', 'operator', 'wf-op',
    'ecommerce_id', ec_a, 'expected_revision', 2, 'product', jsonb_build_object('public_title', 'Other', 'price', '1', 'category', 'x')));
  IF NOT (res->>'duplicate')::boolean OR (res->>'request_id')::uuid <> req_a THEN
    RAISE EXCEPTION 'Repeated creation request was not deduplicated: %', res;
  END IF;
  IF (SELECT count(*) FROM public.mp_catalog_requests WHERE ecommerce_id = ec_a) <> 1 THEN
    RAISE EXCEPTION 'Duplicate creation request queued';
  END IF;
  ready := public.mp_catalog_operator(jsonb_build_object('action', 'readiness', 'ecommerce_id', ec_a));
  IF ready->>'stage' <> 'request_queued' OR (ready->>'ready_to_activate')::boolean
     OR NOT ('request_open' = ANY (pg_temp.blocker_codes(ready))) OR NOT ('woo_product' = ANY (pg_temp.blocker_codes(ready))) THEN
    RAISE EXCEPTION 'Queued readiness wrong: %', ready;
  END IF;
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'activate', 'acknowledged_warnings', '["tax_unverified", "tax_not_enforced", "visibility_undeclared", "woo_not_published", "erp_content_draft"]'::jsonb, 'operator', 'wf-op', 'reason', 'Too early',
    'ecommerce_id', ec_a, 'expected_revision', 2, 'confirmed_live_impact', true), 'A catalog creation or link request is still open%');
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'abandon_draft', 'operator', 'wf-op',
    'ecommerce_id', ec_a, 'expected_revision', 2, 'reason', 'Should not be allowed', 'confirm_abandon', true), '%is still pending%');

  -- 5. Interrupted worker: stale claim becomes uncertain and is only reconciled, never re-created.
  claimed := public.mp_catalog_worker('{"action":"claim_request","provider":"woocommerce","site_key":"danks.store","request_kind":"create_new_product"}'::jsonb);
  IF (claimed->>'request_id')::uuid <> req_a THEN RAISE EXCEPTION 'Claim returned %', claimed; END IF;
  UPDATE public.mp_catalog_requests SET claimed_at = now() - interval '30 minutes' WHERE request_id = req_a;
  res := public.mp_catalog_worker('{"action":"recover_stale","provider":"woocommerce","site_key":"danks.store"}'::jsonb);
  IF (res->>'recovered')::int <> 1
     OR (SELECT status || ':' || reconcile_only FROM public.mp_catalog_requests WHERE request_id = req_a) <> 'uncertain:true' THEN
    RAISE EXCEPTION 'Stale claim not recovered: %', res;
  END IF;
  ready := public.mp_catalog_operator(jsonb_build_object('action', 'readiness', 'ecommerce_id', ec_a));
  IF ready->>'stage' <> 'request_uncertain' THEN RAISE EXCEPTION 'Uncertain readiness wrong: %', ready; END IF;
  IF public.mp_catalog_worker('{"action":"claim_request","provider":"woocommerce","site_key":"danks.store","request_kind":"create_new_product"}'::jsonb) <> '{}'::jsonb THEN
    RAISE EXCEPTION 'Uncertain request claimed as a new creation';
  END IF;
  claimed := public.mp_catalog_worker('{"action":"claim_request","mode":"reconcile","provider":"woocommerce","site_key":"danks.store"}'::jsonb);
  IF (claimed->>'request_id')::uuid <> req_a OR NOT (claimed->>'reconcile_only')::boolean
     OR (claimed->>'reconcile_attempts')::int <> 1 THEN
    RAISE EXCEPTION 'Reconcile claim wrong: %', claimed;
  END IF;
  PERFORM public.mp_catalog_worker(jsonb_build_object('action', 'complete_request', 'request_id', req_a,
    'claim_token', claimed->>'claim_token', 'actor', 'catalog-request-worker',
    'result', jsonb_build_object('verified', true, 'erp_item_code', sku_a, 'erp_content_name', sku_a,
      'erp_channel_mapping_name', 'CCM-WF-4101', 'erp_public_title', 'Lions Mane Grain Spawn - 3 lb',
      'erp_publication_status', 'Draft', 'sku', sku_a, 'external_product_id', '4101',
      'woo_title', 'Lions Mane Grain Spawn - 3 lb', 'woo_status', 'draft',
      'source_key', 'mushroomprocess:danks.store:ecommerce:' || ec_a, 'editorial_drift_status', 'pending_projection')));
  IF (SELECT external_product_id FROM public.ecommerce WHERE nocopk = ec_a) <> '4101'
     OR (SELECT identity_verified_digest FROM public.mp_catalog_mappings WHERE ecommerce_id = ec_a)
        IS DISTINCT FROM public.mp_catalog_identity_digest(ec_a) THEN
    RAISE EXCEPTION 'Verified creation identities not recorded';
  END IF;
  ready := public.mp_catalog_operator(jsonb_build_object('action', 'readiness', 'ecommerce_id', ec_a));
  IF ready->>'stage' <> 'remote_review' OR pg_temp.blocker_codes(ready) <> ARRAY['visibility_unverified']
     OR NOT (ready->'identity'->>'verified')::boolean
     OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(ready->'warnings') w WHERE w->>'code' = 'woo_not_published') THEN
    RAISE EXCEPTION 'Post-creation readiness wrong: %', ready;
  END IF;
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'activate', 'acknowledged_warnings', '["tax_unverified", "tax_not_enforced", "visibility_undeclared", "woo_not_published", "erp_content_draft"]'::jsonb, 'operator', 'wf-op', 'reason', 'Hidden not verified',
    'ecommerce_id', ec_a, 'expected_revision', pg_temp.rev(ec_a), 'confirmed_live_impact', true),
    'Verify the intended WooCommerce catalog visibility%');

  -- 6. Visibility intent survives creation and is verified by readback; then activation succeeds.
  IF (public.mp_catalog_visibility_state(ec_a))->>'intended_visibility' <> 'hidden' THEN
    RAISE EXCEPTION 'Visibility intent lost during creation';
  END IF;
  PERFORM public.mp_catalog_visibility_worker(jsonb_build_object('action', 'record_readback', 'source', 'product_creation',
    'actor', 'catalog-request-worker', 'results', jsonb_build_array(jsonb_build_object('ecommerce_id', ec_a,
      'woo_product_id', '4101', 'catalog_visibility', 'hidden', 'product_type', 'simple', 'status', 'publish', 'purchasable', true))));
  ready := public.mp_catalog_operator(jsonb_build_object('action', 'readiness', 'ecommerce_id', ec_a));
  IF ready->>'stage' <> 'ready_to_activate' OR NOT (ready->>'ready_to_activate')::boolean THEN
    RAISE EXCEPTION 'Fully reviewed mapping not ready: %', ready;
  END IF;
  res := public.mp_catalog_operator(jsonb_build_object('action', 'activate', 'acknowledged_warnings', '["tax_unverified", "tax_not_enforced", "visibility_undeclared", "woo_not_published", "erp_content_draft"]'::jsonb, 'operator', 'wf-op',
    'reason', 'Reviewed synthetic gourmet launch', 'ecommerce_id', ec_a, 'expected_revision', pg_temp.rev(ec_a),
    'confirmed_live_impact', true));
  IF res->>'lifecycle_state' <> 'active' THEN RAISE EXCEPTION 'Activation failed: %', res; END IF;
  res := public.mp_catalog_worker('{"action":"active_cohort","provider":"woocommerce","site_key":"danks.store"}'::jsonb);
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(res->'active_mappings') a
                 WHERE (a->>'ecommerce_id')::bigint = ec_a AND (a->>'woo_id')::bigint = 4101 AND a->>'sku' = sku_a
                   AND (a->>'is_owner')::boolean) THEN
    RAISE EXCEPTION 'Activated mapping missing from the published cohort: %', res;
  END IF;
  SELECT available_from_products + available_from_lots INTO n
  FROM public.mp_ecommerce_catalog_inventory() WHERE ecommerce_id = ec_a;
  IF n <> 4 OR (SELECT available_quantity FROM public.mp_commerce_inventory() WHERE ecommerce_id = ec_a) <> 4 THEN
    RAISE EXCEPTION 'Stock pool differs from the preview (expected 4, got %)', n;
  END IF;
  IF (SELECT available_from_lots FROM public.mp_ecommerce_catalog_inventory() WHERE ecommerce_id = ec_a) <> 2 THEN
    RAISE EXCEPTION 'Sterilized pool must hold exactly the two sterilized lots';
  END IF;
  IF (public.mp_catalog_visibility_state(ec_a))->>'intended_visibility' <> 'hidden' THEN
    RAISE EXCEPTION 'Activation changed the visibility intent';
  END IF;

  -- 7. Existing-product link: local save is not verification; mismatched evidence is refused.
  res := public.mp_catalog_operator(jsonb_build_object('action', 'create_draft', 'operator', 'wf-op',
    'request_key', 'draft-key-000002', 'item_id', item_lm, 'strain_id', strain_lm, 'status', 'Pasteurized'));
  ec_b := (res->>'ecommerce_id')::bigint;
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'request_creation', 'operator', 'wf-op',
    'ecommerce_id', ec_b, 'expected_revision', 1, 'product', jsonb_build_object('public_title', 'Duplicate SKU',
    'price', '20.00', 'category', 'Grain Spawn', 'sku', sku_a)), 'SKU % is already used by another mapping%');
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'request_link_verification', 'operator', 'wf-op',
    'ecommerce_id', ec_b, 'expected_revision', 1, 'external_sku', 'LM-PAST-EXIST', 'erp_item_code', 'ERP-LM-PAST'),
    'The numeric WooCommerce product ID%');
  res := public.mp_catalog_operator(jsonb_build_object('action', 'request_link_verification', 'operator', 'wf-op',
    'reason', 'Existing pasteurized listing', 'ecommerce_id', ec_b, 'expected_revision', 1,
    'external_sku', 'LM-PAST-EXIST', 'external_product_id', '4200', 'erp_item_code', 'ERP-LM-PAST'));
  req_b := (res->>'request_id')::uuid;
  IF NOT (res->>'saved_locally')::boolean OR (res->>'verified')::boolean OR res->>'status' <> 'pending' THEN
    RAISE EXCEPTION 'Link request must report local save without verification: %', res;
  END IF;
  ready := public.mp_catalog_operator(jsonb_build_object('action', 'readiness', 'ecommerce_id', ec_b));
  IF ready->>'stage' <> 'request_queued' OR (ready->'identity'->>'verified')::boolean THEN
    RAISE EXCEPTION 'Unverified link reported as verified: %', ready;
  END IF;
  res := public.mp_catalog_operator(jsonb_build_object('action', 'request_link_verification', 'operator', 'wf-op',
    'ecommerce_id', ec_b, 'expected_revision', pg_temp.rev(ec_b), 'external_sku', 'LM-PAST-EXIST',
    'external_product_id', '4200', 'erp_item_code', 'ERP-LM-PAST'));
  IF NOT (res->>'duplicate')::boolean OR (res->>'request_id')::uuid <> req_b THEN
    RAISE EXCEPTION 'Repeated link request was not deduplicated: %', res;
  END IF;
  claimed := public.mp_catalog_worker('{"action":"claim_request","provider":"woocommerce","site_key":"danks.store","request_kind":"link_existing"}'::jsonb);
  PERFORM pg_temp.expect_worker_error(jsonb_build_object('action', 'complete_request', 'request_id', req_b,
    'claim_token', claimed->>'claim_token', 'result', jsonb_build_object('verified', true, 'sku', 'OTHER-SKU',
      'external_product_id', '4200', 'erp_item_code', 'ERP-LM-PAST')), 'Link verification result does not match%');
  PERFORM public.mp_catalog_worker(jsonb_build_object('action', 'complete_request', 'request_id', req_b,
    'claim_token', claimed->>'claim_token', 'result', jsonb_build_object('verified', true, 'sku', 'LM-PAST-EXIST',
      'external_product_id', '4200', 'erp_item_code', 'ERP-LM-PAST', 'source_key', 'ecwid:synthetic:product:4200',
      'woo_status', 'publish', 'erp_publication_status', 'Published')));
  ready := public.mp_catalog_operator(jsonb_build_object('action', 'readiness', 'ecommerce_id', ec_b));
  IF NOT (ready->'identity'->>'verified')::boolean OR ready->'identity'->>'source_key' <> 'ecwid:synthetic:product:4200'
     OR ready->>'stage' <> 'ready_to_activate' THEN
    RAISE EXCEPTION 'Verified link readiness wrong: %', ready;
  END IF;
  PERFORM public.mp_catalog_operator(jsonb_build_object('action', 'update_draft', 'operator', 'wf-op',
    'ecommerce_id', ec_b, 'expected_revision', pg_temp.rev(ec_b), 'external_sku', 'LM-PAST-TYPED'));
  ready := public.mp_catalog_operator(jsonb_build_object('action', 'readiness', 'ecommerce_id', ec_b));
  IF ready->>'stage' <> 'identities_unverified' OR NOT ('identity_unverified' = ANY (pg_temp.blocker_codes(ready))) THEN
    RAISE EXCEPTION 'Typed identity change still reported verified: %', ready;
  END IF;
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'activate', 'acknowledged_warnings', '["tax_unverified", "tax_not_enforced", "visibility_undeclared", "woo_not_published", "erp_content_draft"]'::jsonb, 'operator', 'wf-op', 'reason', 'Unverified',
    'ecommerce_id', ec_b, 'expected_revision', pg_temp.rev(ec_b), 'confirmed_live_impact', true),
    'Verified ERPNext and WooCommerce identities are required%');

  -- 8. Failed creation: explicit failure, reviewed retry with the same identities, cancellation.
  res := public.mp_catalog_operator(jsonb_build_object('action', 'create_draft', 'operator', 'wf-op',
    'request_key', 'draft-key-000003', 'item_id', item_lm, 'strain_id', strain_lm, 'status', ''));
  ec_c := (res->>'ecommerce_id')::bigint;
  res := public.mp_catalog_operator(jsonb_build_object('action', 'request_creation', 'operator', 'wf-op',
    'ecommerce_id', ec_c, 'expected_revision', 1, 'product', jsonb_build_object('public_title', 'Lions Mane Spawn Bag',
    'price', '19.50', 'category', 'Grain Spawn', 'sku', 'LM-SPAWN-BAG')));
  req_c := (res->>'request_id')::uuid;
  claimed := public.mp_catalog_worker('{"action":"claim_request","provider":"woocommerce","site_key":"danks.store","request_kind":"create_new_product"}'::jsonb);
  PERFORM public.mp_catalog_worker(jsonb_build_object('action', 'fail_request', 'request_id', req_c,
    'claim_token', claimed->>'claim_token', 'error', 'WooCommerce rejected the product: product_invalid_sku'));
  ready := public.mp_catalog_operator(jsonb_build_object('action', 'readiness', 'ecommerce_id', ec_c));
  IF ready->>'stage' <> 'request_failed' OR NOT ('request_failed' = ANY (pg_temp.blocker_codes(ready))) THEN
    RAISE EXCEPTION 'Failed request readiness wrong: %', ready;
  END IF;
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'retry_request', 'operator', 'wf-op',
    'request_id', req_c, 'expected_revision', pg_temp.rev(ec_c)), 'A reason is required to retry%');
  res := public.mp_catalog_operator(jsonb_build_object('action', 'retry_request', 'operator', 'wf-op',
    'reason', 'SKU conflict resolved in Woo', 'request_id', req_c, 'expected_revision', pg_temp.rev(ec_c)));
  req_c2 := (res->>'request_id')::uuid;
  IF (res->>'attempt')::int <> 2
     OR (SELECT payload->>'sku' FROM public.mp_catalog_requests WHERE request_id = req_c2) <> 'LM-SPAWN-BAG'
     OR (SELECT payload->>'source_key' FROM public.mp_catalog_requests WHERE request_id = req_c2)
        <> 'mushroomprocess:danks.store:ecommerce:' || ec_c THEN
    RAISE EXCEPTION 'Retry did not keep the reserved identities: %', res;
  END IF;
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'cancel_request', 'operator', 'wf-op',
    'request_id', req_c2), 'A reason is required to cancel%');
  -- An uncertain request is reconciled at most five times, then needs a reviewed cancel.
  UPDATE public.mp_catalog_requests SET status = 'uncertain', reconcile_only = true, reconcile_attempts = 2
  WHERE request_id = req_c2;
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'cancel_request', 'operator', 'wf-op',
    'request_id', req_c2, 'reason', 'Listing postponed', 'confirm_remote_reviewed', true),
    'Automatic reconciliation is still in progress for this request (attempt 2 of 5)%');
  UPDATE public.mp_catalog_requests SET reconcile_attempts = 5 WHERE request_id = req_c2;
  IF public.mp_catalog_worker('{"action":"claim_request","mode":"reconcile","provider":"woocommerce","site_key":"danks.store"}'::jsonb) <> '{}'::jsonb THEN
    RAISE EXCEPTION 'Exhausted reconcile request was claimed again';
  END IF;
  ready := public.mp_catalog_operator(jsonb_build_object('action', 'readiness', 'ecommerce_id', ec_c));
  IF ready->>'stage' <> 'request_needs_review' OR ready->>'next_action' NOT LIKE 'Automatic reconciliation stopped%' THEN
    RAISE EXCEPTION 'Exhausted reconcile readiness wrong: %', ready;
  END IF;
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'cancel_request', 'operator', 'wf-op',
    'request_id', req_c2, 'reason', 'Listing postponed'), 'Confirm that ERPNext and WooCommerce were checked%');
  PERFORM public.mp_catalog_operator(jsonb_build_object('action', 'cancel_request', 'operator', 'wf-op',
    'request_id', req_c2, 'reason', 'Checked Woo and ERP: no product exists', 'confirm_remote_reviewed', true));
  IF (SELECT status FROM public.mp_catalog_requests WHERE request_id = req_c2) <> 'cancelled' THEN
    RAISE EXCEPTION 'Reviewed cancel of an exhausted uncertain request failed';
  END IF;
  res := public.mp_catalog_operator(jsonb_build_object('action', 'abandon_draft', 'operator', 'wf-op',
    'ecommerce_id', ec_c, 'expected_revision', pg_temp.rev(ec_c), 'reason', 'Listing postponed indefinitely',
    'confirm_abandon', true));
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'request_creation', 'operator', 'wf-op',
    'ecommerce_id', ec_b, 'expected_revision', pg_temp.rev(ec_b), 'product', jsonb_build_object('public_title', 'Reuse',
    'price', '20.00', 'category', 'Grain Spawn', 'sku', 'LM-SPAWN-BAG')), '%');
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'abandon_draft', 'operator', 'wf-op',
    'ecommerce_id', ec_a, 'expected_revision', pg_temp.rev(ec_a), 'reason', 'Active mapping abandonment', 'confirm_abandon', true),
    'Only a draft mapping can be abandoned%');

  -- 9. Restricted roles: the operator reaches only the wrapper; internals stay private.
  IF has_function_privilege('mp_catalog_operator', 'public.mp_catalog_operator_074(jsonb)', 'EXECUTE')
     OR has_function_privilege('mp_catalog_worker', 'public.mp_catalog_worker_074(jsonb)', 'EXECUTE')
     OR has_function_privilege('mp_catalog_operator', 'public.mp_catalog_readiness(bigint)', 'EXECUTE')
     OR NOT has_function_privilege('mp_catalog_operator', 'public.mp_catalog_operator(jsonb)', 'EXECUTE')
     OR NOT has_function_privilege('mp_catalog_worker', 'public.mp_catalog_worker(jsonb)', 'EXECUTE') THEN
    RAISE EXCEPTION 'Catalog role privileges wrong after 096';
  END IF;
  BEGIN
    UPDATE public.mp_catalog_draft_requests SET created_by = 'x';
    RAISE EXCEPTION 'Draft request keys must be append-only';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE 'Catalog mapping revision history is immutable%' THEN RAISE; END IF;
  END;

  RAISE NOTICE '096 catalog product workflow regression passed';
END $$;

SET LOCAL ROLE mp_catalog_operator;
SELECT CASE WHEN (public.mp_catalog_operator('{"action":"list"}'::jsonb) ? 'mappings') THEN '096 operator role list ok' END;
RESET ROLE;

ROLLBACK;
