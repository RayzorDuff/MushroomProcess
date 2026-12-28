-- State of 068_shipment_operations: applied, pending, or unknown (partial or divergent; investigate).
SELECT CASE
  WHEN EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_print_jobs') AND attname='artifact_id' AND NOT attisdropped) AND
    EXISTS(SELECT FROM pg_constraint WHERE conrelid=to_regclass('public.mp_shipping_print_jobs') AND conname='mp_shipping_print_jobs_artifact_id_box_id_fkey') AND
    to_regprocedure('public.mp_shipping_carrier_enabled()') IS NOT NULL AND
    to_regprocedure('public.mp_shipping_internal_action(uuid,jsonb)') IS NOT NULL AND
    to_regprocedure('public.mp_shipping_internal_pdf(mp_shipping_boxes,text)') IS NOT NULL AND
    to_regprocedure('public.mp_shipping_unit_display(mp_commerce_inventory_assignments)') IS NOT NULL AND
    to_regprocedure('public.mp_shipping_validate_package(text,jsonb)') IS NOT NULL AND
    to_regclass('public.mp_shipping_carrier_config_pkey') IS NOT NULL AND
    to_regclass('public.mp_shipping_internal_labels_box_id_kind_box_version_key') IS NOT NULL AND
    to_regclass('public.mp_shipping_internal_labels_id_box_id_key') IS NOT NULL AND
    to_regclass('public.mp_shipping_internal_labels_pkey') IS NOT NULL AND
    to_regclass('public.mp_shipping_carrier_config') IS NOT NULL AND
    to_regclass('public.mp_shipping_internal_labels') IS NOT NULL THEN 'applied'
  WHEN NOT (EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_print_jobs') AND attname='artifact_id' AND NOT attisdropped)) AND
    NOT (EXISTS(SELECT FROM pg_constraint WHERE conrelid=to_regclass('public.mp_shipping_print_jobs') AND conname='mp_shipping_print_jobs_artifact_id_box_id_fkey')) AND
    NOT (to_regprocedure('public.mp_shipping_carrier_enabled()') IS NOT NULL) AND
    NOT (to_regprocedure('public.mp_shipping_internal_action(uuid,jsonb)') IS NOT NULL) AND
    NOT (to_regprocedure('public.mp_shipping_internal_pdf(mp_shipping_boxes,text)') IS NOT NULL) AND
    NOT (to_regprocedure('public.mp_shipping_unit_display(mp_commerce_inventory_assignments)') IS NOT NULL) AND
    NOT (to_regprocedure('public.mp_shipping_validate_package(text,jsonb)') IS NOT NULL) AND
    NOT (to_regclass('public.mp_shipping_carrier_config_pkey') IS NOT NULL) AND
    NOT (to_regclass('public.mp_shipping_internal_labels_box_id_kind_box_version_key') IS NOT NULL) AND
    NOT (to_regclass('public.mp_shipping_internal_labels_id_box_id_key') IS NOT NULL) AND
    NOT (to_regclass('public.mp_shipping_internal_labels_pkey') IS NOT NULL) AND
    NOT (to_regclass('public.mp_shipping_carrier_config') IS NOT NULL) AND
    NOT (to_regclass('public.mp_shipping_internal_labels') IS NOT NULL) THEN 'pending'
  ELSE 'unknown' END;
