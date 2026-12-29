-- State of 085_production_shipping_policy: applied, pending, or unknown (partial or divergent; investigate).
SELECT CASE
  WHEN EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_carrier_config') AND attname='allowed_site_key' AND NOT attisdropped) AND
    EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_carrier_config') AND attname='max_box_postage_cents' AND NOT attisdropped) AND
    EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_carrier_config') AND attname='max_daily_postage_cents' AND NOT attisdropped) AND
    EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_carrier_config') AND attname='pause_reason' AND NOT attisdropped) AND
    EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_carrier_config') AND attname='paused' AND NOT attisdropped) AND
    EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_carrier_config') AND attname='policy_updated_at' AND NOT attisdropped) AND
    EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_carrier_config') AND attname='policy_updated_by' AND NOT attisdropped) AND
    EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_carrier_config') AND attname='production_policy_mode' AND NOT attisdropped) AND
    EXISTS(SELECT FROM pg_constraint WHERE conrelid=to_regclass('public.mp_shipping_carrier_config') AND conname='mp_shipping_carrier_config_max_box_postage_cents_check') AND
    EXISTS(SELECT FROM pg_constraint WHERE conrelid=to_regclass('public.mp_shipping_carrier_config') AND conname='mp_shipping_carrier_config_max_daily_postage_cents_check') AND
    EXISTS(SELECT FROM pg_constraint WHERE conrelid=to_regclass('public.mp_shipping_carrier_config') AND conname='mp_shipping_carrier_config_policy_chk') AND
    EXISTS(SELECT FROM pg_constraint WHERE conrelid=to_regclass('public.mp_shipping_carrier_config') AND conname='mp_shipping_carrier_config_production_policy_mode_check') AND
    to_regprocedure('public.mp_shipping_box_policy_allowed(mp_shipping_boxes,mp_shipping_carrier_config)') IS NOT NULL AND
    to_regprocedure('public.mp_shipping_carrier_policy(jsonb)') IS NOT NULL AND
    to_regprocedure('public.mp_shipping_daily_production_spend_cents()') IS NOT NULL AND
    to_regclass('public.mp_shipping_carrier_policy_audit_pkey') IS NOT NULL AND
    to_regclass('public.mp_shipping_carrier_policy_audit') IS NOT NULL THEN 'applied'
  WHEN NOT (EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_carrier_config') AND attname='allowed_site_key' AND NOT attisdropped)) AND
    NOT (EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_carrier_config') AND attname='max_box_postage_cents' AND NOT attisdropped)) AND
    NOT (EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_carrier_config') AND attname='max_daily_postage_cents' AND NOT attisdropped)) AND
    NOT (EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_carrier_config') AND attname='pause_reason' AND NOT attisdropped)) AND
    NOT (EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_carrier_config') AND attname='paused' AND NOT attisdropped)) AND
    NOT (EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_carrier_config') AND attname='policy_updated_at' AND NOT attisdropped)) AND
    NOT (EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_carrier_config') AND attname='policy_updated_by' AND NOT attisdropped)) AND
    NOT (EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_carrier_config') AND attname='production_policy_mode' AND NOT attisdropped)) AND
    NOT (EXISTS(SELECT FROM pg_constraint WHERE conrelid=to_regclass('public.mp_shipping_carrier_config') AND conname='mp_shipping_carrier_config_max_box_postage_cents_check')) AND
    NOT (EXISTS(SELECT FROM pg_constraint WHERE conrelid=to_regclass('public.mp_shipping_carrier_config') AND conname='mp_shipping_carrier_config_max_daily_postage_cents_check')) AND
    NOT (EXISTS(SELECT FROM pg_constraint WHERE conrelid=to_regclass('public.mp_shipping_carrier_config') AND conname='mp_shipping_carrier_config_policy_chk')) AND
    NOT (EXISTS(SELECT FROM pg_constraint WHERE conrelid=to_regclass('public.mp_shipping_carrier_config') AND conname='mp_shipping_carrier_config_production_policy_mode_check')) AND
    NOT (to_regprocedure('public.mp_shipping_box_policy_allowed(mp_shipping_boxes,mp_shipping_carrier_config)') IS NOT NULL) AND
    NOT (to_regprocedure('public.mp_shipping_carrier_policy(jsonb)') IS NOT NULL) AND
    NOT (to_regprocedure('public.mp_shipping_daily_production_spend_cents()') IS NOT NULL) AND
    NOT (to_regclass('public.mp_shipping_carrier_policy_audit_pkey') IS NOT NULL) AND
    NOT (to_regclass('public.mp_shipping_carrier_policy_audit') IS NOT NULL) THEN 'pending'
  ELSE 'unknown' END;
