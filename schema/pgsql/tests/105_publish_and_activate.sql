-- One authorization publishes and activates a product. Synthetic lawful gourmet fixtures only. Needs 074..105.
\set ON_ERROR_STOP on
BEGIN;
CREATE FUNCTION pg_temp.op(p jsonb) RETURNS jsonb LANGUAGE sql AS $$
  SELECT public.mp_catalog_operator(p || '{"operator":"pub-op"}'::jsonb); $$;
CREATE FUNCTION pg_temp.wk(p jsonb) RETURNS jsonb LANGUAGE sql AS $$
  SELECT public.mp_catalog_worker(p || '{"provider":"woocommerce","site_key":"danks.store","actor":"pub-worker","reconcile_spacing_seconds":0}'::jsonb); $$;
CREATE FUNCTION pg_temp.rev(p_ec bigint) RETURNS bigint LANGUAGE sql AS $$
  SELECT revision FROM public.mp_catalog_mappings WHERE ecommerce_id = p_ec; $$;
CREATE FUNCTION pg_temp.view(p_ec bigint) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.op(jsonb_build_object('action', 'readiness', 'ecommerce_id', p_ec))->'publish'; $$;
CREATE FUNCTION pg_temp.step(p_ec bigint, k text) RETURNS text LANGUAGE sql AS $$
  SELECT s->>'state' FROM jsonb_array_elements(pg_temp.view(p_ec)->'steps') s WHERE s->>'key' = k; $$;
