-- #145: Intended WooCommerce catalog visibility, verified remote readback,
-- visibility drift reporting and verified direct add-to-cart links.
--
-- Forward-only. Visibility is deliberately independent of the mapping
-- lifecycle, of mp_catalog_mappings.revision (and therefore of the reviewed
-- active-cohort digest and tax/checkout policy packets) and of physical stock.
-- Hidden products remain ordinary published WooCommerce products: admission,
-- reservation, accounting and fulfillment never consult visibility.
BEGIN;

DO $$
BEGIN
  IF to_regclass('public.mp_catalog_mappings') IS NULL
     OR to_regclass('public.mp_catalog_channel_config') IS NULL
     OR to_regclass('public.mp_catalog_requests') IS NULL
     OR to_regclass('public.mp_catalog_mapping_revisions') IS NULL
     OR to_regprocedure('public.mp_catalog_worker(jsonb)') IS NULL THEN
    RAISE EXCEPTION '094 requires the 074 Inventory & Commerce Mapping schema';
  END IF;
  IF to_regclass('public.mp_catalog_visibility') IS NOT NULL THEN
    RAISE EXCEPTION '094 catalog visibility is already installed';
  END IF;
END;
$$;

-- One row per mapping once an intent is declared or a remote readback exists.
-- intended_visibility NULL means "undeclared" (legacy mappings): no drift
-- enforcement, the remote value is reported but never treated as a defect.
CREATE TABLE public.mp_catalog_visibility (
  ecommerce_id bigint PRIMARY KEY REFERENCES public.mp_catalog_mappings(ecommerce_id),
  intended_visibility text
    CHECK (intended_visibility IS NULL OR intended_visibility IN ('visible', 'catalog', 'search', 'hidden')),
  visibility_revision bigint NOT NULL DEFAULT 0 CHECK (visibility_revision >= 0),
  set_by text,
  set_reason text,
  set_at timestamptz,
  remote_product_id text CHECK (remote_product_id IS NULL OR remote_product_id ~ '^[1-9][0-9]*$'),
  remote_variation_id text CHECK (remote_variation_id IS NULL OR remote_variation_id ~ '^[1-9][0-9]*$'),
  remote_visibility text
    CHECK (remote_visibility IS NULL OR remote_visibility IN ('visible', 'catalog', 'search', 'hidden')),
  remote_product_type text CHECK (remote_product_type IS NULL OR remote_product_type ~ '^[a-z_-]{1,40}$'),
  remote_status text CHECK (remote_status IS NULL OR remote_status ~ '^[a-z_-]{1,40}$'),
  remote_parent_status text CHECK (remote_parent_status IS NULL OR remote_parent_status ~ '^[a-z_-]{1,40}$'),
  remote_purchasable boolean,
  remote_attributes_complete boolean,
  remote_source text,
  remote_verified_at timestamptz,
  remote_error text,
  updated_at timestamptz NOT NULL DEFAULT now(),
  CHECK ((intended_visibility IS NULL) = (set_by IS NULL)),
  CHECK ((intended_visibility IS NULL) = (set_reason IS NULL)),
  CHECK ((intended_visibility IS NULL) = (visibility_revision = 0))
);

-- Reviewed remote visibility changes. Kept separate from mp_catalog_requests so
-- the generic 074 claim/complete path cannot claim them or bump mapping revisions.
CREATE TABLE public.mp_catalog_visibility_requests (
  request_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  idempotency_key text NOT NULL UNIQUE CHECK (btrim(idempotency_key) <> ''),
  ecommerce_id bigint NOT NULL REFERENCES public.mp_catalog_mappings(ecommerce_id),
  provider text NOT NULL CHECK (provider = 'woocommerce'),
  site_key text NOT NULL CHECK (btrim(site_key) <> ''),
  target_product_id text NOT NULL CHECK (target_product_id ~ '^[1-9][0-9]*$'),
  variation_id text CHECK (variation_id IS NULL OR variation_id ~ '^[1-9][0-9]*$'),
  sku text,
  source_key text,
  visibility text NOT NULL CHECK (visibility IN ('visible', 'catalog', 'search', 'hidden')),
  visibility_revision bigint NOT NULL CHECK (visibility_revision >= 1),
  status text NOT NULL DEFAULT 'pending'
    CHECK (status IN ('pending', 'claimed', 'completed', 'uncertain', 'failed', 'superseded')),
  requested_by text NOT NULL CHECK (btrim(requested_by) <> ''),
  reason text NOT NULL CHECK (btrim(reason) <> ''),
  claim_token uuid,
  claimed_at timestamptz,
  completed_at timestamptz,
  result jsonb,
  error text,
  created_at timestamptz NOT NULL DEFAULT now()
);

-- One unresolved remote write per Woo product (visibility is a parent property).
CREATE UNIQUE INDEX uq_mp_catalog_visibility_open_target
  ON public.mp_catalog_visibility_requests (provider, site_key, target_product_id)
  WHERE status IN ('pending', 'claimed', 'uncertain');
