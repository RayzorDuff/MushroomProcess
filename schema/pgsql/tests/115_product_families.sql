-- Reusable variable product families. Synthetic lawful gourmet fixtures only. Needs migrations through 115 and
-- the synthetic CI seed. Rolled back at the end.
\set ON_ERROR_STOP on
BEGIN;
INSERT INTO public.strains(strain_id, species_strain, active) VALUES
 ('PF-REISHI', 'Synthetic Reishi', true), ('PF-TURKEY', 'Synthetic Turkey Tail', true);
-- Distinct inventory specifications per weight, as stock counting requires.
INSERT INTO public.items(item_id, name, category, active) VALUES
 ('PF-BAG-25', 'Synthetic grow bag 2.5 lb', 'fruiting_block', true),
 ('PF-BAG-50', 'Synthetic grow bag 5 lb', 'fruiting_block', true);

-- Earlier suites may leave queued work behind; this one claims only its own (rolled back at the end).
UPDATE public.mp_catalog_requests SET status = 'cancelled', completed_at = now() WHERE status = 'pending';
CREATE FUNCTION pg_temp.fam(p jsonb) RETURNS jsonb LANGUAGE sql AS $$
 SELECT public.mp_product_family(p || '{"operator":"pf-op"}'::jsonb) $$;
CREATE FUNCTION pg_temp.op(p jsonb) RETURNS jsonb LANGUAGE sql AS $$
 SELECT public.mp_catalog_operator(p || '{"operator":"pf-op","reason":"Synthetic"}'::jsonb) $$;
CREATE FUNCTION pg_temp.wk(p jsonb) RETURNS jsonb LANGUAGE sql AS $$
 SELECT public.mp_catalog_worker(p || '{"provider":"woocommerce","site_key":"danks.store","actor":"pf-worker"}'::jsonb) $$;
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
CREATE FUNCTION pg_temp.draft(p_name text, p_item text, p_strain text, p_sku text) RETURNS bigint LANGUAGE sql AS $$
 SELECT (pg_temp.op(jsonb_build_object('action', 'create_draft', 'name', p_name,
  'item_id', (SELECT nocopk FROM public.items WHERE item_id = p_item),
  'strain_id', (SELECT nocopk FROM public.strains WHERE strain_id = p_strain),
  'status', 'Fully Colonized', 'provider', 'woocommerce', 'site_key', 'danks.store',
  'external_sku', p_sku))->>'ecommerce_id')::bigint $$;

-- Changing families needs the existing administrator permission; reading does not.
SELECT pg_temp.refused($q$SELECT pg_temp.fam('{"action":"save","title":"Refused"}')$q$, 'Only an administrator%');
SELECT pg_temp.expect('list without permission',
 (public.mp_product_family('{"action":"list","operator":"pf-op"}')->>'ok'), 'true');
SELECT public.mp_setting_grant_admin('pf-op', 'synthetic-test');

DO $$
DECLARE
 fam jsonb; r jsonb; a bigint; b bigint; c bigint; dup bigint; reishi bigint; turkey bigint; req jsonb; q jsonb;
 base jsonb; ready jsonb; block jsonb;
