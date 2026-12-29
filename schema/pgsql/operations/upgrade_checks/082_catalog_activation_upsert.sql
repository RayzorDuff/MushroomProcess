-- State of 082_catalog_activation_upsert: applied, pending, or unknown (partial or divergent; investigate).
SELECT CASE
  WHEN EXISTS(SELECT FROM pg_trigger WHERE tgrelid=to_regclass('public.mp_catalog_mappings') AND tgname='mp_catalog_tax_active_insert_guard' AND NOT tgisinternal) THEN 'applied'
  WHEN NOT (EXISTS(SELECT FROM pg_trigger WHERE tgrelid=to_regclass('public.mp_catalog_mappings') AND tgname='mp_catalog_tax_active_insert_guard' AND NOT tgisinternal)) THEN 'pending'
  ELSE 'unknown' END;
