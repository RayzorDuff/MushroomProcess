-- #145: complete the reviewed new-product workflow of Inventory & Commerce Mapping.
--
-- Additive and forward-only. Keeps the public mp_catalog_operator(jsonb) and
-- mp_catalog_worker(jsonb) signatures and their role grants; the 074
-- implementations are renamed to *_074 (like 081 did for the tax worker) and are
-- reachable only through the new wrappers. Existing actions keep their behavior.
--
-- Adds:
--   * Products-only versus lot-stage specification semantics that match the 058
--     inventory pool in discovery, preview and drilldown (no quantity changes).
--   * Idempotent draft creation and duplicate-specification protection.
--   * Reviewed abandonment of duplicate or mistaken drafts (audit retained).
--   * A creation request with generated, stable SKU / ERP Item / source-key
--     identities, a verified existing-product link request, retry and cancel.
--   * Worker recovery for interrupted or uncertain requests (reconcile only;
--     never blind re-creation) and verified-identity recording.
--   * A readiness report that names the current stage, next action and every
--     outstanding activation requirement.
BEGIN;

DO $$
BEGIN
  IF to_regprocedure('public.mp_catalog_operator(jsonb)') IS NULL
     OR to_regprocedure('public.mp_catalog_worker(jsonb)') IS NULL
     OR to_regprocedure('public.mp_catalog_tax_status(bigint)') IS NULL
     OR to_regprocedure('public.mp_catalog_visibility_state(bigint)') IS NULL THEN
    RAISE EXCEPTION '096 requires migrations 074, 080 and 094';
  END IF;
  IF to_regprocedure('public.mp_catalog_operator_074(jsonb)') IS NOT NULL THEN
    RAISE EXCEPTION '096 is already applied';
  END IF;
END $$;

ALTER TABLE public.mp_catalog_mappings
  ADD COLUMN identity_verification_required boolean NOT NULL DEFAULT false,
  ADD COLUMN identity_verified_digest text,
  ADD COLUMN identity_verified_at timestamptz,
  ADD COLUMN identity_verified_request uuid,
  ADD COLUMN abandoned_at timestamptz,
  ADD COLUMN abandoned_by text,
  ADD COLUMN abandon_reason text,
  ADD CONSTRAINT mp_catalog_mappings_abandon_check CHECK (
    (abandoned_at IS NULL AND abandoned_by IS NULL AND abandon_reason IS NULL)
    OR (abandoned_at IS NOT NULL AND btrim(coalesce(abandoned_by, '')) <> ''
        AND btrim(coalesce(abandon_reason, '')) <> '' AND lifecycle_state = 'disabled'));

ALTER TABLE public.mp_catalog_requests
  ADD COLUMN attempt integer NOT NULL DEFAULT 1 CHECK (attempt >= 1),
  ADD COLUMN reconcile_only boolean NOT NULL DEFAULT false,
  ADD COLUMN reconcile_attempts integer NOT NULL DEFAULT 0 CHECK (reconcile_attempts >= 0);

CREATE INDEX ix_mp_catalog_requests_ecommerce
  ON public.mp_catalog_requests (ecommerce_id, created_at DESC);

CREATE TABLE public.mp_catalog_draft_requests (
  request_key text PRIMARY KEY CHECK (request_key ~ '^[A-Za-z0-9:_-]{8,120}$'),
  ecommerce_id bigint NOT NULL REFERENCES public.ecommerce(nocopk),
  payload_digest text NOT NULL,
  created_by text NOT NULL CHECK (btrim(created_by) <> ''),
  created_at timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.mp_catalog_draft_requests IS
  'Idempotency keys of Inventory & Commerce Mapping draft creation; append-only.';
CREATE TRIGGER trg_mp_catalog_draft_requests_immutable
  BEFORE UPDATE OR DELETE ON public.mp_catalog_draft_requests
  FOR EACH ROW EXECUTE FUNCTION public.mp_catalog_revisions_immutable();

-- Remote identity fingerprint. A verification is valid only while it matches.
CREATE FUNCTION public.mp_catalog_identity_digest(p_ec bigint) RETURNS text
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
  SELECT md5(concat_ws('|',
    lower(coalesce(btrim(e.provider), '')), coalesce(btrim(e.site_key), ''),
    upper(coalesce(btrim(e.external_sku), '')), coalesce(btrim(e.external_product_id), ''),
    coalesce(btrim(e.external_variation_id), ''), coalesce(btrim(e.erp_item_code), ''),
    coalesce(btrim(m.source_key), '')))
  FROM public.ecommerce e
  LEFT JOIN public.mp_catalog_mappings m ON m.ecommerce_id = e.nocopk
  WHERE e.nocopk = p_ec;
$$;

CREATE FUNCTION public.mp_catalog_status_semantics(p_status text) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
  SELECT CASE regexp_replace(lower(coalesce(p_status, '')), '[^a-z0-9]', '', 'g')
    WHEN '' THEN 'Products only (no lots)'
    WHEN 'sterilized' THEN 'Sterilized or sealed lots plus matching Products'
    WHEN 'pasteurized' THEN 'Pasteurized lots plus matching Products'
    WHEN 'fullycolonized' THEN 'Fully colonized, fridge or cold-shock lots plus matching Products'
    WHEN 'inoculated' THEN 'Inoculated or colonizing lots plus matching Products'
    ELSE 'Unsupported lot status (no lots are eligible)'
  END;
$$;

-- Generated identities: stable per mapping and never reused.
CREATE FUNCTION public.mp_catalog_default_sku(p_ec bigint) RETURNS text
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
  SELECT left(btrim(regexp_replace(upper(concat_ws('-', 'MP', i.item_id, st.strain_id, e.nocopk::text)),
                                   '[^A-Z0-9]+', '-', 'g'), '-'), 64)
  FROM public.ecommerce e
  LEFT JOIN public.items i ON i.nocopk = e.item_id
  LEFT JOIN public.strains st ON st.nocopk = e.strain_id
  WHERE e.nocopk = p_ec;
$$;

CREATE FUNCTION public.mp_catalog_default_source_key(p_ec bigint) RETURNS text
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
  SELECT 'mushroomprocess:' || coalesce(nullif(btrim(e.site_key), ''), 'danks.store') || ':ecommerce:' || e.nocopk::text
  FROM public.ecommerce e WHERE e.nocopk = p_ec;
$$;

ALTER FUNCTION public.mp_catalog_operator(jsonb) RENAME TO mp_catalog_operator_074;
ALTER FUNCTION public.mp_catalog_worker(jsonb) RENAME TO mp_catalog_worker_074;
REVOKE ALL ON FUNCTION public.mp_catalog_operator_074(jsonb), public.mp_catalog_worker_074(jsonb) FROM PUBLIC;
DO $$
DECLARE r text;
BEGIN
  FOREACH r IN ARRAY ARRAY['mp_catalog_operator', 'mp_catalog_worker', 'mp_shipping_operator', 'mp_shipping_worker'] LOOP
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = r) THEN
      EXECUTE format('REVOKE ALL ON FUNCTION public.mp_catalog_operator_074(jsonb), public.mp_catalog_worker_074(jsonb) FROM %I', r);
    END IF;
  END LOOP;
END $$;

-- Current stage, next action and every outstanding activation requirement.
CREATE FUNCTION public.mp_catalog_readiness(p_ec bigint) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp SET jit = off AS $$
DECLARE
  e public.ecommerce%ROWTYPE;
  m public.mp_catalog_mappings%ROWTYPE;
  lr public.mp_catalog_requests%ROWTYPE;
  blockers jsonb := '[]'::jsonb;
  warnings jsonb := '[]'::jsonb;
  vis jsonb;
  tax jsonb;
  st text;
  pool text;
  pool_size text;
  overlap bigint;
  dup bigint;
  verified boolean;
  has_remote boolean;
  open_req boolean;
  created boolean;
  stage text;
  next_action text;
  history boolean;
