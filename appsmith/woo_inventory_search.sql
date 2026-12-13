WITH request AS (
  SELECT jsonb_build_object(
    'provider','woocommerce','site_key','danks.store',
    'external_order_id',{{ String(this.params?.external_order_id ?? '') }}::text,
    'line_id',{{ String(this.params?.line_id ?? '') }}::text,
    'query',{{ String(this.params?.query ?? '') }}::text) AS packet
), matches AS MATERIALIZED (
  SELECT packet, public.mp_commerce_assignment_search(packet) AS result
  FROM request
), lookup AS (
  SELECT packet, packet->>'query' AS code
  FROM matches
  WHERE packet->>'query' ~ '^(PROD|LOT)-[A-Za-z0-9-]{1,100}$'
    AND NOT EXISTS (
      SELECT FROM jsonb_array_elements(result->'products') AS candidate
      WHERE candidate->>'product_code' = packet->>'query'
    )
), physical AS (
  SELECT 'product' AS kind, p.nocopk AS id, p.item_id, p.strain_id,
         p.storage_location_id AS location_id, p.use_by, false AS retired,
         nullif(btrim(p.package_size), '') AS size,
         coalesce(p.net_weight_g::text || ' g', p.net_weight_oz::text || ' oz') AS weight
  FROM lookup l JOIN public.products p ON p.product_id = l.code
  WHERE l.code LIKE 'PROD-%'
  UNION ALL
  SELECT 'lot', u.nocopk, u.item_id, u.strain_id, u.location_id, u.use_by,
         u.retired_at IS NOT NULL, u.unit_size::text || ' lb', NULL
  FROM lookup l JOIN public.lots u ON u.lot_id = l.code
  WHERE l.code LIKE 'LOT-%'
), expected AS (
  SELECT o.reservation_confirmed, o.status, o.snapshot, r.quantity,
         s.pool_key, s.source_item_id, s.size_kind, s.size_value,
         e.item_id, e.strain_id
  FROM lookup l
  JOIN public.mp_commerce_orders o ON o.provider = l.packet->>'provider'
    AND o.site_key = l.packet->>'site_key' AND o.external_order_id = l.packet->>'external_order_id'
  LEFT JOIN public.mp_commerce_reservations r USING (provider, site_key, external_order_id)
  LEFT JOIN public.ecommerce e ON e.nocopk = r.ecommerce_id
  LEFT JOIN public.mp_inventory_specs() s ON s.ecommerce_id = r.ecommerce_id
  WHERE r.line_id = l.packet->>'line_id'
), diagnostic AS (
  SELECT jsonb_build_object(
    'code', l.code, 'size', p.size, 'weight', p.weight, 'location', loc.name,
    'reason', CASE
      WHEN p.id IS NULL THEN 'unit_missing'
      WHEN NOT x.reservation_confirmed OR x.quantity IS NULL OR x.quantity <= 0 THEN 'reservation_pending'
      WHEN x.status NOT IN ('processing','completed') OR jsonb_array_length(x.snapshot->'refunds') <> 0 THEN 'order_review'
      WHEN x.pool_key IS NULL OR x.size_kind = 'review' THEN 'mapping_review'
      WHEN EXISTS (SELECT FROM public.mp_commerce_shipped_units sh WHERE sh.kind = p.kind AND sh.unit_id = p.id)
        THEN 'shipped'
      WHEN EXISTS (SELECT FROM public.mp_commerce_inventory_assignments a WHERE a.kind = p.kind AND a.unit_id = p.id)
        OR (p.kind = 'product' AND EXISTS (SELECT FROM public.mp_commerce_picks k WHERE k.product_id = p.id))
        OR (p.kind = 'lot' AND EXISTS (SELECT FROM public.mp_commerce_lot_picks k WHERE k.lot_id = p.id))
        THEN 'picked'
      WHEN p.retired THEN 'retired'
      WHEN p.use_by < CURRENT_DATE THEN 'expired'
      WHEN NOT public.mp_inventory_location_eligible(p.location_id) THEN 'location'
      WHEN p.item_id IS DISTINCT FROM x.item_id AND p.item_id IS DISTINCT FROM x.source_item_id THEN 'item'
      WHEN p.strain_id IS DISTINCT FROM x.strain_id THEN 'strain'
      WHEN u.eligible THEN 'eligible'
      WHEN EXISTS (SELECT FROM public.mp_inventory_units() other WHERE other.kind = p.kind
        AND other.unit_id = p.id AND other.pool_key <> x.pool_key AND other.eligible) THEN 'pool'
      WHEN u.unit_id IS NOT NULL AND (p.kind = 'product' OR EXISTS (
        SELECT FROM public.lots lot WHERE lot.nocopk = p.id AND coalesce(lot.qty, 1) = 1
          AND NOT EXISTS (SELECT FROM public._m2m_products_lots_origin_lots origin WHERE origin.lots_id = p.id)
      )) THEN 'ambiguous_pool'
      WHEN p.kind = 'lot' AND x.size_kind = 'lb'
        AND NOT EXISTS (SELECT FROM public.lots lot WHERE lot.nocopk = p.id AND lot.unit_size = x.size_value)
        THEN 'size'
      ELSE 'pool_spec'
    END) AS detail
  FROM lookup l
  LEFT JOIN physical p ON true
  LEFT JOIN expected x ON true
  LEFT JOIN public.locations loc ON loc.nocopk = p.location_id
  LEFT JOIN public.mp_inventory_units() u ON (u.pool_key, u.kind, u.unit_id) = (x.pool_key, p.kind, p.id)
)
SELECT result || coalesce((SELECT jsonb_build_object('diagnostic', detail) FROM diagnostic), '{}'::jsonb) AS result
FROM matches;
