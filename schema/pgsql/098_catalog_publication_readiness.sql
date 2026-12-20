-- #145: separate catalog readiness tracks, reviewed publication and visibility intent.
--
-- Additive and forward-only. Keeps the public mp_catalog_operator(jsonb) and
-- mp_catalog_worker(jsonb) signatures and their role grants; the 097 wrappers are
-- renamed to *_097 and are reachable only through the new wrappers. Everything not
-- listed here keeps its 097 behavior; existing activation safeguards are unchanged.
--
-- Defects corrected:
--   * Readiness reported "ready to activate" and the page marked content, price,
--     tax and visibility complete while canonical content and the Woo product were
--     drafts, tax was unverified and no visibility was declared. Readiness now
--     reports separate tracks (identity, content, price, tax, visibility,
--     publication, activation, storefront availability), each with its own state,
--     and separates blocking requirements from advisory items. Activation with
--     advisory items requires the operator to acknowledge each one; the
--     acknowledgement is recorded. Mapping activation (stock synchronization) and
--     storefront publication remain separate steps.
--   * A product creation request carried "hidden" (or the operator's choice) to
--     WooCommerce, but MushroomProcess left the intended visibility undeclared.
--     The operator's creation request now declares that intent, attributed to the
--     requesting operator and recorded in the audit history. Remote state is never
--     used to declare intent.
--   * Submitting Link Existing with the identities that are already verified
--     queued another verification and invalidated them. An unchanged submission of
--     verified identities is now an idempotent no-op; changed identities still
--     require verification.
--
-- Adds reviewed storefront publication of a verified product and read-only
-- editorial reconciliation as requests the catalog request worker executes. They
-- live in their own table, so the generic 074/096 claim paths cannot take them.
-- Publication projects Published ERPNext canonical content (title, descriptions,
-- SEO) to the Woo product and publishes it with the declared catalog visibility.
-- It never changes price, stock, tax, categories or images and never activates a
-- mapping.
BEGIN;

DO $$
BEGIN
  IF to_regprocedure('public.mp_catalog_operator_096(jsonb)') IS NULL
     OR to_regprocedure('public.mp_catalog_readiness_097(bigint)') IS NULL
     OR to_regprocedure('public.mp_catalog_visibility_record(jsonb,text,text,text,text)') IS NULL THEN
    RAISE EXCEPTION '098 requires migrations 094 through 097';
  END IF;
  IF to_regclass('public.mp_catalog_publication_requests') IS NOT NULL
     OR to_regprocedure('public.mp_catalog_operator_097(jsonb)') IS NOT NULL THEN
    RAISE EXCEPTION '098 catalog publication readiness is already installed';
  END IF;
END;
$$;

-- Reviewed publication and read-only editorial reconciliation of a verified product.
CREATE TABLE public.mp_catalog_publication_requests (
  request_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  idempotency_key text NOT NULL UNIQUE CHECK (btrim(idempotency_key) <> ''),
  ecommerce_id bigint NOT NULL REFERENCES public.mp_catalog_mappings(ecommerce_id),
  request_kind text NOT NULL CHECK (request_kind IN ('publish_product', 'editorial_check')),
  provider text NOT NULL CHECK (provider = 'woocommerce'),
  site_key text NOT NULL CHECK (btrim(site_key) <> ''),
  target_product_id text NOT NULL CHECK (target_product_id ~ '^[1-9][0-9]*$'),
  target_variation_id text CHECK (target_variation_id IS NULL OR target_variation_id ~ '^[1-9][0-9]*$'),
  sku text NOT NULL CHECK (btrim(sku) <> ''),
  erp_item_code text NOT NULL CHECK (btrim(erp_item_code) <> ''),
  source_key text NOT NULL CHECK (btrim(source_key) <> ''),
  intended_visibility text CHECK (intended_visibility IS NULL OR intended_visibility IN ('visible', 'catalog', 'search', 'hidden')),
  mapping_revision bigint NOT NULL,
  status text NOT NULL DEFAULT 'pending'
    CHECK (status IN ('pending', 'claimed', 'completed', 'uncertain', 'failed', 'cancelled')),
  attempt integer NOT NULL DEFAULT 1 CHECK (attempt >= 1),
  reconcile_attempts integer NOT NULL DEFAULT 0 CHECK (reconcile_attempts >= 0),
  requested_by text NOT NULL CHECK (btrim(requested_by) <> ''),
  reason text NOT NULL CHECK (btrim(reason) <> ''),
  claim_token uuid,
  claimed_at timestamptz,
  completed_at timestamptz,
  result jsonb,
  error text,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  CHECK (request_kind <> 'publish_product' OR (intended_visibility IS NOT NULL AND target_variation_id IS NULL))
);
CREATE UNIQUE INDEX uq_mp_catalog_publication_open
  ON public.mp_catalog_publication_requests (ecommerce_id)
  WHERE status IN ('pending', 'claimed', 'uncertain');
CREATE INDEX ix_mp_catalog_publication_requests_ec
  ON public.mp_catalog_publication_requests (ecommerce_id, created_at DESC);
CREATE INDEX ix_mp_catalog_publication_requests_status
  ON public.mp_catalog_publication_requests (status, provider, site_key, created_at);

-- Operator-facing label of a catalog request kind.
CREATE FUNCTION public.mp_catalog_request_label(p_kind text) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
  SELECT CASE p_kind
    WHEN 'create_new_product' THEN 'Product creation'
    WHEN 'link_existing' THEN 'Link verification'
    WHEN 'publish_product' THEN 'Storefront publication'
    WHEN 'editorial_check' THEN 'Editorial reconciliation'
    WHEN 'verify_readback' THEN 'Stock readback'
    WHEN 'disable_remote' THEN 'Remote shutdown'
    ELSE replace(coalesce(p_kind, 'request'), '_', ' ') END;
$$;

CREATE FUNCTION public.mp_catalog_request_summary(p_kind text, p_id uuid, p_status text, p_attempt integer,
                                                  p_error text, p_created timestamptz, p_claimed timestamptz,
                                                  p_completed timestamptz, p_by text) RETURNS jsonb
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
  SELECT CASE WHEN p_id IS NULL THEN NULL ELSE jsonb_build_object(
    'request_id', p_id, 'request_kind', p_kind, 'label', public.mp_catalog_request_label(p_kind),
    'status', p_status, 'attempt', p_attempt, 'error', p_error, 'created_at', p_created,
    'claimed_at', p_claimed, 'completed_at', p_completed, 'requested_by', p_by) END;
$$;

-- Last editorial observation reported by the catalog request worker.
CREATE FUNCTION public.mp_catalog_editorial_observation(p_ec bigint) RETURNS jsonb
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
  SELECT q.result || jsonb_build_object('request_id', q.request_id, 'request_kind', q.request_kind,
                                        'observed_at', q.completed_at)
  FROM public.mp_catalog_publication_requests q
  WHERE q.ecommerce_id = p_ec AND q.status = 'completed' AND q.result IS NOT NULL
  ORDER BY q.completed_at DESC, q.created_at DESC LIMIT 1;
$$;

ALTER FUNCTION public.mp_catalog_operator(jsonb) RENAME TO mp_catalog_operator_097;
ALTER FUNCTION public.mp_catalog_worker(jsonb) RENAME TO mp_catalog_worker_097;
REVOKE ALL ON FUNCTION public.mp_catalog_operator_097(jsonb), public.mp_catalog_worker_097(jsonb) FROM PUBLIC;
DO $$
DECLARE r text;
BEGIN
  FOREACH r IN ARRAY ARRAY['mp_catalog_operator', 'mp_catalog_worker', 'mp_shipping_operator', 'mp_shipping_worker'] LOOP
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = r) THEN
      EXECUTE format('REVOKE ALL ON FUNCTION public.mp_catalog_operator_097(jsonb), public.mp_catalog_worker_097(jsonb) FROM %I', r);
    END IF;
  END LOOP;
