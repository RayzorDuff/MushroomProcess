-- WooCommerce categories and search-engine texts of a new product. Synthetic fixtures only. Needs 074..106.
\set ON_ERROR_STOP on
BEGIN;
CREATE FUNCTION pg_temp.op(p jsonb) RETURNS jsonb LANGUAGE sql AS $$
  SELECT public.mp_catalog_operator(p || '{"operator":"cat-op"}'::jsonb); $$;
CREATE FUNCTION pg_temp.wk(p jsonb) RETURNS jsonb LANGUAGE sql AS $$
  SELECT public.mp_catalog_worker(p || '{"provider":"woocommerce","site_key":"danks.store","actor":"cat-worker"}'::jsonb); $$;
CREATE FUNCTION pg_temp.fails(p jsonb, pattern text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  BEGIN PERFORM pg_temp.op(p);
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE pattern THEN RAISE EXCEPTION 'Expected "%", got "%"', pattern, SQLERRM; END IF;
    RETURN;
  END;
  RAISE EXCEPTION 'Not refused: %', pattern;
END $$;
DO $$
DECLARE
  it bigint; lot_status_before text; base jsonb; r jsonb; v jsonb; q jsonb; ec bigint;
BEGIN
  DELETE FROM public.mp_catalog_storefront_categories;
  INSERT INTO public.items(item_id, name, category, active, default_unit_size)
  VALUES ('CAT-I-1', 'Synthetic grow kit', 'grow_kit', true, '5 lb') RETURNING nocopk INTO it;
  PERFORM pg_temp.wk('{"action":"record_item_groups","item_groups":[{"name":"Products"}]}');
  PERFORM pg_temp.wk('{"action":"record_tax_options","options":[{"value":"culinary_food","label":"Culinary food"}]}');

  -- The list is read when it is missing, old or asked for, and not more often than every five minutes.
  IF (pg_temp.op('{"action":"storefront_categories"}')->>'available')::boolean THEN RAISE EXCEPTION 'List before the first read'; END IF;
  IF NOT (pg_temp.wk('{"action":"claim_storefront_categories"}')->>'due')::boolean
     OR (pg_temp.wk('{"action":"claim_storefront_categories"}')->>'due')::boolean THEN RAISE EXCEPTION 'First read'; END IF;
  IF (pg_temp.op('{"action":"storefront_categories"}')->>'available')::boolean THEN RAISE EXCEPTION 'A claim is not a list'; END IF;
  PERFORM pg_temp.wk('{"action":"record_storefront_categories","categories":[{"id":31,"name":"Grow Kits","path":"Supplies > Grow Kits"},{"id":30,"name":"Supplies","path":"Supplies"}]}');
  UPDATE public.mp_catalog_storefront_categories SET attempted_at = now() - interval '1 hour', observed_at = now() - interval '1 hour';
  IF (pg_temp.wk('{"action":"claim_storefront_categories"}')->>'due')::boolean THEN RAISE EXCEPTION 'A fresh list was read again'; END IF;
  -- Also while a scheduled refresh is open, which 099 returns instead of a new request.
  INSERT INTO public.mp_catalog_metadata_requests(provider, site_key, trigger, requested_by, reason, status)
  VALUES ('woocommerce', 'danks.store', 'schedule', 'cat-worker', 'Scheduled refresh', 'pending');
  IF NOT (pg_temp.op('{"action":"request_item_group_refresh"}')->>'duplicate')::boolean THEN RAISE EXCEPTION 'Scheduled refresh'; END IF;
  IF NOT (pg_temp.wk('{"action":"claim_storefront_categories"}')->>'due')::boolean THEN RAISE EXCEPTION 'Refresh Lists ignored'; END IF;
  r := pg_temp.op('{"action":"storefront_categories"}');
  IF r->'categories'->0->>'path' <> 'Supplies' OR jsonb_array_length(r->'categories') <> 2 THEN RAISE EXCEPTION 'List %', r; END IF;

  -- A product without any physical stock. Its inputs are checked before anything is stored.
  base := jsonb_build_object('action', 'publish_and_activate', 'visibility', 'hidden', 'price', '15.00', 'approve_content', true,
    'classification', '{"category":"culinary_food"}'::jsonb, 'specification', jsonb_build_object('item_id', it, 'status', ''),
    'product', '{"public_title":"Synthetic kit","category":"Products","seo_title":"Kit | Synthetic","seo_description":"A synthetic kit.","woo_category_ids":[31]}'::jsonb);
  PERFORM pg_temp.fails(jsonb_set(base, '{product,woo_category_ids}', '[31,99]'), 'A chosen category is not in the current WooCommerce list%');
  PERFORM pg_temp.fails(jsonb_set(base, '{product,woo_category_ids}', '"31"'), 'Choose at most 20 WooCommerce categories');
  PERFORM pg_temp.fails(jsonb_set(base, '{product,woo_category_ids}', '[null]'), 'WooCommerce category IDs must be%');
  PERFORM pg_temp.fails(jsonb_set(base, '{product,seo_title}', '"<b>Kit</b>"'), 'The search title and description are plain text%');
  PERFORM pg_temp.fails(jsonb_set(base, '{product,seo_title}', to_jsonb(repeat('x', 141))), 'Use at most 140 characters%');
  IF EXISTS (SELECT FROM public.ecommerce WHERE item_id = it) THEN RAISE EXCEPTION 'A refused submission left a draft'; END IF;
  r := pg_temp.op(jsonb_set(base, '{product,woo_categories}', '[{"id":99}]') || '{"request_key":"cat-1"}');
  ec := (r->>'ecommerce_id')::bigint;
  SELECT payload INTO q FROM public.mp_catalog_requests WHERE ecommerce_id = ec;
  IF q->'woo_categories' <> '[{"id":31}]' OR q->>'seo_title' <> 'Kit | Synthetic' OR q->>'seo_description' <> 'A synthetic kit.'
  THEN RAISE EXCEPTION 'Creation request %', q; END IF;
  IF (SELECT approved_content->'fields'->>'seo_title' FROM public.mp_catalog_publish_authorizations WHERE ecommerce_id = ec) <> 'Kit | Synthetic'
  THEN RAISE EXCEPTION 'Search texts were not approved'; END IF;
  IF NOT (pg_temp.op(base || '{"request_key":"cat-1"}')->>'duplicate')::boolean THEN RAISE EXCEPTION 'Repeated submission'; END IF;
  PERFORM pg_temp.wk('{"action":"record_storefront_categories","categories":[{"id":30,"name":"Renamed","path":"Renamed"},{"id":32,"name":"Books","path":"Books"}]}');
  IF NOT (pg_temp.op(base || '{"request_key":"cat-1"}')->>'duplicate')::boolean THEN RAISE EXCEPTION 'Repeated after the list changed'; END IF;
  v := pg_temp.op(jsonb_build_object('action', 'readiness', 'ecommerce_id', ec))->'publish'->'defaults';
  IF v->'woo_category_ids' <> '[31]' OR v->>'seo_title' <> 'Kit | Synthetic' THEN RAISE EXCEPTION 'Entered values were not kept %', v; END IF;
  IF EXISTS (SELECT FROM public.lots WHERE item_id = it) OR EXISTS (SELECT FROM public.products WHERE item_id = it)
  THEN RAISE EXCEPTION 'Physical inventory was created'; END IF;

  -- Another site's category is refused for an existing draft, whatever site the caller names.
  INSERT INTO public.mp_catalog_storefront_categories(provider, site_key, observed_at, categories)
  VALUES ('woocommerce', 'other.example', now(), '[{"id":77,"name":"Other","path":"Other"}]');
  -- An open creation keeps its inputs, so a resubmission with others is refused instead of silently ignored.
  UPDATE public.mp_catalog_requests SET status = 'uncertain' WHERE ecommerce_id = ec;
  PERFORM pg_temp.op(jsonb_build_object('action', 'cancel_publish_and_activate', 'ecommerce_id', ec));
  base := base || jsonb_build_object('ecommerce_id', ec, 'expected_revision', (SELECT revision FROM public.mp_catalog_mappings WHERE ecommerce_id = ec));
  PERFORM pg_temp.fails(jsonb_set(jsonb_set(base, '{product,woo_category_ids}', '[77]'), '{specification,site_key}', '"other.example"'),
                        'A chosen category is not in the current WooCommerce list%');
  PERFORM pg_temp.fails(jsonb_set(base, '{product,woo_category_ids}', '[32]'), 'An earlier creation of this product is not finished%');
  PERFORM pg_temp.fails(jsonb_set(base, '{product,woo_category_ids}', '[]'), 'An earlier creation of this product is not finished%');
END $$;
DO $$
BEGIN
  IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'mp_catalog_operator') AND (
       has_function_privilege('mp_catalog_operator', 'public.mp_catalog_operator_105(jsonb)', 'EXECUTE')
    OR has_function_privilege('mp_catalog_worker', 'public.mp_catalog_worker_105(jsonb)', 'EXECUTE')
    OR has_table_privilege('mp_catalog_operator', 'public.mp_catalog_storefront_categories', 'SELECT')
    OR NOT has_function_privilege('mp_catalog_operator', 'public.mp_catalog_operator(jsonb)', 'EXECUTE')
    OR NOT has_function_privilege('mp_catalog_worker', 'public.mp_catalog_worker(jsonb)', 'EXECUTE')) THEN
    RAISE EXCEPTION 'Role grants';
  END IF;
END $$;
ROLLBACK;
