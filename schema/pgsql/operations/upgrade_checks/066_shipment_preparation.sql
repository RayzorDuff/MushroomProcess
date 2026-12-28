-- State of 066_shipment_preparation: applied, pending, or unknown (partial or divergent; investigate).
SELECT CASE
  WHEN to_regprocedure('public.mp_shipping_action(jsonb)') IS NOT NULL AND
    to_regprocedure('public.mp_shipping_guard_queue_retry()') IS NOT NULL AND
    to_regprocedure('public.mp_shipping_list(jsonb)') IS NOT NULL AND
    to_regprocedure('public.mp_shipping_print(jsonb)') IS NOT NULL AND
    to_regprocedure('public.mp_shipping_worker(jsonb)') IS NOT NULL AND
    to_regclass('public.mp_shipping_audit_pkey') IS NOT NULL AND
    to_regclass('public.mp_shipping_box_units_pkey') IS NOT NULL AND
    to_regclass('public.mp_shipping_boxes_carrier_tracking_key') IS NOT NULL AND
    to_regclass('public.mp_shipping_boxes_pkey') IS NOT NULL AND
    to_regclass('public.mp_shipping_boxes_provider_site_key_reference_key') IS NOT NULL AND
    to_regclass('public.mp_shipping_cost_events_pkey') IS NOT NULL AND
    to_regclass('public.mp_shipping_print_jobs_pkey') IS NOT NULL AND
    to_regclass('public.mp_shipping_audit') IS NOT NULL AND
    to_regclass('public.mp_shipping_box_units') IS NOT NULL AND
    to_regclass('public.mp_shipping_boxes') IS NOT NULL AND
    to_regclass('public.mp_shipping_cost_events') IS NOT NULL AND
    to_regclass('public.mp_shipping_print_jobs') IS NOT NULL AND
    EXISTS(SELECT FROM pg_trigger WHERE tgrelid=to_regclass('public.print_queue') AND tgname='mp_shipping_queue_retry' AND NOT tgisinternal) THEN 'applied'
  WHEN NOT (to_regprocedure('public.mp_shipping_action(jsonb)') IS NOT NULL) AND
    NOT (to_regprocedure('public.mp_shipping_guard_queue_retry()') IS NOT NULL) AND
    NOT (to_regprocedure('public.mp_shipping_list(jsonb)') IS NOT NULL) AND
    NOT (to_regprocedure('public.mp_shipping_print(jsonb)') IS NOT NULL) AND
    NOT (to_regprocedure('public.mp_shipping_worker(jsonb)') IS NOT NULL) AND
    NOT (to_regclass('public.mp_shipping_audit_pkey') IS NOT NULL) AND
    NOT (to_regclass('public.mp_shipping_box_units_pkey') IS NOT NULL) AND
    NOT (to_regclass('public.mp_shipping_boxes_carrier_tracking_key') IS NOT NULL) AND
    NOT (to_regclass('public.mp_shipping_boxes_pkey') IS NOT NULL) AND
    NOT (to_regclass('public.mp_shipping_boxes_provider_site_key_reference_key') IS NOT NULL) AND
    NOT (to_regclass('public.mp_shipping_cost_events_pkey') IS NOT NULL) AND
    NOT (to_regclass('public.mp_shipping_print_jobs_pkey') IS NOT NULL) AND
    NOT (to_regclass('public.mp_shipping_audit') IS NOT NULL) AND
    NOT (to_regclass('public.mp_shipping_box_units') IS NOT NULL) AND
    NOT (to_regclass('public.mp_shipping_boxes') IS NOT NULL) AND
    NOT (to_regclass('public.mp_shipping_cost_events') IS NOT NULL) AND
    NOT (to_regclass('public.mp_shipping_print_jobs') IS NOT NULL) AND
    NOT (EXISTS(SELECT FROM pg_trigger WHERE tgrelid=to_regclass('public.print_queue') AND tgname='mp_shipping_queue_retry' AND NOT tgisinternal)) THEN 'pending'
  ELSE 'unknown' END;
