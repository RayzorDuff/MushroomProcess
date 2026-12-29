-- State of 083_catalog_tax_revocation: applied, pending, or unknown (partial or divergent; investigate).
SELECT CASE
  WHEN to_regclass('public.mp_catalog_tax_revocations_pkey') IS NOT NULL AND
    to_regclass('public.mp_catalog_tax_revocations') IS NOT NULL THEN 'applied'
  WHEN NOT (to_regclass('public.mp_catalog_tax_revocations_pkey') IS NOT NULL) AND
    NOT (to_regclass('public.mp_catalog_tax_revocations') IS NOT NULL) THEN 'pending'
  ELSE 'unknown' END;