CREATE INDEX ix_mp_catalog_visibility_requests_ec
  ON public.mp_catalog_visibility_requests (ecommerce_id, created_at DESC);

-- Derived, read-only state for one mapping: intent, verified readback, drift and
-- the direct purchase link (or the exact reason none can be produced).
CREATE FUNCTION public.mp_catalog_visibility_state(p_ec bigint) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  e public.ecommerce%ROWTYPE;
  m public.mp_catalog_mappings%ROWTYPE;
  v public.mp_catalog_visibility%ROWTYPE;
  r public.mp_catalog_visibility_requests%ROWTYPE;
  prov text;
  site text;
  prod text;
  var text;
  shop_origin text;
  identity_ok boolean;
  drift text;
  link_issue text;
  link_warning text;
  scope jsonb;
BEGIN
  SELECT * INTO e FROM public.ecommerce WHERE nocopk = p_ec;
  IF NOT FOUND THEN
    RETURN NULL;
  END IF;
  SELECT * INTO m FROM public.mp_catalog_mappings WHERE ecommerce_id = p_ec;
  SELECT * INTO v FROM public.mp_catalog_visibility WHERE ecommerce_id = p_ec;
  SELECT * INTO r FROM public.mp_catalog_visibility_requests
  WHERE ecommerce_id = p_ec AND status IN ('pending', 'claimed', 'uncertain')
  ORDER BY created_at DESC LIMIT 1;

  prov := lower(coalesce(nullif(btrim(e.provider), ''), 'ecwid'));
  site := coalesce(nullif(btrim(e.site_key), ''), 'danks.store');
  prod := CASE WHEN coalesce(e.external_product_id, '') ~ '^[1-9][0-9]*$' THEN btrim(e.external_product_id) END;
  var := CASE WHEN coalesce(e.external_variation_id, '') ~ '^[1-9][0-9]*$' THEN btrim(e.external_variation_id) END;
  SELECT c.public_origin INTO shop_origin
  FROM public.mp_catalog_channel_config c WHERE c.provider = prov AND c.site_key = site;

  -- A readback only counts for the identity it observed. Relinking invalidates it.
  identity_ok := v.remote_verified_at IS NOT NULL AND prod IS NOT NULL
    AND v.remote_product_id IS NOT DISTINCT FROM prod
    AND v.remote_variation_id IS NOT DISTINCT FROM var;

  drift := CASE
    WHEN prov <> 'woocommerce' THEN 'not_applicable'
    WHEN v.intended_visibility IS NULL THEN 'undeclared'
    WHEN r.request_id IS NOT NULL THEN 'apply_' || r.status
    WHEN v.remote_error IS NOT NULL THEN 'readback_error'
    WHEN NOT coalesce(identity_ok, false) THEN 'unverified'
    WHEN v.remote_visibility = v.intended_visibility THEN 'in_sync'
    ELSE 'drift_detected'
  END;

  link_issue := CASE
    WHEN prov <> 'woocommerce' THEN 'Direct purchase links are available only for WooCommerce mappings.'
    WHEN shop_origin IS NULL THEN 'No trusted storefront origin is configured for this channel.'
    WHEN prod IS NULL THEN 'Link a numeric WooCommerce product ID first.'
    WHEN m.ecommerce_id IS NULL OR m.lifecycle_state <> 'active' OR m.disable_pending
      THEN 'Activate the reviewed mapping before sharing a purchase link.'
    WHEN v.remote_error IS NOT NULL THEN 'The latest Woo readback failed; verify the product before sharing a link.'
    WHEN NOT coalesce(identity_ok, false) THEN 'Awaiting a verified Woo readback for the linked product.'
    WHEN var IS NULL AND v.remote_product_type = 'variable'
      THEN 'The linked Woo product is a variable parent; link one specific variation instead.'
    WHEN var IS NULL AND v.remote_product_type IS DISTINCT FROM 'simple'
      THEN 'Direct add-to-cart links support only simple products and variations.'
    WHEN var IS NOT NULL AND v.remote_product_type IS DISTINCT FROM 'variation'
      THEN 'The linked Woo variation was not verified as a variation.'
    WHEN var IS NOT NULL AND v.remote_attributes_complete IS NOT TRUE
      THEN 'The variation has an unspecified ("Any") attribute; a direct link cannot choose it.'
    WHEN v.remote_status IS DISTINCT FROM 'publish'
         OR (var IS NOT NULL AND v.remote_parent_status IS DISTINCT FROM 'publish')
      THEN 'The Woo product is not published.'
    WHEN v.remote_purchasable IS NOT TRUE THEN 'Woo reports the product is not purchasable (check its price).'
    ELSE NULL
  END;
  link_warning := CASE
    WHEN link_issue IS NOT NULL THEN NULL
    WHEN m.sync_paused THEN 'Stock synchronization is paused; Woo stock may be stale.'
    WHEN coalesce(m.last_verified_stock, 0) <= 0 THEN 'Woo currently reports zero stock; checkout refuses the item until stock is published.'
    ELSE NULL
  END;

  IF var IS NOT NULL THEN
    SELECT coalesce(jsonb_agg(e2.nocopk ORDER BY e2.nocopk), '[]'::jsonb) INTO scope
    FROM public.ecommerce e2
    JOIN public.mp_catalog_mappings m2 ON m2.ecommerce_id = e2.nocopk
    WHERE e2.nocopk <> p_ec
      AND lower(coalesce(e2.provider, '')) = prov
      AND coalesce(nullif(btrim(e2.site_key), ''), 'danks.store') = site
      AND btrim(coalesce(e2.external_product_id, '')) = prod;
  ELSE
    scope := '[]'::jsonb;
  END IF;

  RETURN jsonb_build_object(
    'ecommerce_id', p_ec,
    'provider', prov,
    'site_key', site,
    'woo_product_id', prod,
    'woo_variation_id', var,
    'visibility_scope', CASE WHEN var IS NOT NULL THEN 'parent_product' ELSE 'product' END,
    'parent_scope_ecommerce_ids', scope,
    'intended_visibility', v.intended_visibility,
    'visibility_revision', coalesce(v.visibility_revision, 0),
    'set_by', v.set_by,
    'set_reason', v.set_reason,
    'set_at', v.set_at,
    'remote_visibility', CASE WHEN identity_ok THEN v.remote_visibility END,
    'remote_product_type', CASE WHEN identity_ok THEN v.remote_product_type END,
    'remote_status', CASE WHEN identity_ok THEN v.remote_status END,
    'remote_parent_status', CASE WHEN identity_ok THEN v.remote_parent_status END,
    'remote_purchasable', CASE WHEN identity_ok THEN v.remote_purchasable END,
    'remote_attributes_complete', CASE WHEN identity_ok THEN v.remote_attributes_complete END,
    'remote_verified_at', CASE WHEN identity_ok THEN v.remote_verified_at END,
    'remote_source', CASE WHEN identity_ok THEN v.remote_source END,
    'remote_error', v.remote_error,
    'visibility_status', drift,
    'open_request', CASE WHEN r.request_id IS NULL THEN NULL ELSE jsonb_build_object(
      'request_id', r.request_id, 'status', r.status, 'visibility', r.visibility,
      'visibility_revision', r.visibility_revision, 'error', r.error, 'created_at', r.created_at) END,
    'purchase_url', CASE WHEN link_issue IS NULL
      THEN shop_origin || '/?add-to-cart=' || coalesce(var, prod) || '&quantity=1' END,
    'purchase_url_issue', link_issue,
    'purchase_url_warning', link_warning
  );