BEGIN
  SELECT * INTO e FROM public.ecommerce WHERE nocopk = p_ec;
  IF NOT FOUND THEN RAISE EXCEPTION 'Mapping % not found', p_ec; END IF;
  SELECT * INTO m FROM public.mp_catalog_mappings WHERE ecommerce_id = p_ec;
  SELECT * INTO lr FROM public.mp_catalog_requests
  WHERE ecommerce_id = p_ec AND request_kind IN ('create_new_product', 'link_existing')
  ORDER BY (status IN ('pending', 'claimed', 'uncertain')) DESC, created_at DESC, attempt DESC LIMIT 1;
  open_req := EXISTS (SELECT 1 FROM public.mp_catalog_requests
                      WHERE ecommerce_id = p_ec AND request_kind IN ('create_new_product', 'link_existing')
                        AND status IN ('pending', 'claimed', 'uncertain'));
  created := EXISTS (SELECT 1 FROM public.mp_catalog_requests
                     WHERE ecommerce_id = p_ec AND request_kind IN ('create_new_product', 'link_existing')
                       AND status = 'completed');
  has_remote := nullif(btrim(coalesce(e.external_product_id, '')), '') IS NOT NULL;
  verified := m.identity_verified_digest IS NOT NULL
              AND m.identity_verified_digest = public.mp_catalog_identity_digest(p_ec);
  history := public.mp_catalog_has_order_history(p_ec);
  vis := public.mp_catalog_visibility_state(p_ec);
  IF m.ecommerce_id IS NOT NULL THEN tax := public.mp_catalog_tax_status(p_ec); END IF;

  IF e.item_id IS NULL THEN
    blockers := blockers || jsonb_build_object('code', 'inventory_item', 'message', 'Select the physical inventory item.');
  END IF;
  IF open_req THEN
    blockers := blockers || jsonb_build_object('code', 'request_open', 'message',
      format('The %s request is %s; wait for the catalog request worker.', replace(lr.request_kind, '_', ' '), lr.status));
  ELSIF lr.status = 'failed' AND NOT (verified AND has_remote) THEN
    blockers := blockers || jsonb_build_object('code', 'request_failed', 'message',
      'The last ' || replace(lr.request_kind, '_', ' ') || ' request failed: ' || coalesce(lr.error, 'no detail') || ' Review it, then retry or cancel.');
  END IF;
  IF nullif(btrim(coalesce(e.erp_item_code, '')), '') IS NULL THEN
    blockers := blockers || jsonb_build_object('code', 'erp_item', 'message', 'ERPNext Item code is missing.');
  END IF;
  IF nullif(btrim(coalesce(e.external_sku, '')), '') IS NULL THEN
    blockers := blockers || jsonb_build_object('code', 'sku', 'message', 'SKU is missing.');
  END IF;
  IF coalesce(e.external_product_id, '') !~ '^[1-9][0-9]*$' THEN
    blockers := blockers || jsonb_build_object('code', 'woo_product', 'message', 'Numeric WooCommerce product ID is missing.');
  END IF;
  IF nullif(btrim(coalesce(m.source_key, '')), '') IS NULL THEN
    blockers := blockers || jsonb_build_object('code', 'source_key', 'message', 'Canonical source key is missing.');
  END IF;
  IF coalesce(m.identity_verification_required, false) AND has_remote AND NOT verified THEN
    blockers := blockers || jsonb_build_object('code', 'identity_unverified', 'message',
      'ERPNext and WooCommerce identities are not verified for the current values; request link verification.');
  END IF;

  SELECT s.pool_key, s.size_kind INTO pool, pool_size FROM public.mp_inventory_specs() s WHERE s.ecommerce_id = p_ec;
  IF e.item_id IS NOT NULL AND (pool IS NULL OR pool_size = 'review') THEN
    blockers := blockers || jsonb_build_object('code', 'specification_review', 'message',
      'The inventory specification needs an explicit size/recipe review.');
  ELSIF pool IS NOT NULL THEN
    SELECT s2.ecommerce_id INTO overlap
    FROM public.mp_inventory_specs() s2
    JOIN public.ecommerce e2 ON e2.nocopk = s2.ecommerce_id
    LEFT JOIN public.mp_catalog_mappings m2 ON m2.ecommerce_id = s2.ecommerce_id
    WHERE s2.pool_key = pool AND s2.ecommerce_id <> p_ec
      AND lower(coalesce(e2.provider, '')) = lower(coalesce(e.provider, ''))
      AND coalesce(e2.site_key, '') = coalesce(e.site_key, '')
      AND coalesce(m2.lifecycle_state, CASE WHEN coalesce(e2.sync_enabled, false) THEN 'active' ELSE 'disabled' END) = 'active'
    LIMIT 1;
    IF overlap IS NOT NULL AND coalesce(m.lifecycle_state, '') <> 'active' THEN
      blockers := blockers || jsonb_build_object('code', 'pool_owned', 'message',
        format('Active mapping #%s already sells this inventory pool.', overlap));
    END IF;
  END IF;
  IF has_remote OR nullif(btrim(coalesce(e.external_sku, '')), '') IS NOT NULL THEN
    SELECT o.nocopk INTO dup FROM public.ecommerce o
    LEFT JOIN public.mp_catalog_mappings om ON om.ecommerce_id = o.nocopk
    WHERE o.nocopk <> p_ec
      AND lower(coalesce(o.provider, '')) = lower(coalesce(e.provider, ''))
      AND coalesce(o.site_key, '') = coalesce(e.site_key, '')
      AND ((has_remote AND coalesce(o.external_product_id, '') = coalesce(e.external_product_id, '')
            AND coalesce(o.external_variation_id, '') = coalesce(e.external_variation_id, ''))
           OR (nullif(btrim(coalesce(e.external_sku, '')), '') IS NOT NULL
               AND upper(coalesce(o.external_sku, '')) = upper(e.external_sku)))
    LIMIT 1;
    IF dup IS NOT NULL THEN
      blockers := blockers || jsonb_build_object('code', 'duplicate_identity', 'message',
        format('Mapping #%s uses the same SKU or WooCommerce product.', dup));
    END IF;
  END IF;

  IF tax IS NOT NULL AND coalesce((tax->>'enforced')::boolean, false) THEN
    IF tax->>'issue' IS NOT NULL THEN
      blockers := blockers || jsonb_build_object('code', 'tax_' || (tax->>'issue'), 'message',
        CASE tax->>'issue'
          WHEN 'readback_required' THEN 'Commerce tax readiness: no ERP/Woo tax readback yet. Run the reviewed tax readiness procedure for this mapping.'
          WHEN 'erp_review_required' THEN 'Commerce tax readiness: an ERPNext item tax and geographic review is required.'
          WHEN 'policy_pending' THEN 'Commerce tax readiness: waiting for the matching active checkout tax policy.'
          ELSE 'Commerce tax readiness: ' || replace(tax->>'issue', '_', ' ') || '.' END);
    ELSIF (tax->>'effective_from')::date > (now() AT TIME ZONE 'UTC')::date THEN
      blockers := blockers || jsonb_build_object('code', 'tax_not_effective', 'message',
        'The ERPNext tax review becomes effective on ' || (tax->>'effective_from') || '.');
    END IF;
  ELSIF tax IS NOT NULL THEN
    warnings := warnings || jsonb_build_object('code', 'tax_not_enforced', 'message',
      'Checkout tax policy is not enforced for this channel; confirm tax treatment before activation.');
  END IF;

  st := vis->>'visibility_status';
  IF st IS NOT NULL AND st NOT IN ('undeclared', 'in_sync', 'not_applicable') THEN
    blockers := blockers || jsonb_build_object('code', 'visibility_' || st, 'message',
      'Storefront visibility is ' || replace(st, '_', ' ') || '; apply and verify it on WooCommerce.');
  ELSIF st = 'undeclared' THEN
    warnings := warnings || jsonb_build_object('code', 'visibility_undeclared', 'message',
      'No storefront visibility is declared; new products are created hidden.');
  END IF;
  IF has_remote AND coalesce(m.woo_status, '') <> 'publish' THEN
    warnings := warnings || jsonb_build_object('code', 'woo_not_published', 'message',
      'The WooCommerce product status is ' || coalesce(nullif(m.woo_status, ''), 'unknown')
      || '; customers cannot buy it until it is published.');
  END IF;
  IF has_remote AND coalesce(m.erp_publication_status, '') <> 'Published' THEN
    warnings := warnings || jsonb_build_object('code', 'erp_content_draft', 'message',
      'ERPNext canonical content is ' || coalesce(nullif(m.erp_publication_status, ''), 'unknown')
      || '; review and publish it through the reviewed catalog publication.');
  END IF;

  stage := CASE
    WHEN m.abandoned_at IS NOT NULL THEN 'abandoned'
    WHEN m.lifecycle_state = 'active' AND m.sync_paused THEN 'paused'
    WHEN m.lifecycle_state = 'active' THEN 'active'
    WHEN m.lifecycle_state = 'disabled' AND m.disable_pending THEN 'disable_pending'
    WHEN lr.status = 'pending' THEN 'request_queued'
    WHEN lr.status = 'claimed' THEN 'request_processing'
    WHEN lr.status = 'uncertain' AND coalesce(lr.reconcile_attempts, 0) >= 5 THEN 'request_needs_review'
    WHEN lr.status = 'uncertain' THEN 'request_uncertain'
    WHEN lr.status = 'failed' AND NOT (verified AND has_remote) THEN 'request_failed'
    WHEN NOT has_remote THEN 'local_draft'
    WHEN coalesce(m.identity_verification_required, false) AND NOT verified THEN 'identities_unverified'
    WHEN jsonb_array_length(blockers) > 0 THEN 'remote_review'
    WHEN m.lifecycle_state = 'disabled' THEN 'ready_to_reenable'
    ELSE 'ready_to_activate'
  END;
  IF stage IN ('active', 'paused', 'abandoned') THEN blockers := '[]'::jsonb; END IF;
  next_action := CASE stage
    WHEN 'abandoned' THEN 'None: this draft was abandoned and is kept for audit history.'
    WHEN 'active' THEN 'Monitor stock publication and storefront visibility.'
    WHEN 'paused' THEN 'Resume sync when the reviewed pause is resolved.'
    WHEN 'disable_pending' THEN 'Wait for the stock worker to confirm zero WooCommerce stock.'
    WHEN 'request_queued' THEN 'Run the catalog request worker (it is not automatic), then refresh.'
    WHEN 'request_processing' THEN 'The catalog request worker is processing; refresh shortly.'
    WHEN 'request_uncertain' THEN 'Run the catalog request worker; it will reconcile by SKU and source key. Do not resubmit.'
    WHEN 'request_needs_review' THEN 'Automatic reconciliation stopped after 5 attempts. Check ERPNext and WooCommerce for the reserved SKU and source key, then cancel the request with confirmation and retry or abandon the draft.'
    WHEN 'request_failed' THEN 'Read the error, correct the product information, then Retry Request or Abandon Draft.'
    WHEN 'local_draft' THEN 'Create new ERPNext + WooCommerce products, or link existing ones for verification.'
    WHEN 'identities_unverified' THEN 'Request link verification of the entered identities.'
    WHEN 'remote_review' THEN 'Resolve the outstanding requirements listed below.'
    WHEN 'ready_to_reenable' THEN 'Re-enable the mapping with a review reason and confirmation.'
    ELSE 'Activate the mapping with a review reason and confirmation.'
  END;

  RETURN jsonb_build_object(
    'ecommerce_id', p_ec,
    'revision', coalesce(m.revision, 0),
    'lifecycle_state', m.lifecycle_state,
    'stage', stage,
    'next_action', next_action,
    'ready_to_activate', stage IN ('ready_to_activate', 'ready_to_reenable'),
    'can_request_creation', m.ecommerce_id IS NOT NULL AND m.abandoned_at IS NULL
      AND m.lifecycle_state IN ('draft', 'review_required') AND NOT has_remote AND NOT open_req AND NOT created
      AND lower(coalesce(e.provider, '')) = 'woocommerce',
    'can_request_link', m.ecommerce_id IS NOT NULL AND m.abandoned_at IS NULL
      AND m.lifecycle_state <> 'active' AND NOT open_req AND lower(coalesce(e.provider, '')) = 'woocommerce',
    'can_abandon', m.ecommerce_id IS NOT NULL AND m.abandoned_at IS NULL
      AND m.lifecycle_state IN ('draft', 'review_required') AND NOT open_req AND NOT has_remote
      AND NOT created AND NOT history,
    'blockers', blockers,
    'warnings', warnings,
    'latest_request', CASE WHEN lr.request_id IS NULL THEN NULL ELSE jsonb_build_object(
      'request_id', lr.request_id, 'request_kind', lr.request_kind, 'status', lr.status, 'error', lr.error,
      'attempt', lr.attempt, 'reconcile_only', lr.reconcile_only, 'created_at', lr.created_at,
      'completed_at', lr.completed_at) END,
    'identity', jsonb_build_object(
      'sku', e.external_sku, 'erp_item_code', e.erp_item_code, 'external_product_id', e.external_product_id,
      'external_variation_id', e.external_variation_id, 'source_key', m.source_key,
      'verification_required', coalesce(m.identity_verification_required, false),
      'verified', verified, 'verified_at', m.identity_verified_at,
      'suggested_sku', public.mp_catalog_default_sku(p_ec),
      'suggested_source_key', public.mp_catalog_default_source_key(p_ec)),
    'tax', tax,
    'visibility', vis
  );
