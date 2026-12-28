-- Narrow interface for the RootedOps stock publisher (#145, RootedOps #235).
-- mp_catalog_worker and mp_catalog_visibility_worker can also bootstrap the cohort, settle product creation and
-- publication requests, record item groups and claim visibility changes. The publisher needs none of that. This
-- function is the only thing its login may execute: it reads the reviewed cohort and the inventory of the mapped
-- products, allocates a publication revision, and confirms what WooCommerce showed afterwards.
BEGIN;
CREATE OR REPLACE FUNCTION public.mp_stock_publisher(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
 act text := p->>'action';
 site text := p->>'site_key';
 scope jsonb;
 ids bigint[];
 rev bigint;
 rows jsonb;
BEGIN
 IF p->>'provider' IS DISTINCT FROM 'woocommerce' OR coalesce(site, '') !~ '^[a-z0-9.-]{3,80}$' THEN
  RAISE EXCEPTION 'WooCommerce site required';
 END IF;
 scope := jsonb_build_object('provider', 'woocommerce', 'site_key', site, 'actor', 'stock-publisher');

 IF act = 'active_cohort' THEN
  RETURN public.mp_catalog_worker(scope || '{"action":"active_cohort"}');

 ELSIF act = 'inventory' THEN
  IF jsonb_typeof(p->'ecommerce_ids') IS DISTINCT FROM 'array' OR jsonb_array_length(p->'ecommerce_ids') > 2000 THEN
   RAISE EXCEPTION 'Mapped products required';
  END IF;
  SELECT coalesce(array_agg(value::bigint), '{}') INTO ids FROM jsonb_array_elements_text(p->'ecommerce_ids');
  -- The same lock as order admission: free stock and the holds it already represents are read together.
  PERFORM pg_advisory_xact_lock(520052);
  rev := nextval('public.mp_commerce_inventory_revision');
  SELECT coalesce(jsonb_agg(jsonb_build_object('ecommerce_id', c.ecommerce_id, 'available', i.available_quantity,
    'provider', c.provider, 'site_key', c.site_key, 'external_product_id', c.external_product_id,
    'external_variation_id', c.external_variation_id, 'external_sku', c.external_sku,
    'pool_key', s.pool_key, 'is_owner', s.is_owner, 'represented', coalesce(held.lines, '[]'::jsonb))), '[]'::jsonb)
  INTO rows
  FROM public.mp_ecommerce_catalog_inventory() c
  JOIN public.mp_commerce_inventory() i USING (ecommerce_id)
  JOIN public.mp_inventory_specs() s USING (ecommerce_id)
  LEFT JOIN LATERAL (
   SELECT jsonb_agg(jsonb_build_array(x.external_order_id, x.line_id, x.quantity)) AS lines FROM (
    SELECT u.external_order_id, u.line_id, sum(u.quantity)::bigint AS quantity FROM (
     SELECT r.external_order_id, r.line_id, r.quantity FROM public.mp_commerce_reservations r
      WHERE r.provider = 'woocommerce' AND r.site_key = site AND r.ecommerce_id = c.ecommerce_id
     UNION ALL
     SELECT h.external_order_id, h.line_id, count(*) FROM public.mp_commerce_shipped_units h
      JOIN public.mp_commerce_orders o USING (provider, site_key, external_order_id)
      CROSS JOIN LATERAL jsonb_array_elements(o.snapshot->'lines') line
      WHERE h.provider = 'woocommerce' AND h.site_key = site AND line->>'line_id' = h.line_id
        AND (line->>'ecommerce_id')::bigint = c.ecommerce_id
      GROUP BY h.external_order_id, h.line_id) u
    GROUP BY u.external_order_id, u.line_id) x
  ) held ON true
  WHERE c.ecommerce_id = ANY (ids) AND lower(c.provider) = 'woocommerce' AND c.site_key = site;
  RETURN jsonb_build_object('revision', rev, 'products', rows);

 ELSIF act = 'confirm_stock' THEN
  rev := (p->>'revision')::bigint;
  IF rev IS NULL OR rev < 1 OR rev > (SELECT last_value FROM public.mp_commerce_inventory_revision) THEN
   RAISE EXCEPTION 'Unknown publication revision';
  END IF;
  IF jsonb_typeof(p->'results') IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'results array required'; END IF;
  -- Only what a stock readback can know. ERPNext identities, titles and hashes are not the publisher's to set.
  SELECT jsonb_agg(jsonb_build_object('ecommerce_id', r->'ecommerce_id', 'mapping_revision', r->'mapping_revision',
    'woo_stock', r->'woo_stock', 'woo_status', r->'woo_status', 'woo_title', r->'woo_title',
    'woo_editorial_hash', r->'woo_editorial_hash')) INTO rows FROM jsonb_array_elements(p->'results') r;
  RETURN public.mp_catalog_worker(scope || jsonb_build_object('action', 'record_sync_readback',
    'revision', rev::text, 'results', coalesce(rows, '[]'::jsonb)));

 ELSIF act = 'record_visibility' THEN
  IF jsonb_typeof(p->'results') IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'results array required'; END IF;
  RETURN public.mp_catalog_visibility_worker(scope || jsonb_build_object('action', 'record_readback',
    'source', 'stock_publication', 'results', p->'results'));
 END IF;
 RAISE EXCEPTION 'Unsupported stock publisher action';
END $$;
REVOKE ALL ON FUNCTION public.mp_stock_publisher(jsonb) FROM PUBLIC;
COMMIT;