BEGIN
 a := pg_temp.draft('Reishi grow bag 2.5', 'PF-BAG-25', 'PF-REISHI', 'PF-R-25');
 b := pg_temp.draft('Reishi grow bag 5', 'PF-BAG-50', 'PF-REISHI', 'PF-R-50');
 c := pg_temp.draft('Turkey Tail grow bag 5', 'PF-BAG-50', 'PF-TURKEY', 'PF-T-50');
 dup := pg_temp.draft('Second Reishi 5', 'PF-BAG-50', 'PF-REISHI', 'PF-R-50B');

 PERFORM pg_temp.wk('{"action":"record_item_groups","item_groups":[{"name":"Products"}]}');
 base := jsonb_build_object('action', 'save', 'title', 'Synthetic Grow Bags', 'catalog_visibility', 'visible',
  'short_description', 'Synthetic', 'full_description', 'Synthetic parent description',
  'attributes', '[{"label":"Strain"},{"label":"Weight","kind":"weight","unit":"lb"}]'::jsonb);
 PERFORM pg_temp.refused(format('SELECT pg_temp.fam(%L)', base || '{"attributes":[]}'), '%one to three%');
 PERFORM pg_temp.refused(format('SELECT pg_temp.fam(%L)', base || '{"attributes":[{"label":"Weight","kind":"weight"}]}'), '%needs the unit%');
 fam := pg_temp.fam(base);
 PERFORM pg_temp.expect('key', fam->>'family_key', 'synthetic-grow-bags');
 q := jsonb_build_object('action', 'add_variation', 'family_key', 'synthetic-grow-bags', 'ecommerce_id', a,
                         'values', '{"weight":"2.5"}'::jsonb);
 PERFORM pg_temp.refused(format('SELECT pg_temp.fam(%L)', q), 'Select an approved%');
 PERFORM pg_temp.refused(format('SELECT pg_temp.fam(%L)', base || '{"expected_revision":"99"}'), 'The family changed%');
 PERFORM pg_temp.fam('{"action":"approve","family_key":"synthetic-grow-bags","expected_revision":"1"}');

 r := pg_temp.fam(q);
 PERFORM pg_temp.expect('combination', r->>'combination',
   'strain=strain-' || (SELECT nocopk FROM public.strains WHERE strain_id = 'PF-REISHI') || '|weight=2-5-lb');
 PERFORM pg_temp.fam(q || jsonb_build_object('ecommerce_id', b, 'values', '{"weight":"5.0"}'::jsonb));
 -- Turkey Tail exists at 5 lb only.
 PERFORM pg_temp.fam(q || jsonb_build_object('ecommerce_id', c, 'values', '{"weight":"5"}'::jsonb));
 PERFORM pg_temp.refused(format('SELECT pg_temp.fam(%L)', q || jsonb_build_object('ecommerce_id', dup, 'values', '{"weight":"5"}'::jsonb)),
                         'This combination already exists%');
 -- A different label cannot create a second selling identity for one inventory pool.
 PERFORM pg_temp.refused(format('SELECT pg_temp.fam(%L)', q || jsonb_build_object('ecommerce_id', dup, 'values', '{"weight":"6"}'::jsonb)),
                         'Mapping % already sells this inventory%');
 PERFORM pg_temp.refused(format('SELECT pg_temp.fam(%L)', q), 'This mapping already belongs%');

 SELECT payload INTO block FROM (SELECT public.mp_product_family_block('synthetic-grow-bags') AS payload) x;
 PERFORM pg_temp.expect('parent sku', block->>'parent_sku', 'MPF-SYNTHETIC-GROW-BAGS');
 PERFORM pg_temp.expect('strain options', jsonb_array_length(block->'attributes'->0->'options'), 2);
 PERFORM pg_temp.expect('weight options', block->'attributes'->1->'options', '["2.5 lb","5 lb"]'::jsonb);

 -- Visibility belongs to the family.
 PERFORM public.mp_catalog_visibility(jsonb_build_object('action', 'set', 'operator', 'pf-op', 'reason', 'Synthetic',
  'ecommerce_id', a, 'visibility', 'hidden',
  'expected_revision', (SELECT revision FROM public.mp_catalog_mappings WHERE ecommerce_id = a),
  'expected_visibility_revision', 0));
 PERFORM pg_temp.expect('visibility', (SELECT intended_visibility FROM public.mp_catalog_visibility WHERE ecommerce_id = a), 'visible');

 -- Creation carries the family and is a variation.
 PERFORM pg_temp.op(jsonb_build_object('action', 'request_creation', 'ecommerce_id', a,
  'expected_revision', (SELECT revision FROM public.mp_catalog_mappings WHERE ecommerce_id = a),
  'product', '{"public_title":"Reishi Grow Bag 2.5 lb","price":"20.00","category":"Products"}'::jsonb));
 req := pg_temp.wk('{"action":"claim_request"}');
 PERFORM pg_temp.expect('type', req->'payload'->>'product_type', 'variation');
 PERFORM pg_temp.expect('values', req->'payload'->'family'->'values', '{"strain":"Synthetic Reishi","weight":"2.5 lb"}'::jsonb);
 PERFORM pg_temp.expect('visibility in payload', req->'payload'->>'catalog_visibility', 'visible');
 PERFORM pg_temp.wk(jsonb_build_object('action', 'complete_request', 'request_id', req->>'request_id',
  'claim_token', req->>'claim_token', 'result', jsonb_build_object('verified', true,
   'erp_item_code', req->'payload'->>'erp_item_code', 'sku', 'PF-R-25', 'external_product_id', '800',
   'external_variation_id', '801', 'source_key', req->'payload'->>'source_key', 'woo_status', 'private',
   'erp_content_name', 'PF-R-25', 'erp_channel_mapping_name', 'ccm-801', 'erp_publication_status', 'Draft')));
 PERFORM pg_temp.expect('stored', (SELECT external_product_id || '/' || external_variation_id FROM public.ecommerce WHERE nocopk = a), '800/801');
 -- The sibling shares the parent product and keeps its own identity.
 PERFORM pg_temp.op(jsonb_build_object('action', 'request_creation', 'ecommerce_id', b,
  'expected_revision', (SELECT revision FROM public.mp_catalog_mappings WHERE ecommerce_id = b),
  'product', '{"public_title":"Reishi Grow Bag 5 lb","price":"30.00","category":"Products"}'::jsonb));
 req := pg_temp.wk('{"action":"claim_request"}');
 PERFORM pg_temp.wk(jsonb_build_object('action', 'complete_request', 'request_id', req->>'request_id',
  'claim_token', req->>'claim_token', 'result', jsonb_build_object('verified', true,
   'erp_item_code', req->'payload'->>'erp_item_code', 'sku', 'PF-R-50', 'external_product_id', '800',
   'external_variation_id', '802', 'source_key', req->'payload'->>'source_key', 'woo_status', 'private',
   'erp_content_name', 'PF-R-50', 'erp_channel_mapping_name', 'ccm-802', 'erp_publication_status', 'Draft')));

 ready := public.mp_catalog_readiness_098(a);
 PERFORM pg_temp.expect('publishable variation', ready::text LIKE '%"code": "variation"%', false);
 -- A variation outside a family keeps the earlier refusal.
 UPDATE public.mp_product_family_variations SET retired_at = now() WHERE ecommerce_id = a;
 PERFORM pg_temp.expect('unmanaged variation', public.mp_catalog_readiness_098(a)::text LIKE '%"code": "variation"%', true);
 UPDATE public.mp_product_family_variations SET retired_at = NULL WHERE ecommerce_id = a;

 -- An option label keeps one meaning; attributes freeze once used.
 PERFORM pg_temp.refused(format('SELECT pg_temp.fam(%L)', base || '{"expected_revision":"2","attributes":[{"label":"Strain"}]}'),
                         'Attributes cannot change%');
 r := pg_temp.fam('{"action":"list","site_key":"danks.store"}');
 PERFORM pg_temp.expect('listed', jsonb_array_length(r->'families'->0->'variations'), 3);
 -- A second family is independent.
 PERFORM pg_temp.fam('{"action":"save","title":"Synthetic Agar Plates","attributes":[{"label":"Strain"}]}');
 PERFORM pg_temp.expect('families', jsonb_array_length(pg_temp.fam('{"action":"list"}')->'families'), 2);
END $$;
ROLLBACK;
