-- Scoped rollback for 115_product_families.sql (#151). Roll back 116 first if installed.
-- Refuses once any variation has a storefront identity or publication history: the storefront then holds
-- variable products this migration's records describe. Retire and disable variations instead.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL lock_timeout = '10s';
SELECT pg_advisory_xact_lock(520052);
DO $$
DECLARE target record; definition text; updated text;
BEGIN
 IF EXISTS (SELECT 1 FROM public.mp_product_family_variations v JOIN public.ecommerce e ON e.nocopk = v.ecommerce_id
            WHERE coalesce(e.external_product_id, '') <> '')
    OR EXISTS (SELECT 1 FROM public.mp_catalog_publication_requests WHERE target_variation_id IS NOT NULL) THEN
  RAISE EXCEPTION 'Refusing to roll back 115: storefront variations or their publication history exist';
 END IF;
 FOR target IN SELECT * FROM (VALUES
   ('public.mp_catalog_readiness_098(bigint)', 'NOT public\.mp_product_family_member\(e\.nocopk\) AND '),
   ('public.mp_catalog_publish_view(bigint,jsonb)', 'NOT public\.mp_product_family_member\(p_ec\) AND ')
  ) t(signature, pattern) LOOP
  SELECT pg_get_functiondef(target.signature::regprocedure) INTO definition;
  updated := regexp_replace(definition, target.pattern, '');
  IF updated = definition THEN RAISE EXCEPTION 'Unrecognized definition of %', target.signature; END IF;
  EXECUTE updated;
 END LOOP;
END $$;
ALTER TABLE public.mp_catalog_publication_requests
 DROP CONSTRAINT mp_catalog_publication_requests_check,
 ADD CONSTRAINT mp_catalog_publication_requests_check
  CHECK (request_kind <> 'publish_product' OR (intended_visibility IS NOT NULL AND target_variation_id IS NULL));
DROP TRIGGER mp_product_family_request ON public.mp_catalog_requests;
DROP TRIGGER mp_product_family_visibility ON public.mp_catalog_visibility;
DROP TRIGGER mp_product_family_visibility ON public.mp_catalog_publish_authorizations;
DROP FUNCTION public.mp_product_family(jsonb), public.mp_product_family_add(jsonb, text),
 public.mp_product_family_request(), public.mp_product_family_visibility(), public.mp_product_family_block(text),
 public.mp_product_family_member(bigint), public.mp_product_family_attributes(jsonb), public.mp_product_family_slug(text);
DROP TABLE public.mp_product_family_variations, public.mp_product_families;
COMMIT;
