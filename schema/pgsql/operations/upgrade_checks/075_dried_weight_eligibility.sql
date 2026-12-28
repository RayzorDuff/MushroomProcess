-- State of 075_dried_weight_eligibility: applied, pending, or unknown (partial or divergent; investigate).
SELECT CASE
  WHEN coalesce((SELECT md5(prosrc) FROM pg_proc WHERE oid=to_regprocedure('public.mp_inventory_units()')) IN ('6fe2d7b2c948a7b26b4b97aa71af4f51'), false) THEN 'applied'
  WHEN coalesce((SELECT md5(prosrc) FROM pg_proc WHERE oid=to_regprocedure('public.mp_inventory_units()')) IN ('051bf6550db21aa279348d2c027ce8a7'), false) THEN 'pending'
  ELSE 'unknown' END;
