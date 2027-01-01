-- Read-only catalog review for upgrades and mapping cleanup (#179, #80).
-- Lists every ecommerce listing with its lifecycle, stock pool, holds, orders and UPC findings as one
-- JSON document. It changes nothing, approves nothing and contains no customer data.
-- Needs migration 074. Run: psql -X -qAt -v ON_ERROR_STOP=1 -f schema/pgsql/operations/catalog_review.sql
-- evidence_sha256 is equal for two runs when no listed fact changed, so it can be compared before and
-- after an upgrade.
\set ON_ERROR_STOP on
BEGIN READ ONLY;
SET LOCAL statement_timeout = '60s';
WITH listing AS (
  SELECT e.nocopk AS id, e.name, e.item_id, e.strain_id,
    lower(coalesce(nullif(btrim(e.provider), ''), 'ecwid')) AS provider,
    nullif(btrim(e.site_key), '') AS site_key,
    coalesce(nullif(btrim(e.external_sku), ''), nullif(btrim(e.ecwid_sku), '')) AS sku,
    nullif(btrim(e.external_product_id), '') AS product_id,
    nullif(btrim(e.external_variation_id), '') AS variation_id,
    nullif(btrim(e.erp_item_code), '') AS erp_item_code,
    coalesce(e.sync_enabled, e.sync_to_ecwid, false) AS sync_enabled,
    coalesce(nullif(btrim(e.upc), ''), nullif(btrim(e.ecwid_upc), '')) AS upc_raw,
    public.mp_normalize_gtin_text(coalesce(nullif(e.upc, ''), nullif(e.ecwid_upc, ''))) AS upc,
    m.ecommerce_id IS NOT NULL AS enrolled, m.lifecycle_state, m.sync_paused, m.disable_pending, m.source_key,
    m.abandoned_at IS NOT NULL AS abandoned
  FROM public.ecommerce e LEFT JOIN public.mp_catalog_mappings m ON m.ecommerce_id = e.nocopk
), specs AS MATERIALIZED (
  SELECT * FROM public.mp_inventory_specs()
), reserved AS (
  SELECT s.pool_key, sum(r.quantity) AS quantity
  FROM public.mp_commerce_reservations r JOIN specs s ON s.ecommerce_id = r.ecommerce_id GROUP BY 1
), orders AS (
  SELECT (line->>'ecommerce_id')::bigint AS id, count(DISTINCT (o.provider, o.site_key, o.external_order_id)) AS total
  FROM public.mp_commerce_orders o
  CROSS JOIN LATERAL jsonb_array_elements(coalesce(o.snapshot->'lines', '[]'::jsonb)) line
  WHERE line->>'ecommerce_id' ~ '^[0-9]{1,18}$' GROUP BY 1
), facts AS (
  SELECT l.*, s.pool_key, s.size_kind, coalesce(s.is_owner, false) AS pool_owner,
    -- A GTIN has 8, 12, 13 or 14 digits and a valid check digit.
    l.upc ~ '^([0-9]{8}|[0-9]{12,14})$' AND (
      SELECT sum(substr(reverse(l.upc), i, 1)::int * CASE WHEN i % 2 = 0 THEN 3 ELSE 1 END)
      FROM generate_series(1, length(l.upc)) i) % 10 = 0 AS upc_valid,
    -- Products of two channels may share a code; two different products may not.
    (SELECT jsonb_agg(o.id ORDER BY o.id) FROM listing o LEFT JOIN specs os ON os.ecommerce_id = o.id
     WHERE o.id <> l.id AND o.upc = l.upc AND NOT o.abandoned
       AND os.pool_key IS DISTINCT FROM s.pool_key
       AND (o.erp_item_code IS NULL OR o.erp_item_code IS DISTINCT FROM l.erp_item_code)
       AND (o.sku IS NULL OR upper(o.sku) IS DISTINCT FROM upper(l.sku))) AS upc_conflicts,
    (SELECT jsonb_agg(o.ecommerce_id ORDER BY o.ecommerce_id) FROM specs o WHERE o.pool_key = s.pool_key AND o.ecommerce_id <> l.id) AS aliases,
    (SELECT o.ecommerce_id FROM specs o WHERE o.pool_key = s.pool_key AND o.is_owner) AS owner_id,
    (SELECT jsonb_agg(o.id ORDER BY o.id) FROM listing o WHERE o.id <> l.id AND NOT o.abandoned
       AND (o.provider, o.site_key) IS NOT DISTINCT FROM (l.provider, l.site_key)
       AND (upper(o.sku) = upper(l.sku)
         OR (o.product_id, o.variation_id) IS NOT DISTINCT FROM (l.product_id, l.variation_id) AND l.product_id IS NOT NULL)
    ) AS identity_conflicts,
    coalesce(r.quantity, 0) AS pool_reserved, public.mp_inventory_legacy_hold(l.id) AS pool_legacy_hold,
    public.mp_catalog_open_order_count(l.id) AS open_orders, coalesce(t.total, 0) AS order_references
  FROM listing l LEFT JOIN specs s ON s.ecommerce_id = l.id
  LEFT JOIN reserved r ON r.pool_key = s.pool_key LEFT JOIN orders t ON t.id = l.id
), reviewed AS (
  SELECT f.*, ARRAY(SELECT x.code FROM (VALUES
      (1, 'item_missing', f.item_id IS NULL OR f.pool_key IS NULL),
      (2, 'inventory_specification_unresolved', f.size_kind = 'review'),
      (3, 'sku_missing', f.sync_enabled AND f.sku IS NULL),
      (4, 'product_id_missing', f.sync_enabled AND f.product_id IS NULL),
      (5, 'erp_item_missing', f.sync_enabled AND f.erp_item_code IS NULL),
      (6, 'identity_conflict', f.identity_conflicts IS NOT NULL AND NOT f.abandoned),
      (7, 'source_key_missing', f.enrolled AND f.lifecycle_state = 'active' AND nullif(btrim(f.source_key), '') IS NULL),
      (8, 'active_without_sync', f.lifecycle_state = 'active' AND NOT f.sync_enabled),
      (9, 'pool_owned_by_other', f.sync_enabled AND f.owner_id IS NOT NULL AND f.owner_id <> f.id),
      (10, 'upc_malformed', f.upc IS NOT NULL AND NOT coalesce(f.upc_valid, false)),
      (11, 'upc_not_plain_text', f.upc_raw IS DISTINCT FROM f.upc),
      (12, 'upc_duplicate', f.upc_conflicts IS NOT NULL AND NOT f.abandoned),
      (13, 'upc_missing', f.sync_enabled AND f.upc IS NULL),
      (14, 'upc_not_in_pool', f.upc IS NOT NULL AND NOT EXISTS (SELECT FROM public.ecommerce_upc_pool u WHERE u.upc = f.upc))
    ) x(n, code, hit) WHERE x.hit ORDER BY x.n) AS findings,
    -- What a person decides next. Nothing here changes a listing.
    CASE WHEN f.abandoned THEN 'none'
      WHEN f.enrolled THEN 'none'
      WHEN NOT f.sync_enabled AND f.sku IS NULL AND f.product_id IS NULL THEN 'classify_unlisted'
      WHEN NOT f.sync_enabled THEN 'confirm_disabled'
      WHEN f.sku IS NULL OR f.product_id IS NULL OR f.item_id IS NULL OR f.size_kind = 'review'
        OR f.identity_conflicts IS NOT NULL THEN 'resolve_identity'
      WHEN f.provider <> 'woocommerce' THEN 'confirm_channel'
      ELSE 'review_enrollment' END AS next_step
  FROM facts f
), doc AS (
  SELECT coalesce(jsonb_agg(jsonb_build_object(
      'ecommerce_id', id, 'name', name, 'item_id', item_id, 'strain_id', strain_id, 'provider', provider,
      'site_key', site_key, 'sku', sku, 'product_id', product_id, 'variation_id', variation_id,
      'erp_item_code', erp_item_code, 'sync_enabled', sync_enabled, 'enrolled', enrolled,
      'lifecycle_state', lifecycle_state, 'sync_paused', sync_paused, 'disable_pending', disable_pending,
      'source_key', source_key, 'pool_owner', pool_owner, 'pool_owner_id', owner_id, 'pool_aliases', coalesce(aliases, '[]'),
      'pool_reserved', pool_reserved, 'pool_legacy_hold', pool_legacy_hold, 'open_orders', open_orders,
      'order_references', order_references, 'upc', upc, 'upc_conflicts', coalesce(upc_conflicts, '[]'),
      'identity_conflicts', coalesce(identity_conflicts, '[]'), 'findings', to_jsonb(findings), 'next_step', next_step)
    ORDER BY id), '[]'::jsonb) AS listings FROM reviewed
)
SELECT jsonb_pretty(jsonb_build_object(
  'database', current_database(), 'observed_at', now(),
  'evidence_sha256', encode(sha256(convert_to(listings::text, 'UTF8')), 'hex'),
  'summary', jsonb_build_object(
    'listings', jsonb_array_length(listings),
    'without_lifecycle_row', (SELECT count(*) FROM reviewed WHERE NOT enrolled),
    'selling_without_lifecycle_row', (SELECT count(*) FROM reviewed WHERE NOT enrolled AND sync_enabled),
    'next_steps', (SELECT coalesce(jsonb_object_agg(next_step, n), '{}') FROM (SELECT next_step, count(*) n FROM reviewed GROUP BY 1) q),
    'findings', (SELECT coalesce(jsonb_object_agg(code, n), '{}') FROM (SELECT unnest(findings) code, count(*) n FROM reviewed GROUP BY 1) q)),
  'listings', listings)) FROM doc;
ROLLBACK;
