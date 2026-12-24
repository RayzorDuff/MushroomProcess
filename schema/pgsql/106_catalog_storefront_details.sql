-- #198: WooCommerce categories and search-engine texts in the one product form.
--
-- Additive and forward-only. Keeps the public mp_catalog_operator(jsonb) and mp_catalog_worker(jsonb)
-- signatures and their role grants; the 105 wrappers are renamed to *_105 and are reachable only through
-- the new wrappers.
--
-- WooCommerce owns its categories. This keeps the last list it returned, for the form's dropdown. The
-- categories chosen for a NEW product travel with its reviewed creation request; the categories of an
-- existing WooCommerce product are never written. The search-engine title and description belong to the
-- canonical ERPNext content like the other texts, and are part of what the operator approves.
BEGIN;

DO $$
BEGIN
  IF to_regclass('public.mp_catalog_publish_authorizations') IS NULL THEN
    RAISE EXCEPTION '106 requires migration 105';
  END IF;
  IF to_regclass('public.mp_catalog_storefront_categories') IS NOT NULL THEN
    RAISE EXCEPTION '106 catalog storefront details are already installed';
  END IF;
END;
$$;

CREATE TABLE public.mp_catalog_storefront_categories (
  provider text NOT NULL CHECK (provider = 'woocommerce'),
  site_key text NOT NULL CHECK (btrim(site_key) <> ''),
  -- [{"id": 12, "name": "Grain Spawn", "path": "Supplies > Grain Spawn"}]
  categories jsonb CHECK (jsonb_typeof(categories) = 'array' AND jsonb_array_length(categories) BETWEEN 1 AND 1000),
  observed_at timestamptz,
  attempted_at timestamptz,
  CHECK ((categories IS NULL) = (observed_at IS NULL)),
  PRIMARY KEY (provider, site_key)
);
COMMENT ON TABLE public.mp_catalog_storefront_categories IS
  'Last product categories read from WooCommerce, which owns them. Choices for new products only.';

-- Unchanged from 105 except that the creation request also carries the new inputs.
CREATE OR REPLACE FUNCTION public.mp_catalog_publish_advance(p_auth uuid, p_raise boolean) RETURNS jsonb
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp SET jit = off AS $$
DECLARE
  a public.mp_catalog_publish_authorizations%ROWTYPE;
  e public.ecommerce%ROWTYPE;
  m public.mp_catalog_mappings%ROWTYPE;
  plan jsonb;
  res jsonb;
  base jsonb;
  why text;
  err text;
  vrev bigint;
