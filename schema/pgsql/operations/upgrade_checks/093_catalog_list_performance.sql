SELECT CASE
    WHEN NOT EXISTS (
        SELECT 1
        FROM pg_proc
        WHERE oid = to_regprocedure(
            'public.mp_catalog_operator(jsonb)'
        )
    ) THEN 'unknown'
    WHEN EXISTS (
        SELECT 1
        FROM pg_proc
        WHERE oid = to_regprocedure(
            'public.mp_catalog_operator(jsonb)'
        )
        AND 'jit=off' = ANY(proconfig)
    ) THEN 'applied'
    ELSE 'pending'
END;
