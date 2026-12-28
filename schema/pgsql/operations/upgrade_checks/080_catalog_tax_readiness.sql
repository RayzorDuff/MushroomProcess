-- State of 080_catalog_tax_readiness: applied, pending, or unknown (partial or divergent; investigate).
SELECT CASE
  WHEN EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_catalog_channel_config') AND attname='tax_policy_digest' AND NOT attisdropped) AND
    EXISTS(SELECT FROM pg_constraint WHERE conrelid=to_regclass('public.mp_catalog_channel_config') AND conname='mp_catalog_channel_config_tax_policy_digest_check') AND
    to_regprocedure('public.mp_catalog_invalidate_tax_readback()') IS NOT NULL AND
    to_regprocedure('public.mp_catalog_tax_activation_guard()') IS NOT NULL AND
    to_regprocedure('public.mp_catalog_tax_status(bigint)') IS NOT NULL AND
    to_regprocedure('public.mp_catalog_tax_worker(jsonb)') IS NOT NULL AND
    to_regclass('public.mp_catalog_tax_readbacks_pkey') IS NOT NULL AND
    to_regclass('public.mp_catalog_tax_readbacks') IS NOT NULL AND
    EXISTS(SELECT FROM pg_trigger WHERE tgrelid=to_regclass('public.ecommerce') AND tgname='mp_catalog_invalidate_tax_readback' AND NOT tgisinternal) AND
    EXISTS(SELECT FROM pg_trigger WHERE tgrelid=to_regclass('public.mp_catalog_mappings') AND tgname='mp_catalog_tax_activation_guard' AND NOT tgisinternal) THEN 'applied'
  WHEN NOT (EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_catalog_channel_config') AND attname='tax_policy_digest' AND NOT attisdropped)) AND
    NOT (EXISTS(SELECT FROM pg_constraint WHERE conrelid=to_regclass('public.mp_catalog_channel_config') AND conname='mp_catalog_channel_config_tax_policy_digest_check')) AND
    NOT (to_regprocedure('public.mp_catalog_invalidate_tax_readback()') IS NOT NULL) AND
    NOT (to_regprocedure('public.mp_catalog_tax_activation_guard()') IS NOT NULL) AND
    NOT (to_regprocedure('public.mp_catalog_tax_status(bigint)') IS NOT NULL) AND
    NOT (to_regprocedure('public.mp_catalog_tax_worker(jsonb)') IS NOT NULL) AND
    NOT (to_regclass('public.mp_catalog_tax_readbacks_pkey') IS NOT NULL) AND
    NOT (to_regclass('public.mp_catalog_tax_readbacks') IS NOT NULL) AND
    NOT (EXISTS(SELECT FROM pg_trigger WHERE tgrelid=to_regclass('public.ecommerce') AND tgname='mp_catalog_invalidate_tax_readback' AND NOT tgisinternal)) AND
    NOT (EXISTS(SELECT FROM pg_trigger WHERE tgrelid=to_regclass('public.mp_catalog_mappings') AND tgname='mp_catalog_tax_activation_guard' AND NOT tgisinternal)) THEN 'pending'
  ELSE 'unknown' END;
