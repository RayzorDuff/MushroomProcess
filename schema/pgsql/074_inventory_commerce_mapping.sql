-- #145 / #222: Permanent Inventory & Commerce Mapping lifecycle, audit,
-- durable cross-system requests, and restricted operator/worker RPCs.
-- Forward-only migration; preserves 058/059 tracked functions and existing ecommerce rows.
BEGIN;

CREATE TABLE public.mp_catalog_channel_config (
  provider text NOT NULL CHECK (provider ~ '^[a-z0-9_]+$'),
  site_key text NOT NULL CHECK (btrim(site_key) <> ''),
  public_origin text NOT NULL CHECK (public_origin ~ '^https://[^[:space:]/]+$'),
  admin_origin text NOT NULL CHECK (admin_origin ~ '^https://[^[:space:]]+$'),
  erp_origin text NOT NULL CHECK (erp_origin ~ '^https://[^[:space:]/]+$'),
  editorial_sync_mode text NOT NULL DEFAULT 'staging_draft_only'
    CHECK (editorial_sync_mode IN ('staging_draft_only', 'disabled', 'reviewed_production')),
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (provider, site_key)
);

INSERT INTO public.mp_catalog_channel_config
  (provider, site_key, public_origin, admin_origin, erp_origin, editorial_sync_mode)
VALUES
  ('woocommerce', 'danks.store', 'https://dankmushrooms.net', 'https://dankmushrooms.net/wp-admin', 'https://erp.danks.store', 'staging_draft_only')
ON CONFLICT (provider, site_key) DO NOTHING;

CREATE TABLE public.mp_catalog_mappings (
  ecommerce_id bigint PRIMARY KEY REFERENCES public.ecommerce(nocopk),
  lifecycle_state text NOT NULL DEFAULT 'draft'
    CHECK (lifecycle_state IN ('draft', 'review_required', 'active', 'disabled')),
  sync_paused boolean NOT NULL DEFAULT false,
  disable_pending boolean NOT NULL DEFAULT false,
  revision bigint NOT NULL DEFAULT 1 CHECK (revision >= 1),
  recipe_id bigint REFERENCES public.recipes(nocopk),
  size_kind text CHECK (size_kind IS NULL OR size_kind IN ('lb', 'oz', 'g', 'ml')),
  size_value numeric CHECK (size_value IS NULL OR size_value > 0),
  source_key text,
  erp_channel_mapping_name text,
  erp_content_name text,
  erp_public_title text,
  erp_publication_status text,
  erp_editorial_hash text,
  woo_title text,
  woo_status text,
  woo_editorial_hash text,
  editorial_drift_status text NOT NULL DEFAULT 'unknown'
    CHECK (editorial_drift_status IN ('unknown', 'in_sync', 'pending_projection', 'drift_detected', 'staging_only')),
  editorial_drift_detail text,
  last_verified_stock integer,
  last_synced_at timestamptz,
  last_sync_error text,
  last_readback_revision bigint,
  review_note text,
  reviewed_by text,
  reviewed_at timestamptz,
  updated_by text,
  updated_at timestamptz NOT NULL DEFAULT now(),
  CHECK ((size_kind IS NULL) = (size_value IS NULL)),
  CHECK (NOT (lifecycle_state <> 'active' AND sync_paused)),
  CHECK (NOT (lifecycle_state = 'active' AND disable_pending))
);

CREATE UNIQUE INDEX uq_mp_catalog_mappings_source_key
  ON public.mp_catalog_mappings (source_key)
  WHERE source_key IS NOT NULL AND btrim(source_key) <> '';

CREATE TABLE public.mp_catalog_mapping_revisions (
  id bigserial PRIMARY KEY,
  ecommerce_id bigint NOT NULL REFERENCES public.ecommerce(nocopk),
  revision bigint NOT NULL,
  action text NOT NULL CHECK (btrim(action) <> ''),
  actor text NOT NULL CHECK (btrim(actor) <> ''),
  reason text,
  before_state jsonb,
  after_state jsonb,
  receipt_id text,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX ix_mp_catalog_revisions_ec
  ON public.mp_catalog_mapping_revisions (ecommerce_id, id DESC);

CREATE TABLE public.mp_catalog_requests (
  request_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  idempotency_key text NOT NULL UNIQUE CHECK (btrim(idempotency_key) <> ''),
  ecommerce_id bigint REFERENCES public.ecommerce(nocopk),
  request_kind text NOT NULL
    CHECK (request_kind IN ('create_new_product', 'link_existing', 'verify_readback', 'disable_remote', 'editorial_check')),
  provider text NOT NULL DEFAULT 'woocommerce',
  site_key text NOT NULL DEFAULT 'danks.store',
  status text NOT NULL DEFAULT 'pending'
    CHECK (status IN ('pending', 'claimed', 'completed', 'uncertain', 'failed', 'cancelled')),
  payload jsonb NOT NULL DEFAULT '{}'::jsonb,
  result jsonb,
  error text,
  requested_by text NOT NULL CHECK (btrim(requested_by) <> ''),
  reason text,
  claim_token uuid,
  claimed_at timestamptz,
  completed_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX ix_mp_catalog_requests_status
  ON public.mp_catalog_requests (status, created_at DESC);

CREATE FUNCTION public.mp_catalog_revisions_immutable() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  RAISE EXCEPTION 'Catalog mapping revision history is immutable and cannot be modified or deleted';
END;
$$;

CREATE TRIGGER trg_mp_catalog_revisions_immutable
  BEFORE UPDATE OR DELETE ON public.mp_catalog_mapping_revisions
  FOR EACH ROW EXECUTE FUNCTION public.mp_catalog_revisions_immutable();

CREATE FUNCTION public.mp_catalog_guard_ecommerce_delete() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.mp_catalog_mappings WHERE ecommerce_id = OLD.nocopk)
     OR EXISTS (SELECT 1 FROM public.mp_catalog_mapping_revisions WHERE ecommerce_id = OLD.nocopk)
     OR EXISTS (SELECT 1 FROM public.mp_commerce_reservations WHERE ecommerce_id = OLD.nocopk) THEN
    RAISE EXCEPTION 'Cannot delete ecommerce mapping % with lifecycle history or reservations; disable it instead', OLD.nocopk;
  END IF;
  RETURN OLD;
END;
$$;

CREATE TRIGGER trg_mp_catalog_guard_ecommerce_delete
  BEFORE DELETE ON public.ecommerce
  FOR EACH ROW EXECUTE FUNCTION public.mp_catalog_guard_ecommerce_delete();

CREATE FUNCTION public.mp_catalog_has_order_history(p_ec bigint) RETURNS boolean
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.mp_commerce_reservations r WHERE r.ecommerce_id = p_ec
  ) OR EXISTS (
    SELECT 1 FROM public.mp_commerce_orders o
    CROSS JOIN LATERAL jsonb_array_elements(coalesce(o.snapshot->'lines', '[]'::jsonb)) line
    WHERE (line->>'ecommerce_id') ~ '^[0-9]+$' AND (line->>'ecommerce_id')::bigint = p_ec
  );
$$;

CREATE FUNCTION public.mp_catalog_open_order_count(p_ec bigint) RETURNS bigint
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
  SELECT count(DISTINCT (o.provider, o.site_key, o.external_order_id))
  FROM public.mp_commerce_orders o
  CROSS JOIN LATERAL jsonb_array_elements(coalesce(o.snapshot->'lines', '[]'::jsonb)) line
  WHERE (line->>'ecommerce_id') ~ '^[0-9]+$'
    AND (line->>'ecommerce_id')::bigint = p_ec
    AND ((NOT o.fulfilled AND lower(coalesce(o.status, '')) NOT IN ('cancelled','refunded','failed'))
      OR EXISTS (SELECT 1 FROM public.mp_commerce_reservations r
                 WHERE r.ecommerce_id=p_ec AND (r.provider,r.site_key,r.external_order_id) =
                   (o.provider,o.site_key,o.external_order_id))
      OR EXISTS (SELECT 1 FROM public.mp_commerce_inventory_assignments a
                 WHERE (a.provider,a.site_key,a.external_order_id)=(o.provider,o.site_key,o.external_order_id)
                   AND (a.handoff_at IS NULL OR EXISTS (
                     SELECT 1 FROM public.mp_commerce_shipment_delivery d
                     WHERE (d.provider,d.site_key,d.movement_reference)=(a.provider,a.site_key,a.reference)
                       AND d.delivered_at IS NULL))));
$$;

CREATE FUNCTION public.mp_catalog_build_links(
  p_provider text,
  p_site_key text,
  p_product_id text,
  p_variation_id text,
  p_public_url text,
  p_erp_item_code text,
  p_erp_content_name text,
  p_erp_channel_mapping_name text
) RETURNS jsonb
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
  WITH cfg AS (
    SELECT c.public_origin, c.admin_origin, c.erp_origin, c.editorial_sync_mode
    FROM public.mp_catalog_channel_config c
    WHERE c.provider = lower(coalesce(nullif(btrim(p_provider), ''), 'woocommerce'))
      AND c.site_key = coalesce(nullif(btrim(p_site_key), ''), 'danks.store')
    LIMIT 1
  ),
  safe AS (
    SELECT
      cfg.public_origin,
      cfg.admin_origin,
      cfg.erp_origin,
      cfg.editorial_sync_mode,
      CASE WHEN coalesce(p_product_id, '') ~ '^[1-9][0-9]*$' THEN btrim(p_product_id) ELSE NULL END AS prod_id,
      CASE WHEN coalesce(p_variation_id, '') ~ '^[1-9][0-9]*$' THEN btrim(p_variation_id) ELSE NULL END AS var_id,
      nullif(btrim(coalesce(p_erp_item_code, '')), '') AS erp_item,
      nullif(btrim(coalesce(p_erp_content_name, '')), '') AS erp_content,
      nullif(btrim(coalesce(p_erp_channel_mapping_name, '')), '') AS erp_mapping
    FROM cfg
  )
  SELECT coalesce((
    SELECT jsonb_build_object(
      'erp_item_url',
        CASE WHEN erp_item IS NOT NULL AND erp_item !~ '[[:space:]/?#]'
          THEN erp_origin || '/app/item/' || erp_item ELSE NULL END,
      'erp_content_url',
        CASE WHEN coalesce(erp_content, erp_item) IS NOT NULL AND coalesce(erp_content, erp_item) !~ '[[:space:]/?#]'
          THEN erp_origin || '/app/commercial-product-content/' || coalesce(erp_content, erp_item) ELSE NULL END,
      'erp_channel_mapping_url',
        CASE WHEN erp_mapping IS NOT NULL AND erp_mapping !~ '[[:space:]/?#]'
          THEN erp_origin || '/app/commerce-channel-mapping/' || erp_mapping ELSE NULL END,
      'woo_admin_edit_url',
        CASE WHEN prod_id IS NOT NULL
          THEN admin_origin || '/post.php?post=' || prod_id || '&action=edit' ELSE NULL END,
      'woo_variation_note',
        CASE WHEN prod_id IS NOT NULL AND var_id IS NOT NULL
          THEN 'Parent product #' || prod_id || ' · Variation #' || var_id ELSE NULL END,
      'woo_public_url',
        CASE
          WHEN nullif(btrim(coalesce(p_public_url, '')), '') IS NOT NULL
               AND btrim(p_public_url) LIKE public_origin || '/%'
            THEN btrim(p_public_url)
          WHEN prod_id IS NOT NULL
            THEN public_origin || '/?p=' || prod_id
          ELSE NULL
        END,
      'editorial_sync_mode', editorial_sync_mode
    )
    FROM safe
  ), '{}'::jsonb);
$$;

