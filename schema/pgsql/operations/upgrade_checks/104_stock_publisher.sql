-- Return exactly one state for the installed migration.
SELECT CASE
    WHEN to_regprocedure('public.mp_catalog_visibility_worker(jsonb)') IS NULL THEN 'unknown'
    WHEN to_regprocedure('public.mp_stock_publisher(jsonb)') IS NULL THEN 'pending'
    WHEN (SELECT prosecdef FROM pg_proc WHERE oid = to_regprocedure('public.mp_stock_publisher(jsonb)')) THEN 'applied'
    ELSE 'unknown'
END;
