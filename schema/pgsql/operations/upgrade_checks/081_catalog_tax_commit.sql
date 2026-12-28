-- State of 081_catalog_tax_commit: applied, pending, or unknown (partial or divergent; investigate).
SELECT CASE
  WHEN to_regprocedure('public.mp_catalog_tax_projection(jsonb)') IS NOT NULL AND
    to_regclass('public.mp_catalog_tax_commits_pkey') IS NOT NULL AND
    to_regclass('public.mp_catalog_tax_commits') IS NOT NULL THEN 'applied'
  WHEN NOT (to_regprocedure('public.mp_catalog_tax_projection(jsonb)') IS NOT NULL) AND
    NOT (to_regclass('public.mp_catalog_tax_commits_pkey') IS NOT NULL) AND
    NOT (to_regclass('public.mp_catalog_tax_commits') IS NOT NULL) THEN 'pending'
  ELSE 'unknown' END;