-- Drill-down helper for a single mapping (or arbitrary inventory specification)
CREATE FUNCTION public.mp_catalog_spec_units(
  p_item_id bigint,
  p_strain_id bigint,
  p_status text,
  p_size_kind text DEFAULT NULL,
  p_size_value numeric DEFAULT NULL,
  p_recipe_codes text[] DEFAULT NULL,
  p_pool_key text DEFAULT NULL
) RETURNS jsonb
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
  WITH params AS (
    SELECT
      p_item_id AS item_id,
      coalesce(src.nocopk, p_item_id) AS source_item_id,
      coalesce(p_size_kind, r.size_kind) AS size_kind,
      coalesce(p_size_value, r.size_value) AS size_value,
      coalesce(p_recipe_codes, r.recipe_codes, ARRAY[]::text[]) AS recipe_codes,
      regexp_replace(lower(coalesce(p_status, '')), '[^a-z0-9]', '', 'g') AS stage
    FROM public.items i
    LEFT JOIN public.mp_inventory_item_rules r ON r.legacy_code = i.item_id
    LEFT JOIN public.items src ON src.item_id = r.source_code
    WHERE i.nocopk = p_item_id
  ),
  prod_rows AS (
    SELECT
      'product'::text AS kind,
      p.nocopk AS unit_id,
      coalesce(p.product_id, 'PROD-' || p.nocopk::text) AS code,
      coalesce(loc.name, '(no location)') AS location,
      coalesce(loc.type, '') AS location_type,
      coalesce(p.process_type_mat, '') AS status_detail,
      p.use_by,
      coalesce(
        nullif(btrim(coalesce(p.package_size, '')), ''),
        CASE WHEN p.net_weight_oz IS NOT NULL THEN p.net_weight_oz::text || ' oz'
             WHEN p.net_weight_g IS NOT NULL THEN p.net_weight_g::text || ' g' ELSE '' END
      ) AS size_display,
      (SELECT string_agg(DISTINCT rc.recipe_id, ', ' ORDER BY rc.recipe_id)
       FROM public._m2m_products_lots_origin_lots m
       JOIN public.lots ol ON ol.nocopk = m.lots_id
       JOIN public.recipes rc ON rc.nocopk = ol.recipe_id
       WHERE m.products_id = p.nocopk) AS recipe_display,
      (SELECT a.external_order_id FROM public.mp_commerce_inventory_assignments a
       WHERE a.kind = 'product' AND a.unit_id = p.nocopk LIMIT 1) AS assigned_order,
      EXISTS (SELECT 1 FROM public.mp_commerce_shipped_units su
              WHERE su.kind = 'product' AND su.unit_id = p.nocopk) AS is_shipped_record,
      EXISTS (SELECT 1 FROM public.mp_commerce_picks pk
              WHERE pk.product_id = p.nocopk) AS is_picked,
      CASE
        WHEN regexp_replace(lower(coalesce(loc.name, '')), '[^a-z0-9]', '', 'g') = 'shipped'
             OR EXISTS (SELECT 1 FROM public.mp_commerce_shipped_units su WHERE su.kind = 'product' AND su.unit_id = p.nocopk)
          THEN 'shipped'
        WHEN p.use_by IS NOT NULL AND p.use_by < CURRENT_DATE
          THEN 'expired'
        WHEN NOT public.mp_inventory_location_eligible(p.storage_location_id)
          THEN 'excluded_location'
        WHEN EXISTS (SELECT 1 FROM public.mp_commerce_inventory_assignments a WHERE a.kind = 'product' AND a.unit_id = p.nocopk)
          THEN 'assigned_to_order'
        WHEN EXISTS (SELECT 1 FROM public.mp_commerce_picks pk WHERE pk.product_id = p.nocopk)
          THEN 'picked_for_order'
        WHEN prm.size_kind IS NOT NULL AND prm.size_kind <> 'review'
             AND NOT (public.mp_inventory_product_size(p, prm.size_kind, prm.size_value)
               OR (p.item_id = prm.item_id AND prm.size_kind = 'oz' AND p.net_weight_oz IS NULL
                   AND nullif(btrim(coalesce(p.package_size, '')), '') IS NULL
                   AND (p.net_weight_g IS NULL OR abs(p.net_weight_g - prm.size_value * 28.349523125) <= 0.5)))
          THEN 'size_mismatch'
        WHEN cardinality(prm.recipe_codes) > 0 AND NOT EXISTS (
          SELECT 1 FROM public._m2m_products_lots_origin_lots m
          JOIN public.lots ol ON ol.nocopk = m.lots_id
          JOIN public.recipes rc ON rc.nocopk = ol.recipe_id
          WHERE m.products_id = p.nocopk AND rc.recipe_id = ANY(prm.recipe_codes)
            AND (prm.size_value IS NULL OR ol.unit_size = prm.size_value)
        )
          THEN 'recipe_mismatch'
        WHEN p_pool_key IS NOT NULL AND EXISTS (
          SELECT 1 FROM public.mp_inventory_units() u
          WHERE u.pool_key = p_pool_key AND u.kind = 'product' AND u.unit_id = p.nocopk AND NOT u.eligible
        )
          THEN 'ambiguous_multi_pool'
        ELSE 'eligible'
      END AS exclusion_reason
    FROM params prm
    JOIN public.products p ON p.item_id IN (prm.item_id, prm.source_item_id)
      AND p.strain_id IS NOT DISTINCT FROM p_strain_id
    LEFT JOIN public.locations loc ON loc.nocopk = p.storage_location_id
  ),
  lot_rows AS (
    SELECT
      'lot'::text AS kind,
      l.nocopk AS unit_id,
      coalesce(l.lot_id, 'LOT-' || l.nocopk::text) AS code,
      coalesce(loc.name, '(no location)') AS location,
      coalesce(loc.type, '') AS location_type,
      coalesce(l.status, '') AS status_detail,
      l.use_by,
      CASE WHEN l.unit_size IS NOT NULL THEN l.unit_size::text || ' lb' ELSE '' END AS size_display,
      coalesce(rc.recipe_id, '') AS recipe_display,
      (SELECT a.external_order_id FROM public.mp_commerce_inventory_assignments a
       WHERE a.kind = 'lot' AND a.unit_id = l.nocopk LIMIT 1) AS assigned_order,
      EXISTS (SELECT 1 FROM public.mp_commerce_shipped_units su
              WHERE su.kind = 'lot' AND su.unit_id = l.nocopk) AS is_shipped_record,
      EXISTS (SELECT 1 FROM public.mp_commerce_lot_picks pk
              WHERE pk.lot_id = l.nocopk) AS is_picked,
      CASE
        WHEN regexp_replace(lower(coalesce(loc.name, '')), '[^a-z0-9]', '', 'g') = 'shipped'
             OR EXISTS (SELECT 1 FROM public.mp_commerce_shipped_units su WHERE su.kind = 'lot' AND su.unit_id = l.nocopk)
          THEN 'shipped'
        WHEN l.retired_at IS NOT NULL
          THEN 'retired'
        WHEN EXISTS (SELECT 1 FROM public._m2m_products_lots_origin_lots m WHERE m.lots_id = l.nocopk)
          THEN 'converted_to_product'
        WHEN l.use_by IS NOT NULL AND l.use_by < CURRENT_DATE
          THEN 'expired'
        WHEN coalesce(l.qty, 1) <> 1
          THEN 'qty_not_one'
        WHEN NOT public.mp_inventory_location_eligible(l.location_id)
          THEN 'excluded_location'
        WHEN EXISTS (SELECT 1 FROM public.mp_commerce_inventory_assignments a WHERE a.kind = 'lot' AND a.unit_id = l.nocopk)
          THEN 'assigned_to_order'
        WHEN EXISTS (SELECT 1 FROM public.mp_commerce_lot_picks pk WHERE pk.lot_id = l.nocopk)
          THEN 'picked_for_order'
        WHEN prm.stage <> '' AND NOT (
          CASE prm.stage
            WHEN 'sterilized' THEN regexp_replace(lower(coalesce(l.status, '')), '[^a-z0-9]', '', 'g') IN ('sterilized', 'sealed')
            WHEN 'pasteurized' THEN regexp_replace(lower(coalesce(l.status, '')), '[^a-z0-9]', '', 'g') = 'pasteurized'
            WHEN 'fullycolonized' THEN regexp_replace(lower(coalesce(l.status, '')), '[^a-z0-9]', '', 'g') IN ('fullycolonized', 'fridge', 'coldshock')
            WHEN 'inoculated' THEN regexp_replace(lower(coalesce(l.status, '')), '[^a-z0-9]', '', 'g') IN ('inoculated', 'colonizing')
            ELSE false
          END
        )
          THEN 'wrong_lot_stage'
        WHEN prm.size_kind IS NOT NULL AND prm.size_kind <> 'review'
             AND NOT (prm.size_kind = 'lb' AND l.unit_size = prm.size_value)
          THEN 'size_mismatch'
        WHEN cardinality(prm.recipe_codes) > 0
             AND NOT ((l.item_id = prm.item_id AND l.recipe_id IS NULL) OR coalesce(rc.recipe_id, '') = ANY(prm.recipe_codes))
          THEN 'recipe_mismatch'
        WHEN p_pool_key IS NOT NULL AND EXISTS (
          SELECT 1 FROM public.mp_inventory_units() u
          WHERE u.pool_key = p_pool_key AND u.kind = 'lot' AND u.unit_id = l.nocopk AND NOT u.eligible
        )
          THEN 'ambiguous_multi_pool'
        ELSE 'eligible'
      END AS exclusion_reason
    FROM params prm
    JOIN public.lots l ON l.item_id IN (prm.item_id, prm.source_item_id)
      AND l.strain_id IS NOT DISTINCT FROM p_strain_id
    LEFT JOIN public.locations loc ON loc.nocopk = l.location_id
    LEFT JOIN public.recipes rc ON rc.nocopk = l.recipe_id
  ),
  combined AS (
    SELECT * FROM prod_rows
    UNION ALL
    SELECT * FROM lot_rows
  )
  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'kind', kind,
    'unit_id', unit_id,
    'code', code,
    'location', location,
    'location_type', location_type,
    'status', status_detail,
    'use_by', use_by,
    'size', size_display,
    'recipe', recipe_display,
    'assigned_order', assigned_order,
    'eligible', (exclusion_reason = 'eligible'),
    'exclusion_reason', exclusion_reason
  ) ORDER BY (exclusion_reason <> 'eligible'), kind, code), '[]'::jsonb)
  FROM combined;
$$;

-- Helper snapshot of a mapping row for revision auditing
CREATE FUNCTION public.mp_catalog_mapping_snapshot(p_ec bigint) RETURNS jsonb
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
  SELECT jsonb_build_object(
    'ecommerce_id', e.nocopk,
    'name', e.name,
    'item_id', e.item_id,
    'strain_id', e.strain_id,
    'status', e.status,
    'provider', e.provider,
    'site_key', e.site_key,
    'external_sku', e.external_sku,
    'external_product_id', e.external_product_id,
    'external_variation_id', e.external_variation_id,
    'erp_item_code', e.erp_item_code,
    'sync_enabled', e.sync_enabled,
    'is_primary_public_listing', e.is_primary_public_listing,
    'lifecycle_state', m.lifecycle_state,
    'sync_paused', m.sync_paused,
    'disable_pending', m.disable_pending,
    'revision', m.revision,
    'recipe_id', m.recipe_id,
    'size_kind', m.size_kind,
    'size_value', m.size_value,
    'source_key', m.source_key,
    'erp_content_name', m.erp_content_name,
    'erp_channel_mapping_name', m.erp_channel_mapping_name
  )
  FROM public.ecommerce e
  LEFT JOIN public.mp_catalog_mappings m ON m.ecommerce_id = e.nocopk
  WHERE e.nocopk = p_ec;
$$;

