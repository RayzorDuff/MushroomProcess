-- Derived ERP/Woo/policy readiness for the existing Inventory & Commerce Mapping lifecycle.
BEGIN;

ALTER TABLE public.mp_catalog_channel_config ADD COLUMN tax_policy_digest text
  CHECK (tax_policy_digest IS NULL OR tax_policy_digest ~ '^[0-9a-f]{64}$');

CREATE TABLE public.mp_catalog_tax_readbacks (
  ecommerce_id bigint PRIMARY KEY REFERENCES public.mp_catalog_mappings(ecommerce_id),
  source_key text,
  erp_item_code text NOT NULL,
  mapping_revision bigint NOT NULL,
  review_id text CHECK (review_id IS NULL OR review_id ~ '^[0-9a-f]{64}$'),
  effective_from date,
  commercial_class text CHECK (commercial_class IN ('grocery_food', 'cultivation_supply', 'other_reviewed')),
  gis_classification integer CHECK (gis_classification IN (1, 623, 235)),
  woo_tax_status text CHECK (woo_tax_status IN ('none', 'shipping', 'taxable')),
  woo_tax_class text,
  policy_digest text CHECK (policy_digest IS NULL OR policy_digest ~ '^[0-9a-f]{64}$'),
  issue text CHECK (issue IN ('erp_identity_mismatch', 'erp_review_required', 'woo_identity_mismatch',
                              'woo_tax_status_review', 'policy_pending', 'synchronization_unavailable')),
  geo_revision text CHECK (geo_revision IS NULL OR geo_revision ~ '^[0-9a-f]{64}$'),
  geo_status text CHECK (geo_status IN ('reviewed', 'review_required', 'review_expired', 'pending')),
  observed_at timestamptz NOT NULL DEFAULT now(),
  CHECK ((review_id IS NULL) = (effective_from IS NULL)),
  CHECK ((review_id IS NULL) = (commercial_class IS NULL)),
  CHECK ((review_id IS NULL) = (gis_classification IS NULL)),
  CHECK (issue IS NOT NULL OR (review_id IS NOT NULL AND policy_digest IS NOT NULL
                                AND woo_tax_status IS NOT DISTINCT FROM 'taxable' AND woo_tax_class IS NOT DISTINCT FROM ''))
);

CREATE FUNCTION public.mp_catalog_tax_status(p_ecommerce_id bigint) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
  SELECT jsonb_build_object(
    'ecommerce_id', e.nocopk, 'review_id', r.review_id, 'effective_from', r.effective_from,
    'commercial_class', r.commercial_class, 'gis_classification', r.gis_classification,
    'woo_tax_status', r.woo_tax_status, 'woo_tax_class', r.woo_tax_class,
    'geo_status', r.geo_status, 'geo_revision', r.geo_revision, 'observed_at', r.observed_at,
    'enforced', c.tax_policy_digest IS NOT NULL,
    'issue', CASE WHEN r.ecommerce_id IS NULL THEN 'readback_required'
                  WHEN r.issue IS NOT NULL THEN r.issue
                  WHEN r.policy_digest IS DISTINCT FROM c.tax_policy_digest THEN 'policy_pending' END)
  FROM public.ecommerce e
  JOIN public.mp_catalog_mappings m ON m.ecommerce_id = e.nocopk
  LEFT JOIN public.mp_catalog_channel_config c ON (c.provider, c.site_key) = (e.provider, e.site_key)
  LEFT JOIN public.mp_catalog_tax_readbacks r ON r.ecommerce_id = e.nocopk
      AND r.source_key IS NOT DISTINCT FROM m.source_key AND r.erp_item_code = e.erp_item_code
  WHERE e.nocopk = p_ecommerce_id;
$$;

