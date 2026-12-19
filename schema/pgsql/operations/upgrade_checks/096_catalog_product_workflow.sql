WITH installed AS (
    SELECT
        to_regclass('public.mp_catalog_mappings') AS mappings,
        to_regclass('public.mp_catalog_draft_requests') AS draft_requests,
        to_regprocedure('public.mp_catalog_operator_074(jsonb)') AS operator_074,
        to_regprocedure('public.mp_catalog_worker_074(jsonb)') AS worker_074,
        to_regprocedure('public.mp_catalog_readiness(bigint)') AS readiness,
        to_regprocedure('public.mp_catalog_list_096(jsonb)') AS list_096,
        EXISTS (
            SELECT 1 FROM pg_attribute
            WHERE attrelid = to_regclass('public.mp_catalog_mappings')
              AND attname = 'abandoned_at' AND NOT attisdropped
        ) AS abandon_column,
        EXISTS (
            SELECT 1 FROM pg_attribute
            WHERE attrelid = to_regclass('public.mp_catalog_requests')
              AND attname = 'reconcile_only' AND NOT attisdropped
        ) AS reconcile_column
)
SELECT CASE
    WHEN mappings IS NULL OR to_regprocedure('public.mp_catalog_operator(jsonb)') IS NULL
         OR to_regprocedure('public.mp_catalog_worker(jsonb)') IS NULL THEN 'unknown'
    WHEN draft_requests IS NULL AND operator_074 IS NULL AND worker_074 IS NULL
         AND readiness IS NULL AND list_096 IS NULL AND NOT abandon_column AND NOT reconcile_column
         THEN 'pending'
    WHEN draft_requests IS NOT NULL AND operator_074 IS NOT NULL AND worker_074 IS NOT NULL
         AND readiness IS NOT NULL AND list_096 IS NOT NULL AND abandon_column AND reconcile_column
         -- 097 renames the 096 wrappers to *_096 behind new wrappers.
         AND pg_get_functiondef(coalesce(to_regprocedure('public.mp_catalog_operator_096(jsonb)'),
                                         'public.mp_catalog_operator(jsonb)'::regprocedure)) LIKE '%mp_catalog_operator_074%'
         AND pg_get_functiondef(coalesce(to_regprocedure('public.mp_catalog_worker_096(jsonb)'),
                                         'public.mp_catalog_worker(jsonb)'::regprocedure)) LIKE '%mp_catalog_worker_074%'
         AND pg_get_functiondef('public.mp_catalog_spec_units(bigint,bigint,text,text,numeric,text[],text)'::regprocedure)
             LIKE '%products_only_specification%'
         THEN 'applied'
    ELSE 'unknown'
END
FROM installed;
