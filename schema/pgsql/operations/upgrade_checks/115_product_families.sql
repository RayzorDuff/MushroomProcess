-- Return exactly one state for the installed migration.
WITH installed AS (
    SELECT num_nonnulls(to_regclass('public.mp_product_families'),
                        to_regclass('public.mp_product_family_variations'),
                        to_regprocedure('public.mp_product_family(jsonb)'),
                        to_regprocedure('public.mp_product_family_member(bigint)'),
                        to_regprocedure('public.mp_product_family_block(text)')) AS parts,
           (SELECT count(*) FROM pg_trigger WHERE tgenabled = 'O'
              AND tgname IN ('mp_product_family_request', 'mp_product_family_visibility')) AS guards
)
SELECT CASE
    WHEN to_regclass('public.mp_catalog_publication_requests') IS NULL THEN 'unknown'
    WHEN parts = 0 AND guards = 0 THEN 'pending'
    WHEN parts = 5 AND guards = 3 THEN 'applied'
    ELSE 'unknown'
END
FROM installed;