-- Restricted operator RPC (granted ONLY to mp_catalog_operator)
CREATE FUNCTION public.mp_catalog_operator(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  act text := coalesce(nullif(btrim(p->>'action'), ''), 'list');
  who text := nullif(btrim(coalesce(p->>'operator', '')), '');
  reason_txt text := nullif(btrim(coalesce(p->>'reason', '')), '');
  ec_id bigint;
  exp_rev bigint;
  new_rev bigint;
  prov text;
  site text;
  sku text;
  prod_id text;
  var_id text;
  erp_code text;
  src_key text;
  it_id bigint;
  st_id bigint;
  rc_id bigint;
  st_label text;
  sz_kind text;
  sz_val numeric;
  e_row public.ecommerce%ROWTYPE;
  m_row public.mp_catalog_mappings%ROWTYPE;
  before_snap jsonb;
  after_snap jsonb;
  has_hist boolean;
  dup_id bigint;
  overlap_id bigint;
  my_pool text;
  my_size_kind text;
  req_id uuid;
  idem_key text;
  req_payload jsonb;
  units_json jsonb;
  elig_prods bigint;
  elig_lots bigint;
  include_zero boolean := coalesce((p->>'include_zero_stock')::boolean, false);
  filter_provider text := nullif(lower(btrim(coalesce(p->>'provider', ''))), '');
  filter_site text := nullif(btrim(coalesce(p->>'site_key', '')), '');
BEGIN
  IF act = 'list' THEN
    RETURN (
      WITH specs AS (
        SELECT * FROM public.mp_inventory_specs()
      ),
      cat_inv AS (
        SELECT * FROM public.mp_ecommerce_catalog_inventory()
      ),
      net_inv AS (
        SELECT * FROM public.mp_commerce_inventory()
      ),
      mapping_rows AS (
        SELECT
          e.nocopk AS ecommerce_id,
          coalesce(nullif(btrim(e.name), ''), i.name, 'Mapping #' || e.nocopk::text) AS mapping_name,
          e.item_id,
          coalesce(i.item_id, '') AS item_code,
          coalesce(i.name, '(missing item)') AS item_name,
          coalesce(i.category, '') AS item_category,
          e.strain_id,
          coalesce(st.species_strain, '') AS strain_name,
          coalesce(e.status, '') AS lot_status,
          coalesce(m.recipe_id, NULL) AS recipe_id,
          coalesce(rc.recipe_id, array_to_string(s.recipe_codes, ', '), '') AS recipe_spec,
          coalesce(m.size_kind, s.size_kind, '') AS size_kind,
          coalesce(m.size_value, s.size_value) AS size_value,
          coalesce(
            CASE WHEN coalesce(m.size_value, s.size_value) IS NOT NULL
              THEN trim(trailing '.' FROM trim(trailing '0' FROM coalesce(m.size_value, s.size_value)::text)) || ' ' || coalesce(m.size_kind, s.size_kind, '')
            END,
            nullif(btrim(coalesce(i.default_unit_size, '')), ''),
            ''
          ) AS size_display,
          lower(coalesce(nullif(btrim(e.provider), ''), 'ecwid')) AS provider,
          coalesce(nullif(btrim(e.site_key), ''), CASE WHEN lower(coalesce(e.provider, 'ecwid')) = 'woocommerce' THEN 'danks.store' ELSE 'dank_mushrooms' END) AS site_key,
          coalesce(nullif(btrim(e.external_sku), ''), nullif(btrim(e.ecwid_sku), ''), '') AS external_sku,
          coalesce(nullif(btrim(e.external_product_id), ''), '') AS external_product_id,
          coalesce(nullif(btrim(e.external_variation_id), ''), '') AS external_variation_id,
          coalesce(nullif(btrim(e.erp_item_code), ''), '') AS erp_item_code,
          coalesce(m.erp_content_name, nullif(btrim(e.erp_item_code), ''), '') AS erp_content_name,
          coalesce(m.erp_channel_mapping_name, '') AS erp_channel_mapping_name,
          coalesce(m.erp_public_title, '') AS erp_public_title,
          coalesce(m.erp_publication_status, '') AS erp_publication_status,
          coalesce(m.woo_title, '') AS woo_title,
          coalesce(m.woo_status, '') AS woo_status,
          coalesce(m.source_key, '') AS source_key,
          coalesce(e.sync_enabled, e.sync_to_ecwid, false) AS sync_enabled,
          coalesce(e.is_primary_public_listing, false) AS is_primary_public_listing,
          coalesce(s.pool_key, '') AS pool_key,
          coalesce(s.is_owner, false) AS is_pool_owner,
          coalesce(m.lifecycle_state,
            CASE
              WHEN coalesce(e.sync_enabled, e.sync_to_ecwid, false)
                   AND nullif(btrim(coalesce(e.external_sku, e.ecwid_sku, '')), '') IS NOT NULL
                   AND e.item_id IS NOT NULL
                   AND s.size_kind IS DISTINCT FROM 'review'
                THEN 'active'
              WHEN e.item_id IS NULL OR s.size_kind = 'review'
                THEN 'review_required'
              ELSE 'disabled'
            END
          ) AS lifecycle_state,
          coalesce(m.sync_paused, false) AS sync_paused,
          coalesce(m.disable_pending, false) AS disable_pending,
          coalesce(m.revision, 0) AS revision,
          (m.ecommerce_id IS NOT NULL) AS lifecycle_managed,
          coalesce(c.available_from_products, 0) AS eligible_products,
          coalesce(c.available_from_lots, 0) AS eligible_lots,
          coalesce(c.desired_quantity, 0) AS gross_eligible,
          coalesce(public.mp_inventory_reserved(e.nocopk), 0) AS reserved_qty,
          coalesce(
            CASE WHEN s.pool_key IS NOT NULL THEN public.mp_inventory_legacy_hold(e.nocopk) ELSE 0 END,
            0
          ) AS legacy_hold_qty,
          coalesce(n.available_quantity, 0) AS net_sellable_qty,
          public.mp_catalog_open_order_count(e.nocopk) AS open_order_count,
          m.last_verified_stock,
          m.last_synced_at,
          m.last_sync_error,
          coalesce(m.editorial_drift_status, 'unknown') AS editorial_drift_status,
          coalesce(m.editorial_drift_detail, '') AS editorial_drift_detail,
          m.review_note,
          m.reviewed_by,
          m.reviewed_at,
          m.updated_by,
          m.updated_at,
          public.mp_catalog_build_links(
            e.provider, e.site_key, e.external_product_id, e.external_variation_id,
            e.public_url, e.erp_item_code, m.erp_content_name, m.erp_channel_mapping_name
          ) AS links,
          CASE
            WHEN e.item_id IS NULL OR s.size_kind = 'review' THEN 'review_required'
            WHEN coalesce(m.lifecycle_state, '') = 'draft' THEN 'draft'
            WHEN coalesce(m.disable_pending, false) THEN 'disable_pending'
            WHEN coalesce(m.lifecycle_state, '') = 'disabled'
                 OR (m.ecommerce_id IS NULL AND NOT coalesce(e.sync_enabled, e.sync_to_ecwid, false)) THEN 'disabled'
            WHEN coalesce(m.sync_paused, false) THEN 'paused'
            WHEN nullif(btrim(coalesce(e.external_product_id, '')), '') IS NULL
                 OR nullif(btrim(coalesce(e.erp_item_code, '')), '') IS NULL
                 OR nullif(btrim(coalesce(e.external_sku, e.ecwid_sku, '')), '') IS NULL THEN 'incomplete'
            WHEN NOT coalesce(s.is_owner, false) THEN 'shared_pool_alias'
            ELSE 'active'
          END AS display_status
        FROM public.ecommerce e
        LEFT JOIN public.items i ON i.nocopk = e.item_id
        LEFT JOIN public.strains st ON st.nocopk = e.strain_id
        LEFT JOIN public.mp_catalog_mappings m ON m.ecommerce_id = e.nocopk
        LEFT JOIN public.recipes rc ON rc.nocopk = m.recipe_id
        LEFT JOIN specs s ON s.ecommerce_id = e.nocopk
        LEFT JOIN cat_inv c ON c.ecommerce_id = e.nocopk
        LEFT JOIN net_inv n ON n.ecommerce_id = e.nocopk
        WHERE (filter_provider IS NULL OR lower(coalesce(nullif(btrim(e.provider), ''), 'ecwid')) = filter_provider)
          AND (filter_site IS NULL OR coalesce(nullif(btrim(e.site_key), ''), 'dank_mushrooms') = filter_site)
      ),
      -- Unmapped inventory discovery grouped by physical specification (item, strain, stage)
      phys_products AS (
        SELECT
          p.item_id,
          p.strain_id,
          ''::text AS stage,
          count(*) FILTER (WHERE (p.use_by IS NULL OR p.use_by >= CURRENT_DATE)
                             AND public.mp_inventory_location_eligible(p.storage_location_id)) AS elig_products,
          count(*) AS total_products
        FROM public.products p
        WHERE p.item_id IS NOT NULL
        GROUP BY p.item_id, p.strain_id
      ),
      phys_lots AS (
        SELECT
          l.item_id,
          l.strain_id,
          CASE
            WHEN regexp_replace(lower(coalesce(l.status, '')), '[^a-z0-9]', '', 'g') IN ('sterilized', 'sealed') THEN 'Sterilized'
            WHEN regexp_replace(lower(coalesce(l.status, '')), '[^a-z0-9]', '', 'g') = 'pasteurized' THEN 'Pasteurized'
            WHEN regexp_replace(lower(coalesce(l.status, '')), '[^a-z0-9]', '', 'g') IN ('fullycolonized', 'fridge', 'coldshock') THEN 'Fully Colonized'
            WHEN regexp_replace(lower(coalesce(l.status, '')), '[^a-z0-9]', '', 'g') IN ('inoculated', 'colonizing') THEN 'Inoculated'
            ELSE coalesce(nullif(btrim(l.status), ''), '')
          END AS stage,
          count(*) FILTER (WHERE (l.use_by IS NULL OR l.use_by >= CURRENT_DATE)
                             AND l.retired_at IS NULL AND coalesce(l.qty, 1) = 1
                             AND public.mp_inventory_location_eligible(l.location_id)
                             AND NOT EXISTS (SELECT 1 FROM public._m2m_products_lots_origin_lots ox WHERE ox.lots_id = l.nocopk)) AS elig_lots,
          count(*) AS total_lots
        FROM public.lots l
        WHERE l.item_id IS NOT NULL
        GROUP BY 1, 2, 3
      ),
      phys_specs AS (
        SELECT
          coalesce(pp.item_id, pl.item_id) AS item_id,
          coalesce(pp.strain_id, pl.strain_id) AS strain_id,
          coalesce(pl.stage, pp.stage, '') AS lot_status,
          coalesce(pp.elig_products, 0) AS elig_products,
          coalesce(pl.elig_lots, 0) AS elig_lots,
          coalesce(pp.total_products, 0) AS total_products,
          coalesce(pl.total_lots, 0) AS total_lots
        FROM phys_products pp
        FULL OUTER JOIN phys_lots pl
          ON pl.item_id = pp.item_id
         AND pl.strain_id IS NOT DISTINCT FROM pp.strain_id
         AND pl.stage = pp.stage
      ),
      woo_matches AS (
        SELECT
          ps.item_id,
          ps.strain_id,
          ps.lot_status,
          ps.elig_products,
          ps.elig_lots,
          ps.total_products,
          ps.total_lots,
          i.item_id AS item_code,
          i.name AS item_name,
          i.category AS item_category,
          coalesce(i.default_unit_size, '') AS default_size,
          coalesce(st.species_strain, '') AS strain_name,
          EXISTS (SELECT 1 FROM public.mp_inventory_item_rules r WHERE r.source_code = i.item_id) AS is_shared_source_item,
          (SELECT count(*) FROM mapping_rows mr
           WHERE mr.provider = 'woocommerce'
             AND (mr.item_id = ps.item_id OR EXISTS (
               SELECT 1 FROM public.mp_inventory_item_rules r
               JOIN public.items li ON li.item_id = r.legacy_code
               WHERE r.source_code = i.item_id AND mr.item_id = li.nocopk
             ))
             AND mr.strain_id IS NOT DISTINCT FROM ps.strain_id
             AND (ps.lot_status = '' OR regexp_replace(lower(mr.lot_status), '[^a-z0-9]', '', 'g') = regexp_replace(lower(ps.lot_status), '[^a-z0-9]', '', 'g'))
             AND mr.display_status = 'active') AS active_woo_count,
          (SELECT count(*) FROM mapping_rows mr
           WHERE mr.provider = 'woocommerce'
             AND mr.item_id = ps.item_id
             AND mr.strain_id IS NOT DISTINCT FROM ps.strain_id
             AND (ps.lot_status = '' OR regexp_replace(lower(mr.lot_status), '[^a-z0-9]', '', 'g') = regexp_replace(lower(ps.lot_status), '[^a-z0-9]', '', 'g'))
             AND mr.display_status IN ('disabled', 'disable_pending')) AS disabled_woo_count,
          (SELECT count(*) FROM mapping_rows mr
           WHERE mr.provider = 'woocommerce'
             AND mr.item_id = ps.item_id
             AND mr.strain_id IS NOT DISTINCT FROM ps.strain_id
             AND (ps.lot_status = '' OR regexp_replace(lower(mr.lot_status), '[^a-z0-9]', '', 'g') = regexp_replace(lower(ps.lot_status), '[^a-z0-9]', '', 'g'))
             AND mr.display_status IN ('draft', 'incomplete', 'review_required')) AS incomplete_woo_count,
          (SELECT count(*) FROM mapping_rows mr
           WHERE mr.provider = 'woocommerce'
             AND mr.item_id = ps.item_id
             AND mr.strain_id IS NOT DISTINCT FROM ps.strain_id
             AND mr.external_product_id = '') AS missing_woo_id_count,
          (SELECT count(*) FROM mapping_rows mr
           WHERE mr.provider = 'woocommerce'
             AND mr.item_id = ps.item_id
             AND mr.strain_id IS NOT DISTINCT FROM ps.strain_id
             AND mr.erp_item_code = '') AS missing_erp_count,
          (SELECT count(*) FROM mapping_rows mr
           WHERE mr.provider <> 'woocommerce'
             AND mr.item_id = ps.item_id
             AND mr.strain_id IS NOT DISTINCT FROM ps.strain_id
             AND mr.display_status = 'active') AS other_channel_count
        FROM phys_specs ps
        JOIN public.items i ON i.nocopk = ps.item_id
        LEFT JOIN public.strains st ON st.nocopk = ps.strain_id
        WHERE (include_zero OR (ps.elig_products + ps.elig_lots) > 0)
      ),
      unmapped_rows AS (
        SELECT
          wm.*,
          CASE
            WHEN wm.active_woo_count > 1 THEN 'ambiguous_mapping'
            WHEN wm.is_shared_source_item AND wm.active_woo_count = 0 THEN 'review_required'
            WHEN wm.disabled_woo_count > 0 THEN 'disabled_mapping_exists'
            WHEN wm.incomplete_woo_count > 0 AND wm.missing_woo_id_count > 0 THEN 'missing_woo_identity'
            WHEN wm.incomplete_woo_count > 0 AND wm.missing_erp_count > 0 THEN 'missing_erp_relationship'
            WHEN wm.incomplete_woo_count > 0 THEN 'review_required'
            WHEN wm.other_channel_count > 0 THEN 'shared_pool_alias'
            ELSE 'unmapped'
          END AS discovery_status
        FROM woo_matches wm
        WHERE wm.active_woo_count <> 1
      )
      SELECT jsonb_build_object(
        'mappings', coalesce((SELECT jsonb_agg(to_jsonb(mr) ORDER BY (mr.display_status <> 'active'), mr.provider, mr.item_name, mr.ecommerce_id) FROM mapping_rows mr), '[]'::jsonb),
        'unmapped', coalesce((SELECT jsonb_agg(to_jsonb(ur) ORDER BY (ur.elig_products + ur.elig_lots) DESC, ur.item_name, ur.strain_name) FROM unmapped_rows ur), '[]'::jsonb),
        'activity', coalesce((
          SELECT jsonb_agg(jsonb_build_object(
            'id', r.id,
            'ecommerce_id', r.ecommerce_id,
            'mapping_name', coalesce(e.name, 'Mapping #' || r.ecommerce_id::text),
            'revision', r.revision,
            'action', r.action,
            'actor', r.actor,
            'reason', r.reason,
            'receipt_id', r.receipt_id,
            'created_at', r.created_at
          ) ORDER BY r.id DESC)
          FROM (SELECT * FROM public.mp_catalog_mapping_revisions ORDER BY id DESC LIMIT 150) r
          LEFT JOIN public.ecommerce e ON e.nocopk = r.ecommerce_id
        ), '[]'::jsonb),
        'requests', coalesce((
          SELECT jsonb_agg(jsonb_build_object(
            'request_id', q.request_id,
            'idempotency_key', q.idempotency_key,
            'ecommerce_id', q.ecommerce_id,
            'request_kind', q.request_kind,
            'provider', q.provider,
            'site_key', q.site_key,
            'status', q.status,
            'requested_by', q.requested_by,
            'reason', q.reason,
            'error', q.error,
            'result', q.result,
            'created_at', q.created_at,
            'completed_at', q.completed_at
          ) ORDER BY q.created_at DESC)
          FROM (SELECT * FROM public.mp_catalog_requests ORDER BY created_at DESC LIMIT 100) q
        ), '[]'::jsonb),
        'lookups', jsonb_build_object(
          'items', coalesce((SELECT jsonb_agg(jsonb_build_object('id', nocopk, 'code', item_id, 'name', name, 'category', category, 'default_size', default_unit_size) ORDER BY name) FROM public.items WHERE active IS DISTINCT FROM false), '[]'::jsonb),
          'strains', coalesce((SELECT jsonb_agg(jsonb_build_object('id', nocopk, 'code', strain_id, 'name', species_strain) ORDER BY species_strain) FROM public.strains WHERE active IS DISTINCT FROM false), '[]'::jsonb),
          'recipes', coalesce((SELECT jsonb_agg(jsonb_build_object('id', nocopk, 'code', recipe_id, 'name', name, 'category', category) ORDER BY name) FROM public.recipes WHERE active IS DISTINCT FROM false), '[]'::jsonb),
          'statuses', jsonb_build_array('Sterilized', 'Pasteurized', 'Fully Colonized', 'Inoculated', ''),
          'channels', coalesce((SELECT jsonb_agg(to_jsonb(c) ORDER BY c.provider, c.site_key) FROM public.mp_catalog_channel_config c), '[]'::jsonb)
        ),
        'summary', jsonb_build_object(
          'total_mappings', (SELECT count(*) FROM mapping_rows),
          'active_mappings', (SELECT count(*) FROM mapping_rows WHERE display_status = 'active'),
          'paused_mappings', (SELECT count(*) FROM mapping_rows WHERE display_status = 'paused'),
          'disabled_mappings', (SELECT count(*) FROM mapping_rows WHERE display_status IN ('disabled', 'disable_pending')),
          'draft_or_incomplete', (SELECT count(*) FROM mapping_rows WHERE display_status IN ('draft', 'incomplete', 'review_required')),
          'unmapped_specs', (SELECT count(*) FROM unmapped_rows WHERE discovery_status = 'unmapped'),
          'editorial_drift_count', (SELECT count(*) FROM mapping_rows WHERE editorial_drift_status IN ('drift_detected', 'pending_projection'))
        )
      )
    );
  END IF;

  IF act = 'drilldown' THEN
    IF p ? 'ecommerce_id' AND nullif(btrim(coalesce(p->>'ecommerce_id', '')), '') IS NOT NULL THEN
      ec_id := (p->>'ecommerce_id')::bigint;
      SELECT * INTO STRICT e_row FROM public.ecommerce WHERE nocopk = ec_id;
      SELECT * INTO m_row FROM public.mp_catalog_mappings WHERE ecommerce_id = ec_id;
      SELECT s.pool_key, s.size_kind, s.size_value, s.recipe_codes
        INTO my_pool, sz_kind, sz_val
      FROM public.mp_inventory_specs() s WHERE s.ecommerce_id = ec_id;
      units_json := public.mp_catalog_spec_units(
        e_row.item_id, e_row.strain_id, e_row.status,
        coalesce(m_row.size_kind, sz_kind), coalesce(m_row.size_value, sz_val),
        (SELECT CASE WHEN m_row.recipe_id IS NOT NULL THEN ARRAY[(SELECT recipe_id FROM public.recipes WHERE nocopk = m_row.recipe_id)] ELSE s.recipe_codes END
         FROM public.mp_inventory_specs() s WHERE s.ecommerce_id = ec_id),
        my_pool
      );
      RETURN jsonb_build_object(
        'ecommerce_id', ec_id,
        'pool_key', my_pool,
        'reserved_qty', coalesce(public.mp_inventory_reserved(ec_id), 0),
        'legacy_hold_qty', coalesce(CASE WHEN my_pool IS NOT NULL THEN public.mp_inventory_legacy_hold(ec_id) ELSE 0 END, 0),
        'open_order_count', public.mp_catalog_open_order_count(ec_id),
        'units', units_json
      );
    ELSE
      it_id := (p->>'item_id')::bigint;
      st_id := CASE WHEN nullif(btrim(coalesce(p->>'strain_id', '')), '') IS NOT NULL THEN (p->>'strain_id')::bigint ELSE NULL END;
      st_label := coalesce(p->>'status', '');
      units_json := public.mp_catalog_spec_units(it_id, st_id, st_label, nullif(btrim(coalesce(p->>'size_kind', '')), ''),
        CASE WHEN nullif(btrim(coalesce(p->>'size_value', '')), '') IS NOT NULL THEN (p->>'size_value')::numeric ELSE NULL END,
        NULL, NULL);
      RETURN jsonb_build_object('item_id', it_id, 'strain_id', st_id, 'status', st_label, 'units', units_json);
    END IF;
  END IF;

  IF act = 'preview' THEN
    it_id := (p->>'item_id')::bigint;
    IF it_id IS NULL THEN RAISE EXCEPTION 'Inventory item required for preview'; END IF;
    st_id := CASE WHEN nullif(btrim(coalesce(p->>'strain_id', '')), '') IS NOT NULL THEN (p->>'strain_id')::bigint ELSE NULL END;
    st_label := coalesce(p->>'status', '');
    rc_id := CASE WHEN nullif(btrim(coalesce(p->>'recipe_id', '')), '') IS NOT NULL THEN (p->>'recipe_id')::bigint ELSE NULL END;
    sz_kind := nullif(btrim(coalesce(p->>'size_kind', '')), '');
    sz_val := CASE WHEN nullif(btrim(coalesce(p->>'size_value', '')), '') IS NOT NULL THEN (p->>'size_value')::numeric ELSE NULL END;
    ec_id := CASE WHEN nullif(btrim(coalesce(p->>'ecommerce_id', '')), '') IS NOT NULL THEN (p->>'ecommerce_id')::bigint ELSE NULL END;
    prov := lower(coalesce(nullif(btrim(p->>'provider'), ''), 'woocommerce'));
    site := coalesce(nullif(btrim(p->>'site_key'), ''), 'danks.store');
    sku := nullif(btrim(coalesce(p->>'external_sku', '')), '');
    prod_id := nullif(btrim(coalesce(p->>'external_product_id', '')), '');
    var_id := nullif(btrim(coalesce(p->>'external_variation_id', '')), '');

    units_json := public.mp_catalog_spec_units(
      it_id, st_id, st_label, sz_kind, sz_val,
      CASE WHEN rc_id IS NOT NULL THEN ARRAY[(SELECT recipe_id FROM public.recipes WHERE nocopk = rc_id)] ELSE NULL END,
      NULL
    );
    SELECT
      count(*) FILTER (WHERE (u->>'kind') = 'product' AND (u->>'eligible')::boolean),
      count(*) FILTER (WHERE (u->>'kind') = 'lot' AND (u->>'eligible')::boolean)
      INTO elig_prods, elig_lots
    FROM jsonb_array_elements(units_json) u;

    RETURN jsonb_build_object(
      'eligible_products', elig_prods,
      'eligible_lots', elig_lots,
      'gross_eligible', elig_prods + elig_lots,
      'units', units_json,
      'duplicate_sku_ids', coalesce((
        SELECT jsonb_agg(e.nocopk) FROM public.ecommerce e
        WHERE sku IS NOT NULL
          AND lower(coalesce(nullif(btrim(e.provider), ''), 'ecwid')) = prov
          AND coalesce(nullif(btrim(e.site_key), ''), 'dank_mushrooms') = site
          AND upper(coalesce(nullif(btrim(e.external_sku), ''), nullif(btrim(e.ecwid_sku), ''), '')) = upper(sku)
          AND e.nocopk IS DISTINCT FROM ec_id
      ), '[]'::jsonb),
      'duplicate_target_ids', coalesce((
        SELECT jsonb_agg(e.nocopk) FROM public.ecommerce e
        WHERE prod_id IS NOT NULL
          AND lower(coalesce(nullif(btrim(e.provider), ''), 'ecwid')) = prov
          AND coalesce(nullif(btrim(e.site_key), ''), 'dank_mushrooms') = site
          AND coalesce(nullif(btrim(e.external_product_id), ''), '') = prod_id
          AND coalesce(nullif(btrim(e.external_variation_id), ''), '') = coalesce(var_id, '')
          AND e.nocopk IS DISTINCT FROM ec_id
      ), '[]'::jsonb),
      'overlapping_pool_ids', coalesce((
        SELECT jsonb_agg(e.nocopk) FROM public.ecommerce e
        LEFT JOIN public.mp_catalog_mappings m ON m.ecommerce_id = e.nocopk
        WHERE e.item_id = it_id
          AND e.strain_id IS NOT DISTINCT FROM st_id
          AND regexp_replace(lower(coalesce(e.status, '')), '[^a-z0-9]', '', 'g') = regexp_replace(lower(st_label), '[^a-z0-9]', '', 'g')
          AND lower(coalesce(nullif(btrim(e.provider), ''), 'ecwid')) = prov
          AND coalesce(nullif(btrim(e.site_key), ''), 'dank_mushrooms') = site
          AND e.nocopk IS DISTINCT FROM ec_id
          AND coalesce(m.lifecycle_state, CASE WHEN coalesce(e.sync_enabled, false) THEN 'active' ELSE 'disabled' END) <> 'disabled'
      ), '[]'::jsonb)
    );
  END IF;

  -- All mutations require operator identity and serialized catalog lock
  IF who IS NULL THEN RAISE EXCEPTION 'Operator identity required'; END IF;
  PERFORM pg_advisory_xact_lock(520075);
  PERFORM pg_advisory_xact_lock(520074);
  PERFORM pg_advisory_xact_lock(520052);

  IF act = 'create_draft' THEN
    it_id := (p->>'item_id')::bigint;
    IF it_id IS NULL OR NOT EXISTS (SELECT 1 FROM public.items WHERE nocopk = it_id) THEN
      RAISE EXCEPTION 'Valid inventory item required';
    END IF;
    st_id := CASE WHEN nullif(btrim(coalesce(p->>'strain_id', '')), '') IS NOT NULL THEN (p->>'strain_id')::bigint ELSE NULL END;
    IF st_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.strains WHERE nocopk = st_id) THEN
      RAISE EXCEPTION 'Valid strain required';
    END IF;
    rc_id := CASE WHEN nullif(btrim(coalesce(p->>'recipe_id', '')), '') IS NOT NULL THEN (p->>'recipe_id')::bigint ELSE NULL END;
    IF rc_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.recipes WHERE nocopk = rc_id) THEN
      RAISE EXCEPTION 'Valid recipe required';
    END IF;
    prov := lower(coalesce(nullif(btrim(p->>'provider'), ''), 'woocommerce'));
    site := coalesce(nullif(btrim(p->>'site_key'), ''), 'danks.store');
    st_label := coalesce(nullif(btrim(coalesce(p->>'status', '')), ''), '');
    sz_kind := nullif(btrim(coalesce(p->>'size_kind', '')), '');
    sz_val := CASE WHEN nullif(btrim(coalesce(p->>'size_value', '')), '') IS NOT NULL THEN (p->>'size_value')::numeric ELSE NULL END;
    sku := nullif(btrim(coalesce(p->>'external_sku', '')), '');
    prod_id := nullif(btrim(coalesce(p->>'external_product_id', '')), '');
    var_id := nullif(btrim(coalesce(p->>'external_variation_id', '')), '');
    erp_code := nullif(btrim(coalesce(p->>'erp_item_code', '')), '');
    src_key := nullif(btrim(coalesce(p->>'source_key', '')), '');

    IF prod_id IS NOT NULL AND prod_id !~ '^[1-9][0-9]*$' THEN
      RAISE EXCEPTION 'WooCommerce product ID must be numeric';
    END IF;
    IF var_id IS NOT NULL AND var_id !~ '^[1-9][0-9]*$' THEN
      RAISE EXCEPTION 'WooCommerce variation ID must be numeric';
    END IF;
    IF var_id IS NOT NULL AND prod_id IS NULL THEN
      RAISE EXCEPTION 'Parent WooCommerce product ID required for variation mapping';
    END IF;

    -- Prevent duplicate Woo target or SKU in same provider/site
    IF prod_id IS NOT NULL THEN
      SELECT e.nocopk INTO dup_id FROM public.ecommerce e
      WHERE lower(coalesce(nullif(btrim(e.provider), ''), 'ecwid')) = prov
        AND coalesce(nullif(btrim(e.site_key), ''), 'dank_mushrooms') = site
        AND coalesce(nullif(btrim(e.external_product_id), ''), '') = prod_id
        AND coalesce(nullif(btrim(e.external_variation_id), ''), '') = coalesce(var_id, '')
      LIMIT 1;
      IF dup_id IS NOT NULL THEN
        RAISE EXCEPTION 'Duplicate channel target already mapped on ecommerce_id %', dup_id;
      END IF;
    END IF;
    IF sku IS NOT NULL THEN
      SELECT e.nocopk INTO dup_id FROM public.ecommerce e
      WHERE lower(coalesce(nullif(btrim(e.provider), ''), 'ecwid')) = prov
        AND coalesce(nullif(btrim(e.site_key), ''), 'dank_mushrooms') = site
        AND upper(coalesce(nullif(btrim(e.external_sku), ''), nullif(btrim(e.ecwid_sku), ''), '')) = upper(sku)
      LIMIT 1;
      IF dup_id IS NOT NULL THEN
        RAISE EXCEPTION 'Duplicate SKU % already mapped on ecommerce_id %', sku, dup_id;
      END IF;
    END IF;

    INSERT INTO public.ecommerce
      (name, item_id, strain_id, status, provider, site_key, external_sku,
       external_product_id, external_variation_id, erp_item_code,
       sync_enabled, is_primary_public_listing)
    VALUES
      (coalesce(nullif(btrim(coalesce(p->>'name', '')), ''), (SELECT name FROM public.items WHERE nocopk = it_id)),
       it_id, st_id, nullif(st_label, ''), prov, site, sku, prod_id, var_id, erp_code,
       false, false)
    RETURNING nocopk INTO ec_id;

    INSERT INTO public.mp_catalog_mappings
      (ecommerce_id, lifecycle_state, revision, recipe_id, size_kind, size_value,
       source_key, erp_content_name, erp_channel_mapping_name, review_note, updated_by, updated_at)
    VALUES
      (ec_id, 'draft', 1, rc_id, sz_kind, sz_val, src_key,
       nullif(btrim(coalesce(p->>'erp_content_name', erp_code, '')), ''),
       nullif(btrim(coalesce(p->>'erp_channel_mapping_name', '')), ''),
       reason_txt, who, now());

    after_snap := public.mp_catalog_mapping_snapshot(ec_id);
    INSERT INTO public.mp_catalog_mapping_revisions
      (ecommerce_id, revision, action, actor, reason, before_state, after_state)
    VALUES (ec_id, 1, 'create_draft', who, coalesce(reason_txt, 'Created draft mapping'), NULL, after_snap);

    RETURN jsonb_build_object('ok', true, 'ecommerce_id', ec_id, 'revision', 1, 'lifecycle_state', 'draft');
  END IF;

  -- Actions below operate on an existing ecommerce_id with optimistic revision check
  ec_id := (p->>'ecommerce_id')::bigint;
  IF ec_id IS NULL THEN RAISE EXCEPTION 'ecommerce_id required'; END IF;
  SELECT * INTO STRICT e_row FROM public.ecommerce WHERE nocopk = ec_id FOR UPDATE;
  SELECT * INTO m_row FROM public.mp_catalog_mappings WHERE ecommerce_id = ec_id FOR UPDATE;
  exp_rev := (p->>'expected_revision')::bigint;
  IF exp_rev IS NULL THEN RAISE EXCEPTION 'expected_revision required for concurrency control'; END IF;
  IF coalesce(m_row.revision, 0) <> exp_rev THEN
    RAISE EXCEPTION 'Stale mapping revision: expected %, current %', exp_rev, coalesce(m_row.revision, 0);
  END IF;
  before_snap := public.mp_catalog_mapping_snapshot(ec_id);
  new_rev := coalesce(m_row.revision, 0) + 1;

  IF act IN ('update_draft', 'link_existing') THEN
    IF m_row.ecommerce_id IS NOT NULL AND m_row.lifecycle_state = 'active' THEN
      RAISE EXCEPTION 'Disable active mapping before editing its identity or inventory specification';
    END IF;
    has_hist := public.mp_catalog_has_order_history(ec_id);

    it_id := CASE WHEN p ? 'item_id' AND nullif(btrim(coalesce(p->>'item_id', '')), '') IS NOT NULL THEN (p->>'item_id')::bigint ELSE e_row.item_id END;
    st_id := CASE WHEN p ? 'strain_id' THEN (CASE WHEN nullif(btrim(coalesce(p->>'strain_id', '')), '') IS NOT NULL THEN (p->>'strain_id')::bigint ELSE NULL END) ELSE e_row.strain_id END;
    st_label := CASE WHEN p ? 'status' THEN nullif(btrim(coalesce(p->>'status', '')), '') ELSE e_row.status END;
    prov := lower(coalesce(nullif(btrim(coalesce(p->>'provider', e_row.provider, '')), ''), 'woocommerce'));
    site := coalesce(nullif(btrim(coalesce(p->>'site_key', e_row.site_key, '')), ''), 'danks.store');
    sku := CASE WHEN p ? 'external_sku' THEN nullif(btrim(coalesce(p->>'external_sku', '')), '') ELSE e_row.external_sku END;
    prod_id := CASE WHEN p ? 'external_product_id' THEN nullif(btrim(coalesce(p->>'external_product_id', '')), '') ELSE e_row.external_product_id END;
    var_id := CASE WHEN p ? 'external_variation_id' THEN nullif(btrim(coalesce(p->>'external_variation_id', '')), '') ELSE e_row.external_variation_id END;
    erp_code := CASE WHEN p ? 'erp_item_code' THEN nullif(btrim(coalesce(p->>'erp_item_code', '')), '') ELSE e_row.erp_item_code END;
    src_key := CASE WHEN p ? 'source_key' THEN nullif(btrim(coalesce(p->>'source_key', '')), '') ELSE m_row.source_key END;
    rc_id := CASE WHEN p ? 'recipe_id' THEN (CASE WHEN nullif(btrim(coalesce(p->>'recipe_id', '')), '') IS NOT NULL THEN (p->>'recipe_id')::bigint ELSE NULL END) ELSE m_row.recipe_id END;
    sz_kind := CASE WHEN p ? 'size_kind' THEN nullif(btrim(coalesce(p->>'size_kind', '')), '') ELSE m_row.size_kind END;
    sz_val := CASE WHEN p ? 'size_value' THEN (CASE WHEN nullif(btrim(coalesce(p->>'size_value', '')), '') IS NOT NULL THEN (p->>'size_value')::numeric ELSE NULL END) ELSE m_row.size_value END;

    IF has_hist AND (
      prov IS DISTINCT FROM lower(coalesce(e_row.provider, ''))
      OR site IS DISTINCT FROM coalesce(e_row.site_key, '')
      OR prod_id IS DISTINCT FROM e_row.external_product_id
      OR var_id IS DISTINCT FROM e_row.external_variation_id
      OR sku IS DISTINCT FROM e_row.external_sku
      OR erp_code IS DISTINCT FROM e_row.erp_item_code
    ) THEN
      RAISE EXCEPTION 'Cannot alter channel or ERP identity on mapping % with historical orders or reservations; create a new mapping instead', ec_id;
    END IF;

    IF prod_id IS NOT NULL AND prod_id !~ '^[1-9][0-9]*$' THEN
      RAISE EXCEPTION 'WooCommerce product ID must be numeric';
    END IF;
    IF var_id IS NOT NULL AND var_id !~ '^[1-9][0-9]*$' THEN
      RAISE EXCEPTION 'WooCommerce variation ID must be numeric';
    END IF;
    IF var_id IS NOT NULL AND prod_id IS NULL THEN
      RAISE EXCEPTION 'Parent WooCommerce product ID required for variation mapping';
    END IF;

    IF prod_id IS NOT NULL THEN
      SELECT e.nocopk INTO dup_id FROM public.ecommerce e
      WHERE e.nocopk <> ec_id
        AND lower(coalesce(nullif(btrim(e.provider), ''), 'ecwid')) = prov
        AND coalesce(nullif(btrim(e.site_key), ''), 'dank_mushrooms') = site
        AND coalesce(nullif(btrim(e.external_product_id), ''), '') = prod_id
        AND coalesce(nullif(btrim(e.external_variation_id), ''), '') = coalesce(var_id, '')
      LIMIT 1;
      IF dup_id IS NOT NULL THEN
        RAISE EXCEPTION 'Duplicate channel target already mapped on ecommerce_id %', dup_id;
      END IF;
    END IF;
    IF sku IS NOT NULL THEN
      SELECT e.nocopk INTO dup_id FROM public.ecommerce e
      WHERE e.nocopk <> ec_id
        AND lower(coalesce(nullif(btrim(e.provider), ''), 'ecwid')) = prov
        AND coalesce(nullif(btrim(e.site_key), ''), 'dank_mushrooms') = site
        AND upper(coalesce(nullif(btrim(e.external_sku), ''), nullif(btrim(e.ecwid_sku), ''), '')) = upper(sku)
      LIMIT 1;
      IF dup_id IS NOT NULL THEN
        RAISE EXCEPTION 'Duplicate SKU % already mapped on ecommerce_id %', sku, dup_id;
      END IF;
    END IF;

    UPDATE public.ecommerce
    SET name = coalesce(nullif(btrim(coalesce(p->>'name', '')), ''), name),
        item_id = it_id,
        strain_id = st_id,
        status = st_label,
        provider = prov,
        site_key = site,
        external_sku = sku,
        external_product_id = prod_id,
        external_variation_id = var_id,
        erp_item_code = erp_code,
        nc_updated_at = now()
    WHERE nocopk = ec_id;

    INSERT INTO public.mp_catalog_mappings
      (ecommerce_id, lifecycle_state, revision, recipe_id, size_kind, size_value,
       source_key, erp_content_name, erp_channel_mapping_name, review_note, updated_by, updated_at)
    VALUES
      (ec_id, coalesce(m_row.lifecycle_state, 'draft'), new_rev, rc_id, sz_kind, sz_val, src_key,
       CASE WHEN p ? 'erp_content_name' THEN nullif(btrim(coalesce(p->>'erp_content_name', '')), '') ELSE coalesce(m_row.erp_content_name, erp_code) END,
       CASE WHEN p ? 'erp_channel_mapping_name' THEN nullif(btrim(coalesce(p->>'erp_channel_mapping_name', '')), '') ELSE m_row.erp_channel_mapping_name END,
       coalesce(reason_txt, m_row.review_note), who, now())
    ON CONFLICT (ecommerce_id) DO UPDATE SET
      revision = EXCLUDED.revision,
      recipe_id = EXCLUDED.recipe_id,
      size_kind = EXCLUDED.size_kind,
      size_value = EXCLUDED.size_value,
      source_key = EXCLUDED.source_key,
      erp_content_name = EXCLUDED.erp_content_name,
      erp_channel_mapping_name = EXCLUDED.erp_channel_mapping_name,
      review_note = EXCLUDED.review_note,
      updated_by = EXCLUDED.updated_by,
      updated_at = now();

    after_snap := public.mp_catalog_mapping_snapshot(ec_id);
    INSERT INTO public.mp_catalog_mapping_revisions
      (ecommerce_id, revision, action, actor, reason, before_state, after_state)
    VALUES (ec_id, new_rev, act, who, coalesce(reason_txt, act), before_snap, after_snap);

    RETURN jsonb_build_object('ok', true, 'ecommerce_id', ec_id, 'revision', new_rev);
  END IF;

  IF act = 'request_new_product' THEN
    idem_key := nullif(btrim(coalesce(p->>'idempotency_key', '')), '');
    IF idem_key IS NULL THEN RAISE EXCEPTION 'idempotency_key required for product creation request'; END IF;
    -- Idempotent replay returns existing request without duplicate queueing
    SELECT request_id INTO req_id FROM public.mp_catalog_requests WHERE idempotency_key = idem_key;
    IF req_id IS NOT NULL THEN
      RETURN jsonb_build_object('ok', true, 'request_id', req_id, 'duplicate', true);
    END IF;
    req_payload := p->'product';
    IF jsonb_typeof(req_payload) IS DISTINCT FROM 'object' THEN
      RAISE EXCEPTION 'Reviewed product payload object required';
    END IF;
    IF nullif(btrim(coalesce(req_payload->>'public_title', '')), '') IS NULL
       OR nullif(btrim(coalesce(req_payload->>'sku', '')), '') IS NULL
       OR nullif(btrim(coalesce(req_payload->>'uom', '')), '') IS NULL
       OR nullif(btrim(coalesce(req_payload->>'category', '')), '') IS NULL
       OR nullif(btrim(coalesce(req_payload->>'currency', '')), '') IS NULL
       OR nullif(btrim(coalesce(req_payload->>'tax_class', '')), '') IS NULL
       OR coalesce((req_payload->>'price')::numeric, 0) <= 0 THEN
      RAISE EXCEPTION 'Reviewed public_title, sku, uom, category, positive price, currency, and tax_class are required';
    END IF;
    IF coalesce(req_payload->>'product_type', 'simple') NOT IN ('simple', 'variation') THEN
      RAISE EXCEPTION 'product_type must be simple or variation';
    END IF;
    IF (req_payload->>'product_type') = 'variation'
       AND coalesce(req_payload->>'parent_woo_id', '') !~ '^[1-9][0-9]*$' THEN
      RAISE EXCEPTION 'Numeric parent_woo_id required for variation creation';
    END IF;

    INSERT INTO public.mp_catalog_requests
      (idempotency_key, ecommerce_id, request_kind, provider, site_key, status, payload, requested_by, reason)
    VALUES
      (idem_key, ec_id, 'create_new_product',
       lower(coalesce(nullif(btrim(e_row.provider), ''), 'woocommerce')),
       coalesce(nullif(btrim(e_row.site_key), ''), 'danks.store'),
       'pending', req_payload, who, reason_txt)
    RETURNING request_id INTO req_id;

    INSERT INTO public.mp_catalog_mapping_revisions
      (ecommerce_id, revision, action, actor, reason, before_state, after_state, receipt_id)
    VALUES (ec_id, coalesce(m_row.revision, 0), 'request_product_creation', who,
            coalesce(reason_txt, 'Requested reviewed ERP/Woo draft creation'),
            before_snap, before_snap, req_id::text);

    RETURN jsonb_build_object('ok', true, 'request_id', req_id, 'duplicate', false);
  END IF;

  IF act IN ('activate', 'reenable') THEN
    IF coalesce((p->>'confirmed_live_impact')::boolean, false) IS NOT TRUE THEN
      RAISE EXCEPTION 'Explicit confirmation of live inventory impact is required';
    END IF;
    IF reason_txt IS NULL THEN
      RAISE EXCEPTION 'Operator review reason required to % mapping', act;
    END IF;
    IF act = 'reenable' AND coalesce(m_row.lifecycle_state, '') <> 'disabled' THEN
      RAISE EXCEPTION 'Only a disabled mapping can be re-enabled';
    END IF;
    IF e_row.item_id IS NULL
       OR nullif(btrim(coalesce(e_row.erp_item_code, '')), '') IS NULL
       OR nullif(btrim(coalesce(e_row.external_sku, '')), '') IS NULL
       OR coalesce(e_row.external_product_id, '') !~ '^[1-9][0-9]*$'
       OR nullif(btrim(coalesce(m_row.source_key, '')), '') IS NULL THEN
      RAISE EXCEPTION 'Verified inventory item, ERP Item code, SKU, numeric WooCommerce ID, and source_key required before activation';
    END IF;

    -- Prevent duplicate active target or SKU
    SELECT e.nocopk INTO dup_id FROM public.ecommerce e
    WHERE e.nocopk <> ec_id
      AND lower(coalesce(e.provider, '')) = lower(coalesce(e_row.provider, ''))
      AND coalesce(e.site_key, '') = coalesce(e_row.site_key, '')
      AND (
        (coalesce(e.external_product_id, '') = coalesce(e_row.external_product_id, '')
         AND coalesce(e.external_variation_id, '') = coalesce(e_row.external_variation_id, ''))
        OR upper(coalesce(e.external_sku, '')) = upper(coalesce(e_row.external_sku, ''))
      )
    LIMIT 1;
    IF dup_id IS NOT NULL THEN
      RAISE EXCEPTION 'Conflicting channel target or SKU on ecommerce_id %', dup_id;
    END IF;

    -- Verify pool specification is not ambiguous ('review') and has no competing active owner on same provider/site
    SELECT s.pool_key, s.size_kind INTO my_pool, my_size_kind
    FROM public.mp_inventory_specs() s WHERE s.ecommerce_id = ec_id;
    IF my_pool IS NULL OR my_size_kind = 'review' THEN
      RAISE EXCEPTION 'Mapping requires explicit size/recipe specification review before activation';
    END IF;
    SELECT s2.ecommerce_id INTO overlap_id
    FROM public.mp_inventory_specs() s2
    JOIN public.ecommerce e2 ON e2.nocopk = s2.ecommerce_id
    LEFT JOIN public.mp_catalog_mappings m2 ON m2.ecommerce_id = s2.ecommerce_id
    WHERE s2.pool_key = my_pool
      AND s2.ecommerce_id <> ec_id
      AND lower(coalesce(e2.provider, '')) = lower(coalesce(e_row.provider, ''))
      AND coalesce(e2.site_key, '') = coalesce(e_row.site_key, '')
      AND coalesce(m2.lifecycle_state, CASE WHEN coalesce(e2.sync_enabled, false) THEN 'active' ELSE 'disabled' END) = 'active'
    LIMIT 1;
    IF overlap_id IS NOT NULL THEN
      RAISE EXCEPTION 'Overlapping active inventory pool already owned by ecommerce_id %', overlap_id;
    END IF;

    UPDATE public.ecommerce
    SET sync_enabled = true,
        is_primary_public_listing = true,
        nc_updated_at = now()
    WHERE nocopk = ec_id;

    -- Demote any non-same-provider legacy listing in same pool ONLY if explicitly requested via handoff
    IF coalesce((p->>'take_pool_ownership')::boolean, false) THEN
      UPDATE public.ecommerce e_other
      SET is_primary_public_listing = false, nc_updated_at = now()
      FROM public.mp_inventory_specs() s_other
      WHERE e_other.nocopk = s_other.ecommerce_id
        AND s_other.pool_key = my_pool
        AND e_other.nocopk <> ec_id;
    END IF;

    INSERT INTO public.mp_catalog_mappings
      (ecommerce_id, lifecycle_state, sync_paused, disable_pending, revision,
       reviewed_by, reviewed_at, review_note, updated_by, updated_at)
    VALUES
      (ec_id, 'active', false, false, new_rev, who, now(), reason_txt, who, now())
    ON CONFLICT (ecommerce_id) DO UPDATE SET
      lifecycle_state = 'active',
      sync_paused = false,
      disable_pending = false,
      revision = EXCLUDED.revision,
      reviewed_by = EXCLUDED.reviewed_by,
      reviewed_at = EXCLUDED.reviewed_at,
      review_note = EXCLUDED.review_note,
      updated_by = EXCLUDED.updated_by,
      updated_at = now();

    after_snap := public.mp_catalog_mapping_snapshot(ec_id);
    INSERT INTO public.mp_catalog_mapping_revisions
      (ecommerce_id, revision, action, actor, reason, before_state, after_state)
    VALUES (ec_id, new_rev, act, who, reason_txt, before_snap, after_snap);

    RETURN jsonb_build_object('ok', true, 'ecommerce_id', ec_id, 'revision', new_rev, 'lifecycle_state', 'active');
  END IF;

  IF act IN ('pause_sync', 'resume_sync') THEN
    IF m_row.ecommerce_id IS NULL OR m_row.lifecycle_state <> 'active' THEN
      RAISE EXCEPTION 'Only an active mapping can pause or resume synchronization';
    END IF;
    IF reason_txt IS NULL THEN
      RAISE EXCEPTION 'Reason required to %', act;
    END IF;
    UPDATE public.mp_catalog_mappings
    SET sync_paused = (act = 'pause_sync'),
        revision = new_rev,
        review_note = reason_txt,
        updated_by = who,
        updated_at = now()
    WHERE ecommerce_id = ec_id;

    after_snap := public.mp_catalog_mapping_snapshot(ec_id);
    INSERT INTO public.mp_catalog_mapping_revisions
      (ecommerce_id, revision, action, actor, reason, before_state, after_state)
    VALUES (ec_id, new_rev, act, who, reason_txt, before_snap, after_snap);

    RETURN jsonb_build_object('ok', true, 'ecommerce_id', ec_id, 'revision', new_rev, 'sync_paused', (act = 'pause_sync'));
  END IF;

  IF act = 'disable' THEN
    IF coalesce((p->>'confirmed_live_impact')::boolean, false) IS NOT TRUE THEN
      RAISE EXCEPTION 'Explicit confirmation of live sellability disablement is required';
    END IF;
    IF reason_txt IS NULL THEN
      RAISE EXCEPTION 'Operator reason required to disable mapping';
    END IF;

    UPDATE public.ecommerce
    SET sync_enabled = false,
        nc_updated_at = now()
    WHERE nocopk = ec_id;

    INSERT INTO public.mp_catalog_mappings
      (ecommerce_id, lifecycle_state, sync_paused, disable_pending, revision,
       review_note, reviewed_by, reviewed_at, updated_by, updated_at)
    VALUES
      (ec_id, 'disabled', false, true, new_rev, reason_txt, who, now(), who, now())
    ON CONFLICT (ecommerce_id) DO UPDATE SET
      lifecycle_state = 'disabled',
      sync_paused = false,
      disable_pending = true,
      revision = EXCLUDED.revision,
      review_note = EXCLUDED.review_note,
      reviewed_by = EXCLUDED.reviewed_by,
      reviewed_at = EXCLUDED.reviewed_at,
      updated_by = EXCLUDED.updated_by,
      updated_at = now();

    -- Queue durable remote disable/zero-stock request so stale stock is never left purchasable
    INSERT INTO public.mp_catalog_requests
      (idempotency_key, ecommerce_id, request_kind, provider, site_key, status, payload, requested_by, reason)
    VALUES
      ('disable:' || ec_id::text || ':rev:' || new_rev::text, ec_id, 'disable_remote',
       lower(coalesce(nullif(btrim(e_row.provider), ''), 'woocommerce')),
       coalesce(nullif(btrim(e_row.site_key), ''), 'danks.store'),
       'pending',
       jsonb_build_object('ecommerce_id', ec_id, 'revision', new_rev, 'external_product_id', e_row.external_product_id, 'external_variation_id', e_row.external_variation_id, 'external_sku', e_row.external_sku),
       who, reason_txt)
    ON CONFLICT (idempotency_key) DO NOTHING;

    after_snap := public.mp_catalog_mapping_snapshot(ec_id);
    INSERT INTO public.mp_catalog_mapping_revisions
      (ecommerce_id, revision, action, actor, reason, before_state, after_state)
    VALUES (ec_id, new_rev, 'disable', who, reason_txt, before_snap, after_snap);

    RETURN jsonb_build_object(
      'ok', true,
      'ecommerce_id', ec_id,
      'revision', new_rev,
      'lifecycle_state', 'disabled',
      'disable_pending', true,
      'open_order_count', public.mp_catalog_open_order_count(ec_id)
    );
  END IF;

  RAISE EXCEPTION 'Unsupported mp_catalog_operator action: %', act;
