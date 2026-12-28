-- Reusable variable product families (#151, #198, RootedOps #238).
-- A family is presentation only: it is never a mapping, a SKU that stock is published to, or an inventory pool.
-- Each variation stays one ordinary catalog mapping. Nothing here creates a product or changes availability.
BEGIN;
SET LOCAL lock_timeout = '10s';
DO $$ BEGIN
 IF to_regprocedure('public.mp_catalog_publish_view(bigint,jsonb)') IS NULL
    OR to_regclass('public.mp_catalog_publication_requests') IS NULL THEN
  RAISE EXCEPTION 'Install migrations through 106 before 115';
 END IF;
 IF to_regprocedure('public.mp_setting_has_permission(text,text)') IS NULL THEN
  RAISE EXCEPTION 'Install migration 108 before 115';
 END IF;
END $$;

CREATE TABLE public.mp_product_families (
 family_key text PRIMARY KEY CHECK (family_key ~ '^[a-z0-9][a-z0-9-]{1,39}$'),
 provider text NOT NULL DEFAULT 'woocommerce' CHECK (provider = 'woocommerce'),
 site_key text NOT NULL CHECK (btrim(site_key) <> ''),
 title text NOT NULL CHECK (btrim(title) <> '' AND length(title) <= 140),
 short_description text NOT NULL DEFAULT '',
 full_description text NOT NULL DEFAULT '',
 catalog_visibility text NOT NULL DEFAULT 'hidden'
  CHECK (catalog_visibility IN ('visible', 'catalog', 'search', 'hidden')),
 attributes jsonb NOT NULL CHECK (jsonb_typeof(attributes) = 'array'),
 state text NOT NULL DEFAULT 'draft' CHECK (state IN ('draft', 'approved', 'retired')),
 revision bigint NOT NULL DEFAULT 1,
 created_by text NOT NULL,
 created_at timestamptz NOT NULL DEFAULT now(),
 approved_by text,
 approved_at timestamptz,
 updated_by text NOT NULL,
 updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE public.mp_product_family_variations (
 ecommerce_id bigint PRIMARY KEY REFERENCES public.ecommerce(nocopk),
 family_key text NOT NULL REFERENCES public.mp_product_families(family_key),
 -- {"strain": {"key": "strain-12", "label": "Reishi"}, "weight": {"key": "2-5-lb", "label": "2.5 lb", ...}}
 option_values jsonb NOT NULL CHECK (jsonb_typeof(option_values) = 'object'),
 combination text NOT NULL,
 added_by text NOT NULL,
 added_at timestamptz NOT NULL DEFAULT now(),
 retired_at timestamptz
);
-- A retired variation keeps its row and its history; only live combinations must be unique.
CREATE UNIQUE INDEX uq_mp_product_family_combination
 ON public.mp_product_family_variations (family_key, combination) WHERE retired_at IS NULL;

CREATE FUNCTION public.mp_product_family_member(p_ec bigint) RETURNS boolean
LANGUAGE sql STABLE SET search_path = pg_catalog, public AS $$
 SELECT EXISTS (SELECT 1 FROM public.mp_product_family_variations WHERE ecommerce_id = p_ec AND retired_at IS NULL)
$$;

CREATE FUNCTION public.mp_product_family_slug(p_text text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
 SELECT btrim(regexp_replace(lower(btrim(coalesce(p_text, ''))), '[^a-z0-9]+', '-', 'g'), '-')
$$;

-- The options a parent offers are exactly those of its live variations, never a generated combination.
CREATE FUNCTION public.mp_product_family_block(p_key text) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, public AS $$
 SELECT jsonb_build_object(
  'family_key', f.family_key, 'title', f.title, 'short_description', f.short_description,
  'full_description', f.full_description, 'catalog_visibility', f.catalog_visibility,
  'parent_sku', 'MPF-' || upper(f.family_key), 'parent_source_key', 'mp-family:' || f.family_key,
  'attributes', (SELECT jsonb_agg(a.value || jsonb_build_object('options', coalesce((
      SELECT jsonb_agg(o.label ORDER BY o.label)
      FROM (SELECT DISTINCT v.option_values->(a.value->>'key')->>'label' AS label
            FROM public.mp_product_family_variations v
            WHERE v.family_key = f.family_key AND v.retired_at IS NULL) o), '[]'::jsonb)) ORDER BY a.ordinality)
    FROM jsonb_array_elements(f.attributes) WITH ORDINALITY a))
 FROM public.mp_product_families f WHERE f.family_key = p_key
$$;

CREATE FUNCTION public.mp_product_family_attributes(p jsonb) RETURNS jsonb LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE a jsonb; result jsonb := '[]'; k text; label text; kind text; unit text; seen text[] := '{}';
BEGIN
 IF jsonb_typeof(p) IS DISTINCT FROM 'array' OR jsonb_array_length(p) NOT BETWEEN 1 AND 3 THEN
  RAISE EXCEPTION 'A product family needs one to three variation attributes';
 END IF;
 FOR a IN SELECT value FROM jsonb_array_elements(p) LOOP
  label := btrim(coalesce(a->>'label', ''));
  k := public.mp_product_family_slug(coalesce(nullif(a->>'key', ''), label));
  kind := coalesce(nullif(a->>'kind', ''), 'choice');
  unit := nullif(a->>'unit', '');
  IF k !~ '^[a-z][a-z0-9-]{0,29}$' OR label = '' OR length(label) > 40 THEN
   RAISE EXCEPTION 'Each attribute needs a label of 1 to 40 characters';
  END IF;
  IF k = ANY(seen) OR lower(label) = ANY(seen) THEN RAISE EXCEPTION 'Attribute names must be distinct'; END IF;
  IF kind NOT IN ('choice', 'weight') THEN RAISE EXCEPTION 'Attribute type must be choice or weight'; END IF;
  IF kind = 'weight' AND coalesce(unit, '') NOT IN ('lb', 'oz', 'g') THEN
   RAISE EXCEPTION 'A weight attribute needs the unit lb, oz or g';
  END IF;
  seen := seen || k || lower(label);
  result := result || jsonb_build_array(jsonb_strip_nulls(jsonb_build_object(
    'key', k, 'label', label, 'kind', kind, 'unit', CASE WHEN kind = 'weight' THEN unit END)));
 END LOOP;
 RETURN result;
END $$;

CREATE FUNCTION public.mp_product_family_add(p jsonb, p_who text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE
 f public.mp_product_families%ROWTYPE; e public.ecommerce%ROWTYPE; m public.mp_catalog_mappings%ROWTYPE;
 a jsonb; vals jsonb := '{}'; combo text := ''; k text; label text; amount numeric; value_key text;
 strain_label text; ec bigint; other bigint; spec record;
BEGIN
 PERFORM pg_advisory_xact_lock(520052);
 SELECT * INTO f FROM public.mp_product_families WHERE family_key = p->>'family_key' FOR UPDATE;
 IF NOT FOUND OR f.state <> 'approved' THEN RAISE EXCEPTION 'Select an approved product family'; END IF;
 ec := CASE WHEN coalesce(p->>'ecommerce_id', '') ~ '^[0-9]+$' THEN (p->>'ecommerce_id')::bigint END;
 SELECT * INTO e FROM public.ecommerce WHERE nocopk = ec FOR UPDATE;
 SELECT * INTO m FROM public.mp_catalog_mappings WHERE ecommerce_id = ec;
 IF e.nocopk IS NULL OR m.ecommerce_id IS NULL OR m.abandoned_at IS NOT NULL THEN
  RAISE EXCEPTION 'Save the inventory mapping before adding it to a product family';
 END IF;
 IF lower(coalesce(e.provider, '')) <> f.provider OR e.site_key IS DISTINCT FROM f.site_key THEN
  RAISE EXCEPTION 'The mapping belongs to another storefront';
 END IF;
 IF coalesce(e.external_product_id, '') <> '' AND coalesce(e.external_variation_id, '') = '' THEN
  RAISE EXCEPTION 'This mapping is already a simple product; it cannot become a variation';
 END IF;
 IF public.mp_product_family_member(ec) THEN RAISE EXCEPTION 'This mapping already belongs to a product family'; END IF;

 FOR a IN SELECT value FROM jsonb_array_elements(f.attributes) LOOP
  k := a->>'key';
  label := btrim(coalesce(p->'values'->>k, ''));
  IF a->>'kind' = 'weight' THEN
   IF label !~ '^[0-9]{1,6}(\.[0-9]{1,3})?$' OR label::numeric <= 0 THEN
    RAISE EXCEPTION 'Enter % as a positive number of %', a->>'label', a->>'unit';
   END IF;
   amount := trim_scale(label::numeric);
   IF m.size_kind IS NOT NULL AND (m.size_kind, trim_scale(m.size_value)) IS DISTINCT FROM (a->>'unit', amount) THEN
    RAISE EXCEPTION 'The mapping is specified as % %, not % %', m.size_value, m.size_kind, amount, a->>'unit';
   END IF;
   value_key := replace(amount::text, '.', '-') || '-' || (a->>'unit');
   vals := vals || jsonb_build_object(k, jsonb_build_object('key', value_key, 'amount', amount,
     'unit', a->>'unit', 'label', amount::text || ' ' || (a->>'unit')));
  ELSE
   IF k = 'strain' THEN
    SELECT species_strain INTO strain_label FROM public.strains WHERE nocopk = e.strain_id;
    IF e.strain_id IS NULL OR strain_label IS NULL THEN
     RAISE EXCEPTION 'The mapping has no strain; select its strain first';
    END IF;
    value_key := 'strain-' || e.strain_id::text;
    label := coalesce(nullif(label, ''), btrim(strain_label));
   ELSE
    value_key := public.mp_product_family_slug(label);
   END IF;
   IF value_key = '' OR label = '' OR length(label) > 60 OR label ~ '[|]' THEN
    RAISE EXCEPTION 'Enter % (up to 60 characters)', a->>'label';
   END IF;
   vals := vals || jsonb_build_object(k, jsonb_build_object('key', value_key, 'label', label));
  END IF;
  -- One key has one label and one label one key, so an option never changes meaning.
  IF EXISTS (SELECT 1 FROM public.mp_product_family_variations v WHERE v.family_key = f.family_key
      AND ((v.option_values->k->>'key' = vals->k->>'key' AND v.option_values->k->>'label' <> vals->k->>'label')
        OR (v.option_values->k->>'key' <> vals->k->>'key' AND lower(v.option_values->k->>'label') = lower(vals->k->>'label')))) THEN
   RAISE EXCEPTION '% "%" is already used with a different meaning in this family', a->>'label', vals->k->>'label';
  END IF;
  combo := combo || CASE WHEN combo = '' THEN '' ELSE '|' END || k || '=' || (vals->k->>'key');
 END LOOP;

 IF EXISTS (SELECT 1 FROM public.mp_product_family_variations
            WHERE family_key = f.family_key AND combination = combo AND retired_at IS NULL) THEN
  RAISE EXCEPTION 'This combination already exists in the family';
 END IF;
 -- One inventory pool backs one selling identity.
 SELECT s.pool_key INTO spec FROM public.mp_inventory_specs() s WHERE s.ecommerce_id = ec;
 SELECT v.ecommerce_id INTO other FROM public.mp_product_family_variations v
  JOIN public.mp_inventory_specs() s ON s.ecommerce_id = v.ecommerce_id
  WHERE v.retired_at IS NULL AND v.ecommerce_id <> ec AND s.pool_key = spec.pool_key LIMIT 1;
 IF other IS NOT NULL THEN
  RAISE EXCEPTION 'Mapping % already sells this inventory; each variation needs its own inventory specification', other;
 END IF;

 INSERT INTO public.mp_product_family_variations (ecommerce_id, family_key, option_values, combination, added_by)
 VALUES (ec, f.family_key, vals, combo, p_who)
 ON CONFLICT (ecommerce_id) DO UPDATE SET family_key = excluded.family_key, option_values = excluded.option_values,
  combination = excluded.combination, added_by = excluded.added_by, added_at = now(), retired_at = NULL;
 RETURN jsonb_build_object('ok', true, 'ecommerce_id', ec, 'family_key', f.family_key, 'combination', combo,
                           'values', vals);
END $$;

CREATE FUNCTION public.mp_product_family(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE
 act text := coalesce(p->>'action', 'list'); who text := btrim(coalesce(p->>'operator', ''));
 f public.mp_product_families%ROWTYPE; v public.mp_product_family_variations%ROWTYPE;
 attrs jsonb; new_key text; site text := coalesce(nullif(p->>'site_key', ''), 'danks.store');
BEGIN
 IF act = 'list' THEN
  RETURN jsonb_build_object('ok', true, 'families', coalesce((
   SELECT jsonb_agg(to_jsonb(x) ORDER BY x.title) FROM (
    SELECT pf.family_key, pf.title, pf.state, pf.revision, pf.catalog_visibility, pf.attributes,
           pf.short_description, pf.full_description, pf.site_key,
           coalesce((SELECT jsonb_agg(jsonb_build_object(
               'ecommerce_id', pv.ecommerce_id, 'values', pv.option_values, 'retired', pv.retired_at IS NOT NULL,
               'label', (SELECT string_agg(o.value->>'label', ' · ' ORDER BY o.key) FROM jsonb_each(pv.option_values) o),
               'sku', e.external_sku, 'name', e.name, 'woo_product_id', e.external_product_id,
               'woo_variation_id', e.external_variation_id, 'state', m.lifecycle_state,
               'available', (SELECT i.available_quantity FROM public.mp_commerce_inventory() i
                             WHERE i.ecommerce_id = pv.ecommerce_id)) ORDER BY pv.combination)
             FROM public.mp_product_family_variations pv
             JOIN public.ecommerce e ON e.nocopk = pv.ecommerce_id
             LEFT JOIN public.mp_catalog_mappings m ON m.ecommerce_id = pv.ecommerce_id
             WHERE pv.family_key = pf.family_key), '[]'::jsonb) AS variations
    FROM public.mp_product_families pf WHERE pf.site_key = site) x), '[]'::jsonb));
 END IF;
 IF who = '' THEN RAISE EXCEPTION 'An identified operator is required'; END IF;
 IF NOT public.mp_setting_has_permission(who, 'settings.write') THEN
  RAISE EXCEPTION 'Only an administrator can change product families. Ask an administrator for the settings.write permission.';
 END IF;
 PERFORM pg_advisory_xact_lock(520052);
 IF act = 'save' THEN
  new_key := public.mp_product_family_slug(coalesce(nullif(p->>'family_key', ''), p->>'title'));
  SELECT * INTO f FROM public.mp_product_families WHERE family_key = new_key FOR UPDATE;
  IF FOUND AND coalesce(p->>'expected_revision', '') <> f.revision::text THEN
   RAISE EXCEPTION 'The family changed since it was loaded; refresh and try again';
  END IF;
  attrs := public.mp_product_family_attributes(p->'attributes');
  IF f.family_key IS NOT NULL AND attrs IS DISTINCT FROM f.attributes
     AND EXISTS (SELECT 1 FROM public.mp_product_family_variations WHERE family_key = new_key) THEN
   RAISE EXCEPTION 'Attributes cannot change after variations were added';
  END IF;
  INSERT INTO public.mp_product_families (family_key, site_key, title, short_description, full_description,
    catalog_visibility, attributes, created_by, updated_by)
  VALUES (new_key, site, btrim(coalesce(p->>'title', '')), btrim(coalesce(p->>'short_description', '')),
    btrim(coalesce(p->>'full_description', '')), coalesce(nullif(p->>'catalog_visibility', ''), 'hidden'),
    attrs, who, who)
  ON CONFLICT (family_key) DO UPDATE SET title = excluded.title, short_description = excluded.short_description,
    full_description = excluded.full_description, catalog_visibility = excluded.catalog_visibility,
    attributes = excluded.attributes, state = 'draft', revision = public.mp_product_families.revision + 1,
    updated_by = who, updated_at = now(), approved_by = NULL, approved_at = NULL
  RETURNING * INTO f;
  RETURN jsonb_build_object('ok', true, 'family_key', f.family_key, 'state', f.state, 'revision', f.revision);
 END IF;
 IF act IN ('approve', 'retire') THEN
  SELECT * INTO f FROM public.mp_product_families WHERE family_key = p->>'family_key' FOR UPDATE;
  IF NOT FOUND OR coalesce(p->>'expected_revision', '') <> f.revision::text THEN
   RAISE EXCEPTION 'The family changed since it was loaded; refresh and try again';
  END IF;
  IF act = 'retire' AND EXISTS (SELECT 1 FROM public.mp_product_family_variations pv
      JOIN public.mp_catalog_mappings m USING (ecommerce_id)
      WHERE pv.family_key = f.family_key AND pv.retired_at IS NULL AND m.lifecycle_state = 'active') THEN
   RAISE EXCEPTION 'Disable the active variations before retiring the family';
  END IF;
  UPDATE public.mp_product_families SET state = CASE act WHEN 'approve' THEN 'approved' ELSE 'retired' END,
    approved_by = CASE act WHEN 'approve' THEN who ELSE approved_by END,
    approved_at = CASE act WHEN 'approve' THEN now() ELSE approved_at END,
    revision = revision + 1, updated_by = who, updated_at = now()
  WHERE family_key = f.family_key RETURNING * INTO f;
  RETURN jsonb_build_object('ok', true, 'family_key', f.family_key, 'state', f.state, 'revision', f.revision);
 END IF;
 IF act = 'add_variation' THEN RETURN public.mp_product_family_add(p, who); END IF;
 IF act = 'retire_variation' THEN
  SELECT * INTO v FROM public.mp_product_family_variations
   WHERE ecommerce_id = (p->>'ecommerce_id')::bigint AND retired_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'No live variation for this mapping'; END IF;
  IF EXISTS (SELECT 1 FROM public.mp_catalog_mappings WHERE ecommerce_id = v.ecommerce_id
             AND (lifecycle_state = 'active' OR disable_pending)) THEN
   RAISE EXCEPTION 'Disable the variation and wait for zero stock before retiring it';
  END IF;
  -- A variation with a storefront identity keeps it; one never created can be enrolled again.
  UPDATE public.mp_product_family_variations SET retired_at = now() WHERE ecommerce_id = v.ecommerce_id;
  RETURN jsonb_build_object('ok', true, 'ecommerce_id', v.ecommerce_id, 'retired', true);
 END IF;
 RAISE EXCEPTION 'Unsupported product family action';
END $$;

-- Every creation path (direct request and Publish & Activate) inserts here.
CREATE FUNCTION public.mp_product_family_request() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE v public.mp_product_family_variations%ROWTYPE; block jsonb;
BEGIN
 IF NEW.request_kind <> 'create_new_product' THEN RETURN NEW; END IF;
 SELECT * INTO v FROM public.mp_product_family_variations WHERE ecommerce_id = NEW.ecommerce_id AND retired_at IS NULL;
 IF NOT FOUND THEN RETURN NEW; END IF;
 block := public.mp_product_family_block(v.family_key);
 NEW.payload := NEW.payload || jsonb_build_object('product_type', 'variation',
   'catalog_visibility', block->>'catalog_visibility',
   'family', block || jsonb_build_object('values', (SELECT jsonb_object_agg(o.key, o.value->>'label')
                                                   FROM jsonb_each(v.option_values) o)));
 RETURN NEW;
END $$;
CREATE TRIGGER mp_product_family_request BEFORE INSERT ON public.mp_catalog_requests
 FOR EACH ROW EXECUTE FUNCTION public.mp_product_family_request();

-- Catalog visibility is stored once, on the Woo parent, so siblings cannot disagree about it.
CREATE FUNCTION public.mp_product_family_visibility() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE shared text;
BEGIN
 SELECT f.catalog_visibility INTO shared FROM public.mp_product_family_variations v
  JOIN public.mp_product_families f USING (family_key)
  WHERE v.ecommerce_id = NEW.ecommerce_id AND v.retired_at IS NULL;
 IF shared IS NULL THEN RETURN NEW; END IF;
 IF TG_TABLE_NAME = 'mp_catalog_visibility' THEN
  IF NEW.intended_visibility IS NOT NULL THEN NEW.intended_visibility := shared; END IF;
 ELSE NEW.visibility := shared; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER mp_product_family_visibility BEFORE INSERT OR UPDATE OF intended_visibility
 ON public.mp_catalog_visibility FOR EACH ROW EXECUTE FUNCTION public.mp_product_family_visibility();
CREATE TRIGGER mp_product_family_visibility BEFORE INSERT ON public.mp_catalog_publish_authorizations
 FOR EACH ROW EXECUTE FUNCTION public.mp_product_family_visibility();

-- Enrolled variations may now be published. Variations outside a family keep the earlier refusal.
ALTER TABLE public.mp_catalog_publication_requests
 DROP CONSTRAINT mp_catalog_publication_requests_check,
 ADD CONSTRAINT mp_catalog_publication_requests_check
  CHECK (request_kind <> 'publish_product' OR intended_visibility IS NOT NULL);

DO $$
DECLARE target record; definition text; updated text;
BEGIN
 FOR target IN SELECT * FROM (VALUES
   ('public.mp_catalog_readiness_098(bigint)',
    'IF has_remote AND nullif\(btrim\(coalesce\(e\.external_variation_id, ''''\)\), ''''\) IS NOT NULL THEN',
    'IF has_remote AND NOT public.mp_product_family_member(e.nocopk) AND nullif(btrim(coalesce(e.external_variation_id, '''')), '''') IS NOT NULL THEN'),
   ('public.mp_catalog_publish_view(bigint,jsonb)',
    'WHEN nullif\(btrim\(coalesce\(e\.external_variation_id, ''''\)\), ''''\) IS NOT NULL\s+THEN',
    'WHEN NOT public.mp_product_family_member(p_ec) AND nullif(btrim(coalesce(e.external_variation_id, '''')), '''') IS NOT NULL THEN')
  ) t(signature, pattern, replacement) LOOP
  SELECT pg_get_functiondef(target.signature::regprocedure) INTO definition;
  updated := regexp_replace(definition, target.pattern, target.replacement);
  IF updated = definition THEN
   RAISE EXCEPTION 'Unrecognized installed definition of %; review migration 115', target.signature;
  END IF;
  EXECUTE updated;
 END LOOP;
END $$;

REVOKE ALL ON public.mp_product_families, public.mp_product_family_variations FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mp_product_family(jsonb), public.mp_product_family_add(jsonb, text),
 public.mp_product_family_request(), public.mp_product_family_visibility(), public.mp_product_family_block(text),
 public.mp_product_family_member(bigint) FROM PUBLIC;
DO $$ BEGIN
 IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'mp_catalog_operator') THEN
  GRANT EXECUTE ON FUNCTION public.mp_product_family(jsonb) TO mp_catalog_operator;
 END IF;
END $$;
COMMIT;