END $$;

-- Readiness with separate tracks. Blocking requirements stay exactly those the
-- backend already enforces; advisory items must be acknowledged at activation.
CREATE FUNCTION public.mp_catalog_readiness_098(p_ec bigint) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp SET jit = off AS $$
DECLARE
  r jsonb := public.mp_catalog_readiness_097(p_ec);
  e public.ecommerce%ROWTYPE;
  m public.mp_catalog_mappings%ROWTYPE;
  cq public.mp_catalog_requests%ROWTYPE;
  lq public.mp_catalog_requests%ROWTYPE;
  pq public.mp_catalog_publication_requests%ROWTYPE;
  vis jsonb := r->'visibility';
  tax jsonb := r->'tax';
  obs jsonb := public.mp_catalog_editorial_observation(p_ec);
  blockers jsonb := coalesce(r->'blockers', '[]'::jsonb);
  advisory jsonb := '[]'::jsonb;
  w jsonb;
  steps jsonb := '[]'::jsonb;
  has_remote boolean;
  verified boolean;
  active boolean;
  vstat text := vis->>'visibility_status';
  erp_status text;
  woo_status text;
  editorial text;
  published boolean;
  content_state text;
  price_state text;
  tax_state text;
  vis_state text;
  pub_state text;
  act_state text;
  shop_state text;
  shop_detail text;
  shop_origin text;
  preview_url text;
  public_issue text;
  open_create boolean;
  ready boolean;
  pub_block jsonb := '[]'::jsonb;