BEGIN
  SELECT * INTO a FROM public.mp_catalog_publish_authorizations WHERE authorization_id = p_auth FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Unknown publication authorization'; END IF;
  IF a.state NOT IN ('accepted', 'processing', 'waiting') THEN
    RETURN jsonb_build_object('authorization_id', p_auth, 'ecommerce_id', a.ecommerce_id, 'state', a.state, 'stage', a.stage);
  END IF;
  why := 'Publish & Activate ' || p_auth::text || coalesce(': ' || a.note, '');
  FOR i IN 1..8 LOOP
    plan := public.mp_catalog_publish_plan(a.ecommerce_id, p_auth);
    EXIT WHEN plan->>'next' IS NULL;
    SELECT * INTO e FROM public.ecommerce WHERE nocopk = a.ecommerce_id;
    SELECT * INTO m FROM public.mp_catalog_mappings WHERE ecommerce_id = a.ecommerce_id;
    base := jsonb_build_object('operator', a.authorized_by, 'reason', why, 'ecommerce_id', a.ecommerce_id,
                               'expected_revision', m.revision);
    BEGIN
      CASE plan->>'next'
        WHEN 'declare_visibility' THEN
          SELECT coalesce(max(visibility_revision), 0) INTO vrev FROM public.mp_catalog_visibility WHERE ecommerce_id = a.ecommerce_id;
          PERFORM public.mp_catalog_visibility(base || jsonb_build_object('action', 'set', 'visibility', a.visibility,
                                                                         'expected_visibility_revision', vrev));
        WHEN 'create_products' THEN
          res := public.mp_catalog_operator_099(base || jsonb_build_object('action', 'request_creation',
            'product', a.product || jsonb_build_object('price', a.approved_price::text, 'catalog_visibility', a.visibility)));
          UPDATE public.mp_catalog_requests
          SET authorization_id = p_auth,
              payload = payload || jsonb_strip_nulls(jsonb_build_object(
                'full_description', nullif(btrim(coalesce(a.product->>'full_description', '')), ''),
                'seo_title', nullif(btrim(coalesce(a.product->>'seo_title', '')), ''),
                'seo_description', nullif(btrim(coalesce(a.product->>'seo_description', '')), ''),
                'woo_categories', CASE WHEN jsonb_array_length(coalesce(a.product->'woo_categories', '[]'::jsonb)) > 0
                                       THEN a.product->'woo_categories' END))
          WHERE request_id = (res->>'request_id')::uuid;
        WHEN 'verify_identity' THEN
          res := public.mp_catalog_operator_099(base || jsonb_build_object('action', 'request_link_verification',
            'external_product_id', e.external_product_id, 'external_variation_id', e.external_variation_id,
            'external_sku', e.external_sku, 'erp_item_code', e.erp_item_code, 'source_key', m.source_key,
            'confirm_source_key_write', true));
          UPDATE public.mp_catalog_requests SET authorization_id = p_auth WHERE request_id = (res->>'request_id')::uuid;
        WHEN 'check_content' THEN
          res := public.mp_catalog_operator_099(base || jsonb_build_object('action', 'request_editorial_check'));
          UPDATE public.mp_catalog_publication_requests SET authorization_id = p_auth
          WHERE request_id = (res->>'request_id')::uuid;
        WHEN 'read_classification' THEN
          PERFORM public.mp_catalog_request_classification_read(a.ecommerce_id);
        WHEN 'classify' THEN
          PERFORM public.mp_catalog_classify(a.ecommerce_id, a.classification->>'category',
                                             a.classification->>'expected_review', a.authorized_by, p_auth);
        WHEN 'publish' THEN
          res := public.mp_catalog_operator_099(base || jsonb_build_object('action', 'request_publication', 'confirm_publication', true));
          UPDATE public.mp_catalog_publication_requests
          SET authorization_id = p_auth, approved_content = a.approved_content, approved_price = a.approved_price::text
          WHERE request_id = (res->>'request_id')::uuid;
        WHEN 'activate' THEN
          PERFORM public.mp_catalog_operator_099(base || jsonb_build_object('action', 'activate',
            'confirmed_live_impact', true,
            -- The plan reaches activation only with a classification read back from ERPNext.
            'acknowledged_warnings', a.acknowledged || '["tax_unverified", "tax_not_enforced"]'::jsonb));
      END CASE;
      UPDATE public.mp_catalog_publish_authorizations
      SET target_product_id = coalesce(target_product_id, nullif(btrim(coalesce(e.external_product_id, '')), ''))
      WHERE authorization_id = p_auth;
    EXCEPTION
      WHEN deadlock_detected OR serialization_failure OR lock_not_available OR query_canceled THEN RAISE;
      WHEN OTHERS THEN
        IF p_raise THEN RAISE; END IF;
        GET STACKED DIAGNOSTICS err = MESSAGE_TEXT;
        plan := jsonb_build_object('state', 'failed', 'stage', plan->>'stage', 'message', left(err, 500), 'decisions', '[]'::jsonb);
        EXIT;
    END;
  END LOOP;
  UPDATE public.mp_catalog_publish_authorizations
  SET state = plan->>'state', stage = plan->>'stage', message = left(plan->>'message', 1000),
      decisions = plan->'decisions', outcome = plan->>'outcome', updated_at = clock_timestamp(),
      finished_at = CASE WHEN plan->>'state' IN ('accepted', 'processing', 'waiting') THEN NULL ELSE clock_timestamp() END
  WHERE authorization_id = p_auth
    AND (state, stage, coalesce(message, ''), decisions) IS DISTINCT FROM
        (plan->>'state', plan->>'stage', coalesce(left(plan->>'message', 1000), ''), plan->'decisions');
  IF FOUND AND plan->>'state' NOT IN ('processing', 'waiting') THEN
    INSERT INTO public.mp_catalog_mapping_revisions
      (ecommerce_id, revision, action, actor, reason, before_state, after_state, receipt_id)
    SELECT a.ecommerce_id, mm.revision, 'publish_and_activate_' || (plan->>'state'), a.authorized_by, why,
           jsonb_build_object('state', a.state, 'stage', a.stage), plan - 'next', p_auth::text
    FROM public.mp_catalog_mappings mm WHERE mm.ecommerce_id = a.ecommerce_id;
  END IF;
  RETURN jsonb_build_object('authorization_id', p_auth, 'ecommerce_id', a.ecommerce_id) || (plan - 'next');
