-- Two gourmet culture variations from one family: publication, stock readback, drift and recovery (#198).
-- Synthetic lawful gourmet fixtures only. Needs migrations through 117 and the synthetic CI seed. Rolled back.
\set ON_ERROR_STOP on
BEGIN;
UPDATE public.mp_catalog_requests SET status = 'cancelled', completed_at = now() WHERE status = 'pending';
UPDATE public.mp_catalog_publication_requests SET status = 'cancelled', completed_at = now() WHERE status = 'pending';
CREATE FUNCTION pg_temp.fam(p jsonb) RETURNS jsonb LANGUAGE sql AS $$
 SELECT public.mp_product_family(p || '{"operator":"ms-op"}'::jsonb) $$;
CREATE FUNCTION pg_temp.op(p jsonb) RETURNS jsonb LANGUAGE sql AS $$
 SELECT public.mp_catalog_operator(p || '{"operator":"ms-op"}'::jsonb) $$;
CREATE FUNCTION pg_temp.wk(p jsonb) RETURNS jsonb LANGUAGE sql AS $$
 SELECT public.mp_catalog_worker(p || '{"provider":"woocommerce","site_key":"danks.store","actor":"ms-worker","reconcile_spacing_seconds":0}'::jsonb) $$;
CREATE FUNCTION pg_temp.expect(label text, got anyelement, want anyelement) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
 IF got IS DISTINCT FROM want THEN RAISE EXCEPTION '%: expected %, got %', label, want, got; END IF;
END $$;
CREATE FUNCTION pg_temp.h(t text) RETURNS text LANGUAGE sql AS $$ SELECT encode(sha256(convert_to(t, 'UTF8')), 'hex') $$;
CREATE TEMP TABLE erp_reviews(item text PRIMARY KEY, category text);
CREATE FUNCTION pg_temp.review(p_item text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('item', p_item, 'scheduled', NULL, 'current', (SELECT jsonb_build_object('review_id', md5(item || category),
    'category', category, 'label', 'Cultivation supplies', 'effective_from', '2026-12-23', 'reviewer', 'ms-op')
    FROM erp_reviews WHERE item = p_item)); $$;
CREATE FUNCTION pg_temp.erp() RETURNS integer LANGUAGE plpgsql AS $$
DECLARE x jsonb; c jsonb; n integer := 0;
BEGIN
  LOOP
    c := pg_temp.wk('{"action":"claim_classification"}');
    EXIT WHEN c = '{}'::jsonb;
    INSERT INTO erp_reviews VALUES (c->>'erp_item_code', c->>'category') ON CONFLICT (item) DO UPDATE SET category = excluded.category;
    PERFORM pg_temp.wk(jsonb_build_object('action', 'settle_classification', 'request_id', c->>'request_id', 'claim_token', c->>'claim_token',
      'status', 'completed', 'outcome', 'recorded', 'result', pg_temp.review(c->>'erp_item_code')));
    n := n + 1;
  END LOOP;
  FOR x IN SELECT * FROM jsonb_array_elements(pg_temp.wk('{"action":"classification_reads"}')->'reads') LOOP
    PERFORM pg_temp.wk(jsonb_build_object('action', 'record_classification') || x
      || jsonb_build_object('result', pg_temp.review(x->>'erp_item_code')));
    n := n + 1;
  END LOOP;
  RETURN n;
END $$;
CREATE FUNCTION pg_temp.advance() RETURNS void LANGUAGE plpgsql AS $$
DECLARE i text;
BEGIN
  FOR n IN 1..4 LOOP
    FOR i IN SELECT * FROM jsonb_array_elements_text(pg_temp.wk('{"action":"open_publish_authorizations"}')->'authorizations') LOOP
      PERFORM pg_temp.wk(jsonb_build_object('action', 'advance_publish_authorization', 'authorization_id', i));
    END LOOP;
    EXIT WHEN pg_temp.erp() = 0;
  END LOOP;
END $$;
-- Stand-ins for the RootedOps executors of a family variation (parent 7000).
CREATE FUNCTION pg_temp.create_remote(p_ec bigint, p_var text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb;
BEGIN
  c := pg_temp.wk('{"action":"claim_request"}');
  PERFORM pg_temp.expect('creation claim', (c->>'ecommerce_id')::bigint, p_ec);
  PERFORM pg_temp.wk(jsonb_build_object('action', 'complete_request', 'request_id', c->>'request_id', 'claim_token', c->>'claim_token',
    'result', jsonb_build_object('verified', true, 'erp_item_code', c->'payload'->>'erp_item_code', 'erp_content_name', c->'payload'->>'erp_item_code',
      'erp_channel_mapping_name', 'CCM-' || p_var, 'erp_public_title', c->'payload'->>'public_title', 'erp_publication_status', 'Draft',
      'sku', c->'payload'->>'sku', 'external_product_id', '7000', 'external_variation_id', p_var,
      'woo_title', c->'payload'->>'public_title', 'woo_status', 'draft', 'source_key', c->'payload'->>'source_key',
      'editorial_drift_status', 'pending_projection')));
  PERFORM public.mp_catalog_visibility_worker(jsonb_build_object('action', 'record_readback', 'provider', 'woocommerce', 'site_key', 'danks.store',
    'actor', 'ms-worker', 'source', 'product_creation', 'results', jsonb_build_array(jsonb_build_object('ecommerce_id', p_ec,
      'woo_product_id', '7000', 'woo_variation_id', p_var, 'catalog_visibility', c->'payload'->>'catalog_visibility',
      'product_type', 'variation', 'status', 'draft', 'parent_status', 'draft', 'attributes_complete', true, 'purchasable', true))));
  RETURN c;
END $$;
CREATE FUNCTION pg_temp.settle(p_ec bigint, p_kind text, p_var text, p_fields jsonb DEFAULT NULL) RETURNS void LANGUAGE plpgsql AS $$
DECLARE c jsonb; pub boolean := p_kind = 'publish_product'; st text;
BEGIN
  c := pg_temp.wk('{"action":"claim_publication"}');
  IF (c->>'ecommerce_id')::bigint IS DISTINCT FROM p_ec OR c->>'request_kind' <> p_kind THEN
    RAISE EXCEPTION 'Expected % claim for %, got %', p_kind, p_ec, c;
  END IF;
  st := CASE WHEN pub THEN 'publish' ELSE 'draft' END;
  PERFORM pg_temp.wk(jsonb_build_object('action', 'complete_publication', 'request_id', c->>'request_id', 'claim_token', c->>'claim_token',
    'result', jsonb_strip_nulls(jsonb_build_object('woo_fields', p_fields)) || jsonb_build_object('external_product_id', '7000', 'sku', c->>'sku', 'erp_publication_status', CASE WHEN pub THEN 'Published' ELSE 'Draft' END,
      'erp_public_title', 'Synthetic culture', 'erp_editorial_hash', pg_temp.h('erp-' || p_var), 'woo_title', 'Synthetic cultures',
      'woo_status', st, 'woo_editorial_hash', pg_temp.h('variation-' || p_var),
      'editorial_drift_status', CASE WHEN pub THEN 'in_sync' ELSE 'pending_projection' END, 'catalog_visibility', 'visible',
      'erp_price', '9.95', 'woo_price', '9.95', 'price_matches', true,
      'visibility_readback', jsonb_build_object('woo_product_id', '7000', 'woo_variation_id', p_var, 'catalog_visibility', 'visible',
        'product_type', 'variation', 'status', st, 'parent_status', st, 'attributes_complete', true, 'purchasable', true))));
END $$;
-- One stock publication readback, through the publisher's own narrow interface.
CREATE FUNCTION pg_temp.sync(p_ec bigint, p_qty integer, p_hash text, p_fields jsonb) RETURNS void LANGUAGE plpgsql AS $$
DECLARE snap jsonb;
BEGIN
  snap := public.mp_stock_publisher(jsonb_build_object('action', 'inventory', 'provider', 'woocommerce',
    'site_key', 'danks.store', 'ecommerce_ids', jsonb_build_array(p_ec)));
  PERFORM public.mp_stock_publisher(jsonb_build_object('action', 'confirm_stock', 'provider', 'woocommerce', 'site_key', 'danks.store',
    'revision', snap->>'revision', 'results', jsonb_build_array(jsonb_strip_nulls(jsonb_build_object('ecommerce_id', p_ec,
      'mapping_revision', (SELECT revision FROM public.mp_catalog_mappings WHERE ecommerce_id = p_ec),
      'woo_stock', p_qty, 'woo_status', 'publish', 'woo_title', 'Synthetic cultures',
      'woo_editorial_hash', p_hash, 'woo_fields', p_fields)))));
END $$;
CREATE FUNCTION pg_temp.drift(p_ec bigint) RETURNS text LANGUAGE sql AS $$
  SELECT editorial_drift_status || coalesce(' | ' || editorial_drift_detail, '') FROM public.mp_catalog_mappings WHERE ecommerce_id = p_ec $$;
CREATE FUNCTION pg_temp.fields(p_var text, p_title text DEFAULT 'title', p_variation text DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('title', pg_temp.h(p_title), 'short_description', pg_temp.h('short'), 'full_description', pg_temp.h('full'),
    'seo_title', pg_temp.h(''), 'seo_description', pg_temp.h(''),
    'variation_description', pg_temp.h(coalesce(p_variation, 'description-' || p_var))) $$;

SELECT public.mp_setting_grant_admin('ms-op', 'synthetic-test');
DO $$
DECLARE
  item bigint; s1 bigint; s2 bigint; a bigint; b bigint; base jsonb; r jsonb; v jsonb; msg text; n bigint; i integer;
BEGIN
  INSERT INTO public.items(item_id, name, category, active) VALUES ('MS-LC', 'Synthetic LC Syringe', 'lc_syringe', true) RETURNING nocopk INTO item;
  INSERT INTO public.strains(strain_id, species_strain, active) VALUES ('MS-BLUE', 'Synthetic Blue Oyster', true) RETURNING nocopk INTO s1;
  INSERT INTO public.strains(strain_id, species_strain, active) VALUES ('MS-LION', 'Synthetic Lions Mane', true) RETURNING nocopk INTO s2;
  PERFORM pg_temp.wk('{"action":"record_item_groups","item_groups":[{"name":"Cultivation supplies"}]}');
  PERFORM pg_temp.wk('{"action":"record_tax_options","options":[{"value":"cultivation_supply","label":"Cultivation supplies"}]}');
  PERFORM pg_temp.fam('{"action":"save","title":"Synthetic Gourmet Cultures","catalog_visibility":"visible","attributes":[{"label":"Strain"}]}');
  PERFORM pg_temp.fam('{"action":"approve","family_key":"synthetic-gourmet-cultures","expected_revision":"1"}');

  base := jsonb_build_object('action', 'publish_and_activate', 'visibility', 'visible', 'price', '9.95', 'approve_content', true,
    'classification', '{"category":"cultivation_supply"}'::jsonb,
    'product', '{"public_title":"Synthetic culture","category":"Cultivation supplies","full_description":"Strain text"}'::jsonb,
    'specification', jsonb_build_object('item_id', item, 'strain_id', s1, 'status', ''),
    'family', '{"family_key":"synthetic-gourmet-cultures","values":{}}'::jsonb, 'request_key', 'ms-a');

  -- 1. A refused variation leaves no draft and no membership.
  BEGIN
    PERFORM pg_temp.op(base || '{"price":"0"}');
    RAISE EXCEPTION 'Accepted a zero price';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE 'A positive price%' THEN RAISE; END IF;
  END;
  PERFORM pg_temp.expect('no draft left', (SELECT count(*) FROM public.ecommerce WHERE item_id = item), 0::bigint);
  -- Membership still needs its own permission.
  BEGIN
    PERFORM public.mp_catalog_operator(base || '{"operator":"ms-nobody"}');
    RAISE EXCEPTION 'Added a variation without permission';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE 'Only an administrator%' THEN RAISE; END IF;
  END;

  -- 2. One submission: draft, membership, creation as a variation, publication and activation.
  r := pg_temp.op(base);
  a := (r->>'ecommerce_id')::bigint;
  PERFORM pg_temp.expect('member', public.mp_product_family_member(a), true);
  PERFORM pg_temp.expect('repeat', (pg_temp.op(base)->>'duplicate')::boolean, true);
  r := pg_temp.create_remote(a, '7001');
  PERFORM pg_temp.expect('type', r->'payload'->>'product_type', 'variation');
  PERFORM pg_temp.advance();
  PERFORM pg_temp.settle(a, 'editorial_check', '7001');
  PERFORM pg_temp.advance();
  PERFORM pg_temp.settle(a, 'publish_product', '7001');
  PERFORM pg_temp.advance();
  PERFORM pg_temp.expect('active', (SELECT lifecycle_state FROM public.mp_catalog_mappings WHERE ecommerce_id = a), 'active');
  PERFORM pg_temp.expect('verified', pg_temp.drift(a), 'in_sync');

  -- 3. What production saw: a readback hashing another object. The verification says so, without a field.
  PERFORM pg_temp.sync(a, 0, pg_temp.h('parent-object'), NULL);
  PERFORM pg_temp.expect('wrong object', pg_temp.drift(a), 'drift_detected');
  PERFORM pg_temp.advance();
  SELECT message INTO msg FROM public.mp_catalog_publish_authorizations WHERE ecommerce_id = a ORDER BY seq DESC LIMIT 1;
  IF msg NOT LIKE 'The product was published, but the check afterwards did not hold: content check:%' THEN
    RAISE EXCEPTION 'Unclear message: %', msg;
  END IF;
  -- The corrected publisher hashes the variation. No state is set by hand.
  PERFORM pg_temp.sync(a, 0, pg_temp.h('variation-7001'), pg_temp.fields('7001'));
  PERFORM pg_temp.expect('recovered', pg_temp.drift(a), 'in_sync');
  v := pg_temp.op(jsonb_build_object('action', 'readiness', 'ecommerce_id', a));
  PERFORM pg_temp.expect('superseded', v->'publish'->'authorization'->>'state', 'superseded');
  IF v->'storefront'->>'detail' NOT LIKE 'Out of stock: WooCommerce confirmed zero stock%'
     OR v->'publish'->'availability'->>'detail' NOT LIKE 'Out of stock:%' THEN
    RAISE EXCEPTION 'Zero stock reads as unverified: %', v->'storefront';
  END IF;

  -- 4. Stock-only synchronization never creates drift.
  PERFORM pg_temp.sync(a, 0, pg_temp.h('variation-7001'), pg_temp.fields('7001'));
  PERFORM pg_temp.expect('stock only', pg_temp.drift(a), 'in_sync');

  -- 5. The second strain reuses the family: one parent, two variations, separate identities.
  -- A retired Ecwid listing of the same strain still owns its inventory pool.
  INSERT INTO public.ecommerce(name, item_id, strain_id, status, provider, site_key, external_sku, sync_enabled,
                               is_primary_public_listing)
  VALUES ('Retired Ecwid lions mane', item, s2, '', 'ecwid', 'dank_mushrooms', 'MS-OLD-ECWID', true, true)
  RETURNING nocopk INTO n;
  r := pg_temp.op(base || jsonb_build_object('request_key', 'ms-b', 'specification',
         jsonb_build_object('item_id', item, 'strain_id', s2, 'status', '')));
  b := (r->>'ecommerce_id')::bigint;
  PERFORM pg_temp.create_remote(b, '7002');
  PERFORM pg_temp.advance();
  PERFORM pg_temp.settle(b, 'editorial_check', '7002');
  PERFORM pg_temp.advance();
  PERFORM pg_temp.settle(b, 'publish_product', '7002', pg_temp.fields('7002'));
  PERFORM pg_temp.advance();
  PERFORM pg_temp.expect('pool handed over', (SELECT string_agg(ecommerce_id::text, ',' ORDER BY ecommerce_id)
                           FROM public.mp_inventory_specs() WHERE ecommerce_id IN (n, b) AND is_owner), b::text);
  PERFORM pg_temp.expect('receipt', (SELECT count(*) FROM public.mp_commerce_pool_owner_changes WHERE new_owner = b), 1::bigint);
  PERFORM pg_temp.expect('history kept', (SELECT external_sku FROM public.ecommerce WHERE nocopk = n), 'MS-OLD-ECWID');
  PERFORM public.mp_commerce_restore_inventory_owner((SELECT token FROM public.mp_commerce_pool_owner_changes WHERE new_owner = b));
  PERFORM pg_temp.expect('reversible', (SELECT is_owner FROM public.mp_inventory_specs() WHERE ecommerce_id = n), true);
  PERFORM public.mp_commerce_select_woo_inventory_owner(b, n);
  PERFORM pg_temp.expect('parents', (SELECT count(DISTINCT external_product_id) FROM public.ecommerce WHERE nocopk IN (a, b)), 1::bigint);
  PERFORM pg_temp.expect('variations', (SELECT count(DISTINCT external_variation_id) FROM public.ecommerce WHERE nocopk IN (a, b)), 2::bigint);
  PERFORM pg_temp.expect('skus', (SELECT count(DISTINCT external_sku) FROM public.ecommerce WHERE nocopk IN (a, b)), 2::bigint);
  PERFORM pg_temp.expect('items', (SELECT count(DISTINCT erp_item_code) FROM public.ecommerce WHERE nocopk IN (a, b)), 2::bigint);
  -- The verification itself recorded the baseline: an edit before the first stock run is not accepted.
  PERFORM pg_temp.sync(b, 3, pg_temp.h('variation-7002'), pg_temp.fields('7002', 'edited before any stock run'));
  PERFORM pg_temp.expect('early edit', pg_temp.drift(b), 'drift_detected | WooCommerce changed since it was last verified: parent title');
  PERFORM pg_temp.sync(b, 3, pg_temp.h('variation-7002'), pg_temp.fields('7002'));
  PERFORM pg_temp.expect('second in sync', pg_temp.drift(b), 'in_sync');
  -- The first variation keeps its own description hash and takes the parent hashes its sibling just verified.
  PERFORM pg_temp.sync(a, 0, pg_temp.h('variation-7001'), pg_temp.fields('7001'));
  PERFORM pg_temp.expect('stock is separate', (SELECT string_agg(last_verified_stock::text, ',' ORDER BY ecommerce_id)
                                               FROM public.mp_catalog_mappings WHERE ecommerce_id IN (a, b)), '0,3');

  -- 6. Genuine edits are still found, named, and clear themselves when WooCommerce matches again.
  PERFORM pg_temp.sync(a, 0, pg_temp.h('variation-7001'), pg_temp.fields('7001', 'edited title'));
  PERFORM pg_temp.expect('parent edit', pg_temp.drift(a), 'drift_detected | WooCommerce changed since it was last verified: parent title');
  PERFORM pg_temp.sync(a, 0, pg_temp.h('variation-7001'), pg_temp.fields('7001', 'edited title'));
  PERFORM pg_temp.expect('edit persists', pg_temp.drift(a), 'drift_detected | WooCommerce changed since it was last verified: parent title');
  PERFORM pg_temp.sync(a, 0, pg_temp.h('variation-7001'), pg_temp.fields('7001'));
  PERFORM pg_temp.expect('parent reverted', pg_temp.drift(a), 'in_sync');
  PERFORM pg_temp.sync(a, 0, pg_temp.h('edited'), pg_temp.fields('7001', 'title', 'edited'));
  PERFORM pg_temp.expect('variation edit', pg_temp.drift(a), 'drift_detected | WooCommerce changed since it was last verified: variation description');
  PERFORM pg_temp.sync(a, 0, pg_temp.h('variation-7001'), pg_temp.fields('7001'));
  PERFORM pg_temp.expect('variation reverted', pg_temp.drift(a), 'in_sync');

  -- 7. The page gets its channels from the setting and sees publication requests.
  v := pg_temp.op('{"action":"list"}');
  PERFORM pg_temp.expect('channels', v->'active_channels'->0->>'provider', 'woocommerce');
  IF NOT v->'publication_requests' @> '[{"request_kind":"publish_product","status":"completed"}]' THEN
    RAISE EXCEPTION 'Publication requests missing';
  END IF;
END $$;
ROLLBACK;