BEGIN
  SELECT * INTO e FROM public.ecommerce WHERE nocopk = p_ec;
  SELECT * INTO m FROM public.mp_catalog_mappings WHERE ecommerce_id = p_ec;
  SELECT * INTO cq FROM public.mp_catalog_requests
  WHERE ecommerce_id = p_ec AND request_kind = 'create_new_product' ORDER BY created_at DESC, attempt DESC LIMIT 1;
  SELECT * INTO lq FROM public.mp_catalog_requests
  WHERE ecommerce_id = p_ec AND request_kind = 'link_existing' ORDER BY created_at DESC, attempt DESC LIMIT 1;
  SELECT * INTO pq FROM public.mp_catalog_publication_requests
  WHERE ecommerce_id = p_ec ORDER BY (status IN ('pending', 'claimed', 'uncertain')) DESC, created_at DESC LIMIT 1;

  has_remote := coalesce(e.external_product_id, '') ~ '^[1-9][0-9]*$';
  verified := coalesce((r->'identity'->>'verified')::boolean, false);
  active := m.lifecycle_state = 'active';
  open_create := EXISTS (SELECT 1 FROM public.mp_catalog_requests
                         WHERE ecommerce_id = p_ec AND request_kind IN ('create_new_product', 'link_existing')
                           AND status IN ('pending', 'claimed', 'uncertain'));
  erp_status := coalesce(obs->>'erp_publication_status', nullif(m.erp_publication_status, ''));
  woo_status := coalesce(vis->>'remote_status', obs->>'woo_status', nullif(m.woo_status, ''));
  editorial := coalesce(nullif(m.editorial_drift_status, ''), 'unknown');
  published := woo_status = 'publish';

  -- Advisory items: everything the 096/097 readiness reported as a warning, with
  -- unverified tax classification named separately from the unenforced policy.
  FOR w IN SELECT * FROM jsonb_array_elements(coalesce(r->'warnings', '[]'::jsonb)) LOOP
    IF w->>'code' = 'tax_not_enforced' AND tax->>'issue' IS NOT NULL THEN
      advisory := advisory || jsonb_build_object('code', 'tax_unverified', 'message',
        'Tax classification is not verified (' || replace(tax->>'issue', '_', ' ')
        || '), and the checkout tax policy is not enforced for this channel. This is not an approved tax exemption.');
    ELSE
      advisory := advisory || w;
    END IF;
  END LOOP;

  -- Content: ERPNext canonical content must be Published and match the Woo product.
  content_state := CASE
    WHEN NOT has_remote THEN 'pending'
    WHEN erp_status = 'Published' AND editorial = 'in_sync' THEN 'done'
    WHEN editorial = 'drift_detected' THEN 'attention'
    ELSE 'pending' END;
  price_state := CASE
    WHEN NOT has_remote THEN 'pending'
    WHEN (obs->>'price_matches')::boolean IS TRUE THEN 'done'
    WHEN (obs->>'price_matches')::boolean IS FALSE THEN 'attention'
    ELSE 'pending' END;
  tax_state := CASE
    WHEN tax IS NULL OR NOT has_remote THEN 'pending'
    WHEN tax->>'issue' IS NULL AND coalesce((tax->>'effective_from')::date <= (now() AT TIME ZONE 'UTC')::date, true) THEN 'done'
    WHEN coalesce((tax->>'enforced')::boolean, false) THEN 'blocking'
    ELSE 'advisory' END;
  vis_state := CASE
    WHEN vstat = 'not_applicable' THEN 'done'
    WHEN vstat = 'in_sync' THEN 'done'
    WHEN vstat = 'undeclared' OR vstat IS NULL THEN 'pending'
    WHEN vstat LIKE 'apply_%' OR vstat = 'unverified' THEN 'in_progress'
    ELSE 'attention' END;

  -- Publication of the Woo product (separate from activation).
  IF NOT has_remote THEN
    pub_block := pub_block || jsonb_build_object('code', 'no_remote_product', 'message', 'Create or link the products first.');
  END IF;
  IF has_remote AND NOT verified THEN
    pub_block := pub_block || jsonb_build_object('code', 'identity_unverified', 'message', 'Verify the ERPNext and WooCommerce identities first.');
  END IF;
  IF open_create THEN
    pub_block := pub_block || jsonb_build_object('code', 'request_open', 'message', 'Wait for the open creation or link request.');
  END IF;
  IF has_remote AND nullif(btrim(coalesce(e.external_variation_id, '')), '') IS NOT NULL THEN
    pub_block := pub_block || jsonb_build_object('code', 'variation', 'message', 'Publish variations and their parent product in WooCommerce; this publishes simple products only.');
  END IF;
  IF vis->>'intended_visibility' IS NULL THEN
    pub_block := pub_block || jsonb_build_object('code', 'visibility_undeclared', 'message', 'Declare the intended storefront visibility first.');
  END IF;
  IF m.abandoned_at IS NOT NULL THEN
    pub_block := '[]'::jsonb || jsonb_build_object('code', 'abandoned', 'message', 'This draft was abandoned.');
  END IF;
  pub_state := CASE
    WHEN pq.status = 'uncertain' AND pq.reconcile_attempts >= 5 THEN 'attention'
    WHEN pq.status IN ('pending', 'claimed', 'uncertain') AND pq.request_kind = 'publish_product' THEN 'in_progress'
    WHEN published AND erp_status = 'Published' AND editorial = 'in_sync' THEN 'done'
    WHEN pq.status = 'failed' AND pq.request_kind = 'publish_product' THEN 'attention'
    ELSE 'pending' END;

  ready := coalesce((r->>'ready_to_activate')::boolean, false);
  act_state := CASE
    WHEN active THEN 'done'
    WHEN ready AND jsonb_array_length(advisory) = 0 THEN 'ready'
    WHEN ready THEN 'ready_with_advisories'
    WHEN has_remote THEN 'blocking'
    ELSE 'pending' END;

  -- Storefront availability: what a customer can actually do now.
  SELECT c.public_origin INTO shop_origin FROM public.mp_catalog_channel_config c
  WHERE c.provider = lower(coalesce(nullif(btrim(e.provider), ''), 'woocommerce'))
    AND c.site_key = coalesce(nullif(btrim(e.site_key), ''), 'danks.store');
  public_issue := CASE
    WHEN NOT has_remote THEN 'There is no WooCommerce product yet.'
    WHEN woo_status IS NULL THEN 'The WooCommerce product status has not been read back yet.'
    WHEN NOT published THEN 'The WooCommerce product is ' || woo_status
      || '; its public page returns "not found" until it is published. Use Preview Draft (requires WordPress login).'
    END;
  preview_url := CASE WHEN has_remote AND NOT coalesce(published, false) AND shop_origin IS NOT NULL
    THEN shop_origin || '/?post_type=product&p=' || btrim(e.external_product_id) || '&preview=true' END;
  shop_state := CASE
    WHEN active AND published AND coalesce((vis->>'remote_purchasable')::boolean, false)
         AND coalesce(m.last_verified_stock, 0) > 0 AND vstat IN ('in_sync', 'not_applicable') THEN 'done'
    ELSE 'pending' END;
  shop_detail := CASE
    WHEN shop_state = 'done' THEN
      CASE vis->>'intended_visibility'
        WHEN 'hidden' THEN 'Purchasable through the direct link only; hidden from shop and search.'
        WHEN 'catalog' THEN 'Purchasable; listed in the shop but not in search.'
        WHEN 'search' THEN 'Purchasable; found by search but not listed in the shop.'
        ELSE 'Purchasable and listed in the shop and search.' END
    WHEN NOT has_remote THEN 'No WooCommerce product yet.'
    WHEN NOT coalesce(published, false) THEN 'Not purchasable: the WooCommerce product is ' || coalesce(woo_status, 'not yet read back') || '.'
    WHEN NOT active THEN 'Not purchasable: the mapping is not active, so no stock is published.'
    WHEN coalesce(m.last_verified_stock, 0) <= 0 THEN 'Not purchasable: no stock has been verified on WooCommerce yet.'
    ELSE 'Not purchasable: ' || coalesce(vis->>'purchase_url_issue', 'WooCommerce reports it cannot be purchased') || '.' END;

  steps := jsonb_build_array(
    jsonb_build_object('key', 'remote_products', 'label', 'Create or link products',
      'state', CASE WHEN has_remote THEN 'done' WHEN open_create THEN 'in_progress'
                    WHEN r->>'stage' = 'request_failed' THEN 'attention' ELSE 'pending' END,
      'detail', CASE WHEN has_remote THEN 'WooCommerce product #' || e.external_product_id
                     WHEN open_create THEN 'A request is open.' ELSE 'Request new products or link existing ones.' END),
    jsonb_build_object('key', 'identity', 'label', 'Verify identities',
      'state', CASE WHEN NOT has_remote THEN 'pending' WHEN verified OR NOT coalesce(m.identity_verification_required, false) THEN 'done'
                    WHEN open_create THEN 'in_progress' ELSE 'blocking' END,
      'detail', CASE WHEN verified THEN 'Verified ' || to_char(m.identity_verified_at AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI "UTC"')
                     ELSE 'Not verified for the current values.' END),
    jsonb_build_object('key', 'content', 'label', 'Canonical content',
      'state', content_state,
      'detail', 'ERPNext content ' || coalesce(erp_status, 'not yet read back') || '; Woo editorial ' || replace(editorial, '_', ' ') || '.'),
    jsonb_build_object('key', 'price', 'label', 'Price',
      'state', price_state,
      'detail', CASE price_state
        WHEN 'done' THEN 'ERPNext Item Price ' || coalesce(obs->>'erp_price', '?') || ' matches WooCommerce.'
        WHEN 'attention' THEN 'ERPNext Item Price ' || coalesce(obs->>'erp_price', 'missing') || ' differs from WooCommerce ' || coalesce(obs->>'woo_price', 'missing') || '.'
        ELSE 'Not yet compared; request an editorial check.' END),
    jsonb_build_object('key', 'tax', 'label', 'Tax classification',
      'state', tax_state,
      'detail', CASE tax_state WHEN 'done' THEN 'Verified tax readback.'
        WHEN 'blocking' THEN 'Required: ' || replace(coalesce(tax->>'issue', 'review'), '_', ' ') || '.'
        WHEN 'advisory' THEN 'Not verified (' || replace(coalesce(tax->>'issue', 'review'), '_', ' ') || '); checkout tax policy not enforced.'
        ELSE 'Not yet reviewed.' END),
    jsonb_build_object('key', 'visibility', 'label', 'Storefront visibility',
      'state', vis_state,
      'detail', CASE WHEN vis->>'intended_visibility' IS NULL THEN 'Not declared.'
        ELSE 'Intended ' || (vis->>'intended_visibility') || '; ' || replace(coalesce(vstat, 'unknown'), '_', ' ') || '.' END),
    jsonb_build_object('key', 'publication', 'label', 'Publish storefront product',
      'state', pub_state,
      'detail', CASE WHEN pq.status = 'uncertain' AND pq.reconcile_attempts >= 5
        THEN 'Reconciliation stopped after 5 attempts. Check the product in WooCommerce, then cancel the request with confirmation.'
        ELSE 'WooCommerce status ' || coalesce(woo_status, 'not yet read back') || '.' END),
    jsonb_build_object('key', 'activation', 'label', 'Activate mapping (stock sync)',
      'state', act_state,
      'detail', CASE act_state WHEN 'done' THEN 'Active.' WHEN 'ready' THEN 'All activation safeguards pass.'
        WHEN 'ready_with_advisories' THEN 'Safeguards pass; acknowledge ' || jsonb_array_length(advisory) || ' advisory item(s) to activate.'
        ELSE 'Outstanding requirements remain.' END),
    jsonb_build_object('key', 'storefront', 'label', 'Storefront availability',
      'state', shop_state, 'detail', shop_detail));

  RETURN r || jsonb_build_object(
    'blockers', blockers,
    'warnings', advisory,
    'workflow', steps,
    'activation', jsonb_build_object(
      'ready', ready AND NOT active,
      'blocking', CASE WHEN active THEN '[]'::jsonb ELSE blockers END,
      'advisory', CASE WHEN active THEN '[]'::jsonb ELSE advisory END,
      'acknowledgement_required', CASE WHEN active THEN '[]'::jsonb ELSE
        coalesce((SELECT jsonb_agg(a->>'code' ORDER BY a->>'code') FROM jsonb_array_elements(advisory) a), '[]'::jsonb) END),
    'publication', jsonb_build_object(
      'state', pub_state,
      'can_request', jsonb_array_length(pub_block) = 0 AND NOT coalesce(pq.status IN ('pending', 'claimed', 'uncertain'), false),
      'can_check', has_remote AND m.abandoned_at IS NULL AND NOT open_create
        AND NOT coalesce(pq.status IN ('pending', 'claimed', 'uncertain'), false),
      'blocking', pub_block,
      'erp_publication_status', erp_status,
      'woo_status', woo_status,
      'editorial_drift_status', editorial,
      'observation', obs),
    'storefront', jsonb_build_object(
      'state', shop_state, 'detail', shop_detail, 'published', coalesce(published, false),
      'public_url_issue', public_issue, 'preview_url', preview_url),
    'requests', jsonb_build_object(
      'creation', public.mp_catalog_request_summary(cq.request_kind, cq.request_id, cq.status, cq.attempt, cq.error,
                    cq.created_at, cq.claimed_at, cq.completed_at, cq.requested_by),
      'link', public.mp_catalog_request_summary(lq.request_kind, lq.request_id, lq.status, lq.attempt, lq.error,
                lq.created_at, lq.claimed_at, lq.completed_at, lq.requested_by),
      'publication', public.mp_catalog_request_summary(pq.request_kind, pq.request_id, pq.status, pq.attempt, pq.error,
                       pq.created_at, pq.claimed_at, pq.completed_at, pq.requested_by)
                     || jsonb_build_object('reconcile_attempts', pq.reconcile_attempts,
                                           'needs_review', pq.status = 'uncertain' AND pq.reconcile_attempts >= 5)),
    'creation_visibility', cq.payload->>'catalog_visibility');
END;
$$;

CREATE FUNCTION public.mp_catalog_operator(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET jit = off AS $$
DECLARE
  act text := coalesce(nullif(btrim(p->>'action'), ''), 'list');
  who text := nullif(btrim(coalesce(p->>'operator', '')), '');
  reason_txt text := nullif(btrim(coalesce(p->>'reason', '')), '');
  ec_id bigint;
  e_row public.ecommerce%ROWTYPE;
  m_row public.mp_catalog_mappings%ROWTYPE;
  q_row public.mp_catalog_publication_requests%ROWTYPE;
  rd jsonb;
  res jsonb;
  vis text;
  intended text;
  missing jsonb;
  acknowledged jsonb;
  prod_id text;
  var_id text;
  sku text;
  erp_code text;
  src text;
  attempt_no integer;
  req_id uuid;
  kind text;
BEGIN
  IF act = 'readiness' THEN
    RETURN public.mp_catalog_readiness_098((p->>'ecommerce_id')::bigint);
  END IF;
  IF act NOT IN ('request_creation', 'request_link_verification', 'activate', 'reenable',
                 'request_publication', 'request_editorial_check', 'cancel_publication') THEN
    RETURN public.mp_catalog_operator_097(p);
  END IF;

  ec_id := CASE WHEN coalesce(p->>'ecommerce_id', '') ~ '^[0-9]+$' THEN (p->>'ecommerce_id')::bigint END;

  IF act = 'request_creation' THEN
    -- The operator's creation request declares the intended visibility it sends
    -- to WooCommerce (hidden unless the operator chose otherwise).
    vis := nullif(btrim(coalesce(p->'product'->>'catalog_visibility', '')), '');
    IF vis IS NOT NULL AND vis NOT IN ('visible', 'catalog', 'search', 'hidden') THEN
      RAISE EXCEPTION 'Choose visible, catalog, search or hidden storefront visibility';
    END IF;
    SELECT intended_visibility INTO intended FROM public.mp_catalog_visibility WHERE ecommerce_id = ec_id;
    IF vis IS NOT NULL AND intended IS NOT NULL AND vis <> intended THEN
      RAISE EXCEPTION 'The intended storefront visibility is already %; change it under Storefront Visibility before requesting products', intended;
    END IF;
    IF intended IS NULL AND who IS NOT NULL
       AND EXISTS (SELECT 1 FROM public.mp_catalog_mappings WHERE ecommerce_id = ec_id AND abandoned_at IS NULL
                     AND lifecycle_state IN ('draft', 'review_required'))
       AND EXISTS (SELECT 1 FROM public.ecommerce WHERE nocopk = ec_id AND lower(coalesce(provider, '')) = 'woocommerce'
                     AND coalesce(external_product_id, '') = '')
       AND NOT EXISTS (SELECT 1 FROM public.mp_catalog_requests
                       WHERE ecommerce_id = ec_id AND request_kind IN ('create_new_product', 'link_existing')
                         AND status IN ('pending', 'claimed', 'uncertain', 'completed')) THEN
      PERFORM public.mp_catalog_visibility(jsonb_build_object(
        'action', 'set', 'operator', who, 'ecommerce_id', ec_id, 'expected_visibility_revision', 0,
        'visibility', coalesce(vis, 'hidden'),
        'reason', CASE WHEN vis IS NULL
          THEN 'Declared by the product creation request (new products are created hidden unless another visibility is chosen)'
          ELSE 'Declared by the product creation request (' || vis || ')' END));
    END IF;
    RETURN public.mp_catalog_operator_097(CASE WHEN jsonb_typeof(p->'product') = 'object'
      THEN jsonb_set(p, '{product}', (p->'product') - 'catalog_visibility') ELSE p END);
  END IF;

  IF act = 'request_link_verification' THEN
    -- Resubmitting the identities that are already verified changes nothing.
    SELECT * INTO e_row FROM public.ecommerce WHERE nocopk = ec_id;
    SELECT * INTO m_row FROM public.mp_catalog_mappings WHERE ecommerce_id = ec_id;
    prod_id := nullif(btrim(coalesce(p->>'external_product_id', '')), '');
    var_id := nullif(btrim(coalesce(p->>'external_variation_id', '')), '');
    sku := nullif(btrim(coalesce(p->>'external_sku', '')), '');
    erp_code := nullif(btrim(coalesce(p->>'erp_item_code', '')), '');
    src := nullif(btrim(coalesce(p->>'source_key', '')), '');
    IF m_row.ecommerce_id IS NOT NULL AND m_row.abandoned_at IS NULL
       AND m_row.identity_verified_digest IS NOT NULL
       AND m_row.identity_verified_digest = public.mp_catalog_identity_digest(ec_id)
       AND prod_id IS NOT DISTINCT FROM nullif(btrim(coalesce(e_row.external_product_id, '')), '')
       AND var_id IS NOT DISTINCT FROM nullif(btrim(coalesce(e_row.external_variation_id, '')), '')
       AND sku IS NOT DISTINCT FROM nullif(btrim(coalesce(e_row.external_sku, '')), '')
       AND erp_code IS NOT DISTINCT FROM nullif(btrim(coalesce(e_row.erp_item_code, '')), '')
       AND (src IS NULL OR src = m_row.source_key)
       AND NOT EXISTS (SELECT 1 FROM public.mp_catalog_requests
                       WHERE ecommerce_id = ec_id AND request_kind IN ('create_new_product', 'link_existing')
                         AND status IN ('pending', 'claimed', 'uncertain')) THEN
      RETURN jsonb_build_object('ok', true, 'duplicate', true, 'unchanged', true, 'verified', true,
        'ecommerce_id', ec_id, 'revision', m_row.revision, 'request_id', m_row.identity_verified_request,
        'status', 'completed', 'verified_at', m_row.identity_verified_at,
        'message', 'These identities are already verified; nothing was queued and verification is unchanged.');
    END IF;
    RETURN public.mp_catalog_operator_097(p);
  END IF;

  IF act IN ('activate', 'reenable') THEN
    -- Advisory items do not block activation, but each must be acknowledged.
    -- Blocking requirements keep their existing errors (raised below by 074-097).
    SELECT * INTO m_row FROM public.mp_catalog_mappings WHERE ecommerce_id = ec_id;
    IF m_row.ecommerce_id IS NULL OR m_row.abandoned_at IS NOT NULL OR m_row.lifecycle_state = 'active' THEN
      RETURN public.mp_catalog_operator_097(p);
    END IF;
    rd := public.mp_catalog_readiness_098(ec_id);
    IF jsonb_array_length(rd->'activation'->'blocking') = 0 THEN
      acknowledged := CASE WHEN jsonb_typeof(p->'acknowledged_warnings') = 'array' THEN p->'acknowledged_warnings' ELSE '[]'::jsonb END;
      SELECT coalesce(jsonb_agg(a), '[]'::jsonb) INTO missing
      FROM jsonb_array_elements_text(rd->'activation'->'acknowledgement_required') a
      WHERE NOT acknowledged ? a;
      IF jsonb_array_length(missing) > 0 THEN
        RAISE EXCEPTION 'Acknowledge each advisory item before activation: %',
          (SELECT string_agg(x->>'message', ' | ') FROM jsonb_array_elements(rd->'activation'->'advisory') x
           WHERE missing ? (x->>'code'));
      END IF;
    END IF;
    res := public.mp_catalog_operator_097(p);
    IF jsonb_array_length(rd->'activation'->'advisory') > 0 THEN
      INSERT INTO public.mp_catalog_mapping_revisions
        (ecommerce_id, revision, action, actor, reason, before_state, after_state)
      SELECT ec_id, mm.revision, 'acknowledge_activation_advisories', coalesce(who, 'unknown'),
             coalesce(reason_txt, 'Activation with acknowledged advisory items'),
             jsonb_build_object('lifecycle_state', m_row.lifecycle_state),
             jsonb_build_object('lifecycle_state', mm.lifecycle_state, 'advisory', rd->'activation'->'advisory')
      FROM public.mp_catalog_mappings mm WHERE mm.ecommerce_id = ec_id;
    END IF;
    RETURN res;
  END IF;

  -- Reviewed storefront publication, read-only editorial check, cancellation.
  IF who IS NULL THEN RAISE EXCEPTION 'Operator identity required'; END IF;
  SELECT * INTO e_row FROM public.ecommerce WHERE nocopk = ec_id FOR UPDATE;
  SELECT * INTO m_row FROM public.mp_catalog_mappings WHERE ecommerce_id = ec_id FOR UPDATE;
  IF m_row.ecommerce_id IS NULL THEN RAISE EXCEPTION 'Mapping % not found', ec_id; END IF;
  IF m_row.abandoned_at IS NOT NULL THEN
    RAISE EXCEPTION 'Mapping % was abandoned and is kept only for audit history', ec_id;
  END IF;
  IF coalesce(p->>'expected_revision', '') !~ '^[0-9]+$' THEN
    RAISE EXCEPTION 'expected_revision required for concurrency control';
  END IF;
  IF (p->>'expected_revision')::bigint <> m_row.revision THEN
    RAISE EXCEPTION 'Stale mapping revision: expected %, current %. Refresh and review the mapping.',
      (p->>'expected_revision')::bigint, m_row.revision;
  END IF;

  IF act = 'cancel_publication' THEN
    UPDATE public.mp_catalog_publication_requests
    SET status = 'cancelled', completed_at = clock_timestamp(), error = 'Cancelled by ' || who || coalesce(': ' || reason_txt, '')
    WHERE ecommerce_id = ec_id
      AND (status = 'pending'
           OR (status = 'uncertain' AND reconcile_attempts >= 5
               AND coalesce((p->>'confirm_remote_reviewed')::boolean, false)))
    RETURNING * INTO q_row;
    IF q_row.request_id IS NULL THEN
      RAISE EXCEPTION 'Only a publication or editorial check that the worker has not claimed can be cancelled, or one whose reconciliation stopped after the WooCommerce product was checked and confirmed';
    END IF;
    INSERT INTO public.mp_catalog_mapping_revisions
      (ecommerce_id, revision, action, actor, reason, before_state, after_state, receipt_id)
    VALUES (ec_id, m_row.revision, 'cancel_' || q_row.request_kind, who, coalesce(reason_txt, 'Cancelled'),
            jsonb_build_object('status', 'pending'), jsonb_build_object('status', 'cancelled'), q_row.request_id::text);
    RETURN jsonb_build_object('ok', true, 'request_id', q_row.request_id, 'status', 'cancelled');
  END IF;

  kind := CASE act WHEN 'request_publication' THEN 'publish_product' ELSE 'editorial_check' END;
  SELECT * INTO q_row FROM public.mp_catalog_publication_requests
  WHERE ecommerce_id = ec_id AND status IN ('pending', 'claimed', 'uncertain');
  IF FOUND THEN
    IF q_row.request_kind = kind THEN
      RETURN jsonb_build_object('ok', true, 'duplicate', true, 'ecommerce_id', ec_id, 'request_id', q_row.request_id,
                                'request_kind', q_row.request_kind, 'status', q_row.status);
    END IF;
    RAISE EXCEPTION 'A % request is already %; wait for it to finish', public.mp_catalog_request_label(q_row.request_kind), q_row.status;
  END IF;

  rd := public.mp_catalog_readiness_098(ec_id);
  IF kind = 'publish_product' AND jsonb_array_length(rd->'publication'->'blocking') > 0 THEN
    RAISE EXCEPTION 'Publication is not available: %',
      (SELECT string_agg(x->>'message', ' ') FROM jsonb_array_elements(rd->'publication'->'blocking') x);
  END IF;
  IF coalesce(e_row.external_product_id, '') !~ '^[1-9][0-9]*$' THEN
    RAISE EXCEPTION 'Create or link the WooCommerce product first';
  END IF;
  IF lower(coalesce(e_row.provider, '')) <> 'woocommerce' THEN
    RAISE EXCEPTION 'Storefront publication applies only to WooCommerce mappings';
  END IF;
  IF nullif(btrim(coalesce(m_row.source_key, '')), '') IS NULL
     OR nullif(btrim(coalesce(e_row.external_sku, '')), '') IS NULL
     OR nullif(btrim(coalesce(e_row.erp_item_code, '')), '') IS NULL THEN
    RAISE EXCEPTION 'The SKU, ERPNext Item code and source key are required';
  END IF;
  IF kind = 'publish_product' THEN
    IF coalesce((p->>'confirm_publication')::boolean, false) IS NOT TRUE THEN
      RAISE EXCEPTION 'Confirm that the canonical content, price, tax and visibility were reviewed before publication';
    END IF;
    IF reason_txt IS NULL OR length(reason_txt) < 10 THEN
      RAISE EXCEPTION 'Enter a publication review reason of at least 10 characters';
    END IF;
  ELSIF EXISTS (SELECT 1 FROM public.mp_catalog_requests
                WHERE ecommerce_id = ec_id AND request_kind IN ('create_new_product', 'link_existing')
                  AND status IN ('pending', 'claimed', 'uncertain')) THEN
    RAISE EXCEPTION 'Wait for the open creation or link request first';
  END IF;

  SELECT count(*) + 1 INTO attempt_no FROM public.mp_catalog_publication_requests
  WHERE ecommerce_id = ec_id AND request_kind = kind;
  INSERT INTO public.mp_catalog_publication_requests
    (idempotency_key, ecommerce_id, request_kind, provider, site_key, target_product_id, target_variation_id,
     sku, erp_item_code, source_key, intended_visibility, mapping_revision, attempt, requested_by, reason)
  VALUES (kind || ':' || ec_id::text || ':attempt:' || attempt_no::text, ec_id, kind, 'woocommerce',
          coalesce(nullif(btrim(e_row.site_key), ''), 'danks.store'), btrim(e_row.external_product_id),
          nullif(btrim(coalesce(e_row.external_variation_id, '')), ''),
          btrim(e_row.external_sku), btrim(e_row.erp_item_code), m_row.source_key,
          CASE WHEN kind = 'publish_product' THEN rd->'visibility'->>'intended_visibility' END,
          m_row.revision, attempt_no, who,
          coalesce(reason_txt, 'Read ERPNext and WooCommerce editorial state'))
  RETURNING request_id INTO req_id;
  INSERT INTO public.mp_catalog_mapping_revisions
    (ecommerce_id, revision, action, actor, reason, before_state, after_state, receipt_id)
  VALUES (ec_id, m_row.revision, 'request_' || kind, who, coalesce(reason_txt, 'Editorial check'),
          jsonb_build_object('woo_status', rd->'publication'->>'woo_status',
                             'erp_publication_status', rd->'publication'->>'erp_publication_status'),
          jsonb_build_object('request_kind', kind, 'intended_visibility', rd->'visibility'->>'intended_visibility'),
          req_id::text);
  RETURN jsonb_build_object('ok', true, 'duplicate', false, 'ecommerce_id', ec_id, 'request_id', req_id,
                            'request_kind', kind, 'status', 'pending', 'attempt', attempt_no);
END;
$$;

CREATE FUNCTION public.mp_catalog_worker(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET jit = off AS $$
DECLARE
  act text := nullif(btrim(coalesce(p->>'action', '')), '');
  prov text := lower(coalesce(nullif(btrim(p->>'provider'), ''), 'woocommerce'));
  site text := coalesce(nullif(btrim(p->>'site_key'), ''), 'danks.store');
  who text := coalesce(nullif(btrim(p->>'actor'), ''), 'catalog-worker');
  q public.mp_catalog_publication_requests%ROWTYPE;
  e public.ecommerce%ROWTYPE;
  res jsonb := p->'result';
  tok uuid;
  n integer;
  woo_ok boolean;
BEGIN
  IF act NOT IN ('claim_publication', 'complete_publication', 'fail_publication',
                 'mark_publication_uncertain', 'recover_publication') THEN
    RETURN public.mp_catalog_worker_097(p);
  END IF;

  IF act = 'recover_publication' THEN
    UPDATE public.mp_catalog_publication_requests
    SET status = 'uncertain', claim_token = NULL,
        error = 'Worker stopped while processing; reconcile by readback'
    WHERE status = 'claimed' AND provider = prov AND site_key = site
      AND claimed_at < now() - make_interval(mins => greatest(coalesce((p->>'stale_minutes')::integer, 15), 5));
    GET DIAGNOSTICS n = ROW_COUNT;
    RETURN jsonb_build_object('ok', true, 'recovered', n);
  END IF;

  IF act = 'claim_publication' THEN
    IF coalesce(p->>'mode', 'pending') = 'reconcile' THEN
      SELECT * INTO q FROM public.mp_catalog_publication_requests
      WHERE status = 'uncertain' AND provider = prov AND site_key = site AND reconcile_attempts < 5
      ORDER BY created_at LIMIT 1 FOR UPDATE SKIP LOCKED;
    ELSE
      SELECT * INTO q FROM public.mp_catalog_publication_requests
      WHERE status = 'pending' AND provider = prov AND site_key = site
      ORDER BY created_at LIMIT 1 FOR UPDATE SKIP LOCKED;
    END IF;
    IF NOT FOUND THEN RETURN '{}'::jsonb; END IF;
    tok := gen_random_uuid();
    UPDATE public.mp_catalog_publication_requests
    SET status = 'claimed', claim_token = tok, claimed_at = clock_timestamp(),
        reconcile_attempts = reconcile_attempts + CASE WHEN q.status = 'uncertain' THEN 1 ELSE 0 END
    WHERE request_id = q.request_id;
    RETURN to_jsonb(q) || jsonb_build_object('status', 'claimed', 'claim_token', tok,
                                            'reconcile_only', q.status = 'uncertain');
  END IF;

  SELECT * INTO q FROM public.mp_catalog_publication_requests
  WHERE request_id = (p->>'request_id')::uuid FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Unknown publication request'; END IF;
  IF q.status <> 'claimed' OR q.claim_token IS DISTINCT FROM (p->>'claim_token')::uuid THEN
    RAISE EXCEPTION 'Publication request % is not claimed by this worker', q.request_id;
  END IF;

  IF act IN ('fail_publication', 'mark_publication_uncertain') THEN
    UPDATE public.mp_catalog_publication_requests
    SET status = CASE act WHEN 'fail_publication' THEN 'failed' ELSE 'uncertain' END,
        claim_token = NULL, error = left(coalesce(nullif(btrim(p->>'error'), ''), 'No detail'), 500),
        completed_at = CASE act WHEN 'fail_publication' THEN clock_timestamp() END,
        result = CASE WHEN jsonb_typeof(res) = 'object' THEN res ELSE result END
    WHERE request_id = q.request_id;
    RETURN jsonb_build_object('ok', true, 'request_id', q.request_id,
                              'status', CASE act WHEN 'fail_publication' THEN 'failed' ELSE 'uncertain' END);
  END IF;

  -- complete_publication: record the verified readback.
  IF jsonb_typeof(res) IS DISTINCT FROM 'object' THEN RAISE EXCEPTION 'Publication result required'; END IF;
  SELECT * INTO e FROM public.ecommerce WHERE nocopk = q.ecommerce_id FOR UPDATE;
  PERFORM 1 FROM public.mp_catalog_mappings WHERE ecommerce_id = q.ecommerce_id FOR UPDATE;
  IF btrim(coalesce(e.external_product_id, '')) <> q.target_product_id
     OR nullif(btrim(coalesce(e.external_variation_id, '')), '') IS DISTINCT FROM q.target_variation_id
     OR btrim(coalesce(e.external_sku, '')) <> q.sku OR btrim(coalesce(e.erp_item_code, '')) <> q.erp_item_code
     OR coalesce(res->>'external_product_id', '') <> q.target_product_id
     OR coalesce(res->>'sku', '') <> q.sku THEN
    RAISE EXCEPTION 'The mapping identity changed since publication request % was queued', q.request_id;
  END IF;
  IF coalesce(res->>'erp_publication_status', '') NOT IN ('Draft', 'Published', 'Retired')
     OR coalesce(res->>'woo_status', '') !~ '^[a-z_-]{1,40}$'
     OR coalesce(res->>'editorial_drift_status', '') NOT IN ('in_sync', 'drift_detected', 'pending_projection')
     OR jsonb_typeof(res->'price_matches') IS DISTINCT FROM 'boolean' THEN
    RAISE EXCEPTION 'Incomplete publication readback';
  END IF;
  IF q.request_kind = 'publish_product' THEN
    woo_ok := res->>'woo_status' = 'publish' AND res->>'erp_publication_status' = 'Published'
      AND res->>'editorial_drift_status' = 'in_sync' AND res->>'catalog_visibility' = q.intended_visibility
      AND (res->>'price_matches')::boolean;
    IF NOT woo_ok THEN
      RAISE EXCEPTION 'Publication readback does not match the reviewed publication; fail or reconcile the request';
    END IF;
  END IF;
  UPDATE public.mp_catalog_mappings
  SET erp_publication_status = res->>'erp_publication_status',
      erp_public_title = coalesce(nullif(res->>'erp_public_title', ''), erp_public_title),
      erp_editorial_hash = coalesce(nullif(res->>'erp_editorial_hash', ''), erp_editorial_hash),
      woo_title = coalesce(nullif(res->>'woo_title', ''), woo_title),
      woo_status = res->>'woo_status',
      woo_editorial_hash = coalesce(nullif(res->>'woo_editorial_hash', ''), woo_editorial_hash),
      editorial_drift_status = res->>'editorial_drift_status',
      editorial_drift_detail = nullif(left(coalesce(res->>'editorial_drift_detail', ''), 500), '')
  WHERE ecommerce_id = q.ecommerce_id;
  IF jsonb_typeof(res->'visibility_readback') = 'object' THEN
    PERFORM public.mp_catalog_visibility_record(res->'visibility_readback' || jsonb_build_object('ecommerce_id', q.ecommerce_id),
                                                q.provider, q.site_key, who, 'catalog_' || q.request_kind);
  END IF;
  UPDATE public.mp_catalog_publication_requests
  SET status = 'completed', claim_token = NULL, completed_at = clock_timestamp(), error = NULL, result = res
  WHERE request_id = q.request_id;
  INSERT INTO public.mp_catalog_mapping_revisions
    (ecommerce_id, revision, action, actor, reason, before_state, after_state, receipt_id)
  SELECT q.ecommerce_id, mm.revision,
         CASE q.request_kind WHEN 'publish_product' THEN 'catalog_publication_verified' ELSE 'editorial_check_recorded' END,
         who, q.reason, jsonb_build_object('requested_by', q.requested_by),
         jsonb_build_object('woo_status', res->>'woo_status', 'erp_publication_status', res->>'erp_publication_status',
                            'editorial_drift_status', res->>'editorial_drift_status', 'price_matches', res->'price_matches',
                            'catalog_visibility', res->>'catalog_visibility', 'woo_written', coalesce(res->'woo_written', 'false'::jsonb)),
         q.request_id::text
  FROM public.mp_catalog_mappings mm WHERE mm.ecommerce_id = q.ecommerce_id;
  RETURN jsonb_build_object('ok', true, 'request_id', q.request_id, 'status', 'completed');
END;
$$;

REVOKE ALL ON public.mp_catalog_publication_requests FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mp_catalog_request_label(text),
  public.mp_catalog_request_summary(text, uuid, text, integer, text, timestamptz, timestamptz, timestamptz, text),
  public.mp_catalog_editorial_observation(bigint),
  public.mp_catalog_readiness_098(bigint),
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
