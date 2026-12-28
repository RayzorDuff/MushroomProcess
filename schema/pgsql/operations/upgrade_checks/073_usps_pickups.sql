-- State of 073_usps_pickups: applied, pending, or unknown (partial or divergent; investigate).
SELECT CASE
  WHEN to_regprocedure('public.mp_pickup_box_eligible(mp_shipping_boxes)') IS NOT NULL AND
    to_regprocedure('public.mp_pickup_guard_box()') IS NOT NULL AND
    to_regprocedure('public.mp_pickup_operator(jsonb)') IS NOT NULL AND
    to_regprocedure('public.mp_pickup_worker(jsonb)') IS NOT NULL AND
    to_regclass('public.mp_carrier_pickup_audit_pkey') IS NOT NULL AND
    to_regclass('public.mp_carrier_pickup_boxes_pkey') IS NOT NULL AND
    to_regclass('public.mp_carrier_pickup_one_active_box') IS NOT NULL AND
    to_regclass('public.mp_carrier_pickups_confirmation_key') IS NOT NULL AND
    to_regclass('public.mp_carrier_pickups_pkey') IS NOT NULL AND
    to_regclass('public.mp_pickup_facilities_pkey') IS NOT NULL AND
    to_regclass('public.mp_carrier_pickup_audit') IS NOT NULL AND
    to_regclass('public.mp_carrier_pickup_boxes') IS NOT NULL AND
    to_regclass('public.mp_carrier_pickups') IS NOT NULL AND
    to_regclass('public.mp_pickup_facilities') IS NOT NULL AND
    EXISTS(SELECT FROM pg_trigger WHERE tgrelid=to_regclass('public.mp_shipping_boxes') AND tgname='mp_pickup_guard_box' AND NOT tgisinternal) THEN 'applied'
  WHEN NOT (to_regprocedure('public.mp_pickup_box_eligible(mp_shipping_boxes)') IS NOT NULL) AND
    NOT (to_regprocedure('public.mp_pickup_guard_box()') IS NOT NULL) AND
    NOT (to_regprocedure('public.mp_pickup_operator(jsonb)') IS NOT NULL) AND
    NOT (to_regprocedure('public.mp_pickup_worker(jsonb)') IS NOT NULL) AND
    NOT (to_regclass('public.mp_carrier_pickup_audit_pkey') IS NOT NULL) AND
    NOT (to_regclass('public.mp_carrier_pickup_boxes_pkey') IS NOT NULL) AND
    NOT (to_regclass('public.mp_carrier_pickup_one_active_box') IS NOT NULL) AND
    NOT (to_regclass('public.mp_carrier_pickups_confirmation_key') IS NOT NULL) AND
    NOT (to_regclass('public.mp_carrier_pickups_pkey') IS NOT NULL) AND
    NOT (to_regclass('public.mp_pickup_facilities_pkey') IS NOT NULL) AND
    NOT (to_regclass('public.mp_carrier_pickup_audit') IS NOT NULL) AND
    NOT (to_regclass('public.mp_carrier_pickup_boxes') IS NOT NULL) AND
    NOT (to_regclass('public.mp_carrier_pickups') IS NOT NULL) AND
    NOT (to_regclass('public.mp_pickup_facilities') IS NOT NULL) AND
    NOT (EXISTS(SELECT FROM pg_trigger WHERE tgrelid=to_regclass('public.mp_shipping_boxes') AND tgname='mp_pickup_guard_box' AND NOT tgisinternal)) THEN 'pending'
  ELSE 'unknown' END;
