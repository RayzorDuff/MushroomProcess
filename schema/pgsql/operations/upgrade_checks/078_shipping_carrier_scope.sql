-- State of 078_shipping_carrier_scope: applied, pending, or unknown (partial or divergent; investigate).
SELECT CASE
  WHEN EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_carrier_config') AND attname='production_scope_expires_at' AND NOT attisdropped) AND
    to_regprocedure('public.mp_shipping_carrier_scope(jsonb)') IS NOT NULL AND
    to_regprocedure('public.mp_shipping_worker_scoped_impl(jsonb)') IS NOT NULL THEN 'applied'
  WHEN NOT (EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_carrier_config') AND attname='production_scope_expires_at' AND NOT attisdropped)) AND
    NOT (to_regprocedure('public.mp_shipping_carrier_scope(jsonb)') IS NOT NULL) AND
    NOT (to_regprocedure('public.mp_shipping_worker_scoped_impl(jsonb)') IS NOT NULL) THEN 'pending'
  ELSE 'unknown' END;
