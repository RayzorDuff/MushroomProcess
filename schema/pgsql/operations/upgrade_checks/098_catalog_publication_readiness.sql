WITH installed AS (
    SELECT
        to_regclass('public.mp_catalog_publication_requests') AS publication_requests,
        to_regprocedure('public.mp_catalog_operator_097(jsonb)') AS operator_097,
        to_regprocedure('public.mp_catalog_worker_097(jsonb)') AS worker_097,
        to_regprocedure('public.mp_catalog_readiness_098(bigint)') AS readiness_098,
        to_regprocedure('public.mp_catalog_editorial_observation(bigint)') AS observation
)
SELECT CASE
    WHEN to_regprocedure('public.mp_catalog_operator(jsonb)') IS NULL
         OR to_regprocedure('public.mp_catalog_worker(jsonb)') IS NULL
         OR to_regprocedure('public.mp_catalog_operator_096(jsonb)') IS NULL THEN 'unknown'
    WHEN publication_requests IS NULL AND operator_097 IS NULL AND worker_097 IS NULL
         AND readiness_098 IS NULL AND observation IS NULL THEN 'pending'
    WHEN publication_requests IS NOT NULL AND operator_097 IS NOT NULL AND worker_097 IS NOT NULL
         AND readiness_098 IS NOT NULL AND observation IS NOT NULL
         -- 099 renames the 098 wrappers to *_098 behind new wrappers.
         AND pg_get_functiondef(coalesce(to_regprocedure('public.mp_catalog_operator_098(jsonb)'),
                                         'public.mp_catalog_operator(jsonb)'::regprocedure)) LIKE '%mp_catalog_operator_097%'
         AND pg_get_functiondef(coalesce(to_regprocedure('public.mp_catalog_worker_098(jsonb)'),
                                         'public.mp_catalog_worker(jsonb)'::regprocedure)) LIKE '%mp_catalog_worker_097%'
         THEN 'applied'
    ELSE 'unknown'
END
FROM installed;
