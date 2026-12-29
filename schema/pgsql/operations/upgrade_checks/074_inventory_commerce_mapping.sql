-- State of 074_inventory_commerce_mapping: applied, pending, or unknown (partial or divergent; investigate).
SELECT CASE
  WHEN to_regprocedure('public.mp_catalog_build_links(text,text,text,text,text,text,text,text)') IS NOT NULL AND
    to_regprocedure('public.mp_catalog_guard_ecommerce_delete()') IS NOT NULL AND
    to_regprocedure('public.mp_catalog_has_order_history(bigint)') IS NOT NULL AND
    to_regprocedure('public.mp_catalog_mapping_snapshot(bigint)') IS NOT NULL AND
    to_regprocedure('public.mp_catalog_open_order_count(bigint)') IS NOT NULL AND
    to_regprocedure('public.mp_catalog_operator(jsonb)') IS NOT NULL AND
    to_regprocedure('public.mp_catalog_revisions_immutable()') IS NOT NULL AND
    to_regprocedure('public.mp_catalog_spec_units(bigint,bigint,text,text,numeric,text[],text)') IS NOT NULL AND
    to_regprocedure('public.mp_catalog_worker(jsonb)') IS NOT NULL AND
    to_regclass('public.ix_mp_catalog_requests_status') IS NOT NULL AND
    to_regclass('public.ix_mp_catalog_revisions_ec') IS NOT NULL AND
    to_regclass('public.mp_catalog_channel_config_pkey') IS NOT NULL AND
    to_regclass('public.mp_catalog_mapping_revisions_pkey') IS NOT NULL AND
    to_regclass('public.mp_catalog_mappings_pkey') IS NOT NULL AND
    to_regclass('public.mp_catalog_requests_idempotency_key_key') IS NOT NULL AND
    to_regclass('public.mp_catalog_requests_pkey') IS NOT NULL AND
    to_regclass('public.uq_mp_catalog_mappings_source_key') IS NOT NULL AND
    to_regclass('public.mp_catalog_channel_config') IS NOT NULL AND
    to_regclass('public.mp_catalog_mapping_revisions') IS NOT NULL AND
    to_regclass('public.mp_catalog_mappings') IS NOT NULL AND
    to_regclass('public.mp_catalog_requests') IS NOT NULL AND
    EXISTS(SELECT FROM pg_trigger WHERE tgrelid=to_regclass('public.ecommerce') AND tgname='trg_mp_catalog_guard_ecommerce_delete' AND NOT tgisinternal) THEN 'applied'
  WHEN NOT (to_regprocedure('public.mp_catalog_build_links(text,text,text,text,text,text,text,text)') IS NOT NULL) AND
    NOT (to_regprocedure('public.mp_catalog_guard_ecommerce_delete()') IS NOT NULL) AND
    NOT (to_regprocedure('public.mp_catalog_has_order_history(bigint)') IS NOT NULL) AND
    NOT (to_regprocedure('public.mp_catalog_mapping_snapshot(bigint)') IS NOT NULL) AND
    NOT (to_regprocedure('public.mp_catalog_open_order_count(bigint)') IS NOT NULL) AND
    NOT (to_regprocedure('public.mp_catalog_operator(jsonb)') IS NOT NULL) AND
    NOT (to_regprocedure('public.mp_catalog_revisions_immutable()') IS NOT NULL) AND
    NOT (to_regprocedure('public.mp_catalog_spec_units(bigint,bigint,text,text,numeric,text[],text)') IS NOT NULL) AND
    NOT (to_regprocedure('public.mp_catalog_worker(jsonb)') IS NOT NULL) AND
    NOT (to_regclass('public.ix_mp_catalog_requests_status') IS NOT NULL) AND
    NOT (to_regclass('public.ix_mp_catalog_revisions_ec') IS NOT NULL) AND
    NOT (to_regclass('public.mp_catalog_channel_config_pkey') IS NOT NULL) AND
    NOT (to_regclass('public.mp_catalog_mapping_revisions_pkey') IS NOT NULL) AND
    NOT (to_regclass('public.mp_catalog_mappings_pkey') IS NOT NULL) AND
    NOT (to_regclass('public.mp_catalog_requests_idempotency_key_key') IS NOT NULL) AND
    NOT (to_regclass('public.mp_catalog_requests_pkey') IS NOT NULL) AND
    NOT (to_regclass('public.uq_mp_catalog_mappings_source_key') IS NOT NULL) AND
    NOT (to_regclass('public.mp_catalog_channel_config') IS NOT NULL) AND
    NOT (to_regclass('public.mp_catalog_mapping_revisions') IS NOT NULL) AND
    NOT (to_regclass('public.mp_catalog_mappings') IS NOT NULL) AND
    NOT (to_regclass('public.mp_catalog_requests') IS NOT NULL) AND
    NOT (EXISTS(SELECT FROM pg_trigger WHERE tgrelid=to_regclass('public.ecommerce') AND tgname='trg_mp_catalog_guard_ecommerce_delete' AND NOT tgisinternal)) THEN 'pending'
  ELSE 'unknown' END;
