-- Isolated PostgreSQL regression test for 098_catalog_publication_readiness.sql (#145).
-- Synthetic lawful gourmet fixtures only. Requires 074..098 and the 074 catalog roles.
\set ON_ERROR_STOP on
BEGIN;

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

CREATE FUNCTION pg_temp.ready(p_ec bigint) RETURNS jsonb LANGUAGE sql AS $$
  SELECT public.mp_catalog_operator(jsonb_build_object('action', 'readiness', 'ecommerce_id', p_ec));
$$;

CREATE FUNCTION pg_temp.step(p_ready jsonb, p_key text) RETURNS text LANGUAGE sql AS $$
  SELECT s->>'state' FROM jsonb_array_elements(p_ready->'workflow') s WHERE s->>'key' = p_key;
$$;

CREATE FUNCTION pg_temp.draft(p_key text, p_item bigint, p_strain bigint, p_name text) RETURNS bigint
LANGUAGE sql AS $$
  SELECT (public.mp_catalog_operator(jsonb_build_object('action', 'create_draft', 'operator', 'c3-op',
    'request_key', p_key, 'item_id', p_item, 'strain_id', p_strain, 'status', '', 'name', p_name,
    'provider', 'woocommerce', 'site_key', 'danks.store'))->>'ecommerce_id')::bigint;
$$;

CREATE FUNCTION pg_temp.request_creation(p_ec bigint, p_title text, p_vis text) RETURNS jsonb
LANGUAGE sql AS $$
  SELECT public.mp_catalog_operator(jsonb_build_object('action', 'request_creation', 'operator', 'c3-op',
    'ecommerce_id', p_ec, 'expected_revision', pg_temp.rev(p_ec),
    'product', jsonb_strip_nulls(jsonb_build_object('public_title', p_title, 'price', '15.00',
      'category', 'Products', 'catalog_visibility', p_vis))));
$$;

-- Claim the creation request of one mapping (other test data may be queued).
CREATE FUNCTION pg_temp.claim_for(p_ec bigint, p_mode text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb; skipped jsonb := '[]'; r jsonb;
BEGIN
  LOOP
    c := public.mp_catalog_worker(jsonb_build_object('action', 'claim_request', 'mode', p_mode,
      'provider', 'woocommerce', 'site_key', 'danks.store', 'actor', 'c3-worker', 'reconcile_spacing_seconds', 0));
    EXIT WHEN c = '{}'::jsonb OR (c->>'ecommerce_id')::bigint = p_ec;
    skipped := skipped || jsonb_build_array(c);
  END LOOP;
  FOR r IN SELECT * FROM jsonb_array_elements(skipped) LOOP
    UPDATE public.mp_catalog_requests SET status = CASE WHEN p_mode = 'pending' THEN 'pending' ELSE 'uncertain' END,
      claim_token = NULL WHERE request_id = (r->>'request_id')::uuid;
  END LOOP;
  IF c = '{}'::jsonb THEN RAISE EXCEPTION 'No % request for mapping %', p_mode, p_ec; END IF;
  RETURN c;
END;
$$;

CREATE FUNCTION pg_temp.complete_creation(p_claim jsonb, p_woo text, p_vis text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE ec bigint := (p_claim->>'ecommerce_id')::bigint;
BEGIN
  PERFORM public.mp_catalog_worker(jsonb_build_object('action', 'complete_request', 'request_id', p_claim->>'request_id',
    'claim_token', p_claim->>'claim_token', 'actor', 'c3-worker',
    'result', jsonb_build_object('verified', true, 'erp_item_code', p_claim->'payload'->>'erp_item_code',
      'erp_content_name', p_claim->'payload'->>'erp_item_code', 'erp_channel_mapping_name', 'CCM-C3-' || p_woo,
      'erp_public_title', p_claim->'payload'->>'public_title', 'erp_publication_status', 'Draft',
      'sku', p_claim->'payload'->>'sku', 'external_product_id', p_woo, 'woo_title', p_claim->'payload'->>'public_title',
      'woo_status', 'draft', 'source_key', p_claim->'payload'->>'source_key', 'editorial_drift_status', 'pending_projection')));
  PERFORM public.mp_catalog_visibility_worker(jsonb_build_object('action', 'record_readback', 'provider', 'woocommerce',
    'site_key', 'danks.store', 'actor', 'c3-worker', 'source', 'product_creation', 'results', jsonb_build_array(
      jsonb_build_object('ecommerce_id', ec, 'woo_product_id', p_woo, 'catalog_visibility', p_vis,
        'product_type', 'simple', 'status', 'draft', 'purchasable', true))));
END;
$$;

CREATE FUNCTION pg_temp.claim_publication(p_ec bigint, p_mode text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb;
BEGIN
  c := public.mp_catalog_worker(jsonb_build_object('action', 'claim_publication', 'mode', p_mode,
    'provider', 'woocommerce', 'site_key', 'danks.store', 'actor', 'c3-worker', 'reconcile_spacing_seconds', 0));
  IF c = '{}'::jsonb OR (c->>'ecommerce_id')::bigint <> p_ec THEN
    RAISE EXCEPTION 'Expected a % publication claim for %, got %', p_mode, p_ec, c;
  END IF;
  RETURN c;
END;
$$;

CREATE FUNCTION pg_temp.publication_result(p_claim jsonb, p_woo_status text, p_vis text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('external_product_id', p_claim->>'target_product_id', 'sku', p_claim->>'sku',
    'erp_publication_status', 'Published', 'erp_public_title', 'Reviewed title', 'erp_editorial_hash', 'erp-hash-1',
    'woo_title', 'Reviewed title', 'woo_status', p_woo_status, 'woo_editorial_hash', 'erp-hash-1',
    'editorial_drift_status', 'in_sync', 'catalog_visibility', p_vis, 'price_matches', true,
    'erp_price', '15.00', 'woo_price', '15.00', 'woo_written', true,
    'visibility_readback', jsonb_build_object('woo_product_id', p_claim->>'target_product_id',
      'catalog_visibility', p_vis, 'product_type', 'simple', 'status', p_woo_status, 'purchasable', true));
$$;

DO $$
DECLARE
  loc bigint;
  item_fb bigint;
  s_chest bigint; s_king bigint; s_pink bigint; s_lion bigint;
  ec_h bigint; ec_v bigint; ec_c bigint; ec_l bigint;
  res jsonb;
  ready jsonb;
  claim jsonb;
  vis jsonb;
  n bigint;
  ack constant jsonb := '["tax_unverified", "tax_not_enforced", "visibility_undeclared", "woo_not_published", "erp_content_draft"]';
  active_before bigint;
BEGIN
  INSERT INTO public.locations(name, active, type) VALUES ('C3 Test Cooler', true, 'Storage') RETURNING nocopk INTO loc;
  INSERT INTO public.items(item_id, name, category, active, default_unit_size)
    VALUES ('GOURMET-FB-C3', 'Gourmet Fruiting Block 5 lb', 'fruiting_block', true, '5 lb') RETURNING nocopk INTO item_fb;
  INSERT INTO public.strains(strain_id, species_strain, active) VALUES ('STR-CH-C3', 'Chestnut (synthetic)', true) RETURNING nocopk INTO s_chest;
  INSERT INTO public.strains(strain_id, species_strain, active) VALUES ('STR-KT-C3', 'King Trumpet (synthetic)', true) RETURNING nocopk INTO s_king;
  INSERT INTO public.strains(strain_id, species_strain, active) VALUES ('STR-PK-C3', 'Pink Oyster (synthetic)', true) RETURNING nocopk INTO s_pink;
  INSERT INTO public.strains(strain_id, species_strain, active) VALUES ('STR-LM-C3', 'Lions Mane (synthetic)', true) RETURNING nocopk INTO s_lion;
  INSERT INTO public.products(product_id, item_id, strain_id, storage_location_id, use_by, net_weight_oz) VALUES
    ('C3-PROD-CH', item_fb, s_chest, loc, CURRENT_DATE + 20, 80),
    ('C3-PROD-KT', item_fb, s_king, loc, CURRENT_DATE + 20, 80),
    ('C3-PROD-PK', item_fb, s_pink, loc, CURRENT_DATE + 20, 80),
    ('C3-PROD-LM', item_fb, s_lion, loc, CURRENT_DATE + 20, 80);
  PERFORM public.mp_catalog_worker('{"action":"record_item_groups","actor":"c3-worker","item_groups":[{"name":"Products"}]}'::jsonb);
  SELECT count(*) INTO active_before FROM public.mp_catalog_mappings WHERE lifecycle_state = 'active';

  -- 1. Creation declares the intended visibility it sends (default hidden), attributed to the operator.
  ec_h := pg_temp.draft('draft-c3-chestnut', item_fb, s_chest, 'Fruiting Block — Chestnut');
  ready := pg_temp.ready(ec_h);
  IF ready->'visibility'->>'intended_visibility' IS NOT NULL OR pg_temp.step(ready, 'remote_products') <> 'pending' THEN
    RAISE EXCEPTION 'A new draft has no declared visibility or remote products: %', ready;
  END IF;
  res := pg_temp.request_creation(ec_h, 'Chestnut Fruiting Block', NULL);
  vis := public.mp_catalog_visibility_state(ec_h);
  IF vis->>'intended_visibility' <> 'hidden' OR vis->>'set_by' <> 'c3-op'
     OR vis->>'set_reason' NOT LIKE 'Declared by the product creation request (new products are created hidden%'
     OR (SELECT payload->>'catalog_visibility' FROM public.mp_catalog_requests WHERE request_id = (res->>'request_id')::uuid) <> 'hidden'
     OR NOT EXISTS (SELECT 1 FROM public.mp_catalog_mapping_revisions WHERE ecommerce_id = ec_h AND action = 'set_catalog_visibility'
                    AND actor = 'c3-op') THEN
    RAISE EXCEPTION 'Default hidden intent not declared by the creation request: % %', vis, res;
  END IF;
  -- A duplicate request changes nothing.
  res := pg_temp.request_creation(ec_h, 'Chestnut Fruiting Block', NULL);
  IF NOT (res->>'duplicate')::boolean OR (public.mp_catalog_visibility_state(ec_h)->>'visibility_revision')::int <> 1 THEN
    RAISE EXCEPTION 'Duplicate creation request must not change visibility: %', res;
  END IF;

  -- 2. An explicit visible choice is declared and carried to WooCommerce.
  ec_v := pg_temp.draft('draft-c3-king', item_fb, s_king, 'Fruiting Block — King Trumpet');
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'request_creation', 'operator', 'c3-op',
    'ecommerce_id', ec_v, 'expected_revision', pg_temp.rev(ec_v),
    'product', jsonb_build_object('public_title', 'King', 'price', '15', 'category', 'Products', 'catalog_visibility', 'everywhere')),
    'Choose visible, catalog, search or hidden%');
  res := pg_temp.request_creation(ec_v, 'King Trumpet Fruiting Block', 'visible');
  IF public.mp_catalog_visibility_state(ec_v)->>'intended_visibility' <> 'visible'
     OR (SELECT payload->>'catalog_visibility' FROM public.mp_catalog_requests WHERE request_id = (res->>'request_id')::uuid) <> 'visible' THEN
    RAISE EXCEPTION 'Explicit visible intent not declared: %', public.mp_catalog_visibility_state(ec_v);
  END IF;

  -- 3. A previously declared intent wins; a different request choice is refused.
  ec_c := pg_temp.draft('draft-c3-pink', item_fb, s_pink, 'Fruiting Block — Pink Oyster');
  PERFORM public.mp_catalog_visibility(jsonb_build_object('action', 'set', 'operator', 'c3-op', 'reason', 'Catalog only',
    'ecommerce_id', ec_c, 'expected_visibility_revision', 0, 'visibility', 'catalog'));
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'request_creation', 'operator', 'c3-op',
    'ecommerce_id', ec_c, 'expected_revision', pg_temp.rev(ec_c),
    'product', jsonb_build_object('public_title', 'Pink', 'price', '15', 'category', 'Products', 'catalog_visibility', 'visible')),
    'The intended storefront visibility is already catalog%');
  res := pg_temp.request_creation(ec_c, 'Pink Oyster Fruiting Block', NULL);
  IF (SELECT payload->>'catalog_visibility' FROM public.mp_catalog_requests WHERE request_id = (res->>'request_id')::uuid) <> 'catalog'
     OR (public.mp_catalog_visibility_state(ec_c)->>'visibility_revision')::int <> 1 THEN
    RAISE EXCEPTION 'Declared intent must be carried unchanged';
  END IF;

  -- 4. Interrupted creation keeps the declared intent; reconciliation completes it.
  claim := pg_temp.claim_for(ec_h, 'pending');
  PERFORM public.mp_catalog_worker(jsonb_build_object('action', 'mark_uncertain', 'request_id', claim->>'request_id',
    'claim_token', claim->>'claim_token', 'actor', 'c3-worker', 'error', 'Woo response lost'));
  ready := pg_temp.ready(ec_h);
  IF ready->>'stage' <> 'request_uncertain' OR pg_temp.step(ready, 'remote_products') <> 'in_progress'
     OR ready->'requests'->'creation'->>'label' <> 'Product creation' OR ready->'requests'->'creation'->>'status' <> 'uncertain'
     OR ready->'visibility'->>'intended_visibility' <> 'hidden' THEN
    RAISE EXCEPTION 'Interrupted creation readiness wrong: %', ready;
  END IF;
  claim := pg_temp.claim_for(ec_h, 'reconcile');
  PERFORM pg_temp.complete_creation(claim, '5301', 'hidden');
  claim := pg_temp.claim_for(ec_v, 'pending');
  PERFORM pg_temp.complete_creation(claim, '5302', 'visible');

  -- 5. Readiness separates tracks: identity verified, visibility verified, but content,
  --    price and publication outstanding and tax only advisory. Not "all complete".
  ready := pg_temp.ready(ec_h);
  IF pg_temp.step(ready, 'identity') <> 'done' OR pg_temp.step(ready, 'visibility') <> 'done'
     OR pg_temp.step(ready, 'content') <> 'pending' OR pg_temp.step(ready, 'price') <> 'pending'
     OR pg_temp.step(ready, 'tax') <> 'advisory' OR pg_temp.step(ready, 'publication') <> 'pending'
     OR pg_temp.step(ready, 'activation') <> 'ready_with_advisories' OR pg_temp.step(ready, 'storefront') <> 'pending' THEN
    RAISE EXCEPTION 'Readiness tracks wrong after verified creation: %', ready->'workflow';
  END IF;
  IF NOT (ready->'activation'->'acknowledgement_required' @> '["tax_unverified", "woo_not_published", "erp_content_draft"]')
     OR ready->'activation'->'acknowledgement_required' ? 'visibility_undeclared'
     OR jsonb_array_length(ready->'activation'->'blocking') <> 0
     OR ready->'storefront'->>'preview_url' <> 'https://dankmushrooms.net/?post_type=product&p=5301&preview=true'
     OR ready->'storefront'->>'public_url_issue' NOT LIKE 'The WooCommerce product is draft; its public page returns "not found"%'
     OR (ready->'publication'->>'can_request')::boolean IS NOT TRUE THEN
    RAISE EXCEPTION 'Activation, storefront or publication readiness wrong: %', ready;
  END IF;

  -- 6. Link Existing with the verified identities is a no-op; changed identities still verify.
  n := pg_temp.rev(ec_v);
  res := public.mp_catalog_operator(jsonb_build_object('action', 'request_link_verification', 'operator', 'c3-op',
    'ecommerce_id', ec_v, 'expected_revision', n,
    'external_sku', (SELECT external_sku FROM public.ecommerce WHERE nocopk = ec_v), 'external_product_id', '5302',
    'erp_item_code', (SELECT erp_item_code FROM public.ecommerce WHERE nocopk = ec_v)));
  IF NOT (res->>'unchanged')::boolean OR pg_temp.rev(ec_v) <> n
     OR EXISTS (SELECT 1 FROM public.mp_catalog_requests WHERE ecommerce_id = ec_v AND request_kind = 'link_existing')
     OR NOT (pg_temp.ready(ec_v)->'identity'->>'verified')::boolean THEN
    RAISE EXCEPTION 'Unchanged link must be an idempotent no-op: %', res;
  END IF;
  ec_l := pg_temp.draft('draft-c3-lion', item_fb, s_lion, 'Fruiting Block — Lions Mane');
  res := public.mp_catalog_operator(jsonb_build_object('action', 'request_link_verification', 'operator', 'c3-op',
    'ecommerce_id', ec_l, 'expected_revision', pg_temp.rev(ec_l),
    'external_sku', 'C3-LM-EXIST', 'external_product_id', '5304', 'erp_item_code', 'ERP-C3-LM'));
  IF (res->>'unchanged')::boolean OR res->>'status' <> 'pending'
     OR pg_temp.ready(ec_l)->'requests'->'link'->>'label' <> 'Link verification' THEN
    RAISE EXCEPTION 'A new link must queue verification: %', res;
  END IF;
  -- Resubmitting while that verification is open is not treated as verified.
  res := public.mp_catalog_operator(jsonb_build_object('action', 'request_link_verification', 'operator', 'c3-op',
    'ecommerce_id', ec_l, 'expected_revision', pg_temp.rev(ec_l),
    'external_sku', 'C3-LM-EXIST', 'external_product_id', '5304', 'erp_item_code', 'ERP-C3-LM'));
  IF (res->>'unchanged')::boolean THEN RAISE EXCEPTION 'An unverified link is never a no-op: %', res; END IF;
  -- Linked products have no declared visibility; publication requires it (never inferred from Woo).
  IF pg_temp.ready(ec_l)->'publication'->'blocking' @> '[{"code":"visibility_undeclared"}]' IS NOT TRUE THEN
    RAISE EXCEPTION 'Linked product must declare visibility before publication: %', pg_temp.ready(ec_l)->'publication';
  END IF;

  -- 7. Reviewed publication: confirmation, reason, duplicates, failure, retry, interruption.
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'request_publication', 'operator', 'c3-op',
    'ecommerce_id', ec_h, 'expected_revision', pg_temp.rev(ec_h), 'reason', 'Reviewed content and price'),
    'Confirm that the canonical content%');
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'request_publication', 'operator', 'c3-op',
    'ecommerce_id', ec_h, 'expected_revision', pg_temp.rev(ec_h), 'reason', 'short', 'confirm_publication', true),
    'Enter a publication review reason%');
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'request_publication', 'operator', 'c3-op',
    'ecommerce_id', ec_h, 'expected_revision', 99, 'reason', 'Reviewed content and price', 'confirm_publication', true),
    'Stale mapping revision%');
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'request_publication', 'operator', 'c3-op',
    'ecommerce_id', ec_l, 'expected_revision', pg_temp.rev(ec_l), 'reason', 'Reviewed content and price', 'confirm_publication', true),
    'Publication is not available:%');
  res := public.mp_catalog_operator(jsonb_build_object('action', 'request_publication', 'operator', 'c3-op',
    'ecommerce_id', ec_h, 'expected_revision', pg_temp.rev(ec_h), 'reason', 'Reviewed content and price', 'confirm_publication', true));
  IF res->>'status' <> 'pending' OR (res->>'duplicate')::boolean THEN RAISE EXCEPTION 'Publication not queued: %', res; END IF;
  res := public.mp_catalog_operator(jsonb_build_object('action', 'request_publication', 'operator', 'c3-op',
    'ecommerce_id', ec_h, 'expected_revision', pg_temp.rev(ec_h), 'reason', 'Reviewed content and price', 'confirm_publication', true));
  IF NOT (res->>'duplicate')::boolean THEN RAISE EXCEPTION 'Repeated publication request must be idempotent: %', res; END IF;
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'request_editorial_check', 'operator', 'c3-op',
    'ecommerce_id', ec_h, 'expected_revision', pg_temp.rev(ec_h)), 'A Storefront publication request is already pending%');
  -- The generic creation claim never takes publication requests.
  claim := public.mp_catalog_worker('{"action":"claim_request","mode":"pending","provider":"woocommerce","site_key":"danks.store"}'::jsonb);
  IF claim->>'ecommerce_id' = ec_h::text THEN
    RAISE EXCEPTION 'Generic claim must not take publication requests';
  END IF;
  IF claim <> '{}'::jsonb THEN
    UPDATE public.mp_catalog_requests SET status = 'pending', claim_token = NULL WHERE request_id = (claim->>'request_id')::uuid;
  END IF;
  claim := pg_temp.claim_publication(ec_h, 'pending');
  IF claim->>'request_kind' <> 'publish_product' OR claim->>'intended_visibility' <> 'hidden' OR claim->>'target_product_id' <> '5301' THEN
    RAISE EXCEPTION 'Publication claim payload wrong: %', claim;
  END IF;
  PERFORM pg_temp.expect_worker_error(jsonb_build_object('action', 'complete_publication', 'request_id', claim->>'request_id',
    'claim_token', gen_random_uuid(), 'result', pg_temp.publication_result(claim, 'publish', 'hidden')), '%is not claimed by this worker');
  PERFORM pg_temp.expect_worker_error(jsonb_build_object('action', 'complete_publication', 'request_id', claim->>'request_id',
    'claim_token', claim->>'claim_token', 'result', pg_temp.publication_result(claim, 'draft', 'hidden')),
    'Publication readback does not match%');
  PERFORM pg_temp.expect_worker_error(jsonb_build_object('action', 'complete_publication', 'request_id', claim->>'request_id',
    'claim_token', claim->>'claim_token', 'result', pg_temp.publication_result(claim, 'publish', 'visible')),
    'Publication readback does not match%');
  PERFORM public.mp_catalog_worker(jsonb_build_object('action', 'fail_publication', 'request_id', claim->>'request_id',
    'claim_token', claim->>'claim_token', 'actor', 'c3-worker',
    'error', 'ERPNext canonical content is Draft; set it to Published in ERPNext, then request publication again'));
  ready := pg_temp.ready(ec_h);
  IF pg_temp.step(ready, 'publication') <> 'attention' OR ready->'requests'->'publication'->>'status' <> 'failed'
     OR ready->'requests'->'publication'->>'error' NOT LIKE 'ERPNext canonical content is Draft%'
     OR ready->'requests'->'publication'->>'label' <> 'Storefront publication' THEN
    RAISE EXCEPTION 'Failed publication not reported: %', ready->'requests';
  END IF;
  res := public.mp_catalog_operator(jsonb_build_object('action', 'request_publication', 'operator', 'c3-op',
    'ecommerce_id', ec_h, 'expected_revision', pg_temp.rev(ec_h), 'reason', 'Content published in ERPNext', 'confirm_publication', true));
  IF (res->>'attempt')::int <> 2 THEN RAISE EXCEPTION 'Retry must be attempt 2: %', res; END IF;
  claim := pg_temp.claim_publication(ec_h, 'pending');
  UPDATE public.mp_catalog_publication_requests SET claimed_at = now() - interval '1 hour'
  WHERE request_id = (claim->>'request_id')::uuid;
  res := public.mp_catalog_worker('{"action":"recover_publication","provider":"woocommerce","site_key":"danks.store","stale_minutes":15}'::jsonb);
  IF (res->>'recovered')::int <> 1 THEN RAISE EXCEPTION 'Stale publication claim not recovered: %', res; END IF;
  IF public.mp_catalog_worker('{"action":"claim_publication","mode":"pending"}'::jsonb) <> '{}'::jsonb THEN
    RAISE EXCEPTION 'An uncertain publication must only be reconciled';
  END IF;
  claim := pg_temp.claim_publication(ec_h, 'reconcile');
  IF NOT (claim->>'reconcile_only')::boolean THEN RAISE EXCEPTION 'Reconcile claim not flagged: %', claim; END IF;
  PERFORM public.mp_catalog_worker(jsonb_build_object('action', 'complete_publication', 'request_id', claim->>'request_id',
    'claim_token', claim->>'claim_token', 'actor', 'c3-worker', 'result', pg_temp.publication_result(claim, 'publish', 'hidden')));
  ready := pg_temp.ready(ec_h);
  IF pg_temp.step(ready, 'content') <> 'done' OR pg_temp.step(ready, 'price') <> 'done'
     OR pg_temp.step(ready, 'publication') <> 'done' OR pg_temp.step(ready, 'visibility') <> 'done'
     OR (ready->'storefront'->>'published')::boolean IS NOT TRUE OR ready->'storefront'->>'preview_url' IS NOT NULL
     OR ready->'storefront'->>'detail' NOT LIKE 'Not purchasable: the mapping is not active%'
     OR ready->'activation'->'acknowledgement_required' <> '["tax_unverified"]'::jsonb
     OR (SELECT woo_status FROM public.mp_catalog_mappings WHERE ecommerce_id = ec_h) <> 'publish'
     OR NOT EXISTS (SELECT 1 FROM public.mp_catalog_mapping_revisions WHERE ecommerce_id = ec_h
                    AND action = 'catalog_publication_verified' AND receipt_id = claim->>'request_id') THEN
    RAISE EXCEPTION 'Verified publication readiness wrong: %', ready;
  END IF;
  -- Publication never activates the mapping or changes the active cohort.
  IF (SELECT lifecycle_state FROM public.mp_catalog_mappings WHERE ecommerce_id = ec_h) = 'active'
     OR (SELECT count(*) FROM public.mp_catalog_mappings WHERE lifecycle_state = 'active') <> active_before THEN
    RAISE EXCEPTION 'Publication must not activate mappings';
  END IF;
  -- Published but not active: visibility verified, no purchase link yet.
  vis := public.mp_catalog_visibility_state(ec_h);
  IF vis->>'visibility_status' <> 'in_sync' OR vis->>'purchase_url' IS NOT NULL OR vis->>'remote_status' <> 'publish'
     OR vis->>'purchase_url_issue' NOT LIKE 'Activate the reviewed mapping%' THEN
    RAISE EXCEPTION 'Published inactive product must not offer a purchase link: %', vis;
  END IF;

  -- 8. Activation: blocking requirements unchanged; advisory items must be acknowledged and are recorded.
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'activate', 'operator', 'c3-op', 'reason', 'Go live',
    'ecommerce_id', ec_h, 'expected_revision', pg_temp.rev(ec_h), 'confirmed_live_impact', true),
    'Acknowledge each advisory item before activation: Tax classification is not verified%');
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'activate', 'operator', 'c3-op', 'reason', 'Go live',
    'ecommerce_id', ec_l, 'expected_revision', pg_temp.rev(ec_l), 'confirmed_live_impact', true, 'acknowledged_warnings', ack),
    'A catalog creation or link request is still open%');
  PERFORM public.mp_catalog_operator(jsonb_build_object('action', 'activate', 'operator', 'c3-op', 'reason', 'Go live',
    'ecommerce_id', ec_h, 'expected_revision', pg_temp.rev(ec_h), 'confirmed_live_impact', true,
    'acknowledged_warnings', '["tax_unverified"]'::jsonb));
  ready := pg_temp.ready(ec_h);
  IF ready->>'stage' <> 'active' OR pg_temp.step(ready, 'activation') <> 'done'
     OR jsonb_array_length(ready->'activation'->'acknowledgement_required') <> 0
     OR NOT EXISTS (SELECT 1 FROM public.mp_catalog_mapping_revisions WHERE ecommerce_id = ec_h
                    AND action = 'acknowledge_activation_advisories' AND actor = 'c3-op'
                    AND after_state->'advisory' @> '[{"code":"tax_unverified"}]') THEN
    RAISE EXCEPTION 'Acknowledged activation not recorded: %', ready;
  END IF;
  -- Stock synchronization: the mapping joins the reviewed cohort; storefront waits for verified stock.
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(public.mp_catalog_worker(
       '{"action":"active_cohort","provider":"woocommerce","site_key":"danks.store"}'::jsonb)->'active_mappings') r
     WHERE (r->>'ecommerce_id')::bigint = ec_h) THEN
    RAISE EXCEPTION 'Activated mapping must join the reviewed stock cohort';
  END IF;
  IF pg_temp.step(ready, 'storefront') <> 'pending' OR ready->'storefront'->>'detail' NOT LIKE '%no stock has been verified%' THEN
    RAISE EXCEPTION 'Storefront availability must wait for verified stock: %', ready->'storefront';
  END IF;
  UPDATE public.mp_catalog_mappings SET last_verified_stock = 3 WHERE ecommerce_id = ec_h;
  ready := pg_temp.ready(ec_h);
  IF pg_temp.step(ready, 'storefront') <> 'done' OR ready->'storefront'->>'detail' NOT LIKE 'Purchasable through the direct link only%' THEN
    RAISE EXCEPTION 'Hidden storefront availability wrong: %', ready->'storefront';
  END IF;
  -- Hidden, published and active: purchasable through the direct link only.
  vis := public.mp_catalog_visibility_state(ec_h);
  IF vis->>'purchase_url' <> 'https://dankmushrooms.net/?add-to-cart=5301&quantity=1' THEN
    RAISE EXCEPTION 'Hidden active product must have a direct purchase link: %', vis;
  END IF;

  -- 9. Visible product: ordinary listing after publication.
  PERFORM public.mp_catalog_operator(jsonb_build_object('action', 'request_publication', 'operator', 'c3-op',
    'ecommerce_id', ec_v, 'expected_revision', pg_temp.rev(ec_v), 'reason', 'Reviewed visible listing', 'confirm_publication', true));
  claim := pg_temp.claim_publication(ec_v, 'pending');
  IF claim->>'intended_visibility' <> 'visible' THEN RAISE EXCEPTION 'Visible intent not carried: %', claim; END IF;
  PERFORM public.mp_catalog_worker(jsonb_build_object('action', 'complete_publication', 'request_id', claim->>'request_id',
    'claim_token', claim->>'claim_token', 'actor', 'c3-worker', 'result', pg_temp.publication_result(claim, 'publish', 'visible')));
  IF public.mp_catalog_visibility_state(ec_v)->>'visibility_status' <> 'in_sync' THEN
    RAISE EXCEPTION 'Visible publication must verify visibility';
  END IF;

  -- 10. Read-only editorial reconciliation reports drift without publishing.
  res := public.mp_catalog_operator(jsonb_build_object('action', 'request_editorial_check', 'operator', 'c3-op',
    'ecommerce_id', ec_v, 'expected_revision', pg_temp.rev(ec_v)));
  claim := pg_temp.claim_publication(ec_v, 'pending');
  PERFORM public.mp_catalog_worker(jsonb_build_object('action', 'complete_publication', 'request_id', claim->>'request_id',
    'claim_token', claim->>'claim_token', 'actor', 'c3-worker',
    'result', pg_temp.publication_result(claim, 'publish', 'visible')
      || '{"editorial_drift_status":"drift_detected","editorial_drift_detail":"Woo title edited","woo_written":false}'));
  ready := pg_temp.ready(ec_v);
  IF pg_temp.step(ready, 'content') <> 'attention' OR ready->'requests'->'publication'->>'label' <> 'Editorial reconciliation'
     OR (SELECT editorial_drift_detail FROM public.mp_catalog_mappings WHERE ecommerce_id = ec_v) <> 'Woo title edited' THEN
    RAISE EXCEPTION 'Editorial check result wrong: %', ready;
  END IF;

  -- 11. Cancel a pending publication; claimed ones cannot be cancelled.
  PERFORM public.mp_catalog_operator(jsonb_build_object('action', 'request_editorial_check', 'operator', 'c3-op',
    'ecommerce_id', ec_v, 'expected_revision', pg_temp.rev(ec_v)));
  res := public.mp_catalog_operator(jsonb_build_object('action', 'cancel_publication', 'operator', 'c3-op',
    'ecommerce_id', ec_v, 'expected_revision', pg_temp.rev(ec_v), 'reason', 'Not needed'));
  IF res->>'status' <> 'cancelled' THEN RAISE EXCEPTION 'Cancel failed: %', res; END IF;
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'cancel_publication', 'operator', 'c3-op',
    'ecommerce_id', ec_v, 'expected_revision', pg_temp.rev(ec_v)), 'Only a publication or editorial check that is still queued%');

  -- 11b. A publication whose reconciliation stopped is surfaced and can be cancelled after review.
  PERFORM public.mp_catalog_operator(jsonb_build_object('action', 'request_editorial_check', 'operator', 'c3-op',
    'ecommerce_id', ec_v, 'expected_revision', pg_temp.rev(ec_v)));
  claim := pg_temp.claim_publication(ec_v, 'pending');
  PERFORM public.mp_catalog_worker(jsonb_build_object('action', 'mark_publication_uncertain', 'request_id', claim->>'request_id',
    'claim_token', claim->>'claim_token', 'error', 'Woo timeout'));
  FOR n IN 1..5 LOOP
    claim := pg_temp.claim_publication(ec_v, 'reconcile');
    PERFORM public.mp_catalog_worker(jsonb_build_object('action', 'mark_publication_uncertain', 'request_id', claim->>'request_id',
      'claim_token', claim->>'claim_token', 'error', 'Woo timeout'));
  END LOOP;
  IF public.mp_catalog_worker('{"action":"claim_publication","mode":"reconcile","reconcile_spacing_seconds":0}'::jsonb) <> '{}'::jsonb THEN
    RAISE EXCEPTION 'Reconciliation must stop after five attempts';
  END IF;
  ready := pg_temp.ready(ec_v);
  IF NOT (ready->'requests'->'publication'->>'needs_review')::boolean
     OR (ready->'requests'->'publication'->>'reconcile_attempts')::int <> 5 THEN
    RAISE EXCEPTION 'Stopped reconciliation not surfaced: %', ready->'requests'->'publication';
  END IF;
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'cancel_publication', 'operator', 'c3-op',
    'ecommerce_id', ec_v, 'expected_revision', pg_temp.rev(ec_v), 'reason', 'Checked Woo'), 'Only a publication or editorial check%');
  res := public.mp_catalog_operator(jsonb_build_object('action', 'cancel_publication', 'operator', 'c3-op',
    'ecommerce_id', ec_v, 'expected_revision', pg_temp.rev(ec_v), 'reason', 'Checked Woo', 'confirm_remote_reviewed', true));
  IF res->>'status' <> 'cancelled' OR (pg_temp.ready(ec_v)->'publication'->>'can_check')::boolean IS NOT TRUE THEN
    RAISE EXCEPTION 'Reviewed cancel of a stopped reconciliation failed: %', res;
  END IF;

  -- 12. Restricted roles reach only the wrappers.
  IF has_table_privilege('mp_catalog_operator', 'public.mp_catalog_publication_requests', 'SELECT')
     OR has_table_privilege('mp_catalog_worker', 'public.mp_catalog_publication_requests', 'SELECT')
     OR has_function_privilege('mp_catalog_operator', 'public.mp_catalog_operator_097(jsonb)', 'EXECUTE')
     OR has_function_privilege('mp_catalog_worker', 'public.mp_catalog_worker_097(jsonb)', 'EXECUTE')
     OR has_function_privilege('mp_catalog_operator', 'public.mp_catalog_readiness_098(bigint)', 'EXECUTE')
     OR NOT has_function_privilege('mp_catalog_operator', 'public.mp_catalog_operator(jsonb)', 'EXECUTE')
     OR NOT has_function_privilege('mp_catalog_worker', 'public.mp_catalog_worker(jsonb)', 'EXECUTE') THEN
    RAISE EXCEPTION '098 privileges wrong';
  END IF;
  RAISE NOTICE '098 catalog publication readiness regression passed';
END;
$$;

SET LOCAL ROLE mp_catalog_worker;
SELECT public.mp_catalog_worker('{"action":"claim_publication","provider":"woocommerce","site_key":"none.example"}'::jsonb) = '{}'::jsonb
       AS worker_role_claim_ok;
RESET ROLE;

ROLLBACK;