END;
$$;

CREATE FUNCTION public.mp_catalog_list_096(p jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp SET jit = off AS $$
DECLARE
  include_zero boolean := coalesce((p->>'include_zero_stock')::boolean, false);
  filter_provider text := nullif(lower(btrim(coalesce(p->>'provider', ''))), '');
  filter_site text := nullif(btrim(coalesce(p->>'site_key', '')), '');
BEGIN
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
            WHEN m.abandoned_at IS NOT NULL THEN 'abandoned'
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
          END AS display_status,
          m.abandoned_at,
          m.abandoned_by,
          m.abandon_reason,
          coalesce(m.identity_verification_required, false) AS identity_verification_required,
          (m.identity_verified_digest IS NOT NULL
           AND m.identity_verified_digest = public.mp_catalog_identity_digest(e.nocopk)) AS identity_verified,
          m.identity_verified_at,
          CASE WHEN lr.request_id IS NULL THEN NULL ELSE jsonb_build_object(
            'request_id', lr.request_id, 'request_kind', lr.request_kind, 'status', lr.status,
            'error', lr.error, 'created_at', lr.created_at, 'completed_at', lr.completed_at,
            'attempt', lr.attempt) END AS latest_request
        FROM public.ecommerce e
        LEFT JOIN public.items i ON i.nocopk = e.item_id
        LEFT JOIN public.strains st ON st.nocopk = e.strain_id
        LEFT JOIN public.mp_catalog_mappings m ON m.ecommerce_id = e.nocopk
        LEFT JOIN public.recipes rc ON rc.nocopk = m.recipe_id
        LEFT JOIN specs s ON s.ecommerce_id = e.nocopk
        LEFT JOIN cat_inv c ON c.ecommerce_id = e.nocopk
        LEFT JOIN net_inv n ON n.ecommerce_id = e.nocopk
        LEFT JOIN LATERAL (
          SELECT q.request_id, q.request_kind, q.status, q.error, q.created_at, q.completed_at, q.attempt
          FROM public.mp_catalog_requests q
          WHERE q.ecommerce_id = e.nocopk AND q.request_kind IN ('create_new_product', 'link_existing')
          ORDER BY (q.status IN ('pending', 'claimed', 'uncertain')) DESC, q.created_at DESC, q.attempt DESC
          LIMIT 1
        ) lr ON true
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
            ELSE 'Unsupported: ' || coalesce(nullif(btrim(l.status), ''), '(blank)')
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
        -- 058 pool semantics: a blank status is a Products-only pool; a lot-stage
        -- pool contains the lots in that stage plus the item's matching Products.
        SELECT pp.item_id, pp.strain_id, ''::text AS lot_status,
               pp.elig_products, 0::bigint AS elig_lots, pp.total_products, 0::bigint AS total_lots
        FROM phys_products pp
        UNION ALL
        SELECT pl.item_id, pl.strain_id, pl.stage,
               CASE WHEN pl.stage LIKE 'Unsupported: %' THEN 0 ELSE coalesce(pp.elig_products, 0) END,
               pl.elig_lots,
               CASE WHEN pl.stage LIKE 'Unsupported: %' THEN 0 ELSE coalesce(pp.total_products, 0) END,
               pl.total_lots
        FROM phys_lots pl
        LEFT JOIN phys_products pp
          ON pp.item_id = pl.item_id AND pp.strain_id IS NOT DISTINCT FROM pl.strain_id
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
             AND mr.display_status <> 'abandoned'
             AND mr.external_product_id = '') AS missing_woo_id_count,
          (SELECT count(*) FROM mapping_rows mr
           WHERE mr.provider = 'woocommerce'
             AND mr.item_id = ps.item_id
             AND mr.strain_id IS NOT DISTINCT FROM ps.strain_id
             AND mr.display_status <> 'abandoned'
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
            WHEN wm.lot_status LIKE 'Unsupported: %' THEN 'unsupported_lot_status'
            WHEN wm.active_woo_count > 1 THEN 'ambiguous_mapping'
            WHEN wm.is_shared_source_item AND wm.active_woo_count = 0 THEN 'review_required'
            WHEN wm.disabled_woo_count > 0 THEN 'disabled_mapping_exists'
            WHEN wm.incomplete_woo_count > 0 AND wm.missing_woo_id_count > 0 THEN 'missing_woo_identity'
            WHEN wm.incomplete_woo_count > 0 AND wm.missing_erp_count > 0 THEN 'missing_erp_relationship'
            WHEN wm.incomplete_woo_count > 0 THEN 'review_required'
            WHEN wm.other_channel_count > 0 THEN 'shared_pool_alias'
            ELSE 'unmapped'
          END AS discovery_status,
          CASE WHEN wm.lot_status = '' THEN 'products_only'
               WHEN wm.lot_status LIKE 'Unsupported: %' THEN 'unsupported'
               ELSE 'lot_stage_and_products' END AS spec_semantics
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
          'status_semantics', jsonb_build_object('', 'Products only', 'Sterilized', 'Sterilized or sealed lots plus matching Products', 'Pasteurized', 'Pasteurized lots plus matching Products', 'Fully Colonized', 'Fully colonized, fridge or cold-shock lots plus matching Products', 'Inoculated', 'Inoculated or colonizing lots plus matching Products'),
          'channels', coalesce((SELECT jsonb_agg(to_jsonb(c) ORDER BY c.provider, c.site_key) FROM public.mp_catalog_channel_config c), '[]'::jsonb)
        ),
        'summary', jsonb_build_object(
          'total_mappings', (SELECT count(*) FROM mapping_rows),
          'active_mappings', (SELECT count(*) FROM mapping_rows WHERE display_status = 'active'),
          'paused_mappings', (SELECT count(*) FROM mapping_rows WHERE display_status = 'paused'),
          'disabled_mappings', (SELECT count(*) FROM mapping_rows WHERE display_status IN ('disabled', 'disable_pending')),
          'draft_or_incomplete', (SELECT count(*) FROM mapping_rows WHERE display_status IN ('draft', 'incomplete', 'review_required')),
          'abandoned_mappings', (SELECT count(*) FROM mapping_rows WHERE display_status = 'abandoned'),
          'unmapped_specs', (SELECT count(*) FROM unmapped_rows WHERE discovery_status = 'unmapped'),
          'editorial_drift_count', (SELECT count(*) FROM mapping_rows WHERE editorial_drift_status IN ('drift_detected', 'pending_projection'))
        )
      )
    );