CREATE FUNCTION public.mp_catalog_tax_worker(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  ec public.ecommerce%ROWTYPE;
  mapping public.mp_catalog_mappings%ROWTYPE;
  r jsonb := p->'result';
BEGIN
  IF p->>'action' = 'cohort' THEN
    RETURN coalesce((
      SELECT jsonb_agg(to_jsonb(cohort) ORDER BY cohort.ecommerce_id) FROM (
        SELECT e.nocopk AS ecommerce_id, m.revision, m.lifecycle_state, m.source_key,
               e.erp_item_code, e.external_product_id AS product_id, e.external_variation_id AS variation_id,
               e.external_sku AS sku, e.provider, e.site_key
        FROM public.mp_catalog_mappings m JOIN public.ecommerce e ON e.nocopk = m.ecommerce_id
        WHERE (e.provider, e.site_key) = (p->>'provider', p->>'site_key')
          AND m.lifecycle_state IN ('draft', 'review_required', 'active', 'disabled')
        ORDER BY e.nocopk LIMIT 1001
      ) cohort
    ), '[]'::jsonb);
  END IF;
  IF p->>'action' IS DISTINCT FROM 'record' THEN
    RAISE EXCEPTION 'Unsupported tax readback action';
  END IF;
  -- Same inventory coordination lock as mapping edits and activation.
  PERFORM pg_advisory_xact_lock(520074);
  SELECT * INTO STRICT ec FROM public.ecommerce WHERE nocopk = (p->>'ecommerce_id')::bigint FOR UPDATE;
  SELECT * INTO STRICT mapping FROM public.mp_catalog_mappings WHERE ecommerce_id = ec.nocopk FOR UPDATE;
  IF mapping.revision IS DISTINCT FROM (p->>'revision')::bigint
     OR ec.erp_item_code IS DISTINCT FROM p->>'erp_item_code'
     OR ec.erp_item_code IS NULL THEN
    RAISE EXCEPTION 'Catalog mapping changed after tax readback';
  END IF;
  INSERT INTO public.mp_catalog_tax_readbacks
    (ecommerce_id, source_key, erp_item_code, mapping_revision, review_id, effective_from,
     commercial_class, gis_classification, woo_tax_status, woo_tax_class, policy_digest, issue, geo_revision, geo_status)
  VALUES (ec.nocopk, mapping.source_key, ec.erp_item_code, mapping.revision, r->>'review_id',
          (r->>'effective_from')::date, r->>'commercial_class', (r->>'gis_classification')::int,
          r->>'woo_tax_status', r->>'woo_tax_class', r->>'policy_digest', r->>'issue', r->>'geo_revision', r->>'geo_status')
  ON CONFLICT (ecommerce_id) DO UPDATE SET
    source_key = EXCLUDED.source_key, erp_item_code = EXCLUDED.erp_item_code,
    mapping_revision = EXCLUDED.mapping_revision, review_id = EXCLUDED.review_id,
    effective_from = EXCLUDED.effective_from, commercial_class = EXCLUDED.commercial_class,
    gis_classification = EXCLUDED.gis_classification, woo_tax_status = EXCLUDED.woo_tax_status,
    woo_tax_class = EXCLUDED.woo_tax_class, policy_digest = EXCLUDED.policy_digest,
    issue = EXCLUDED.issue, geo_revision = EXCLUDED.geo_revision, geo_status = EXCLUDED.geo_status, observed_at = now();
  RETURN public.mp_catalog_tax_status(ec.nocopk);
END;
$$;

CREATE FUNCTION public.mp_catalog_tax_activation_guard() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  status jsonb;
BEGIN
  IF NEW.lifecycle_state <> 'active' OR (TG_OP = 'UPDATE' AND OLD.lifecycle_state = 'active') THEN
    RETURN NEW;
  END IF;
  status := public.mp_catalog_tax_status(NEW.ecommerce_id);
  IF TG_OP = 'INSERT' THEN
    -- An active insert has no existing reviewed MP mapping to bind.
    IF EXISTS (SELECT 1 FROM public.ecommerce e
               JOIN public.mp_catalog_channel_config c ON (e.provider, e.site_key) = (c.provider, c.site_key)
               WHERE e.nocopk = NEW.ecommerce_id AND c.tax_policy_digest IS NOT NULL) THEN
      RAISE EXCEPTION 'Create a draft and complete commerce tax readiness before activation';
    END IF;
  ELSIF coalesce((status->>'enforced')::boolean, false) AND (status->>'issue' IS NOT NULL
            OR (status->>'effective_from')::date > (now() AT TIME ZONE 'UTC')::date) THEN
    RAISE EXCEPTION 'ERP, storefront and active checkout policy tax readiness required';
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER mp_catalog_tax_activation_guard
BEFORE INSERT OR UPDATE OF lifecycle_state ON public.mp_catalog_mappings
FOR EACH ROW EXECUTE FUNCTION public.mp_catalog_tax_activation_guard();

CREATE FUNCTION public.mp_catalog_invalidate_tax_readback() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF (NEW.item_id, NEW.provider, NEW.site_key, NEW.erp_item_code, NEW.external_sku,
      NEW.external_product_id, NEW.external_variation_id) IS DISTINCT FROM
     (OLD.item_id, OLD.provider, OLD.site_key, OLD.erp_item_code, OLD.external_sku,
      OLD.external_product_id, OLD.external_variation_id) THEN
    DELETE FROM public.mp_catalog_tax_readbacks WHERE ecommerce_id = NEW.nocopk;
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER mp_catalog_invalidate_tax_readback AFTER UPDATE ON public.ecommerce
FOR EACH ROW EXECUTE FUNCTION public.mp_catalog_invalidate_tax_readback();

REVOKE ALL ON public.mp_catalog_tax_readbacks FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mp_catalog_tax_status(bigint), public.mp_catalog_tax_worker(jsonb),
  public.mp_catalog_tax_activation_guard(), public.mp_catalog_invalidate_tax_readback() FROM PUBLIC;
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'mp_catalog_operator') THEN
    GRANT EXECUTE ON FUNCTION public.mp_catalog_tax_status(bigint) TO mp_catalog_operator;
  END IF;
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'mp_catalog_worker') THEN
    GRANT EXECUTE ON FUNCTION public.mp_catalog_tax_worker(jsonb) TO mp_catalog_worker;
  END IF;
END;
$$;

COMMIT;
