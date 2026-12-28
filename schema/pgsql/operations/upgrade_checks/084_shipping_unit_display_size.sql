-- State of 084_shipping_unit_display_size: applied, pending, or unknown (partial or divergent; investigate).
SELECT CASE
  WHEN coalesce((SELECT md5(prosrc) FROM pg_proc WHERE oid=to_regprocedure('public.mp_shipping_unit_display(mp_commerce_inventory_assignments)')) IN ('9216703ed5941ddd2dc29872472ac6ab'), false) THEN 'applied'
  WHEN coalesce((SELECT md5(prosrc) FROM pg_proc WHERE oid=to_regprocedure('public.mp_shipping_unit_display(mp_commerce_inventory_assignments)')) IN ('de4ed80957a15a38c2995367062a6913'), false) THEN 'pending'
  ELSE 'unknown' END;