END;
$$;

-- Restricted server-side worker RPC (granted ONLY to mp_catalog_worker)
CREATE FUNCTION public.mp_catalog_worker(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  act text := nullif(btrim(coalesce(p->>'action', '')), '');
  prov text := lower(coalesce(nullif(btrim(p->>'provider'), ''), 'woocommerce'));
  site text := coalesce(nullif(btrim(p->>'site_key'), ''), 'danks.store');
  who text := coalesce(nullif(btrim(p->>'actor'), ''), 'catalog-worker');
  reason_txt text := nullif(btrim(coalesce(p->>'reason', '')), '');
  entry jsonb;
  ec_id bigint;
  e_row public.ecommerce%ROWTYPE;
  m_row public.mp_catalog_mappings%ROWTYPE;
  req_row public.mp_catalog_requests%ROWTYPE;
  claim_tok uuid;
  bootstrapped int := 0;
  updated_cnt int := 0;
  cohort_hash text;
  woo_qty int;
  woo_st text;
  drift_st text;
  err_txt text;
  new_rev bigint;
BEGIN
  IF act IS NULL THEN RAISE EXCEPTION 'Worker action required'; END IF;

  IF act = 'active_cohort' THEN
    PERFORM pg_advisory_xact_lock_shared(520074);
    WITH rows AS (
      SELECT
        e.nocopk AS ecommerce_id,
        coalesce(nullif(btrim(e.external_variation_id), ''), nullif(btrim(e.external_product_id), '')) AS woo_id_text,
        nullif(btrim(e.external_product_id), '') AS parent_woo_id_text,
        nullif(btrim(e.external_variation_id), '') AS variation_woo_id_text,
        nullif(btrim(e.external_sku), '') AS sku,
        nullif(btrim(e.erp_item_code), '') AS erp_item_code,
        m.source_key,
        m.lifecycle_state,
        m.sync_paused,
        m.disable_pending,
        m.revision,
        coalesce(s.pool_key, '') AS pool_key,
        coalesce(s.is_owner, false) AS is_owner,
        public.mp_catalog_open_order_count(e.nocopk) AS open_order_count
      FROM public.mp_catalog_mappings m
      JOIN public.ecommerce e ON e.nocopk = m.ecommerce_id
      LEFT JOIN public.mp_inventory_specs() s ON s.ecommerce_id = e.nocopk
      WHERE lower(coalesce(e.provider, '')) = prov
        AND coalesce(e.site_key, '') = site
    )
    SELECT encode(sha256(convert_to(coalesce(string_agg(
      jsonb_build_array(ecommerce_id,revision,lifecycle_state,sync_paused,disable_pending,
                        sku,source_key,erp_item_code,parent_woo_id_text,variation_woo_id_text,pool_key,is_owner)::text,
      '|' ORDER BY ecommerce_id
    ), ''), 'UTF8')), 'hex')
    INTO cohort_hash
    FROM rows;

    RETURN (
      WITH rows AS (
        SELECT
          e.nocopk AS ecommerce_id,
          CASE WHEN nullif(btrim(e.external_variation_id), '') ~ '^[1-9][0-9]*$'
            THEN btrim(e.external_variation_id)::bigint
            WHEN nullif(btrim(e.external_product_id), '') ~ '^[1-9][0-9]*$'
            THEN btrim(e.external_product_id)::bigint
            ELSE NULL END AS woo_id,
          CASE WHEN nullif(btrim(e.external_variation_id), '') ~ '^[1-9][0-9]*$'
               AND nullif(btrim(e.external_product_id), '') ~ '^[1-9][0-9]*$'
            THEN btrim(e.external_product_id)::bigint
            ELSE NULL END AS parent_woo_id,
          CASE WHEN nullif(btrim(e.external_product_id), '') ~ '^[1-9][0-9]*$'
            THEN btrim(e.external_product_id)::bigint ELSE NULL END AS product_id,
          nullif(btrim(e.external_sku), '') AS sku,
          nullif(btrim(e.erp_item_code), '') AS erp_item_code,
          m.source_key,
          m.lifecycle_state,
          m.sync_paused,
          m.disable_pending,
          m.revision,
          coalesce(s.pool_key, '') AS pool_key,
          coalesce(s.is_owner, false) AS is_owner,
          public.mp_catalog_open_order_count(e.nocopk) AS open_order_count
        FROM public.mp_catalog_mappings m
        JOIN public.ecommerce e ON e.nocopk = m.ecommerce_id
        LEFT JOIN public.mp_inventory_specs() s ON s.ecommerce_id = e.nocopk
        WHERE lower(coalesce(e.provider, '')) = prov
          AND coalesce(e.site_key, '') = site
      )
      SELECT jsonb_build_object(
        'provider', prov,
        'site_key', site,
        'cohort_revision', cohort_hash,
        'active_mappings', coalesce((
          SELECT jsonb_agg(jsonb_build_object(
            'ecommerce_id', ecommerce_id, 'woo_id', woo_id, 'parent_woo_id', parent_woo_id,
            'product_id', product_id, 'sku', sku, 'erp_item_code', erp_item_code,
            'source_key', source_key, 'revision', revision, 'pool_key', pool_key, 'is_owner', is_owner
          ) ORDER BY ecommerce_id)
          FROM rows WHERE lifecycle_state = 'active' AND NOT sync_paused
        ), '[]'::jsonb),
        'paused_mappings', coalesce((
          SELECT jsonb_agg(jsonb_build_object(
            'ecommerce_id', ecommerce_id, 'woo_id', woo_id, 'product_id', product_id,
            'sku', sku, 'erp_item_code', erp_item_code, 'source_key', source_key, 'revision', revision
          ) ORDER BY ecommerce_id)
          FROM rows WHERE lifecycle_state = 'active' AND sync_paused
        ), '[]'::jsonb),
        'disable_pending_mappings', coalesce((
          SELECT jsonb_agg(jsonb_build_object(
            'ecommerce_id', ecommerce_id, 'woo_id', woo_id, 'parent_woo_id', parent_woo_id,
            'product_id', product_id, 'sku', sku, 'erp_item_code', erp_item_code,
            'source_key', source_key, 'revision', revision
          ) ORDER BY ecommerce_id)
          FROM rows WHERE lifecycle_state = 'disabled' AND disable_pending
        ), '[]'::jsonb),
        'order_mappings', coalesce((
          SELECT jsonb_agg(jsonb_build_object(
            'ecommerce_id', ecommerce_id, 'woo_id', woo_id, 'product_id', product_id,
            'sku', sku, 'erp_item_code', erp_item_code, 'source_key', source_key,
            'enabled', (lifecycle_state = 'active'),
            'lifecycle_state', lifecycle_state, 'revision', revision, 'open_order_count', open_order_count
          ) ORDER BY ecommerce_id)
          FROM rows
          WHERE lifecycle_state = 'active'
             OR (lifecycle_state = 'disabled' AND (disable_pending OR open_order_count > 0))
        ), '[]'::jsonb),
        'disabled_ecommerce_ids', coalesce((
          SELECT jsonb_agg(ecommerce_id ORDER BY ecommerce_id)
          FROM rows WHERE lifecycle_state = 'disabled'
        ), '[]'::jsonb)
      )
    );
  END IF;

  IF act <> 'record_sync_readback' THEN
    PERFORM pg_advisory_xact_lock(520075);
    PERFORM pg_advisory_xact_lock(520074);
  END IF;
  PERFORM pg_advisory_xact_lock(520052);

  IF act = 'bootstrap_cohort' THEN
    IF jsonb_typeof(p->'mappings') IS DISTINCT FROM 'array' OR jsonb_array_length(p->'mappings') = 0 THEN
      RAISE EXCEPTION 'Non-empty reviewed mappings array required for cohort bootstrap';
    END IF;
    FOR entry IN SELECT value FROM jsonb_array_elements(p->'mappings') LOOP
      ec_id := (entry->>'ecommerce_id')::bigint;
      SELECT * INTO STRICT e_row FROM public.ecommerce WHERE nocopk = ec_id FOR UPDATE;
      IF lower(coalesce(e_row.provider, '')) <> prov OR coalesce(e_row.site_key, '') <> site THEN
        RAISE EXCEPTION 'Bootstrap mapping % provider/site mismatch', ec_id;
      END IF;
      IF nullif(btrim(coalesce(entry->>'source_key', '')), '') IS NULL THEN
        RAISE EXCEPTION 'Bootstrap mapping % missing source_key', ec_id;
      END IF;
      IF upper(coalesce(e_row.external_sku, '')) <> upper(coalesce(entry->>'sku', '')) THEN
        RAISE EXCEPTION 'Bootstrap mapping % SKU mismatch (% vs %)', ec_id, e_row.external_sku, entry->>'sku';
      END IF;
      IF coalesce(nullif(btrim(e_row.external_variation_id), ''), nullif(btrim(e_row.external_product_id), '')) <> (entry->>'woo_id') THEN
        RAISE EXCEPTION 'Bootstrap mapping % Woo ID mismatch', ec_id;
      END IF;

      SELECT * INTO m_row FROM public.mp_catalog_mappings WHERE ecommerce_id = ec_id FOR UPDATE;
      IF m_row.ecommerce_id IS NULL THEN
        INSERT INTO public.mp_catalog_mappings
          (ecommerce_id, lifecycle_state, sync_paused, disable_pending, revision,
           source_key, erp_content_name, erp_channel_mapping_name, erp_public_title,
           woo_title, woo_status, last_verified_stock, last_synced_at,
           reviewed_by, reviewed_at, review_note, updated_by, updated_at)
        VALUES
          (ec_id, 'active', false, false, 1,
           btrim(entry->>'source_key'),
           coalesce(nullif(btrim(entry->>'erp_content_name'), ''), e_row.erp_item_code),
           nullif(btrim(coalesce(entry->>'erp_channel_mapping_name', '')), ''),
           nullif(btrim(coalesce(entry->>'erp_public_title', '')), ''),
           nullif(btrim(coalesce(entry->>'woo_title', '')), ''),
           nullif(btrim(coalesce(entry->>'woo_status', '')), ''),
           CASE WHEN entry ? 'last_verified_stock' AND entry->>'last_verified_stock' IS NOT NULL THEN (entry->>'last_verified_stock')::int ELSE NULL END,
           CASE WHEN entry ? 'last_verified_stock' AND entry->>'last_verified_stock' IS NOT NULL THEN now() ELSE NULL END,
           who, now(), coalesce(reason_txt, 'Bootstrapped existing reviewed cohort'), who, now());

        INSERT INTO public.mp_catalog_mapping_revisions
          (ecommerce_id, revision, action, actor, reason, before_state, after_state)
        VALUES (ec_id, 1, 'bootstrap_cohort', who, coalesce(reason_txt, 'Bootstrapped existing reviewed cohort'),
                NULL, public.mp_catalog_mapping_snapshot(ec_id));
        bootstrapped := bootstrapped + 1;
      ELSE
        -- Idempotent bootstrap: verify source_key matches without resetting active/disabled operator state
        IF m_row.source_key IS DISTINCT FROM btrim(entry->>'source_key') THEN
          RAISE EXCEPTION 'Bootstrap source_key drift on ecommerce_id %', ec_id;
        END IF;
      END IF;
    END LOOP;
    RETURN jsonb_build_object('ok', true, 'bootstrapped', bootstrapped);
  END IF;

  IF act = 'record_sync_readback' THEN
    IF jsonb_typeof(p->'results') IS DISTINCT FROM 'array' THEN
      RAISE EXCEPTION 'results array required';
    END IF;
    FOR entry IN SELECT value FROM jsonb_array_elements(p->'results') LOOP
      ec_id := (entry->>'ecommerce_id')::bigint;
      SELECT * INTO m_row FROM public.mp_catalog_mappings WHERE ecommerce_id = ec_id FOR UPDATE;
      IF m_row.ecommerce_id IS NULL OR NOT EXISTS (
          SELECT 1 FROM public.ecommerce e WHERE e.nocopk=ec_id AND lower(e.provider)=prov AND e.site_key=site)
        OR (entry->>'mapping_revision')::bigint IS DISTINCT FROM m_row.revision THEN
        RAISE EXCEPTION 'Missing or stale catalog mapping readback';
      END IF;
      IF entry ? 'woo_stock' AND ((p->>'revision')::bigint IS NULL
          OR (p->>'revision')::bigint <= coalesce(m_row.last_readback_revision,0)
          OR (entry->>'woo_stock')::int IS NULL OR (entry->>'woo_stock')::int < 0) THEN
        RAISE EXCEPTION 'Invalid or stale stock readback';
      END IF;
      woo_qty := CASE WHEN entry ? 'woo_stock' AND entry->>'woo_stock' IS NOT NULL THEN (entry->>'woo_stock')::int ELSE m_row.last_verified_stock END;
      woo_st := nullif(btrim(coalesce(entry->>'woo_status', m_row.woo_status, '')), '');
      err_txt := nullif(btrim(coalesce(entry->>'error', '')), '');
      drift_st := coalesce(
        nullif(btrim(coalesce(entry->>'editorial_drift_status', '')), ''),
        CASE
          WHEN nullif(btrim(coalesce(entry->>'erp_editorial_hash', m_row.erp_editorial_hash, '')), '') IS NOT NULL
               AND nullif(btrim(coalesce(entry->>'woo_editorial_hash', m_row.woo_editorial_hash, '')), '') IS NOT NULL
            THEN CASE
              WHEN coalesce(entry->>'erp_editorial_hash', m_row.erp_editorial_hash) = coalesce(entry->>'woo_editorial_hash', m_row.woo_editorial_hash)
                THEN 'in_sync'
              ELSE 'drift_detected'
            END
          ELSE m_row.editorial_drift_status
        END
      );

      IF m_row.lifecycle_state = 'disabled' AND m_row.disable_pending AND err_txt IS NULL
         AND entry ? 'woo_stock' AND woo_qty = 0 THEN
        new_rev := m_row.revision + 1;
        UPDATE public.mp_catalog_mappings
        SET disable_pending = false,
            revision = new_rev,
            last_verified_stock = coalesce(woo_qty, 0),
            last_synced_at = now(),
            last_sync_error = NULL,
            last_readback_revision = coalesce((p->>'revision')::bigint, last_readback_revision),
            woo_title = coalesce(nullif(btrim(coalesce(entry->>'woo_title', '')), ''), woo_title),
            woo_status = woo_st,
            woo_editorial_hash = coalesce(nullif(btrim(coalesce(entry->>'woo_editorial_hash', '')), ''), woo_editorial_hash),
            erp_public_title = coalesce(nullif(btrim(coalesce(entry->>'erp_public_title', '')), ''), erp_public_title),
            erp_publication_status = coalesce(nullif(btrim(coalesce(entry->>'erp_publication_status', '')), ''), erp_publication_status),
            erp_editorial_hash = coalesce(nullif(btrim(coalesce(entry->>'erp_editorial_hash', '')), ''), erp_editorial_hash),
            editorial_drift_status = drift_st,
            editorial_drift_detail = coalesce(entry->>'editorial_drift_detail', editorial_drift_detail),
            updated_by = who,
            updated_at = now()
        WHERE ecommerce_id = ec_id;

        UPDATE public.mp_catalog_requests
        SET status = 'completed',
            result = jsonb_build_object('woo_stock', coalesce(woo_qty, 0), 'woo_status', woo_st, 'revision', p->>'revision'),
            completed_at = now()
        WHERE ecommerce_id = ec_id AND request_kind = 'disable_remote' AND status IN ('pending', 'claimed');

        INSERT INTO public.mp_catalog_mapping_revisions
          (ecommerce_id, revision, action, actor, reason, after_state, receipt_id)
        VALUES (ec_id, new_rev, 'disable_confirmed', who,
                'Verified non-purchasable or zero stock in WooCommerce readback',
                public.mp_catalog_mapping_snapshot(ec_id), p->>'revision');
      ELSE
        UPDATE public.mp_catalog_mappings
        SET last_verified_stock = woo_qty,
            last_synced_at = CASE WHEN err_txt IS NULL THEN now() ELSE last_synced_at END,
            last_sync_error = err_txt,
            last_readback_revision = CASE WHEN err_txt IS NULL THEN coalesce((p->>'revision')::bigint, last_readback_revision) ELSE last_readback_revision END,
            woo_title = coalesce(nullif(btrim(coalesce(entry->>'woo_title', '')), ''), woo_title),
            woo_status = woo_st,
            woo_editorial_hash = coalesce(nullif(btrim(coalesce(entry->>'woo_editorial_hash', '')), ''), woo_editorial_hash),
            erp_public_title = coalesce(nullif(btrim(coalesce(entry->>'erp_public_title', '')), ''), erp_public_title),
            erp_publication_status = coalesce(nullif(btrim(coalesce(entry->>'erp_publication_status', '')), ''), erp_publication_status),
            erp_editorial_hash = coalesce(nullif(btrim(coalesce(entry->>'erp_editorial_hash', '')), ''), erp_editorial_hash),
            erp_content_name = coalesce(nullif(btrim(coalesce(entry->>'erp_content_name', '')), ''), erp_content_name),
            erp_channel_mapping_name = coalesce(nullif(btrim(coalesce(entry->>'erp_channel_mapping_name', '')), ''), erp_channel_mapping_name),
            editorial_drift_status = drift_st,
            editorial_drift_detail = coalesce(entry->>'editorial_drift_detail', editorial_drift_detail),
            updated_at = now()
        WHERE ecommerce_id = ec_id;
      END IF;
      updated_cnt := updated_cnt + 1;
    END LOOP;
    RETURN jsonb_build_object('ok', true, 'updated', updated_cnt);
  END IF;

  IF act = 'claim_request' THEN
    SELECT * INTO req_row FROM public.mp_catalog_requests
    WHERE status = 'pending'
      AND provider = prov AND site_key = site
      AND (p->>'request_kind' IS NULL OR request_kind = p->>'request_kind')
    ORDER BY created_at ASC
    LIMIT 1
    FOR UPDATE SKIP LOCKED;
    IF NOT FOUND THEN RETURN '{}'::jsonb; END IF;
    claim_tok := gen_random_uuid();
    UPDATE public.mp_catalog_requests
    SET status = 'claimed', claim_token = claim_tok, claimed_at = now()
    WHERE request_id = req_row.request_id;
    RETURN to_jsonb(req_row) || jsonb_build_object('status', 'claimed', 'claim_token', claim_tok);
  END IF;

  IF act IN ('complete_request', 'mark_uncertain', 'fail_request') THEN
    SELECT * INTO STRICT req_row FROM public.mp_catalog_requests
    WHERE request_id = (p->>'request_id')::uuid FOR UPDATE;
    IF req_row.status NOT IN ('claimed', 'uncertain') THEN
      RAISE EXCEPTION 'Request % is not claimed or uncertain (status=%)', req_row.request_id, req_row.status;
    END IF;
    IF req_row.status = 'claimed' AND req_row.claim_token IS DISTINCT FROM (p->>'claim_token')::uuid THEN
      RAISE EXCEPTION 'Invalid claim_token for request %', req_row.request_id;
    END IF;

    IF act = 'complete_request' THEN
      UPDATE public.mp_catalog_requests
      SET status = 'completed', result = p->'result', error = NULL, completed_at = now()
      WHERE request_id = req_row.request_id;

      -- Link newly created/verified ERP & Woo draft identities onto the draft mapping (stays draft!)
      IF req_row.ecommerce_id IS NOT NULL AND jsonb_typeof(p->'result') = 'object' THEN
        SELECT * INTO STRICT m_row FROM public.mp_catalog_mappings WHERE ecommerce_id = req_row.ecommerce_id FOR UPDATE;
        new_rev := m_row.revision + 1;
        UPDATE public.ecommerce
        SET erp_item_code = coalesce(nullif(btrim(p->'result'->>'erp_item_code'), ''), erp_item_code),
            external_sku = coalesce(nullif(btrim(p->'result'->>'sku'), ''), external_sku),
            external_product_id = coalesce(nullif(btrim(p->'result'->>'external_product_id'), ''), external_product_id),
            external_variation_id = coalesce(nullif(btrim(p->'result'->>'external_variation_id'), ''), external_variation_id),
            nc_updated_at = now()
        WHERE nocopk = req_row.ecommerce_id;

        UPDATE public.mp_catalog_mappings
        SET revision = new_rev,
            source_key = coalesce(nullif(btrim(p->'result'->>'source_key'), ''), source_key),
            erp_content_name = coalesce(nullif(btrim(p->'result'->>'erp_content_name'), ''), erp_content_name),
            erp_channel_mapping_name = coalesce(nullif(btrim(p->'result'->>'erp_channel_mapping_name'), ''), erp_channel_mapping_name),
            erp_public_title = coalesce(nullif(btrim(p->'result'->>'erp_public_title'), ''), erp_public_title),
            erp_publication_status = coalesce(nullif(btrim(p->'result'->>'erp_publication_status'), ''), erp_publication_status),
            erp_editorial_hash = coalesce(nullif(btrim(p->'result'->>'erp_editorial_hash'), ''), erp_editorial_hash),
            woo_title = coalesce(nullif(btrim(p->'result'->>'woo_title'), ''), woo_title),
            woo_status = coalesce(nullif(btrim(p->'result'->>'woo_status'), ''), woo_status),
            woo_editorial_hash = coalesce(nullif(btrim(p->'result'->>'woo_editorial_hash'), ''), woo_editorial_hash),
            editorial_drift_status = coalesce(nullif(btrim(p->'result'->>'editorial_drift_status'), ''), editorial_drift_status),
            updated_by = who,
            updated_at = now()
        WHERE ecommerce_id = req_row.ecommerce_id;

        INSERT INTO public.mp_catalog_mapping_revisions
          (ecommerce_id, revision, action, actor, reason, after_state, receipt_id)
        VALUES (req_row.ecommerce_id, new_rev, 'complete_' || req_row.request_kind, who,
                coalesce(reason_txt, 'Completed server-side catalog request'),
                public.mp_catalog_mapping_snapshot(req_row.ecommerce_id), req_row.request_id::text);
      END IF;
      RETURN jsonb_build_object('ok', true, 'request_id', req_row.request_id, 'status', 'completed');
    ELSIF act = 'mark_uncertain' THEN
      UPDATE public.mp_catalog_requests
      SET status = 'uncertain', error = coalesce(p->>'error', 'Uncertain remote outcome; reconcile with same idempotency_key')
      WHERE request_id = req_row.request_id;
      RETURN jsonb_build_object('ok', true, 'request_id', req_row.request_id, 'status', 'uncertain');
    ELSE
      UPDATE public.mp_catalog_requests
      SET status = 'failed', error = coalesce(p->>'error', 'Catalog request failed'), completed_at = now()
      WHERE request_id = req_row.request_id;
      RETURN jsonb_build_object('ok', true, 'request_id', req_row.request_id, 'status', 'failed');
    END IF;
  END IF;

  RAISE EXCEPTION 'Unsupported mp_catalog_worker action: %', act;
END;
$$;

-- Strict least-privilege revocations (required so 066_shipping_verify_roles.inc stays green)
REVOKE ALL ON public.mp_catalog_channel_config, public.mp_catalog_mappings,
  public.mp_catalog_mapping_revisions, public.mp_catalog_requests FROM PUBLIC;
REVOKE ALL ON SEQUENCE public.mp_catalog_mapping_revisions_id_seq FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mp_catalog_revisions_immutable(),
  public.mp_catalog_guard_ecommerce_delete(),
  public.mp_catalog_has_order_history(bigint),
  public.mp_catalog_open_order_count(bigint),
  public.mp_catalog_build_links(text, text, text, text, text, text, text, text),
  public.mp_catalog_spec_units(bigint, bigint, text, text, numeric, text[], text),
  public.mp_catalog_mapping_snapshot(bigint),
  public.mp_catalog_operator(jsonb),
  public.mp_catalog_worker(jsonb) FROM PUBLIC;

COMMIT;