END;
$$;

-- Internal: record one verified (or failed) readback. Callers hold the row lock
-- order mapping -> visibility. Never changes the mapping revision or lifecycle.
CREATE FUNCTION public.mp_catalog_visibility_record(p_entry jsonb, p_prov text, p_site text, p_actor text, p_source text)
RETURNS jsonb
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  ec_id bigint;
  e public.ecommerce%ROWTYPE;
  m public.mp_catalog_mappings%ROWTYPE;
  v public.mp_catalog_visibility%ROWTYPE;
  prod text;
  var text;
  rp text := nullif(btrim(coalesce(p_entry->>'woo_product_id', '')), '');
  rv text := nullif(btrim(coalesce(p_entry->>'woo_variation_id', '')), '');
  vis text := nullif(btrim(coalesce(p_entry->>'catalog_visibility', '')), '');
  ptype text := lower(nullif(btrim(coalesce(p_entry->>'product_type', '')), ''));
  st text := lower(nullif(btrim(coalesce(p_entry->>'status', '')), ''));
  pst text := lower(nullif(btrim(coalesce(p_entry->>'parent_status', '')), ''));
  err text := left(nullif(btrim(coalesce(p_entry->>'error', '')), ''), 500);
  before_state jsonb;
  after_state jsonb;
BEGIN
  IF coalesce(p_entry->>'ecommerce_id', '') !~ '^[1-9][0-9]*$' THEN
    RAISE EXCEPTION 'Visibility readback requires a numeric ecommerce_id';
  END IF;
  ec_id := (p_entry->>'ecommerce_id')::bigint;
  SELECT * INTO m FROM public.mp_catalog_mappings WHERE ecommerce_id = ec_id FOR UPDATE;
  SELECT * INTO e FROM public.ecommerce WHERE nocopk = ec_id;
  IF m.ecommerce_id IS NULL OR e.nocopk IS NULL
     OR lower(coalesce(e.provider, '')) <> p_prov
     OR coalesce(nullif(btrim(e.site_key), ''), 'danks.store') <> p_site THEN
    RAISE EXCEPTION 'Unknown catalog mapping % for visibility readback', ec_id;
  END IF;
  prod := CASE WHEN coalesce(e.external_product_id, '') ~ '^[1-9][0-9]*$' THEN btrim(e.external_product_id) END;
  var := CASE WHEN coalesce(e.external_variation_id, '') ~ '^[1-9][0-9]*$' THEN btrim(e.external_variation_id) END;
  IF prod IS NULL OR rp IS DISTINCT FROM prod OR rv IS DISTINCT FROM var THEN
    RAISE EXCEPTION 'Visibility readback identity differs from mapping %', ec_id;
  END IF;
  IF err IS NULL AND (
       vis IS NULL OR vis NOT IN ('visible', 'catalog', 'search', 'hidden')
       OR ptype IS NULL OR ptype !~ '^[a-z_-]{1,40}$'
       OR st IS NULL OR st !~ '^[a-z_-]{1,40}$'
       OR (var IS NOT NULL AND (pst IS NULL OR pst !~ '^[a-z_-]{1,40}$'))
       OR jsonb_typeof(p_entry->'purchasable') IS DISTINCT FROM 'boolean'
       OR (var IS NOT NULL AND jsonb_typeof(p_entry->'attributes_complete') IS DISTINCT FROM 'boolean')) THEN
    RAISE EXCEPTION 'Incomplete visibility readback for mapping %', ec_id;
  END IF;

  INSERT INTO public.mp_catalog_visibility (ecommerce_id) VALUES (ec_id) ON CONFLICT DO NOTHING;
  SELECT * INTO v FROM public.mp_catalog_visibility WHERE ecommerce_id = ec_id FOR UPDATE;
  before_state := jsonb_build_object('intended_visibility', v.intended_visibility,
    'remote_visibility', v.remote_visibility, 'remote_product_id', v.remote_product_id,
    'remote_variation_id', v.remote_variation_id);

  IF err IS NOT NULL THEN
    UPDATE public.mp_catalog_visibility
    SET remote_error = err, remote_source = p_source, updated_at = now()
    WHERE ecommerce_id = ec_id;
  ELSE
    UPDATE public.mp_catalog_visibility
    SET remote_product_id = prod,
        remote_variation_id = var,
        remote_visibility = vis,
        remote_product_type = ptype,
        remote_status = st,
        remote_parent_status = CASE WHEN var IS NOT NULL THEN pst END,
        remote_purchasable = (p_entry->>'purchasable')::boolean,
        remote_attributes_complete = CASE WHEN var IS NOT NULL THEN (p_entry->>'attributes_complete')::boolean END,
        remote_source = p_source,
        remote_verified_at = now(),
        remote_error = NULL,
        updated_at = now()
    WHERE ecommerce_id = ec_id;

    -- Report an unintended remote change once, when the observed value changes.
    IF v.intended_visibility IS NOT NULL AND vis <> v.intended_visibility
       AND (v.remote_visibility IS DISTINCT FROM vis
            OR v.remote_product_id IS DISTINCT FROM prod
            OR v.remote_variation_id IS DISTINCT FROM var) THEN
      after_state := before_state || jsonb_build_object('remote_visibility', vis,
        'remote_product_id', prod, 'remote_variation_id', var, 'source', p_source);
      INSERT INTO public.mp_catalog_mapping_revisions
        (ecommerce_id, revision, action, actor, reason, before_state, after_state)
      VALUES (ec_id, m.revision, 'catalog_visibility_drift_detected', p_actor,
              format('Woo reports catalog visibility %s; intended %s', vis, v.intended_visibility),
              before_state, after_state);
    END IF;
  END IF;
  RETURN public.mp_catalog_visibility_state(ec_id);
