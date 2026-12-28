-- State of 086_production_carrier_pickup: applied, pending, or unknown (partial or divergent; investigate).
SELECT CASE
  WHEN EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_pickup_facilities') AND attname='environment' AND NOT attisdropped) AND
    EXISTS(SELECT FROM pg_constraint WHERE conrelid=to_regclass('public.mp_carrier_pickups') AND conname='mp_carrier_pickups_environment_chk') AND
    EXISTS(SELECT FROM pg_constraint WHERE conrelid=to_regclass('public.mp_pickup_facilities') AND conname='mp_pickup_facilities_environment_check') THEN 'applied'
  WHEN NOT (EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_pickup_facilities') AND attname='environment' AND NOT attisdropped)) AND
    NOT (EXISTS(SELECT FROM pg_constraint WHERE conrelid=to_regclass('public.mp_carrier_pickups') AND conname='mp_carrier_pickups_environment_chk')) AND
    NOT (EXISTS(SELECT FROM pg_constraint WHERE conrelid=to_regclass('public.mp_pickup_facilities') AND conname='mp_pickup_facilities_environment_check')) THEN 'pending'
  ELSE 'unknown' END;
