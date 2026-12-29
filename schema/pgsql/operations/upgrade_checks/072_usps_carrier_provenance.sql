-- State of 072_usps_carrier_provenance: applied, pending, or unknown (partial or divergent; investigate).
SELECT CASE
  WHEN EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_boxes') AND attname='carrier_environment' AND NOT attisdropped) AND
    EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_boxes') AND attname='carrier_receipt' AND NOT attisdropped) AND
    EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_boxes') AND attname='quote_claim_id' AND NOT attisdropped) AND
    EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_carrier_config') AND attname='environment' AND NOT attisdropped) AND
    EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_carrier_config') AND attname='heartbeat_at' AND NOT attisdropped) AND
    EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_carrier_config') AND attname='production_box_id' AND NOT attisdropped) AND
    EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_cost_events') AND attname='carrier_environment' AND NOT attisdropped) AND
    EXISTS(SELECT FROM pg_constraint WHERE conrelid=to_regclass('public.mp_shipping_boxes') AND conname='mp_shipping_boxes_carrier_environment_check') AND
    EXISTS(SELECT FROM pg_constraint WHERE conrelid=to_regclass('public.mp_shipping_carrier_config') AND conname='mp_shipping_carrier_config_environment_check') AND
    EXISTS(SELECT FROM pg_constraint WHERE conrelid=to_regclass('public.mp_shipping_carrier_config') AND conname='mp_shipping_carrier_config_production_box_id_fkey') AND
    EXISTS(SELECT FROM pg_constraint WHERE conrelid=to_regclass('public.mp_shipping_cost_events') AND conname='mp_shipping_cost_events_carrier_environment_check') AND
    to_regprocedure('public.mp_shipping_cost_provenance()') IS NOT NULL AND
    to_regprocedure('public.mp_shipping_guard_carrier_box()') IS NOT NULL AND
    to_regclass('public.mp_shipping_actual_cost_events') IS NOT NULL AND
    EXISTS(SELECT FROM pg_trigger WHERE tgrelid=to_regclass('public.mp_shipping_boxes') AND tgname='mp_shipping_guard_carrier_box' AND NOT tgisinternal) AND
    EXISTS(SELECT FROM pg_trigger WHERE tgrelid=to_regclass('public.mp_shipping_cost_events') AND tgname='mp_shipping_cost_provenance' AND NOT tgisinternal) THEN 'applied'
  WHEN NOT (EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_boxes') AND attname='carrier_environment' AND NOT attisdropped)) AND
    NOT (EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_boxes') AND attname='carrier_receipt' AND NOT attisdropped)) AND
    NOT (EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_boxes') AND attname='quote_claim_id' AND NOT attisdropped)) AND
    NOT (EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_carrier_config') AND attname='environment' AND NOT attisdropped)) AND
    NOT (EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_carrier_config') AND attname='heartbeat_at' AND NOT attisdropped)) AND
    NOT (EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_carrier_config') AND attname='production_box_id' AND NOT attisdropped)) AND
    NOT (EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_cost_events') AND attname='carrier_environment' AND NOT attisdropped)) AND
    NOT (EXISTS(SELECT FROM pg_constraint WHERE conrelid=to_regclass('public.mp_shipping_boxes') AND conname='mp_shipping_boxes_carrier_environment_check')) AND
    NOT (EXISTS(SELECT FROM pg_constraint WHERE conrelid=to_regclass('public.mp_shipping_carrier_config') AND conname='mp_shipping_carrier_config_environment_check')) AND
    NOT (EXISTS(SELECT FROM pg_constraint WHERE conrelid=to_regclass('public.mp_shipping_carrier_config') AND conname='mp_shipping_carrier_config_production_box_id_fkey')) AND
    NOT (EXISTS(SELECT FROM pg_constraint WHERE conrelid=to_regclass('public.mp_shipping_cost_events') AND conname='mp_shipping_cost_events_carrier_environment_check')) AND
    NOT (to_regprocedure('public.mp_shipping_cost_provenance()') IS NOT NULL) AND
    NOT (to_regprocedure('public.mp_shipping_guard_carrier_box()') IS NOT NULL) AND
    NOT (to_regclass('public.mp_shipping_actual_cost_events') IS NOT NULL) AND
    NOT (EXISTS(SELECT FROM pg_trigger WHERE tgrelid=to_regclass('public.mp_shipping_boxes') AND tgname='mp_shipping_guard_carrier_box' AND NOT tgisinternal)) AND
    NOT (EXISTS(SELECT FROM pg_trigger WHERE tgrelid=to_regclass('public.mp_shipping_cost_events') AND tgname='mp_shipping_cost_provenance' AND NOT tgisinternal)) THEN 'pending'
  ELSE 'unknown' END;