END;
$$;

-- Restricted operator RPC (granted only to mp_catalog_operator).
CREATE FUNCTION public.mp_catalog_visibility(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  act text := coalesce(nullif(btrim(p->>'action'), ''), 'list');
  who text := nullif(btrim(coalesce(p->>'operator', '')), '');
  reason_txt text := nullif(btrim(coalesce(p->>'reason', '')), '');
  vis text := nullif(btrim(coalesce(p->>'visibility', '')), '');
  ec_id bigint;
  e public.ecommerce%ROWTYPE;
  m public.mp_catalog_mappings%ROWTYPE;
  v public.mp_catalog_visibility%ROWTYPE;
  prov text;
  site text;
  prod text;
  var text;
  target record;
  conflicting jsonb;
  results jsonb := '[]'::jsonb;
  open_req public.mp_catalog_visibility_requests%ROWTYPE;
  idem text;
  req_id uuid;
BEGIN
  IF act = 'list' THEN
    RETURN jsonb_build_object(
      'visibility', coalesce((
        SELECT jsonb_agg(public.mp_catalog_visibility_state(mm.ecommerce_id) ORDER BY mm.ecommerce_id)
        FROM public.mp_catalog_mappings mm
        JOIN public.ecommerce ee ON ee.nocopk = mm.ecommerce_id
        WHERE lower(coalesce(ee.provider, '')) = 'woocommerce'
      ), '[]'::jsonb),
      'requests', coalesce((
        SELECT jsonb_agg(jsonb_build_object(
          'request_id', q.request_id, 'ecommerce_id', q.ecommerce_id, 'status', q.status,
          'visibility', q.visibility, 'target_product_id', q.target_product_id,
          'requested_by', q.requested_by, 'reason', q.reason, 'error', q.error,
          'created_at', q.created_at, 'completed_at', q.completed_at) ORDER BY q.created_at DESC)
        FROM (SELECT * FROM public.mp_catalog_visibility_requests ORDER BY created_at DESC LIMIT 50) q
      ), '[]'::jsonb)
    );
  END IF;

  IF coalesce(p->>'ecommerce_id', '') !~ '^[1-9][0-9]*$' THEN
    RAISE EXCEPTION 'ecommerce_id required';
  END IF;
  ec_id := (p->>'ecommerce_id')::bigint;

  IF act = 'get' THEN
    RETURN public.mp_catalog_visibility_state(ec_id);
  END IF;

  IF act NOT IN ('set', 'request_apply') THEN
    RAISE EXCEPTION 'Unsupported mp_catalog_visibility action: %', act;
  END IF;
  IF who IS NULL THEN
    RAISE EXCEPTION 'Authenticated operator identity required';
  END IF;
  IF reason_txt IS NULL THEN
    RAISE EXCEPTION 'Operator review reason required';
  END IF;
  IF coalesce(p->>'expected_visibility_revision', '') !~ '^[0-9]+$' THEN
    RAISE EXCEPTION 'expected_visibility_revision required';
  END IF;

  SELECT * INTO m FROM public.mp_catalog_mappings WHERE ecommerce_id = ec_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Create the draft mapping before choosing catalog visibility';
  END IF;
  SELECT * INTO e FROM public.ecommerce WHERE nocopk = ec_id;
  prov := lower(coalesce(nullif(btrim(e.provider), ''), 'ecwid'));
  site := coalesce(nullif(btrim(e.site_key), ''), 'danks.store');
  IF prov <> 'woocommerce' THEN
    RAISE EXCEPTION 'Catalog visibility applies only to WooCommerce mappings';
  END IF;
  prod := CASE WHEN coalesce(e.external_product_id, '') ~ '^[1-9][0-9]*$' THEN btrim(e.external_product_id) END;
  var := CASE WHEN coalesce(e.external_variation_id, '') ~ '^[1-9][0-9]*$' THEN btrim(e.external_variation_id) END;
  SELECT * INTO v FROM public.mp_catalog_visibility WHERE ecommerce_id = ec_id FOR UPDATE;
  IF coalesce(v.visibility_revision, 0) <> (p->>'expected_visibility_revision')::bigint THEN
    RAISE EXCEPTION 'Catalog visibility changed since it was loaded (revision %); refresh and review again',
      coalesce(v.visibility_revision, 0);
  END IF;

  IF act = 'set' THEN
    IF vis IS NULL OR vis NOT IN ('visible', 'catalog', 'search', 'hidden') THEN
      RAISE EXCEPTION 'Choose visible, catalog, search or hidden catalog visibility';
    END IF;
    -- WooCommerce stores catalog visibility on the parent product. Every mapping
    -- sharing that parent receives the same intent, after explicit confirmation.
    IF var IS NOT NULL THEN
      SELECT coalesce(jsonb_agg(e2.nocopk ORDER BY e2.nocopk), '[]'::jsonb) INTO conflicting
      FROM public.ecommerce e2
      JOIN public.mp_catalog_mappings m2 ON m2.ecommerce_id = e2.nocopk
      LEFT JOIN public.mp_catalog_visibility v2 ON v2.ecommerce_id = e2.nocopk
      WHERE e2.nocopk <> ec_id
        AND lower(coalesce(e2.provider, '')) = prov
        AND coalesce(nullif(btrim(e2.site_key), ''), 'danks.store') = site
        AND btrim(coalesce(e2.external_product_id, '')) = prod
        AND v2.intended_visibility IS DISTINCT FROM vis;
      IF jsonb_array_length(conflicting) > 0
         AND coalesce((p->>'confirm_parent_scope')::boolean, false) IS NOT TRUE THEN
        RAISE EXCEPTION 'Visibility belongs to Woo parent product %; it also changes mapping(s) %. Confirm the parent scope to continue',
          prod, conflicting;
      END IF;
    END IF;

    FOR target IN
      SELECT e2.nocopk AS id
      FROM public.ecommerce e2
      JOIN public.mp_catalog_mappings m2 ON m2.ecommerce_id = e2.nocopk
      WHERE e2.nocopk = ec_id
         OR (var IS NOT NULL
             AND lower(coalesce(e2.provider, '')) = prov
             AND coalesce(nullif(btrim(e2.site_key), ''), 'danks.store') = site
             AND btrim(coalesce(e2.external_product_id, '')) = prod)
      ORDER BY e2.nocopk
    LOOP
      PERFORM 1 FROM public.mp_catalog_mappings WHERE ecommerce_id = target.id FOR UPDATE;
      INSERT INTO public.mp_catalog_visibility (ecommerce_id) VALUES (target.id) ON CONFLICT DO NOTHING;
      SELECT * INTO v FROM public.mp_catalog_visibility WHERE ecommerce_id = target.id FOR UPDATE;
      IF v.intended_visibility IS NOT DISTINCT FROM vis THEN
        CONTINUE;
      END IF;
      UPDATE public.mp_catalog_visibility
      SET intended_visibility = vis,
          visibility_revision = v.visibility_revision + 1,
          set_by = who,
          set_reason = reason_txt,
          set_at = now(),
          updated_at = now()
      WHERE ecommerce_id = target.id;
      UPDATE public.mp_catalog_visibility_requests
      SET status = 'superseded', completed_at = now(),
          error = 'Superseded by a newer intended visibility'
      WHERE ecommerce_id = target.id AND status = 'pending';
      INSERT INTO public.mp_catalog_mapping_revisions
        (ecommerce_id, revision, action, actor, reason, before_state, after_state)
      SELECT target.id, mm.revision, 'set_catalog_visibility', who, reason_txt,
             jsonb_build_object('intended_visibility', v.intended_visibility,
                                'visibility_revision', v.visibility_revision),
             jsonb_build_object('intended_visibility', vis,
                                'visibility_revision', v.visibility_revision + 1,
                                'parent_scope', target.id <> ec_id)
      FROM public.mp_catalog_mappings mm WHERE mm.ecommerce_id = target.id;
      results := results || jsonb_build_array(target.id);
    END LOOP;
    RETURN jsonb_build_object('ok', true, 'changed_ecommerce_ids', results,
                              'state', public.mp_catalog_visibility_state(ec_id));
  END IF;

  -- request_apply: queue one reviewed remote write of the declared intent.
  IF coalesce((p->>'confirmed_remote_change')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'Confirm the WooCommerce storefront visibility change first';
  END IF;
  IF v.intended_visibility IS NULL THEN
    RAISE EXCEPTION 'Save an intended catalog visibility before applying it';
  END IF;
  IF prod IS NULL THEN
    RAISE EXCEPTION 'Link a numeric WooCommerce product ID before applying visibility';
  END IF;
  idem := format('visibility:%s:%s:%s:%s:rev:%s', prov, site, prod, v.intended_visibility, v.visibility_revision);
  SELECT * INTO open_req FROM public.mp_catalog_visibility_requests
  WHERE provider = prov AND site_key = site AND target_product_id = prod
    AND status IN ('pending', 'claimed', 'uncertain')
  FOR UPDATE;
  IF open_req.request_id IS NOT NULL THEN
    IF open_req.idempotency_key = idem THEN
      RETURN jsonb_build_object('ok', true, 'request_id', open_req.request_id, 'duplicate', true,
                                'state', public.mp_catalog_visibility_state(ec_id));
    END IF;
    RAISE EXCEPTION 'A visibility change for Woo product % is already %; resolve it first', prod, open_req.status;
  END IF;
  SELECT request_id INTO req_id FROM public.mp_catalog_visibility_requests WHERE idempotency_key = idem;
  IF req_id IS NOT NULL THEN
    -- A completed or failed write of this exact revision is retried explicitly.
    idem := idem || ':retry:' || to_char(clock_timestamp(), 'YYYYMMDDHH24MISSUS');
  END IF;
  INSERT INTO public.mp_catalog_visibility_requests
    (idempotency_key, ecommerce_id, provider, site_key, target_product_id, variation_id,
     sku, source_key, visibility, visibility_revision, requested_by, reason)
  VALUES (idem, ec_id, prov, site, prod, var,
          nullif(btrim(coalesce(e.external_sku, '')), ''), m.source_key,
          v.intended_visibility, v.visibility_revision, who, reason_txt)
  RETURNING request_id INTO req_id;
  INSERT INTO public.mp_catalog_mapping_revisions
    (ecommerce_id, revision, action, actor, reason, before_state, after_state, receipt_id)
  VALUES (ec_id, m.revision, 'request_catalog_visibility', who, reason_txt,
          NULL, jsonb_build_object('visibility', v.intended_visibility,
                                   'visibility_revision', v.visibility_revision,
                                   'target_product_id', prod),
          req_id::text);
  RETURN jsonb_build_object('ok', true, 'request_id', req_id, 'duplicate', false,
                            'state', public.mp_catalog_visibility_state(ec_id));
END;
$$;

-- Restricted worker RPC (granted only to mp_catalog_worker).
CREATE FUNCTION public.mp_catalog_visibility_worker(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  act text := nullif(btrim(coalesce(p->>'action', '')), '');
  who text := coalesce(nullif(btrim(coalesce(p->>'actor', '')), ''), 'catalog-worker');
  prov text := lower(coalesce(nullif(btrim(p->>'provider'), ''), 'woocommerce'));
  site text := coalesce(nullif(btrim(p->>'site_key'), ''), 'danks.store');
  req public.mp_catalog_visibility_requests%ROWTYPE;
  e public.ecommerce%ROWTYPE;
  m public.mp_catalog_mappings%ROWTYPE;
  entry jsonb;
  state jsonb;
  states jsonb := '[]'::jsonb;
  token uuid;
  observed text;
BEGIN
  IF act = 'record_readback' THEN
    IF jsonb_typeof(p->'results') IS DISTINCT FROM 'array' THEN
      RAISE EXCEPTION 'results array required';
    END IF;
    FOR entry IN SELECT value FROM jsonb_array_elements(p->'results') ORDER BY (value->>'ecommerce_id') LOOP
      state := public.mp_catalog_visibility_record(entry, prov, site, who,
                 coalesce(nullif(btrim(p->>'source'), ''), 'readback'));
      states := states || jsonb_build_array(jsonb_build_object(
        'ecommerce_id', state->'ecommerce_id', 'visibility_status', state->'visibility_status'));
    END LOOP;
    RETURN jsonb_build_object('ok', true, 'updated', jsonb_array_length(states), 'results', states);
  END IF;

  IF act = 'claim' THEN
    SELECT * INTO req FROM public.mp_catalog_visibility_requests
    WHERE status = 'pending' AND provider = prov AND site_key = site
    ORDER BY created_at LIMIT 1 FOR UPDATE SKIP LOCKED;
    IF NOT FOUND THEN
      RETURN '{}'::jsonb;
    END IF;
    SELECT * INTO e FROM public.ecommerce WHERE nocopk = req.ecommerce_id;
    SELECT * INTO m FROM public.mp_catalog_mappings WHERE ecommerce_id = req.ecommerce_id;
    IF btrim(coalesce(e.external_product_id, '')) IS DISTINCT FROM req.target_product_id
       OR nullif(btrim(coalesce(e.external_variation_id, '')), '') IS DISTINCT FROM req.variation_id
       OR nullif(btrim(coalesce(e.external_sku, '')), '') IS DISTINCT FROM req.sku
       OR m.source_key IS DISTINCT FROM req.source_key THEN
      UPDATE public.mp_catalog_visibility_requests
      SET status = 'failed', completed_at = now(),
          error = 'Mapping identity changed after the request; review and request again'
      WHERE request_id = req.request_id;
      RETURN jsonb_build_object('request_id', req.request_id, 'status', 'failed');
    END IF;
    token := gen_random_uuid();
    UPDATE public.mp_catalog_visibility_requests
    SET status = 'claimed', claim_token = token, claimed_at = now()
    WHERE request_id = req.request_id;
    RETURN jsonb_build_object(
      'request_id', req.request_id, 'claim_token', token, 'status', 'claimed',
      'ecommerce_id', req.ecommerce_id, 'provider', req.provider, 'site_key', req.site_key,
      'target_product_id', req.target_product_id, 'variation_id', req.variation_id,
      'sku', req.sku, 'source_key', req.source_key, 'visibility', req.visibility,
      'visibility_revision', req.visibility_revision);
  END IF;

  IF act NOT IN ('complete', 'uncertain', 'fail') THEN
    RAISE EXCEPTION 'Unsupported mp_catalog_visibility_worker action: %', act;
  END IF;
  IF coalesce(p->>'request_id', '') !~ '^[0-9a-fA-F-]{36}$' THEN
    RAISE EXCEPTION 'request_id required';
  END IF;
  SELECT * INTO req FROM public.mp_catalog_visibility_requests
  WHERE request_id = (p->>'request_id')::uuid FOR UPDATE;
  IF NOT FOUND OR req.status NOT IN ('claimed', 'uncertain') THEN
    RAISE EXCEPTION 'Visibility request is not claimed or uncertain';
  END IF;
  IF req.claim_token IS DISTINCT FROM nullif(p->>'claim_token', '')::uuid THEN
    RAISE EXCEPTION 'Invalid claim_token for visibility request %', req.request_id;
  END IF;

  IF act = 'uncertain' THEN
    UPDATE public.mp_catalog_visibility_requests
    SET status = 'uncertain',
        error = left(coalesce(nullif(btrim(p->>'error'), ''), 'Uncertain Woo outcome; read back before retrying'), 500)
    WHERE request_id = req.request_id;
    RETURN jsonb_build_object('ok', true, 'request_id', req.request_id, 'status', 'uncertain');
  END IF;
  IF act = 'fail' THEN
    UPDATE public.mp_catalog_visibility_requests
    SET status = 'failed', completed_at = now(),
        error = left(coalesce(nullif(btrim(p->>'error'), ''), 'Visibility change failed'), 500)
    WHERE request_id = req.request_id;
    RETURN jsonb_build_object('ok', true, 'request_id', req.request_id, 'status', 'failed');
  END IF;

  -- complete: the readback is authoritative; the request succeeds only if Woo
  -- now reports exactly the requested value for exactly the requested identity.
  IF jsonb_typeof(p->'readback') IS DISTINCT FROM 'object'
     OR (p->'readback'->>'ecommerce_id') IS DISTINCT FROM req.ecommerce_id::text THEN
    RAISE EXCEPTION 'Readback for the requested mapping required';
  END IF;
  observed := p->'readback'->>'catalog_visibility';
  UPDATE public.mp_catalog_visibility_requests
  SET status = CASE WHEN observed = req.visibility THEN 'completed' ELSE 'failed' END,
      completed_at = now(),
      result = p->'readback',
      error = CASE WHEN observed = req.visibility THEN NULL
                   ELSE format('Woo readback reports %s, expected %s', coalesce(observed, 'unknown'), req.visibility) END
  WHERE request_id = req.request_id;
  -- Record after resolving the request so the returned state reflects it.
  state := public.mp_catalog_visibility_record(p->'readback', req.provider, req.site_key, who, 'visibility_request');
  SELECT * INTO m FROM public.mp_catalog_mappings WHERE ecommerce_id = req.ecommerce_id;
  INSERT INTO public.mp_catalog_mapping_revisions
    (ecommerce_id, revision, action, actor, reason, before_state, after_state, receipt_id)
  VALUES (req.ecommerce_id, m.revision,
          CASE WHEN observed = req.visibility THEN 'catalog_visibility_applied' ELSE 'catalog_visibility_apply_failed' END,
          who, format('Woo readback reports catalog visibility %s', coalesce(observed, 'unknown')),
          NULL, jsonb_build_object('requested', req.visibility, 'observed', observed,
                                   'visibility_revision', req.visibility_revision),
          req.request_id::text);
  RETURN jsonb_build_object('ok', true, 'request_id', req.request_id,
    'status', CASE WHEN observed = req.visibility THEN 'completed' ELSE 'failed' END, 'state', state);
END;
$$;

-- A declared visibility must be verified on Woo before the listing becomes
-- sellable, so a hidden-intended product is never activated while visible.
-- Undeclared (legacy) mappings keep their existing activation behavior.
CREATE FUNCTION public.mp_catalog_visibility_activation_guard() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  st text;
BEGIN
  IF NEW.lifecycle_state = 'active' AND OLD.lifecycle_state IS DISTINCT FROM 'active' THEN
    st := public.mp_catalog_visibility_state(NEW.ecommerce_id)->>'visibility_status';
    IF st IS NOT NULL AND st NOT IN ('undeclared', 'in_sync', 'not_applicable') THEN
      RAISE EXCEPTION 'Verify the intended WooCommerce catalog visibility before activation (status: %)', st;
    END IF;
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER mp_catalog_visibility_activation_guard
BEFORE UPDATE OF lifecycle_state ON public.mp_catalog_mappings
FOR EACH ROW EXECUTE FUNCTION public.mp_catalog_visibility_activation_guard();

-- Carry the declared intent into reviewed product creation. Without a declared
-- intent the established hidden-draft default is kept.
CREATE FUNCTION public.mp_catalog_visibility_creation_payload() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  intended text;
  requested text := nullif(btrim(coalesce(NEW.payload->>'catalog_visibility', '')), '');
BEGIN
  SELECT intended_visibility INTO intended
  FROM public.mp_catalog_visibility WHERE ecommerce_id = NEW.ecommerce_id;
  IF requested IS NOT NULL AND requested NOT IN ('visible', 'catalog', 'search', 'hidden') THEN
    RAISE EXCEPTION 'Invalid catalog_visibility in product creation request';
  END IF;
  IF requested IS NOT NULL AND intended IS NOT NULL AND requested <> intended THEN
    RAISE EXCEPTION 'Product creation visibility % differs from intended visibility %', requested, intended;
  END IF;
  NEW.payload := NEW.payload || jsonb_build_object('catalog_visibility', coalesce(requested, intended, 'hidden'));
  RETURN NEW;
END;
$$;
CREATE TRIGGER mp_catalog_visibility_creation_payload
BEFORE INSERT ON public.mp_catalog_requests
FOR EACH ROW WHEN (NEW.request_kind = 'create_new_product')
EXECUTE FUNCTION public.mp_catalog_visibility_creation_payload();

REVOKE ALL ON public.mp_catalog_visibility, public.mp_catalog_visibility_requests FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mp_catalog_visibility_state(bigint),
  public.mp_catalog_visibility_record(jsonb, text, text, text, text),
  public.mp_catalog_visibility(jsonb),
  public.mp_catalog_visibility_worker(jsonb),
  public.mp_catalog_visibility_activation_guard(),
  public.mp_catalog_visibility_creation_payload() FROM PUBLIC;

DO $$
BEGIN
  IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'mp_catalog_operator') THEN
    GRANT EXECUTE ON FUNCTION public.mp_catalog_visibility(jsonb) TO mp_catalog_operator;
  END IF;
  IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'mp_catalog_worker') THEN
    GRANT EXECUTE ON FUNCTION public.mp_catalog_visibility_worker(jsonb) TO mp_catalog_worker;
  END IF;
END;
$$;

COMMIT;