CREATE FUNCTION pg_temp.fails(p jsonb, pattern text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  BEGIN PERFORM pg_temp.op(p);
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE pattern THEN RAISE EXCEPTION 'Expected "%", got "%"', pattern, SQLERRM; END IF;
    RETURN;
  END;
  RAISE EXCEPTION 'Not refused: %', pattern;
END $$;
-- Stand-in for ERPNext's classification reviews and the RootedOps executor that reads and records them.
CREATE TEMP TABLE erp_reviews(item text PRIMARY KEY, category text, down boolean NOT NULL DEFAULT false);
CREATE FUNCTION pg_temp.review(p_item text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('item', p_item, 'scheduled', NULL, 'current', (SELECT jsonb_build_object('review_id', md5(item || category), 'category', category,
    'label', initcap(replace(category, '_', ' ')), 'effective_from', '2026-12-23', 'reviewer', 'pub-op') FROM erp_reviews WHERE item = p_item AND category IS NOT NULL)); $$;
CREATE FUNCTION pg_temp.erp() RETURNS integer LANGUAGE plpgsql AS $$
DECLARE x jsonb; c jsonb; n integer := 0;
BEGIN
  LOOP
    c := pg_temp.wk('{"action":"claim_classification"}');
    EXIT WHEN c = '{}'::jsonb;
    INSERT INTO erp_reviews(item, category) VALUES (c->>'erp_item_code', c->>'category') ON CONFLICT (item) DO UPDATE SET category = excluded.category;
    PERFORM pg_temp.wk(jsonb_build_object('action', 'settle_classification', 'request_id', c->>'request_id', 'claim_token', c->>'claim_token',
      'status', 'completed', 'outcome', 'recorded', 'result', pg_temp.review(c->>'erp_item_code')));
    n := n + 1;
  END LOOP;
  FOR x IN SELECT * FROM jsonb_array_elements(pg_temp.wk('{"action":"classification_reads"}')->'reads') LOOP
    PERFORM pg_temp.wk(jsonb_build_object('action', 'record_classification') || x || CASE WHEN EXISTS (SELECT FROM erp_reviews WHERE item = x->>'erp_item_code' AND down)
      THEN '{"error":"HTTP 503"}' ELSE jsonb_build_object('result', pg_temp.review(x->>'erp_item_code')) END);
    n := n + 1;
  END LOOP;
  RETURN n;
END $$;
-- The automatic run's part: continue every open authorization, with the classification work it queues.
CREATE FUNCTION pg_temp.advance(p_ec bigint) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE r jsonb;
BEGIN
  FOR i IN 1..4 LOOP r := coalesce(pg_temp.advance_once(p_ec), r); EXIT WHEN pg_temp.erp() = 0; END LOOP;
  RETURN r;
END $$;
CREATE FUNCTION pg_temp.advance_once(p_ec bigint) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE i text; r jsonb; out jsonb;
BEGIN
  FOR i IN SELECT * FROM jsonb_array_elements_text(pg_temp.wk('{"action":"open_publish_authorizations"}')->'authorizations') LOOP
    r := pg_temp.wk(jsonb_build_object('action', 'advance_publish_authorization', 'authorization_id', i));
    IF (r->>'ecommerce_id')::bigint = p_ec THEN out := r; END IF;
  END LOOP;
  RETURN out;
END $$;
CREATE FUNCTION pg_temp.expect(r jsonb, st text, stg text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF r->>'state' IS DISTINCT FROM st OR r->>'stage' IS DISTINCT FROM stg THEN RAISE EXCEPTION 'Expected %/%, got %', st, stg, r; END IF;
END $$;
-- Stand-ins for the RootedOps executors: creation, editorial check and publication.
CREATE FUNCTION pg_temp.create_remote(p_ec bigint, p_woo text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb;
BEGIN
  c := pg_temp.wk('{"action":"claim_request"}');
  IF (c->>'ecommerce_id')::bigint IS DISTINCT FROM p_ec THEN RAISE EXCEPTION 'Creation claim %', c; END IF;
  PERFORM pg_temp.wk(jsonb_build_object('action', 'complete_request', 'request_id', c->>'request_id', 'claim_token', c->>'claim_token',
    'result', jsonb_build_object('verified', true, 'erp_item_code', c->'payload'->>'erp_item_code', 'erp_content_name', c->'payload'->>'erp_item_code',
      'erp_channel_mapping_name', 'CCM-' || p_woo, 'erp_public_title', c->'payload'->>'public_title', 'erp_publication_status', 'Draft',
      'erp_editorial_hash', 'hash-' || p_woo, 'sku', c->'payload'->>'sku', 'external_product_id', p_woo, 'woo_title', c->'payload'->>'public_title',
      'woo_status', 'draft', 'source_key', c->'payload'->>'source_key', 'editorial_drift_status', 'pending_projection')));
  PERFORM public.mp_catalog_visibility_worker(jsonb_build_object('action', 'record_readback', 'provider', 'woocommerce', 'site_key', 'danks.store',
    'actor', 'pub-worker', 'source', 'product_creation', 'results', jsonb_build_array(jsonb_build_object('ecommerce_id', p_ec, 'woo_product_id', p_woo,
      'catalog_visibility', c->'payload'->>'catalog_visibility', 'product_type', 'simple', 'status', 'draft', 'purchasable', true))));
  RETURN c;
END $$;
CREATE FUNCTION pg_temp.settle(p_ec bigint, p_kind text, p_content text, p_hash text, p_price text, p_woo_price text, p_error text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb; pub boolean := p_kind = 'publish_product'; vis text;
BEGIN
  c := pg_temp.wk('{"action":"claim_publication"}');
  IF (c->>'ecommerce_id')::bigint IS DISTINCT FROM p_ec OR c->>'request_kind' <> p_kind THEN RAISE EXCEPTION 'Expected % claim for %, got %', p_kind, p_ec, c; END IF;
  IF p_error IS NOT NULL THEN
    PERFORM pg_temp.wk(jsonb_build_object('action', 'fail_publication', 'request_id', c->>'request_id', 'claim_token', c->>'claim_token', 'error', p_error));
    RETURN c;
  END IF;
  SELECT CASE WHEN pub THEN intended_visibility ELSE coalesce(remote_visibility, 'visible') END INTO vis FROM public.mp_catalog_visibility WHERE ecommerce_id = p_ec;
  PERFORM pg_temp.wk(jsonb_build_object('action', 'complete_publication', 'request_id', c->>'request_id', 'claim_token', c->>'claim_token',
    'result', jsonb_build_object('external_product_id', c->>'target_product_id', 'sku', c->>'sku', 'erp_publication_status', p_content,
      'erp_public_title', 'Synthetic product', 'erp_editorial_hash', p_hash, 'woo_title', 'Synthetic product', 'woo_status', CASE WHEN pub THEN 'publish' ELSE 'draft' END,
      'editorial_drift_status', CASE WHEN pub THEN 'in_sync' ELSE 'pending_projection' END, 'catalog_visibility', vis,
      'erp_price', p_price, 'woo_price', p_woo_price, 'price_matches', p_price = p_woo_price,
      'visibility_readback', jsonb_build_object('woo_product_id', c->>'target_product_id', 'catalog_visibility', vis, 'product_type', 'simple',
        'status', CASE WHEN pub THEN 'publish' ELSE 'draft' END, 'purchasable', true))));
  RETURN c;
END $$;
CREATE FUNCTION pg_temp.stock(p_ec bigint, n integer) RETURNS void LANGUAGE sql AS $$
  UPDATE public.mp_catalog_mappings SET last_verified_stock = n, last_synced_at = clock_timestamp() WHERE ecommerce_id = p_ec; $$;

DO $$
DECLARE
  loc bigint; item_fb bigint; item_kit bigint; s bigint[] := '{}'; sid bigint;
  ec bigint; ec2 bigint; ec3 bigint; ec4 bigint; r jsonb; r2 jsonb; v jsonb; c jsonb; base jsonb; prod jsonb; n bigint; active_before bigint;
BEGIN
  INSERT INTO public.locations(name, active, type) VALUES ('C6 Cooler', true, 'Storage') RETURNING nocopk INTO loc;
  INSERT INTO public.items(item_id, name, category, active, default_unit_size) VALUES ('C6-FB', 'Synthetic Fruiting Block 5 lb', 'fruiting_block', true, '5 lb') RETURNING nocopk INTO item_fb;
  INSERT INTO public.items(item_id, name, category, active, default_unit_size) VALUES ('C6-KIT', 'Synthetic Ready-to-Grow Kit 5 lb', 'grow_kit', true, '5 lb') RETURNING nocopk INTO item_kit;
  FOR n IN 1..4 LOOP
    INSERT INTO public.strains(strain_id, species_strain, active) VALUES ('C6-S' || n, 'Synthetic Oyster ' || n, true) RETURNING nocopk INTO sid;
    s := s || sid;
    INSERT INTO public.products(product_id, item_id, strain_id, storage_location_id, use_by, net_weight_oz)
    VALUES ('C6-P' || n, CASE WHEN n = 2 THEN item_kit ELSE item_fb END, sid, loc, CURRENT_DATE + 20, 80);
  END LOOP;
  PERFORM pg_temp.wk('{"action":"record_item_groups","item_groups":[{"name":"Products"}]}');
  -- The choices come from ERPNext; before that the page has none and nothing can be chosen.
  IF (pg_temp.op('{"action":"tax_options"}')->>'available')::boolean THEN RAISE EXCEPTION 'Options before the first read'; END IF;
  PERFORM pg_temp.wk('{"action":"record_tax_options","options":[{"value":"culinary_food","label":"Culinary food"},{"value":"cultivation_supply","label":"Cultivation supplies"}]}');
  SELECT count(*) INTO active_before FROM public.mp_catalog_mappings WHERE lifecycle_state = 'active';
  prod := '{"public_title":"Synthetic product","category":"Products","short_description":"Short","full_description":"Long text"}';
  base := jsonb_build_object('action', 'publish_and_activate', 'visibility', 'hidden', 'price', '15.00', 'approve_content', true, 'product', prod,
    'specification', jsonb_build_object('item_id', item_fb, 'strain_id', s[1], 'status', ''));

  -- 1. Incomplete submissions change nothing.
  PERFORM pg_temp.fails(base || '{"visibility":""}', 'Choose visible%');
  PERFORM pg_temp.fails(base || '{"price":"0"}', 'A positive price%');
  PERFORM pg_temp.fails(base || '{"price":"15.001"}', 'A positive price%');
  PERFORM pg_temp.fails(base - 'approve_content', 'Approve the title and descriptions%');
  PERFORM pg_temp.fails(base - 'specification', 'Choose the inventory to sell');
  PERFORM pg_temp.fails(base || '{"product":{"public_title":"X"}}', 'Enter the title and the ERPNext Item Group%');
  PERFORM pg_temp.fails(base || '{"product":{"public_title":"X","category":"Not a group"}}', 'ERPNext Item Group Not a group is not one of%');
  IF EXISTS (SELECT 1 FROM public.ecommerce WHERE item_id = item_fb) THEN RAISE EXCEPTION 'A refused submission left a draft'; END IF;

  PERFORM pg_temp.fails(base || '{"classification":{"category":"made_up"}}', 'Choose a classification that ERPNext offers%');
  IF EXISTS (SELECT 1 FROM public.ecommerce WHERE item_id = item_fb) THEN RAISE EXCEPTION 'A refused classification left a draft'; END IF;

  -- 2. New hidden product: draft, creation, check, publication and activation from one authorization.
  r := pg_temp.op(base || '{"request_key":"k1","classification":{"category":"cultivation_supply"}}');
  ec := (r->>'ecommerce_id')::bigint;
  PERFORM pg_temp.expect(r, 'processing', 'products');
  IF (r->>'duplicate')::boolean OR pg_temp.view(ec)->'authorization'->>'open' <> 'true'
     OR NOT pg_temp.op(jsonb_build_object('action', 'readiness', 'ecommerce_id', ec))->'outstanding_requests' ? 'publish_and_activate' THEN RAISE EXCEPTION 'Submission %', r; END IF;
  -- Duplicate submissions, with and without the same key.
  r2 := pg_temp.op(base || '{"request_key":"k1","classification":{"category":"cultivation_supply"}}');
  IF NOT (r2->>'duplicate')::boolean OR r2->>'authorization_id' <> r->>'authorization_id' THEN RAISE EXCEPTION 'Duplicate key %', r2; END IF;
  PERFORM pg_temp.fails(base || '{"request_key":"k1","price":"16.00"}', 'This submission was already used with different inputs%');
  PERFORM pg_temp.fails(base || '{"price":"16.00"}', 'Publication of mapping % is already in progress with other inputs%');
  IF (SELECT count(*) FROM public.ecommerce WHERE item_id = item_fb) <> 1
     OR (SELECT count(*) FROM public.mp_catalog_requests WHERE ecommerce_id = ec) <> 1 THEN RAISE EXCEPTION 'Duplicate work'; END IF;
  PERFORM pg_temp.expect(pg_temp.advance(ec), 'processing', 'products');
  c := pg_temp.create_remote(ec, '9101');
  IF c->'payload'->>'catalog_visibility' <> 'hidden' OR c->'payload'->>'price' <> '15.00' OR c->'payload'->>'full_description' <> 'Long text'
     OR c->>'requested_by' <> 'pub-op' OR c->>'reason' NOT LIKE 'Publish & Activate %' THEN RAISE EXCEPTION 'Creation %', c; END IF;
  PERFORM pg_temp.expect(pg_temp.advance(ec), 'processing', 'content');
  PERFORM pg_temp.settle(ec, 'editorial_check', 'Draft', 'hash-9101', '15.00', '15.00');
  PERFORM pg_temp.expect(pg_temp.advance(ec), 'processing', 'publication');
  c := pg_temp.settle(ec, 'publish_product', 'Published', 'hash-9101', '15.00', '15.00');
  IF c->>'approved_price' <> '15.00' OR c->'approved_content'->'fields'->>'full_description' <> 'Long text' OR c->>'intended_visibility' <> 'hidden' THEN RAISE EXCEPTION 'Approval not passed %', c; END IF;
  r := pg_temp.advance(ec);
  PERFORM pg_temp.expect(r, 'waiting', 'storefront');
  IF r->>'message' NOT LIKE 'Published and active. Waiting for stock%' OR pg_temp.step(ec, 'activation') <> 'done' OR pg_temp.step(ec, 'storefront') <> 'waiting'
     OR NOT EXISTS (SELECT 1 FROM public.mp_catalog_mapping_revisions WHERE ecommerce_id = ec AND action = 'acknowledge_activation_advisories' AND actor = 'pub-op') THEN RAISE EXCEPTION 'Activation %', r; END IF;
  PERFORM pg_temp.stock(ec, 1);
  r := pg_temp.advance(ec);
  PERFORM pg_temp.expect(r, 'completed', 'storefront');
  v := pg_temp.view(ec);
  IF r->>'outcome' <> 'available' OR r->>'message' NOT LIKE '%direct link only%' OR NOT (v->'availability'->>'available')::boolean
     OR EXISTS (SELECT 1 FROM jsonb_array_elements(v->'steps') x WHERE x->>'state' <> 'done') OR NOT (v->'commercial'->>'ready')::boolean THEN RAISE EXCEPTION 'Completion % %', r, v; END IF;
  -- Submitting again for the finished product repeats no write: one read-only check, then done.
  r := pg_temp.op(jsonb_build_object('action', 'publish_and_activate', 'ecommerce_id', ec, 'expected_revision', pg_temp.rev(ec), 'visibility', 'hidden', 'price', '15.00'));
  PERFORM pg_temp.expect(r, 'processing', 'content');
  c := pg_temp.wk('{"action":"claim_publication"}');
  PERFORM pg_temp.wk(jsonb_build_object('action', 'complete_publication', 'request_id', c->>'request_id', 'claim_token', c->>'claim_token', 'result',
    (SELECT result FROM public.mp_catalog_publication_requests WHERE ecommerce_id = ec AND request_kind = 'publish_product')));
  PERFORM pg_temp.expect(pg_temp.advance(ec), 'completed', 'storefront');
  IF (SELECT count(*) FROM public.mp_catalog_publication_requests WHERE ecommerce_id = ec AND request_kind = 'publish_product') <> 1
     OR (SELECT count(*) FROM public.mp_catalog_requests WHERE ecommerce_id = ec) <> 1 THEN RAISE EXCEPTION 'Successful writes were repeated'; END IF;

  -- 3. Visible kit (same rules as a fruiting block). Undecided compliance and changed content stop before publication.
  base := base || jsonb_build_object('visibility', 'visible', 'specification', jsonb_build_object('item_id', item_kit, 'strain_id', s[2], 'status', ''));
  r := pg_temp.op(base || '{"price":"20"}');
  ec2 := (r->>'ecommerce_id')::bigint;
  PERFORM pg_temp.create_remote(ec2, '9102');
  PERFORM pg_temp.advance(ec2);
  PERFORM pg_temp.settle(ec2, 'editorial_check', 'Draft', 'hash-9102', '20.00', '20.00');
  r := pg_temp.advance(ec2);
  PERFORM pg_temp.expect(r, 'needs_decision', 'compliance');
  IF r->'decisions'->0->>'code' <> 'classification_unclassified' OR EXISTS (SELECT 1 FROM public.mp_catalog_publication_requests WHERE ecommerce_id = ec2 AND request_kind = 'publish_product')
     OR pg_temp.step(ec2, 'compliance') <> 'attention' OR (pg_temp.view(ec2)->'commercial'->>'ready')::boolean
     OR NOT (pg_temp.view(ec2)->'technical'->>'ready')::boolean THEN RAISE EXCEPTION 'Compliance stop % %', r, pg_temp.view(ec2); END IF;
  -- Continue with the decision and the reviewed content; the product is reused.
  r2 := jsonb_build_object('action', 'publish_and_activate', 'ecommerce_id', ec2, 'expected_revision', pg_temp.rev(ec2), 'visibility', 'visible', 'price', '20.00',
    'approve_content', true, 'classification', '{"category":"culinary_food"}'::jsonb);
  PERFORM pg_temp.fails(r2 || '{"content_hash":"other"}', 'The ERPNext content changed since this page loaded it%');
  PERFORM pg_temp.fails(r2 || '{"content_hash":"hash-9102","expected_revision":999}', 'Stale mapping revision%');
  PERFORM pg_temp.expect(pg_temp.op(r2 || '{"content_hash":"hash-9102"}'), 'processing', 'content');
  PERFORM pg_temp.settle(ec2, 'editorial_check', 'Draft', 'hash-edited', '20.00', '20.00');
  r := pg_temp.advance(ec2);
  PERFORM pg_temp.expect(r, 'needs_decision', 'content');
  IF r->>'message' NOT LIKE '%changed after it was approved%' THEN RAISE EXCEPTION 'Content binding %', r; END IF;
  -- 4. A definite failure of one stage: continue from that stage only.
  PERFORM pg_temp.op(r2 || jsonb_build_object('content_hash', 'hash-edited', 'expected_revision', pg_temp.rev(ec2)));
  PERFORM pg_temp.settle(ec2, 'editorial_check', 'Draft', 'hash-edited', '20.00', '20.00');
  PERFORM pg_temp.advance(ec2);
  PERFORM pg_temp.settle(ec2, 'publish_product', NULL, NULL, NULL, NULL, 'WooCommerce refused the publication (HTTP 400)');
  r := pg_temp.advance(ec2);
  PERFORM pg_temp.expect(r, 'failed', 'publication');
  IF r->>'message' NOT LIKE '%HTTP 400%' OR pg_temp.step(ec2, 'publication') <> 'attention' OR pg_temp.step(ec2, 'products') <> 'done' THEN RAISE EXCEPTION 'Failure %', r; END IF;
  PERFORM pg_temp.op(r2 || jsonb_build_object('content_hash', 'hash-edited', 'expected_revision', pg_temp.rev(ec2)));
  PERFORM pg_temp.settle(ec2, 'editorial_check', 'Draft', 'hash-edited', '20.00', '20.00');
  PERFORM pg_temp.advance(ec2);
  PERFORM pg_temp.settle(ec2, 'publish_product', 'Published', 'hash-edited', '20.00', '20.00');
  PERFORM pg_temp.expect(pg_temp.advance(ec2), 'waiting', 'storefront');
  -- Active without stock is reported as such, not as available.
  PERFORM pg_temp.stock(ec2, 0);
  r := pg_temp.advance(ec2);
  IF r->>'state' <> 'completed' OR r->>'outcome' <> 'active_no_stock' OR (pg_temp.view(ec2)->'availability'->>'available')::boolean
     OR (SELECT count(*) FROM public.mp_catalog_requests WHERE ecommerce_id = ec2) <> 1 THEN RAISE EXCEPTION 'No stock %', r; END IF;

  -- 5. An existing draft of the same specification is used; creation fails, then continues with the reserved SKU.
  ec3 := (pg_temp.op(jsonb_build_object('action', 'create_draft', 'item_id', item_fb, 'strain_id', s[3], 'status', '', 'name', 'Draft',
    'provider', 'woocommerce', 'site_key', 'danks.store'))->>'ecommerce_id')::bigint;
  base := base || jsonb_build_object('classification', '{"category":"cultivation_supply"}'::jsonb, 'specification', jsonb_build_object('item_id', item_fb, 'strain_id', s[3], 'status', ''));
  r := pg_temp.op(base);
  IF NOT (r->>'reused_draft')::boolean OR (r->>'ecommerce_id')::bigint <> ec3 THEN RAISE EXCEPTION 'Draft not reused %', r; END IF;
  c := pg_temp.wk('{"action":"claim_request"}');
  PERFORM pg_temp.wk(jsonb_build_object('action', 'fail_request', 'request_id', c->>'request_id', 'claim_token', c->>'claim_token', 'error', 'ERPNext refused (HTTP 417)'));
  PERFORM pg_temp.expect(pg_temp.advance(ec3), 'failed', 'products');
  r := pg_temp.op((base - 'specification') || jsonb_build_object('ecommerce_id', ec3, 'expected_revision', pg_temp.rev(ec3)));
  PERFORM pg_temp.expect(r, 'processing', 'products');
  r2 := pg_temp.create_remote(ec3, '9103');
  IF r2->'payload'->>'sku' <> c->'payload'->>'sku' OR r2->'payload'->>'source_key' <> c->'payload'->>'source_key' THEN RAISE EXCEPTION 'Identity not reused'; END IF;
  -- 6. A price that differs from the approved one, and one that differs between the systems, stop for correction.
  PERFORM pg_temp.advance(ec3);
  PERFORM pg_temp.settle(ec3, 'editorial_check', 'Published', 'hash-9103', '17.00', '17.00');
  r := pg_temp.advance(ec3);
  IF r->>'state' <> 'needs_decision' OR r->'decisions'->0->>'code' <> 'price_approval' THEN RAISE EXCEPTION 'Price %', r; END IF;
  base := jsonb_build_object('action', 'publish_and_activate', 'ecommerce_id', ec3, 'visibility', 'visible', 'price', '17.00', 'classification', '{"category":"cultivation_supply"}'::jsonb);
  PERFORM pg_temp.op(base || jsonb_build_object('expected_revision', pg_temp.rev(ec3)));
  PERFORM pg_temp.settle(ec3, 'editorial_check', 'Published', 'hash-9103', '17.00', '16.00');
  r := pg_temp.advance(ec3);
  IF r->>'state' <> 'needs_decision' OR r->'decisions'->0->>'code' <> 'price_mismatch' THEN RAISE EXCEPTION 'Mismatch %', r; END IF;
  -- 7. Cancel withdraws only queued work. A linked draft is then published with a changed visibility and no visibility request.
  r := pg_temp.op(base || jsonb_build_object('expected_revision', pg_temp.rev(ec3), 'visibility', 'hidden'));
  r := pg_temp.op(jsonb_build_object('action', 'cancel_publish_and_activate', 'ecommerce_id', ec3, 'note', 'Later'));
  IF r->>'state' <> 'cancelled' OR EXISTS (SELECT 1 FROM public.mp_catalog_publication_requests WHERE ecommerce_id = ec3 AND status = 'pending') THEN RAISE EXCEPTION 'Cancel %', r; END IF;
  PERFORM pg_temp.fails(jsonb_build_object('action', 'cancel_publish_and_activate', 'ecommerce_id', ec3), 'No publication is in progress%');
  PERFORM pg_temp.op(base || jsonb_build_object('expected_revision', pg_temp.rev(ec3), 'visibility', 'hidden'));
  PERFORM pg_temp.settle(ec3, 'editorial_check', 'Published', 'hash-9103', '17.00', '17.00');
  PERFORM pg_temp.advance(ec3);
  PERFORM pg_temp.settle(ec3, 'publish_product', 'Published', 'hash-9103', '17.00', '17.00');
  PERFORM pg_temp.expect(pg_temp.advance(ec3), 'waiting', 'storefront');
  IF EXISTS (SELECT 1 FROM public.mp_catalog_visibility_requests WHERE ecommerce_id IN (ec, ec2, ec3))
     OR (SELECT intended_visibility FROM public.mp_catalog_visibility WHERE ecommerce_id = ec3) <> 'hidden' THEN RAISE EXCEPTION 'Visibility'; END IF;

  -- 8. The same inventory cannot be sold twice; a disabled mapping is not revived; an old authorization expires.
  PERFORM pg_temp.fails(jsonb_build_object('action', 'publish_and_activate', 'visibility', 'hidden', 'price', '15', 'approve_content', true, 'product', prod,
    'specification', jsonb_build_object('item_id', item_fb, 'strain_id', s[1], 'status', '')), 'Active mapping #% already sells this inventory pool.');
  r := pg_temp.op(jsonb_build_object('action', 'publish_and_activate', 'visibility', 'hidden', 'price', '15', 'approve_content', true, 'product', prod,
    'specification', jsonb_build_object('item_id', item_fb, 'strain_id', s[4], 'status', '')));
  ec4 := (r->>'ecommerce_id')::bigint;
  UPDATE public.mp_catalog_publish_authorizations SET expires_at = now() WHERE ecommerce_id = ec4;
  IF pg_temp.advance(ec4)->>'state' <> 'expired' THEN RAISE EXCEPTION 'Expiry'; END IF;
  PERFORM pg_temp.op(jsonb_build_object('action', 'disable', 'ecommerce_id', ec3, 'expected_revision', pg_temp.rev(ec3), 'reason', 'Stop', 'confirmed_live_impact', true));
  PERFORM pg_temp.expect(pg_temp.advance(ec3), 'failed', 'products');
  PERFORM pg_temp.fails(base || jsonb_build_object('expected_revision', pg_temp.rev(ec3)), 'This mapping was disabled%');
  IF (SELECT count(*) FROM public.mp_catalog_mappings WHERE lifecycle_state = 'active') <> active_before + 2 THEN RAISE EXCEPTION 'Active cohort'; END IF;
  IF pg_temp.op('{"action":"list"}')->'publish'->(ec::text)->>'state' <> 'completed' THEN RAISE EXCEPTION 'List'; END IF;

  -- 9. Classification: one saved record per choice, attributed to the operator; an unchanged choice does nothing.
  c := pg_temp.op(jsonb_build_object('action', 'readiness', 'ecommerce_id', ec))->'classification';
  IF c->>'state' <> 'classified' OR c->'current'->>'category' <> 'cultivation_supply' OR (c->'enforcement'->>'active')::boolean
     OR c->'enforcement'->>'label' NOT LIKE '%not active%not a tax exemption%' THEN RAISE EXCEPTION 'Classification %', c; END IF;
  SELECT count(*) INTO n FROM public.mp_catalog_classification_requests WHERE ecommerce_id = ec;
  IF n <> 1 OR (SELECT actor FROM public.mp_catalog_mapping_revisions WHERE ecommerce_id = ec AND action = 'tax_classification_saved') <> 'pub-op' THEN RAISE EXCEPTION 'Requests %', n; END IF;
  r := pg_temp.op(jsonb_build_object('action', 'save_classification', 'ecommerce_id', ec, 'classification', c->'current'));
  IF NOT (r->>'unchanged')::boolean OR (SELECT count(*) FROM public.mp_catalog_classification_requests WHERE ecommerce_id = ec) <> 1 THEN RAISE EXCEPTION 'Unchanged %', r; END IF;
  PERFORM pg_temp.fails(jsonb_build_object('action', 'save_classification', 'ecommerce_id', ec), 'Choose a tax classification');
  PERFORM pg_temp.fails(jsonb_build_object('action', 'save_classification', 'ecommerce_id', ec4, 'classification', '{"category":"culinary_food"}'::jsonb), 'Create or link the ERPNext Item first');
  -- A new choice, its duplicate and a competing one.
  r := pg_temp.op(jsonb_build_object('action', 'save_classification', 'ecommerce_id', ec, 'classification', '{"category":"culinary_food","expected_review":"x"}'::jsonb));
  r2 := pg_temp.op(jsonb_build_object('action', 'save_classification', 'ecommerce_id', ec, 'classification', '{"category":"culinary_food"}'::jsonb));
  IF NOT (r2->>'duplicate')::boolean OR r2->>'request_id' <> r->>'request_id' THEN RAISE EXCEPTION 'Duplicate %', r2; END IF;
  PERFORM pg_temp.fails(jsonb_build_object('action', 'save_classification', 'ecommerce_id', ec, 'classification', '{"category":"cultivation_supply"}'::jsonb), 'The classification Culinary food is still being saved%');
  IF NOT pg_temp.op(jsonb_build_object('action', 'readiness', 'ecommerce_id', ec))->'outstanding_requests' ? 'classification' THEN RAISE EXCEPTION 'Outstanding'; END IF;
  -- A readback without the choice never completes it; ERPNext's refusal is shown and the old answer stays.
  c := pg_temp.wk('{"action":"claim_classification"}');
  IF c->>'requested_by' <> 'pub-op' OR c->>'expected_review' <> 'x' THEN RAISE EXCEPTION 'Claim %', c; END IF;
  BEGIN
    PERFORM pg_temp.wk(jsonb_build_object('action', 'settle_classification', 'request_id', c->>'request_id', 'claim_token', c->>'claim_token', 'status', 'completed',
      'result', pg_temp.review(c->>'erp_item_code')));
    RAISE EXCEPTION 'completed without readback';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM NOT LIKE 'The ERPNext readback does not show%' THEN RAISE; END IF; END;
  PERFORM pg_temp.wk(jsonb_build_object('action', 'settle_classification', 'request_id', c->>'request_id', 'claim_token', c->>'claim_token', 'status', 'failed',
    'error', 'pub-op is not an enabled ERPNext user', 'result', pg_temp.review(c->>'erp_item_code')));
  c := pg_temp.op(jsonb_build_object('action', 'readiness', 'ecommerce_id', ec))->'classification';
  IF c->'request'->>'status' <> 'failed' OR c->'request'->>'error' NOT LIKE '%not an enabled%' OR c->'current'->>'category' <> 'cultivation_supply' THEN RAISE EXCEPTION 'Refusal %', c; END IF;
  -- ERPNext unavailable: the last answer stays, marked as such, and the read is retried.
  UPDATE erp_reviews SET down = true;
  PERFORM pg_temp.op(jsonb_build_object('action', 'refresh_classification', 'ecommerce_id', ec));
  PERFORM pg_temp.erp();
  c := pg_temp.op(jsonb_build_object('action', 'readiness', 'ecommerce_id', ec))->'classification';
  IF c->>'state' <> 'unavailable' OR c->>'label' NOT LIKE '%HTTP 503%Last read: Cultivation Supply%' OR NOT (c->>'reading')::boolean THEN RAISE EXCEPTION 'Unavailable %', c; END IF;

  -- 10. A stopped publication readback: verified and observed states are both shown, and a new authorization checks it again.
  UPDATE erp_reviews SET down = false;
  UPDATE public.mp_catalog_classifications SET read_failed_at = now() - interval '5 minutes';
  PERFORM pg_temp.erp();
  UPDATE public.mp_catalog_publish_authorizations SET state = 'cancelled' WHERE ecommerce_id = ec AND state = 'waiting';
  PERFORM pg_temp.op(jsonb_build_object('action', 'request_publication', 'ecommerce_id', ec, 'expected_revision', pg_temp.rev(ec), 'confirm_publication', true, 'reason', 'Publish the edited text'));
  c := pg_temp.wk('{"action":"claim_publication"}');
  PERFORM pg_temp.wk(jsonb_build_object('action', 'mark_publication_uncertain', 'request_id', c->>'request_id', 'claim_token', c->>'claim_token', 'error', 'content drift_detected full_description',
    'result', '{"woo_status":"publish","catalog_visibility":"hidden","editorial_drift_status":"drift_detected"}'::jsonb));
  UPDATE public.mp_catalog_publication_requests SET reconcile_attempts = 5 WHERE request_id = (c->>'request_id')::uuid;
  v := pg_temp.view(ec);
  IF v->'remote_state'->'observed'->>'editorial' <> 'drift_detected' OR (v->'remote_state'->'observed'->>'matches')::boolean
     OR v->'remote_state'->'verified'->>'editorial' <> 'in_sync' THEN RAISE EXCEPTION 'Remote state %', v->'remote_state'; END IF;
  r := pg_temp.op(jsonb_build_object('action', 'recheck_publication', 'ecommerce_id', ec));
  PERFORM pg_temp.fails(jsonb_build_object('action', 'recheck_publication', 'ecommerce_id', ec), 'No stopped publication%');
  UPDATE public.mp_catalog_publication_requests SET reconcile_attempts = 5 WHERE request_id = (c->>'request_id')::uuid;
  r := pg_temp.op(jsonb_build_object('action', 'publish_and_activate', 'ecommerce_id', ec, 'expected_revision', pg_temp.rev(ec), 'visibility', 'hidden', 'price', '15.00'));
  PERFORM pg_temp.expect(r, 'processing', 'publication');
  -- When it stops again, checking it once more continues the same authorization, but only for the operator who gave it.
  UPDATE public.mp_catalog_publication_requests SET reconcile_attempts = 5 WHERE request_id = (c->>'request_id')::uuid;
  PERFORM public.mp_catalog_publish_advance((r->>'authorization_id')::uuid, false);
  IF pg_temp.view(ec)->'authorization'->>'state' <> 'failed' THEN RAISE EXCEPTION 'Not stopped %', pg_temp.view(ec)->'authorization'; END IF;
  r2 := public.mp_catalog_operator(jsonb_build_object('action', 'recheck_publication', 'ecommerce_id', ec, 'operator', 'someone-else'));
  IF (r2->>'resumed')::boolean OR pg_temp.view(ec)->'authorization'->>'state' <> 'failed' THEN RAISE EXCEPTION 'Resumed for another operator %', r2; END IF;
  UPDATE public.mp_catalog_publication_requests SET reconcile_attempts = 5 WHERE request_id = (c->>'request_id')::uuid;
  r2 := pg_temp.op(jsonb_build_object('action', 'recheck_publication', 'ecommerce_id', ec));
  IF NOT (r2->>'resumed')::boolean OR pg_temp.view(ec)->'authorization'->>'state' <> 'processing' THEN RAISE EXCEPTION 'Not resumed %', r2; END IF;
  r2 := pg_temp.wk('{"action":"claim_publication","mode":"reconcile"}');
  IF r2->>'request_id' <> c->>'request_id' OR (SELECT count(*) FROM public.mp_catalog_publication_requests WHERE ecommerce_id = ec AND status IN ('pending', 'claimed', 'uncertain')) <> 1 THEN RAISE EXCEPTION 'Recheck %', r2; END IF;
  -- WordPress stored other markup for the same content, so the hashes differ although it is verified.
  PERFORM pg_temp.wk(jsonb_build_object('action', 'complete_publication', 'request_id', r2->>'request_id', 'claim_token', r2->>'claim_token', 'result',
    (SELECT result FROM public.mp_catalog_publication_requests WHERE ecommerce_id = ec AND request_kind = 'publish_product' AND status = 'completed' LIMIT 1)
    || '{"erp_editorial_hash":"erp-form","woo_editorial_hash":"wordpress-form"}'));
  UPDATE public.mp_catalog_mappings SET editorial_drift_status = 'drift_detected', woo_editorial_hash = 'wordpress-form' WHERE ecommerce_id = ec;
  IF (SELECT editorial_drift_status FROM public.mp_catalog_mappings WHERE ecommerce_id = ec) <> 'in_sync' THEN RAISE EXCEPTION 'Verified pair reported as drift'; END IF;
  UPDATE public.mp_catalog_mappings SET editorial_drift_status = 'drift_detected', woo_editorial_hash = 'edited-in-woo' WHERE ecommerce_id = ec;
  IF (SELECT editorial_drift_status FROM public.mp_catalog_mappings WHERE ecommerce_id = ec) <> 'drift_detected' THEN RAISE EXCEPTION 'Real drift hidden'; END IF;
  -- A content comparison that reports a difference wins over the remembered pair, also for equal hashes.
  UPDATE public.mp_catalog_mappings SET editorial_drift_status = 'in_sync', editorial_drift_detail = NULL WHERE ecommerce_id = ec;
  UPDATE public.mp_catalog_mappings SET editorial_drift_status = 'drift_detected', editorial_drift_detail = 'title differs' WHERE ecommerce_id = ec;
  UPDATE public.mp_catalog_mappings SET editorial_drift_status = 'drift_detected' WHERE ecommerce_id = ec;
  IF (SELECT editorial_drift_status FROM public.mp_catalog_mappings WHERE ecommerce_id = ec) <> 'drift_detected' THEN RAISE EXCEPTION 'Reported drift hidden'; END IF;

  -- 11. Roles reach only the two public wrappers.
  IF has_table_privilege('mp_catalog_operator', 'public.mp_catalog_publish_authorizations', 'SELECT')
     OR has_table_privilege('mp_catalog_worker', 'public.mp_catalog_publish_authorizations', 'SELECT')
     OR has_table_privilege('mp_catalog_worker', 'public.mp_catalog_classification_requests', 'INSERT')
     OR has_function_privilege('mp_catalog_worker', 'public.mp_catalog_classify(bigint,text,text,text,uuid)', 'EXECUTE')
     OR has_function_privilege('mp_catalog_operator', 'public.mp_catalog_classification_worker(jsonb)', 'EXECUTE')
     OR has_function_privilege('mp_catalog_operator', 'public.mp_catalog_operator_099(jsonb)', 'EXECUTE')
     OR has_function_privilege('mp_catalog_worker', 'public.mp_catalog_worker_099(jsonb)', 'EXECUTE')
     OR has_function_privilege('mp_catalog_worker', 'public.mp_catalog_publish_advance(uuid,boolean)', 'EXECUTE')
     OR has_function_privilege('mp_catalog_operator', 'public.mp_catalog_publish_advance(uuid,boolean)', 'EXECUTE') THEN RAISE EXCEPTION 'Privileges'; END IF;
END $$;
SET LOCAL ROLE mp_catalog_worker;
DO $$
BEGIN
  PERFORM public.mp_catalog_worker('{"action":"publish_and_activate","visibility":"visible","price":"1"}');
  RAISE EXCEPTION 'worker authorized a publication';
EXCEPTION WHEN OTHERS THEN IF SQLERRM LIKE 'worker authorized%' THEN RAISE; END IF;
END $$;
RESET ROLE;
ROLLBACK;
