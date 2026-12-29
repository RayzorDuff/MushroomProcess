-- State of 077_preserve_disabled_order_holds: applied, pending, or unknown (partial or divergent; investigate).
SELECT CASE
  WHEN coalesce((SELECT md5(prosrc) FROM pg_proc WHERE oid=to_regprocedure('public.mp_commerce_ingest(jsonb)')) IN ('e494d14948d67f74bbd7b325ea62e59c'), false) THEN 'applied'
  WHEN coalesce((SELECT md5(prosrc) FROM pg_proc WHERE oid=to_regprocedure('public.mp_commerce_ingest(jsonb)')) IN ('fa8b8f752f73bba52b9f066166aa0f25'), false) THEN 'pending'
  ELSE 'unknown' END;