END;
$$;

ALTER FUNCTION public.mp_catalog_operator(jsonb) RENAME TO mp_catalog_operator_105;
ALTER FUNCTION public.mp_catalog_worker(jsonb) RENAME TO mp_catalog_worker_105;
REVOKE ALL ON FUNCTION public.mp_catalog_operator_105(jsonb), public.mp_catalog_worker_105(jsonb) FROM PUBLIC;
DO $$
BEGIN
  IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'mp_catalog_operator') THEN
    REVOKE ALL ON FUNCTION public.mp_catalog_operator_105(jsonb) FROM mp_catalog_operator;
  END IF;
  IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'mp_catalog_worker') THEN
    REVOKE ALL ON FUNCTION public.mp_catalog_worker_105(jsonb) FROM mp_catalog_worker;
  END IF;
END $$;

CREATE FUNCTION public.mp_catalog_operator(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET jit = off AS $$
DECLARE
  act text := coalesce(nullif(btrim(p->>'action'), ''), 'list');
  prod jsonb := CASE WHEN jsonb_typeof(p->'product') = 'object' THEN p->'product' END;
  wanted jsonb := prod->'woo_category_ids';
  chosen jsonb;
  res jsonb;
  ec_id bigint;
  latest jsonb;
BEGIN
  IF act = 'storefront_categories' THEN
    RETURN coalesce((SELECT jsonb_build_object('available', true, 'categories', c.categories, 'observed_at', c.observed_at)
      FROM public.mp_catalog_storefront_categories c
      WHERE c.categories IS NOT NULL AND c.provider = lower(coalesce(nullif(btrim(p->>'provider'), ''), 'woocommerce'))
        AND c.site_key = coalesce(nullif(btrim(p->>'site_key'), ''), 'danks.store')),
      jsonb_build_object('available', false, 'categories', '[]'::jsonb,
        'message', 'The WooCommerce categories have not been loaded yet. Choose Refresh Lists.'));
  END IF;

  IF act = 'publish_and_activate' AND prod IS NOT NULL THEN
    IF length(coalesce(prod->>'seo_title', '')) > 140 OR length(coalesce(prod->>'seo_description', '')) > 500 THEN
      RAISE EXCEPTION 'Use at most 140 characters for the search title and 500 for the search description';
    END IF;
    IF coalesce(prod->>'seo_title', '') || coalesce(prod->>'seo_description', '') ~ '[<>]' THEN
      RAISE EXCEPTION 'The search title and description are plain text; remove < and >';
    END IF;
    prod := prod - 'woo_categories' - 'woo_category_ids';
    IF wanted IS NOT NULL AND wanted <> 'null'::jsonb THEN
      IF jsonb_typeof(wanted) <> 'array' OR jsonb_array_length(wanted) > 20 THEN
        RAISE EXCEPTION 'Choose at most 20 WooCommerce categories';
      END IF;
      SELECT jsonb_agg(jsonb_build_object('id', x->'id', 'name', x->>'name') ORDER BY (x->>'id')::bigint) INTO chosen
      FROM public.mp_catalog_storefront_categories c, jsonb_array_elements(c.categories) x
      WHERE c.provider = 'woocommerce'
        AND c.site_key = coalesce(nullif(btrim(p->'specification'->>'site_key'), ''), (SELECT nullif(btrim(e.site_key), '')
              FROM public.ecommerce e WHERE e.nocopk::text = p->>'ecommerce_id'), 'danks.store')
        AND EXISTS (SELECT FROM jsonb_array_elements_text(wanted) w WHERE w = x->>'id');
      IF coalesce(jsonb_array_length(chosen), 0) <> (SELECT count(DISTINCT w) FROM jsonb_array_elements_text(wanted) w) THEN
        RAISE EXCEPTION 'A chosen category is not in the current WooCommerce list. Choose Refresh Lists and select it again.';
      END IF;
      IF chosen IS NOT NULL THEN prod := prod || jsonb_build_object('woo_categories', chosen); END IF;
    END IF;
    p := jsonb_set(p, '{product}', prod);
  END IF;

  res := public.mp_catalog_operator_105(p);

  IF act = 'publish_and_activate' AND prod IS NOT NULL AND res->>'authorization_id' IS NOT NULL THEN
    -- The approval of a new product covers its search-engine texts.
    UPDATE public.mp_catalog_publish_authorizations
    SET approved_content = jsonb_set(approved_content, '{fields}', approved_content->'fields' || jsonb_build_object(
          'seo_title', btrim(coalesce(prod->>'seo_title', '')), 'seo_description', btrim(coalesce(prod->>'seo_description', ''))))
    WHERE authorization_id = (res->>'authorization_id')::uuid AND approved_content ? 'fields'
      AND NOT approved_content->'fields' ? 'seo_title';
  ELSIF act = 'readiness' AND jsonb_typeof(res->'publish'->'defaults') = 'object' THEN
    -- What was entered before, so a corrected resubmission does not start from empty fields.
    ec_id := CASE WHEN coalesce(p->>'ecommerce_id', '') ~ '^[1-9][0-9]*$' THEN (p->>'ecommerce_id')::bigint END;
    SELECT a.product INTO latest FROM public.mp_catalog_publish_authorizations a WHERE a.ecommerce_id = ec_id ORDER BY a.seq DESC LIMIT 1;
    res := jsonb_set(res, '{publish,defaults}', res->'publish'->'defaults' || jsonb_build_object(
      'seo_title', latest->>'seo_title', 'seo_description', latest->>'seo_description', 'weight_oz', latest->>'weight_oz',
      'woo_category_ids', coalesce((SELECT jsonb_agg(x->'id') FROM jsonb_array_elements(latest->'woo_categories') x), '[]'::jsonb)));
  END IF;
  RETURN res;
END;
$$;

CREATE FUNCTION public.mp_catalog_worker(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET jit = off AS $$
DECLARE
  act text := nullif(btrim(coalesce(p->>'action', '')), '');
  prov text := lower(coalesce(nullif(btrim(p->>'provider'), ''), 'woocommerce'));
  site text := coalesce(nullif(btrim(p->>'site_key'), ''), 'danks.store');
BEGIN
  IF act = 'record_storefront_categories' THEN
    IF jsonb_typeof(p->'categories') IS DISTINCT FROM 'array' OR EXISTS (SELECT FROM jsonb_array_elements(p->'categories') x
         WHERE coalesce(x->>'id', '') !~ '^[1-9][0-9]*$' OR jsonb_typeof(x->'id') <> 'number'
            OR nullif(btrim(coalesce(x->>'name', '')), '') IS NULL OR nullif(btrim(coalesce(x->>'path', '')), '') IS NULL) THEN
      RAISE EXCEPTION 'WooCommerce categories with an ID, a name and a path are required';
    END IF;
    INSERT INTO public.mp_catalog_storefront_categories AS c (provider, site_key, observed_at, categories)
    VALUES (prov, site, clock_timestamp(), (SELECT jsonb_agg(jsonb_build_object('id', x->'id', 'name', btrim(x->>'name'), 'path', btrim(x->>'path'))
                                          ORDER BY lower(x->>'path')) FROM jsonb_array_elements(p->'categories') x))
    ON CONFLICT (provider, site_key) DO UPDATE SET categories = excluded.categories, observed_at = clock_timestamp();
    RETURN jsonb_build_object('ok', true);
  END IF;
  IF act = 'claim_storefront_categories' THEN
    -- Read again after 12 hours, or when an operator chose Refresh Lists; at most every five minutes.
    INSERT INTO public.mp_catalog_storefront_categories (provider, site_key) VALUES (prov, site) ON CONFLICT DO NOTHING;
    UPDATE public.mp_catalog_storefront_categories c SET attempted_at = clock_timestamp()
    WHERE c.provider = prov AND c.site_key = site
      AND (c.attempted_at IS NULL OR c.attempted_at < clock_timestamp() - interval '5 minutes')
      AND (c.observed_at IS NULL OR c.observed_at < clock_timestamp() - interval '12 hours' OR EXISTS (
        SELECT FROM public.mp_catalog_metadata_requests q WHERE q.provider = prov AND q.site_key = site
          AND q.trigger = 'operator' AND q.created_at > c.observed_at));
    RETURN jsonb_build_object('due', FOUND);
  END IF;
  RETURN public.mp_catalog_worker_105(p);
END;
$$;

REVOKE ALL ON public.mp_catalog_storefront_categories FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mp_catalog_publish_advance(uuid, boolean), public.mp_catalog_operator(jsonb),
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