END;
$$;

CREATE FUNCTION public.mp_catalog_operator(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET jit = off AS $$
DECLARE
  act text := coalesce(nullif(btrim(p->>'action'), ''), 'list');
  who text := nullif(btrim(coalesce(p->>'operator', '')), '');
  reason_txt text := nullif(btrim(coalesce(p->>'reason', '')), '');
  res jsonb;
  ec_id bigint;
  exp_rev bigint;
  new_rev bigint;
  e_row public.ecommerce%ROWTYPE;
  m_row public.mp_catalog_mappings%ROWTYPE;
  q_row public.mp_catalog_requests%ROWTYPE;
  d_row public.mp_catalog_draft_requests%ROWTYPE;
  draft_key text;
  draft_digest text;
  it_id bigint;
  st_id bigint;
  rc_id bigint;
  dups bigint[];
  product jsonb;
  title text;
  price numeric;
  sku text;
  erp_code text;
  src_key text;
  prod_id text;
  var_id text;
  attempt_no integer;
  req_id uuid;
  before_snap jsonb;
  payload jsonb;
  overlap jsonb;
BEGIN
  IF act = 'list' THEN
    RETURN public.mp_catalog_list_096(p);
  END IF;
  IF act = 'readiness' THEN
    RETURN public.mp_catalog_readiness((p->>'ecommerce_id')::bigint);
  END IF;
  IF act = 'drilldown' THEN
    RETURN public.mp_catalog_operator_074(p);
  END IF;
  IF act = 'preview' THEN
    res := public.mp_catalog_operator_074(p);
    it_id := (p->>'item_id')::bigint;
    st_id := CASE WHEN nullif(btrim(coalesce(p->>'strain_id', '')), '') IS NOT NULL THEN (p->>'strain_id')::bigint END;
    rc_id := CASE WHEN nullif(btrim(coalesce(p->>'recipe_id', '')), '') IS NOT NULL THEN (p->>'recipe_id')::bigint END;
    SELECT coalesce(jsonb_agg(x.id ORDER BY x.id) FILTER (WHERE x.active), '[]'::jsonb),
           coalesce(jsonb_agg(x.id ORDER BY x.id) FILTER (WHERE NOT x.active), '[]'::jsonb)
      INTO overlap, payload
    FROM (
      SELECT (v.value)::bigint AS id, coalesce(m.lifecycle_state, 'active') = 'active' AS active
      FROM jsonb_array_elements_text(coalesce(res->'overlapping_pool_ids', '[]'::jsonb)) v
      LEFT JOIN public.mp_catalog_mappings m ON m.ecommerce_id = (v.value)::bigint
    ) x;
    RETURN res || jsonb_build_object(
      'overlapping_active_ids', overlap,
      'overlapping_draft_ids', payload,
      'evaluated_at', now(),
      'specification', jsonb_build_object(
        'item_id', it_id,
        'item_code', (SELECT item_id FROM public.items WHERE nocopk = it_id),
        'item_name', (SELECT name FROM public.items WHERE nocopk = it_id),
        'strain_id', st_id,
        'strain_name', (SELECT species_strain FROM public.strains WHERE nocopk = st_id),
        'status', coalesce(p->>'status', ''),
        'semantics', public.mp_catalog_status_semantics(p->>'status'),
        'recipe_id', rc_id,
        'recipe_code', (SELECT recipe_id FROM public.recipes WHERE nocopk = rc_id),
        'provider', lower(coalesce(nullif(btrim(p->>'provider'), ''), 'woocommerce')),
        'site_key', coalesce(nullif(btrim(p->>'site_key'), ''), 'danks.store')));
  END IF;

  IF who IS NULL THEN RAISE EXCEPTION 'Operator identity required'; END IF;
  PERFORM pg_advisory_xact_lock(520075);
  PERFORM pg_advisory_xact_lock(520074);
  PERFORM pg_advisory_xact_lock(520052);

  IF act = 'create_draft' THEN
    draft_key := nullif(btrim(coalesce(p->>'request_key', '')), '');
    it_id := CASE WHEN coalesce(p->>'item_id', '') ~ '^[0-9]+$' THEN (p->>'item_id')::bigint END;
    st_id := CASE WHEN coalesce(p->>'strain_id', '') ~ '^[0-9]+$' THEN (p->>'strain_id')::bigint END;
    rc_id := CASE WHEN coalesce(p->>'recipe_id', '') ~ '^[0-9]+$' THEN (p->>'recipe_id')::bigint END;
    draft_digest := md5(jsonb_build_object(
      'item_id', it_id, 'strain_id', st_id, 'recipe_id', rc_id,
      'status', regexp_replace(lower(coalesce(p->>'status', '')), '[^a-z0-9]', '', 'g'),
      'provider', lower(coalesce(nullif(btrim(p->>'provider'), ''), 'woocommerce')),
      'site_key', coalesce(nullif(btrim(p->>'site_key'), ''), 'danks.store'),
      'size_kind', nullif(btrim(coalesce(p->>'size_kind', '')), ''),
      'size_value', nullif(btrim(coalesce(p->>'size_value', '')), ''),
      'external_sku', nullif(btrim(coalesce(p->>'external_sku', '')), ''),
      'external_product_id', nullif(btrim(coalesce(p->>'external_product_id', '')), ''))::text);
    IF draft_key IS NOT NULL THEN
      SELECT * INTO d_row FROM public.mp_catalog_draft_requests WHERE request_key = draft_key;
      IF FOUND THEN
        IF d_row.payload_digest <> draft_digest THEN
          RAISE EXCEPTION 'Draft request key was already used for a different specification; reload the editor and try again';
        END IF;
        SELECT * INTO m_row FROM public.mp_catalog_mappings WHERE ecommerce_id = d_row.ecommerce_id;
        RETURN jsonb_build_object('ok', true, 'ecommerce_id', d_row.ecommerce_id, 'revision', m_row.revision,
                                  'lifecycle_state', m_row.lifecycle_state, 'duplicate', true);
      END IF;
    END IF;
    -- Identity-less drafts of the same specification are the accidental duplicates.
    IF it_id IS NOT NULL AND nullif(btrim(coalesce(p->>'external_sku', '')), '') IS NULL
       AND nullif(btrim(coalesce(p->>'external_product_id', '')), '') IS NULL THEN
      SELECT array_agg(e.nocopk ORDER BY e.nocopk) INTO dups
      FROM public.ecommerce e
      JOIN public.mp_catalog_mappings m ON m.ecommerce_id = e.nocopk
      WHERE e.item_id = it_id
        AND e.strain_id IS NOT DISTINCT FROM st_id
        AND regexp_replace(lower(coalesce(e.status, '')), '[^a-z0-9]', '', 'g')
            = regexp_replace(lower(coalesce(p->>'status', '')), '[^a-z0-9]', '', 'g')
        AND m.recipe_id IS NOT DISTINCT FROM rc_id
        AND m.size_kind IS NOT DISTINCT FROM nullif(btrim(coalesce(p->>'size_kind', '')), '')
        AND m.size_value IS NOT DISTINCT FROM CASE WHEN nullif(btrim(coalesce(p->>'size_value', '')), '') IS NOT NULL
                                                  THEN (p->>'size_value')::numeric END
        AND lower(coalesce(e.provider, '')) = lower(coalesce(nullif(btrim(p->>'provider'), ''), 'woocommerce'))
        AND coalesce(e.site_key, '') = coalesce(nullif(btrim(p->>'site_key'), ''), 'danks.store')
        AND m.abandoned_at IS NULL
        AND m.lifecycle_state IN ('draft', 'review_required');
      IF dups IS NOT NULL THEN
        IF NOT coalesce((p->>'allow_duplicate_specification')::boolean, false) THEN
          RAISE EXCEPTION 'Draft mapping(s) % already cover this inventory specification. Select the existing draft, abandon the duplicate, or confirm a distinct listing with a reason.',
            array_to_string(dups, ', ');
        ELSIF reason_txt IS NULL THEN
          RAISE EXCEPTION 'A reason is required to create another draft for the same inventory specification';
        END IF;
      END IF;
    END IF;
    res := public.mp_catalog_operator_074(p);
    IF draft_key IS NOT NULL THEN
      INSERT INTO public.mp_catalog_draft_requests(request_key, ecommerce_id, payload_digest, created_by)
      VALUES (draft_key, (res->>'ecommerce_id')::bigint, draft_digest, who);
    END IF;
    RETURN res || jsonb_build_object('duplicate', false);
  END IF;

  IF act = 'cancel_request' THEN
    SELECT * INTO q_row FROM public.mp_catalog_requests
    WHERE request_id = (p->>'request_id')::uuid FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Catalog request not found'; END IF;
    IF q_row.status = 'uncertain' THEN
      -- Reconciliation stopped: the operator must have checked ERPNext and Woo for
      -- the reserved SKU and source key. A later retry searches before creating.
      IF coalesce(q_row.reconcile_attempts, 0) < 5 THEN
        RAISE EXCEPTION 'The catalog request worker is still reconciling this request (attempt % of 5); run it again before cancelling', coalesce(q_row.reconcile_attempts, 0);
      END IF;
      IF coalesce((p->>'confirm_remote_reviewed')::boolean, false) IS NOT TRUE THEN
        RAISE EXCEPTION 'Confirm that ERPNext and WooCommerce were checked for the reserved SKU and source key';
      END IF;
    ELSIF q_row.status <> 'pending' THEN
      RAISE EXCEPTION 'Only a pending request, or an uncertain request whose reconciliation stopped, can be cancelled (status: %)', q_row.status;
    END IF;
    IF reason_txt IS NULL THEN RAISE EXCEPTION 'A reason is required to cancel a catalog request'; END IF;
    UPDATE public.mp_catalog_requests
    SET status = 'cancelled', error = 'Cancelled by ' || who || ': ' || reason_txt, completed_at = now()
    WHERE request_id = q_row.request_id;
    SELECT * INTO m_row FROM public.mp_catalog_mappings WHERE ecommerce_id = q_row.ecommerce_id;
    INSERT INTO public.mp_catalog_mapping_revisions
      (ecommerce_id, revision, action, actor, reason, before_state, after_state, receipt_id)
    VALUES (q_row.ecommerce_id, coalesce(m_row.revision, 0), 'cancel_' || q_row.request_kind, who, reason_txt,
            public.mp_catalog_mapping_snapshot(q_row.ecommerce_id), public.mp_catalog_mapping_snapshot(q_row.ecommerce_id),
            q_row.request_id::text);
    RETURN jsonb_build_object('ok', true, 'request_id', q_row.request_id, 'status', 'cancelled');
  END IF;

  IF act IN ('request_creation', 'request_link_verification', 'retry_request', 'abandon_draft') THEN
    IF act = 'retry_request' THEN
      SELECT * INTO q_row FROM public.mp_catalog_requests
      WHERE request_id = (p->>'request_id')::uuid FOR UPDATE;
      IF NOT FOUND THEN RAISE EXCEPTION 'Catalog request not found'; END IF;
      ec_id := q_row.ecommerce_id;
    ELSE
      ec_id := (p->>'ecommerce_id')::bigint;
    END IF;
    IF ec_id IS NULL THEN RAISE EXCEPTION 'ecommerce_id required'; END IF;
    SELECT * INTO e_row FROM public.ecommerce WHERE nocopk = ec_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Mapping % not found', ec_id; END IF;
    SELECT * INTO m_row FROM public.mp_catalog_mappings WHERE ecommerce_id = ec_id FOR UPDATE;
    IF m_row.ecommerce_id IS NULL THEN
      RAISE EXCEPTION 'Mapping % is not managed by Inventory & Commerce Mapping', ec_id;
    END IF;
    exp_rev := (p->>'expected_revision')::bigint;
    IF exp_rev IS NULL THEN RAISE EXCEPTION 'expected_revision required for concurrency control'; END IF;
    IF m_row.revision <> exp_rev THEN
      RAISE EXCEPTION 'Stale mapping revision: expected %, current %. Refresh and review the mapping.', exp_rev, m_row.revision;
    END IF;
    IF m_row.abandoned_at IS NOT NULL THEN RAISE EXCEPTION 'Mapping % was abandoned', ec_id; END IF;
    IF act <> 'abandon_draft' AND lower(coalesce(e_row.provider, '')) <> 'woocommerce' THEN
      RAISE EXCEPTION 'Remote product creation and verification support WooCommerce mappings only';
    END IF;
    IF act <> 'abandon_draft' AND m_row.lifecycle_state = 'active' THEN
      RAISE EXCEPTION 'Disable the active mapping before changing its remote identities';
    END IF;
    SELECT * INTO q_row FROM public.mp_catalog_requests
    WHERE ecommerce_id = ec_id AND request_kind IN ('create_new_product', 'link_existing')
      AND status IN ('pending', 'claimed', 'uncertain')
    ORDER BY created_at DESC, attempt DESC LIMIT 1;
    IF FOUND THEN
      IF act IN ('request_creation', 'request_link_verification') THEN
        RETURN jsonb_build_object('ok', true, 'duplicate', true, 'ecommerce_id', ec_id, 'request_id', q_row.request_id,
                                  'request_kind', q_row.request_kind, 'status', q_row.status, 'revision', m_row.revision);
      END IF;
      RAISE EXCEPTION 'The % request % is still %; wait for the catalog request worker', q_row.request_kind, q_row.request_id, q_row.status;
    END IF;
    before_snap := public.mp_catalog_mapping_snapshot(ec_id);
    new_rev := m_row.revision + 1;

    IF act = 'abandon_draft' THEN
      IF m_row.lifecycle_state NOT IN ('draft', 'review_required') THEN
        RAISE EXCEPTION 'Only a draft mapping can be abandoned; disable active mappings instead';
      END IF;
      IF reason_txt IS NULL OR length(reason_txt) < 10 THEN
        RAISE EXCEPTION 'A reason of at least 10 characters is required to abandon a draft';
      END IF;
      IF coalesce((p->>'confirm_abandon')::boolean, false) IS NOT TRUE THEN
        RAISE EXCEPTION 'Confirm that this draft should be abandoned';
      END IF;
      IF public.mp_catalog_has_order_history(ec_id) OR public.mp_catalog_open_order_count(ec_id) > 0 THEN
        RAISE EXCEPTION 'Mapping % has order history or reservations and cannot be abandoned', ec_id;
      END IF;
      IF nullif(btrim(coalesce(e_row.external_product_id, '')), '') IS NOT NULL
         OR EXISTS (SELECT 1 FROM public.mp_catalog_requests
                    WHERE ecommerce_id = ec_id AND request_kind IN ('create_new_product', 'link_existing')
                      AND status = 'completed') THEN
        RAISE EXCEPTION 'Mapping % names remote ERPNext/WooCommerce records; keep it and link those records deliberately instead of abandoning it', ec_id;
      END IF;
      UPDATE public.ecommerce SET sync_enabled = false, is_primary_public_listing = false, nc_updated_at = now()
      WHERE nocopk = ec_id;
      UPDATE public.mp_catalog_mappings
      SET lifecycle_state = 'disabled', sync_paused = false, disable_pending = false,
          abandoned_at = now(), abandoned_by = who, abandon_reason = reason_txt,
          revision = new_rev, review_note = reason_txt, updated_by = who, updated_at = now()
      WHERE ecommerce_id = ec_id;
      INSERT INTO public.mp_catalog_mapping_revisions
        (ecommerce_id, revision, action, actor, reason, before_state, after_state)
      VALUES (ec_id, new_rev, 'abandon_draft', who, reason_txt, before_snap, public.mp_catalog_mapping_snapshot(ec_id));
      RETURN jsonb_build_object('ok', true, 'ecommerce_id', ec_id, 'revision', new_rev, 'abandoned', true);
    END IF;

    IF act = 'retry_request' THEN
      SELECT * INTO q_row FROM public.mp_catalog_requests WHERE request_id = (p->>'request_id')::uuid;
      IF q_row.request_kind NOT IN ('create_new_product', 'link_existing') OR q_row.status NOT IN ('failed', 'cancelled') THEN
        RAISE EXCEPTION 'Only a failed or cancelled creation or link request can be retried';
      END IF;
      IF reason_txt IS NULL THEN RAISE EXCEPTION 'A reason is required to retry a catalog request'; END IF;
      IF q_row.request_kind = 'create_new_product' AND nullif(btrim(coalesce(e_row.external_product_id, '')), '') IS NOT NULL THEN
        RAISE EXCEPTION 'This mapping already names a WooCommerce product; request link verification instead';
      END IF;
      SELECT count(*) + 1 INTO attempt_no FROM public.mp_catalog_requests
      WHERE ecommerce_id = ec_id AND request_kind = q_row.request_kind;
      payload := q_row.payload - 'catalog_visibility';
      IF q_row.request_kind = 'create_new_product' THEN
        payload := payload || jsonb_build_object('sku', e_row.external_sku, 'erp_item_code', e_row.erp_item_code,
                                                 'source_key', m_row.source_key);
      ELSE
        payload := payload || jsonb_build_object('sku', e_row.external_sku, 'erp_item_code', e_row.erp_item_code,
          'external_product_id', e_row.external_product_id, 'external_variation_id', e_row.external_variation_id,
          'source_key', m_row.source_key);
      END IF;
      INSERT INTO public.mp_catalog_requests
        (idempotency_key, ecommerce_id, request_kind, provider, site_key, status, payload, requested_by, reason, attempt)
      VALUES (q_row.request_kind || ':' || ec_id::text || ':attempt:' || attempt_no::text, ec_id, q_row.request_kind,
              q_row.provider, q_row.site_key, 'pending', payload, who, reason_txt, attempt_no)
      RETURNING request_id INTO req_id;
      INSERT INTO public.mp_catalog_mapping_revisions
        (ecommerce_id, revision, action, actor, reason, before_state, after_state, receipt_id)
      VALUES (ec_id, m_row.revision, 'retry_' || q_row.request_kind, who, reason_txt, before_snap, before_snap, req_id::text);
      RETURN jsonb_build_object('ok', true, 'ecommerce_id', ec_id, 'request_id', req_id, 'status', 'pending',
                                'attempt', attempt_no, 'revision', m_row.revision);
    END IF;

    IF act = 'request_creation' THEN
      IF m_row.lifecycle_state NOT IN ('draft', 'review_required') THEN
        RAISE EXCEPTION 'Only a draft mapping can request new ERPNext and WooCommerce products';
      END IF;
      IF nullif(btrim(coalesce(e_row.external_product_id, '')), '') IS NOT NULL THEN
        RAISE EXCEPTION 'This draft already names WooCommerce product %; use link verification instead', e_row.external_product_id;
      END IF;
      IF EXISTS (SELECT 1 FROM public.mp_catalog_requests
                 WHERE ecommerce_id = ec_id AND request_kind = 'create_new_product' AND status = 'completed') THEN
        RAISE EXCEPTION 'Products were already created for mapping %', ec_id;
      END IF;
      IF e_row.item_id IS NULL THEN RAISE EXCEPTION 'Select the physical inventory item first'; END IF;
      product := p->'product';
      IF jsonb_typeof(product) IS DISTINCT FROM 'object' THEN
        RAISE EXCEPTION 'Product information is required';
      END IF;
      title := nullif(btrim(coalesce(product->>'public_title', '')), '');
      IF title IS NULL OR length(title) > 140 THEN
        RAISE EXCEPTION 'A public title of 1 to 140 characters is required';
      END IF;
      IF coalesce(product->>'price', '') !~ '^[0-9]+(\.[0-9]{1,2})?$' OR (product->>'price')::numeric <= 0 THEN
        RAISE EXCEPTION 'A positive reviewed price with at most two decimals is required';
      END IF;
      price := (product->>'price')::numeric;
      IF nullif(btrim(coalesce(product->>'category', '')), '') IS NULL THEN
        RAISE EXCEPTION 'An ERPNext Item Group (category) is required';
      END IF;
      IF coalesce(nullif(btrim(product->>'currency'), ''), 'USD') !~ '^[A-Z]{3}$' THEN
        RAISE EXCEPTION 'Currency must be a three-letter code';
      END IF;
      -- Stock publication verifies the source key on the Woo parent product and
      -- source keys are unique per mapping, so only simple products are created.
      IF coalesce(product->>'product_type', 'simple') <> 'simple' THEN
        RAISE EXCEPTION 'New products are created as simple products. Create a variation in WooCommerce, then use Link Existing to verify it';
      END IF;
      IF nullif(btrim(coalesce(product->>'weight_oz', '')), '') IS NOT NULL
         AND (product->>'weight_oz' !~ '^[0-9]+(\.[0-9]+)?$' OR (product->>'weight_oz')::numeric <= 0) THEN
        RAISE EXCEPTION 'Weight must be a positive number of ounces';
      END IF;
      sku := coalesce(nullif(btrim(coalesce(product->>'sku', '')), ''), nullif(btrim(coalesce(e_row.external_sku, '')), ''),
                      public.mp_catalog_default_sku(ec_id));
      IF sku !~ '^[A-Za-z0-9][A-Za-z0-9._-]{1,63}$' THEN
        RAISE EXCEPTION 'SKU must be 2 to 64 letters, digits, dots, dashes or underscores';
      END IF;
      erp_code := coalesce(nullif(btrim(coalesce(product->>'erp_item_code', '')), ''),
                           nullif(btrim(coalesce(e_row.erp_item_code, '')), ''), sku);
      IF erp_code !~ '^[A-Za-z0-9][A-Za-z0-9 ._/-]{0,139}$' OR erp_code <> btrim(erp_code) THEN
        RAISE EXCEPTION 'ERPNext Item code must be 1 to 140 letters, digits, spaces, dots, slashes, dashes or underscores';
      END IF;
      src_key := coalesce(nullif(btrim(coalesce(m_row.source_key, '')), ''), public.mp_catalog_default_source_key(ec_id));
      PERFORM 1 FROM public.ecommerce o
      WHERE o.nocopk <> ec_id
        AND lower(coalesce(nullif(btrim(o.provider), ''), 'ecwid')) = lower(e_row.provider)
        AND coalesce(nullif(btrim(o.site_key), ''), 'dank_mushrooms') = e_row.site_key
        AND upper(coalesce(nullif(btrim(o.external_sku), ''), nullif(btrim(o.ecwid_sku), ''), '')) = upper(sku);
      IF FOUND THEN RAISE EXCEPTION 'SKU % is already used by another mapping', sku; END IF;
      PERFORM 1 FROM public.ecommerce o
      LEFT JOIN public.mp_catalog_mappings om ON om.ecommerce_id = o.nocopk
      WHERE o.nocopk <> ec_id
        AND lower(coalesce(nullif(btrim(o.provider), ''), 'ecwid')) = lower(e_row.provider)
        AND coalesce(nullif(btrim(o.site_key), ''), 'dank_mushrooms') = e_row.site_key
        AND upper(btrim(coalesce(o.erp_item_code, ''))) = upper(erp_code);
      IF FOUND THEN RAISE EXCEPTION 'ERPNext Item % is already mapped on this channel', erp_code; END IF;
      PERFORM 1 FROM public.mp_catalog_mappings om WHERE om.ecommerce_id <> ec_id AND om.source_key = src_key;
      IF FOUND THEN RAISE EXCEPTION 'Source key % is already used by another mapping', src_key; END IF;

      UPDATE public.ecommerce SET external_sku = sku, erp_item_code = erp_code, nc_updated_at = now()
      WHERE nocopk = ec_id;
      UPDATE public.mp_catalog_mappings
      SET source_key = src_key, revision = new_rev, identity_verification_required = true,
          identity_verified_digest = NULL, identity_verified_at = NULL, identity_verified_request = NULL,
          erp_content_name = coalesce(erp_content_name, erp_code),
          updated_by = who, updated_at = now()
      WHERE ecommerce_id = ec_id;
      SELECT count(*) + 1 INTO attempt_no FROM public.mp_catalog_requests
      WHERE ecommerce_id = ec_id AND request_kind = 'create_new_product';
      payload := jsonb_strip_nulls(jsonb_build_object(
        'public_title', title, 'sku', sku, 'erp_item_code', erp_code, 'source_key', src_key,
        'uom', coalesce(nullif(btrim(product->>'uom'), ''), 'Nos'),
        'category', btrim(product->>'category'),
        'price', to_char(price, 'FM999999990.00'),
        'currency', coalesce(nullif(btrim(product->>'currency'), ''), 'USD'),
        'tax_class', 'pending_erp_review',
        'weight_oz', nullif(btrim(coalesce(product->>'weight_oz', '')), ''),
        'product_type', coalesce(product->>'product_type', 'simple'),
        'parent_woo_id', nullif(btrim(coalesce(product->>'parent_woo_id', '')), ''),
        'short_description', nullif(btrim(coalesce(product->>'short_description', '')), '')));
      INSERT INTO public.mp_catalog_requests
        (idempotency_key, ecommerce_id, request_kind, provider, site_key, status, payload, requested_by, reason, attempt)
      VALUES ('create_new_product:' || ec_id::text || ':attempt:' || attempt_no::text, ec_id, 'create_new_product',
              lower(e_row.provider), e_row.site_key, 'pending', payload, who,
              coalesce(reason_txt, 'Requested ERPNext and WooCommerce draft creation'), attempt_no)
      RETURNING request_id INTO req_id;
      INSERT INTO public.mp_catalog_mapping_revisions
        (ecommerce_id, revision, action, actor, reason, before_state, after_state, receipt_id)
      VALUES (ec_id, new_rev, 'request_product_creation', who,
              coalesce(reason_txt, 'Requested ERPNext and WooCommerce draft creation'),
              before_snap, public.mp_catalog_mapping_snapshot(ec_id), req_id::text);
      RETURN jsonb_build_object('ok', true, 'duplicate', false, 'ecommerce_id', ec_id, 'request_id', req_id,
                                'status', 'pending', 'revision', new_rev, 'sku', sku, 'erp_item_code', erp_code,
                                'source_key', src_key, 'attempt', attempt_no);
    END IF;

    -- request_link_verification: persist the reviewed identities, then verify remotely.
    prod_id := nullif(btrim(coalesce(p->>'external_product_id', '')), '');
    var_id := nullif(btrim(coalesce(p->>'external_variation_id', '')), '');
    sku := nullif(btrim(coalesce(p->>'external_sku', '')), '');
    erp_code := nullif(btrim(coalesce(p->>'erp_item_code', '')), '');
    IF prod_id IS NULL OR prod_id !~ '^[1-9][0-9]*$' THEN
      RAISE EXCEPTION 'The numeric WooCommerce product ID of the existing product is required';
    END IF;
    IF var_id IS NOT NULL AND var_id !~ '^[1-9][0-9]*$' THEN
      RAISE EXCEPTION 'WooCommerce variation ID must be numeric';
    END IF;
    IF sku IS NULL THEN RAISE EXCEPTION 'The SKU of the existing WooCommerce product is required'; END IF;
    IF erp_code IS NULL THEN RAISE EXCEPTION 'The existing ERPNext Item code is required'; END IF;
    res := public.mp_catalog_operator_074(jsonb_build_object(
      'action', 'link_existing', 'operator', who, 'reason', coalesce(reason_txt, 'Link existing ERPNext and WooCommerce products'),
      'ecommerce_id', ec_id, 'expected_revision', m_row.revision,
      'external_sku', sku, 'external_product_id', prod_id, 'external_variation_id', var_id,
      'erp_item_code', erp_code, 'erp_content_name', erp_code)
      || CASE WHEN nullif(btrim(coalesce(p->>'source_key', '')), '') IS NOT NULL
              THEN jsonb_build_object('source_key', btrim(p->>'source_key')) ELSE '{}'::jsonb END);
    new_rev := (res->>'revision')::bigint;
    UPDATE public.mp_catalog_mappings
    SET identity_verification_required = true, identity_verified_digest = NULL,
        identity_verified_at = NULL, identity_verified_request = NULL
    WHERE ecommerce_id = ec_id
    RETURNING * INTO m_row;
    SELECT count(*) + 1 INTO attempt_no FROM public.mp_catalog_requests
    WHERE ecommerce_id = ec_id AND request_kind = 'link_existing';
    INSERT INTO public.mp_catalog_requests
      (idempotency_key, ecommerce_id, request_kind, provider, site_key, status, payload, requested_by, reason, attempt)
    VALUES ('link_existing:' || ec_id::text || ':attempt:' || attempt_no::text, ec_id, 'link_existing',
            lower(e_row.provider), e_row.site_key, 'pending',
            jsonb_strip_nulls(jsonb_build_object(
              'sku', sku, 'erp_item_code', erp_code, 'external_product_id', prod_id, 'external_variation_id', var_id,
              'source_key', m_row.source_key, 'proposed_source_key', public.mp_catalog_default_source_key(ec_id),
              'allow_source_key_write', coalesce((p->>'confirm_source_key_write')::boolean, false))),
            who, coalesce(reason_txt, 'Verify existing ERPNext and WooCommerce products'), attempt_no)
    RETURNING request_id INTO req_id;
    RETURN jsonb_build_object('ok', true, 'duplicate', false, 'ecommerce_id', ec_id, 'revision', new_rev,
                              'saved_locally', true, 'verified', false, 'request_id', req_id, 'status', 'pending');
  END IF;

  IF act IN ('update_draft', 'link_existing', 'request_new_product', 'activate', 'reenable',
             'pause_sync', 'resume_sync', 'disable') THEN
    ec_id := CASE WHEN coalesce(p->>'ecommerce_id', '') ~ '^[0-9]+$' THEN (p->>'ecommerce_id')::bigint END;
    SELECT * INTO m_row FROM public.mp_catalog_mappings WHERE ecommerce_id = ec_id;
    IF m_row.abandoned_at IS NOT NULL THEN
      RAISE EXCEPTION 'Mapping % was abandoned and is kept only for audit history', ec_id;
    END IF;
    IF act IN ('activate', 'reenable') AND m_row.ecommerce_id IS NOT NULL THEN
      IF EXISTS (SELECT 1 FROM public.mp_catalog_requests
                 WHERE ecommerce_id = ec_id AND request_kind IN ('create_new_product', 'link_existing')
                   AND status IN ('pending', 'claimed', 'uncertain')) THEN
        RAISE EXCEPTION 'A catalog creation or link request is still open for mapping %', ec_id;
      END IF;
      IF m_row.identity_verification_required
         AND m_row.identity_verified_digest IS DISTINCT FROM public.mp_catalog_identity_digest(ec_id) THEN
        RAISE EXCEPTION 'Verified ERPNext and WooCommerce identities are required before activation; request link verification for the current identities';
      END IF;
    END IF;
  END IF;

  RETURN public.mp_catalog_operator_074(p);
END;
$$;

CREATE FUNCTION public.mp_catalog_worker(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET jit = off AS $$
DECLARE
  act text := nullif(btrim(coalesce(p->>'action', '')), '');
  prov text := lower(coalesce(nullif(btrim(p->>'provider'), ''), 'woocommerce'));
  site text := coalesce(nullif(btrim(p->>'site_key'), ''), 'danks.store');
  who text := coalesce(nullif(btrim(p->>'actor'), ''), 'catalog-worker');
  q_row public.mp_catalog_requests%ROWTYPE;
  e_row public.ecommerce%ROWTYPE;
  res jsonb;
  result jsonb := p->'result';
  n integer;
  tok uuid;
BEGIN
  IF act = 'recover_stale' THEN
    WITH stale AS (
      UPDATE public.mp_catalog_requests
      SET status = 'uncertain', reconcile_only = true, claim_token = NULL,
          error = 'Worker stopped after claiming this request; reconcile by SKU and source key before any retry'
      WHERE status = 'claimed' AND provider = prov AND site_key = site
        AND request_kind IN ('create_new_product', 'link_existing')
        AND claimed_at < now() - make_interval(mins => greatest(coalesce((p->>'stale_minutes')::int, 15), 5))
      RETURNING request_id
    )
    SELECT count(*) INTO n FROM stale;
    RETURN jsonb_build_object('ok', true, 'recovered', n);
  END IF;

  IF act = 'claim_request' AND coalesce(p->>'mode', 'pending') = 'reconcile' THEN
    SELECT * INTO q_row FROM public.mp_catalog_requests
    WHERE status = 'uncertain' AND reconcile_only AND provider = prov AND site_key = site
      AND request_kind IN ('create_new_product', 'link_existing')
      AND (p->>'request_kind' IS NULL OR request_kind = p->>'request_kind')
      AND reconcile_attempts < 5
    ORDER BY created_at
    LIMIT 1
    FOR UPDATE SKIP LOCKED;
    IF NOT FOUND THEN RETURN '{}'::jsonb; END IF;
    tok := gen_random_uuid();
    UPDATE public.mp_catalog_requests
    SET status = 'claimed', claim_token = tok, claimed_at = now(), reconcile_attempts = reconcile_attempts + 1
    WHERE request_id = q_row.request_id
    RETURNING * INTO q_row;
    RETURN to_jsonb(q_row);
  END IF;

  IF act = 'mark_uncertain' THEN
    res := public.mp_catalog_worker_074(p);
    UPDATE public.mp_catalog_requests SET reconcile_only = true WHERE request_id = (p->>'request_id')::uuid;
    RETURN res;
  END IF;

  IF act = 'complete_request' THEN
    SELECT * INTO q_row FROM public.mp_catalog_requests WHERE request_id = (p->>'request_id')::uuid FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Catalog request not found'; END IF;
    IF q_row.request_kind = 'link_existing' AND q_row.ecommerce_id IS NOT NULL THEN
      SELECT * INTO e_row FROM public.ecommerce WHERE nocopk = q_row.ecommerce_id;
      IF jsonb_typeof(result) IS DISTINCT FROM 'object'
         OR upper(coalesce(result->>'sku', '')) <> upper(coalesce(e_row.external_sku, ''))
         OR coalesce(result->>'external_product_id', '') <> coalesce(e_row.external_product_id, '')
         OR coalesce(result->>'external_variation_id', '') <> coalesce(e_row.external_variation_id, '')
         OR coalesce(result->>'erp_item_code', '') <> coalesce(e_row.erp_item_code, '') THEN
        RAISE EXCEPTION 'Link verification result does not match the requested identities; fail the request instead';
      END IF;
    END IF;
    res := public.mp_catalog_worker_074(p);
    IF q_row.request_kind IN ('create_new_product', 'link_existing') AND q_row.ecommerce_id IS NOT NULL
       AND coalesce((result->>'verified')::boolean, false) THEN
      UPDATE public.mp_catalog_mappings
      SET identity_verified_digest = public.mp_catalog_identity_digest(q_row.ecommerce_id),
          identity_verified_at = now(), identity_verified_request = q_row.request_id
      WHERE ecommerce_id = q_row.ecommerce_id;
    END IF;
    RETURN res || jsonb_build_object('verified', coalesce((result->>'verified')::boolean, false));
  END IF;

  RETURN public.mp_catalog_worker_074(p);
END;
$$;

-- Preview and drilldown use the 058 pool semantics: a blank status is a
-- Products-only specification and never includes lots.
CREATE OR REPLACE FUNCTION public.mp_catalog_spec_units(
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
        WHEN prm.stage = ''
          THEN 'products_only_specification'
        WHEN NOT (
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

REVOKE ALL ON public.mp_catalog_draft_requests FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mp_catalog_identity_digest(bigint),
  public.mp_catalog_status_semantics(text),
  public.mp_catalog_default_sku(bigint),
  public.mp_catalog_default_source_key(bigint),
  public.mp_catalog_readiness(bigint),
  public.mp_catalog_list_096(jsonb),
  public.mp_catalog_operator(jsonb),
  public.mp_catalog_worker(jsonb) FROM PUBLIC;
DO $$
BEGIN
  IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'mp_catalog_operator') THEN
    GRANT EXECUTE ON FUNCTION public.mp_catalog_operator(jsonb) TO mp_catalog_operator;
  END IF;
  IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'mp_catalog_worker') THEN
    GRANT EXECUTE ON FUNCTION public.mp_catalog_worker(jsonb) TO mp_catalog_worker;
  END IF;
END $$;

COMMIT;
