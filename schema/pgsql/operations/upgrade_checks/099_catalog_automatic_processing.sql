WITH installed AS (
    SELECT
        to_regclass('public.mp_catalog_automation_status') AS automation_status,
        to_regclass('public.mp_catalog_metadata_requests') AS metadata_requests,
        to_regprocedure('public.mp_catalog_operator_098(jsonb)') AS operator_098,
        to_regprocedure('public.mp_catalog_worker_098(jsonb)') AS worker_098,
        to_regprocedure('public.mp_catalog_readiness_099(bigint)') AS readiness_099,
        EXISTS (SELECT 1 FROM information_schema.columns
                WHERE table_schema = 'public' AND table_name = 'mp_catalog_visibility_requests'
                  AND column_name = 'reconcile_attempts') AS visibility_reconcile
)
SELECT CASE
    WHEN to_regprocedure('public.mp_catalog_operator(jsonb)') IS NULL
         OR to_regprocedure('public.mp_catalog_worker(jsonb)') IS NULL
         OR to_regprocedure('public.mp_catalog_readiness_098(bigint)') IS NULL THEN 'unknown'
    WHEN automation_status IS NULL AND metadata_requests IS NULL AND operator_098 IS NULL AND worker_098 IS NULL
         AND readiness_099 IS NULL AND NOT visibility_reconcile THEN 'pending'
    WHEN automation_status IS NOT NULL AND metadata_requests IS NOT NULL AND operator_098 IS NOT NULL
         AND worker_098 IS NOT NULL AND readiness_099 IS NOT NULL AND visibility_reconcile
         -- 105 renames the 099 wrappers to *_099 behind new wrappers.
         AND pg_get_functiondef(coalesce(to_regprocedure('public.mp_catalog_operator_099(jsonb)'),
                                         'public.mp_catalog_operator(jsonb)'::regprocedure)) LIKE '%mp_catalog_operator_098%'
         AND pg_get_functiondef(coalesce(to_regprocedure('public.mp_catalog_worker_099(jsonb)'),
                                         'public.mp_catalog_worker(jsonb)'::regprocedure)) LIKE '%mp_catalog_worker_098%'
         THEN 'applied'
    ELSE 'unknown'
END
FROM installed;
