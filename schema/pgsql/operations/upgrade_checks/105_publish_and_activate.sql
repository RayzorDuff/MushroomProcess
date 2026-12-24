WITH installed AS (
    SELECT
        to_regclass('public.mp_catalog_publish_authorizations') AS authorizations,
        num_nonnulls(to_regclass('public.mp_catalog_tax_options'), to_regclass('public.mp_catalog_classifications'),
                     to_regclass('public.mp_catalog_classification_requests'),
                     to_regprocedure('public.mp_catalog_classification_worker(jsonb)'),
                     to_regprocedure('public.mp_catalog_editorial_equivalence()')) AS classification,
        to_regprocedure('public.mp_catalog_operator_099(jsonb)') AS operator_099,
        to_regprocedure('public.mp_catalog_worker_099(jsonb)') AS worker_099,
        to_regprocedure('public.mp_catalog_publish_plan(bigint,uuid,jsonb)') AS plan,
        to_regprocedure('public.mp_catalog_publish_advance(uuid,boolean)') AS advance
)
SELECT CASE
    WHEN to_regprocedure('public.mp_catalog_operator(jsonb)') IS NULL
         OR to_regprocedure('public.mp_catalog_worker(jsonb)') IS NULL
         OR to_regprocedure('public.mp_catalog_readiness_099(bigint)') IS NULL THEN 'unknown'
    WHEN authorizations IS NULL AND classification = 0 AND operator_099 IS NULL AND worker_099 IS NULL AND plan IS NULL AND advance IS NULL THEN 'pending'
    WHEN authorizations IS NOT NULL AND classification = 5 AND operator_099 IS NOT NULL AND worker_099 IS NOT NULL AND plan IS NOT NULL AND advance IS NOT NULL
         AND pg_get_functiondef(coalesce(to_regprocedure('public.mp_catalog_operator_105(jsonb)'),  -- renamed by 106
                                         'public.mp_catalog_operator(jsonb)'::regprocedure)) LIKE '%mp_catalog_operator_099%'
         AND pg_get_functiondef(coalesce(to_regprocedure('public.mp_catalog_worker_105(jsonb)'),
                                         'public.mp_catalog_worker(jsonb)'::regprocedure)) LIKE '%mp_catalog_worker_099%'
         THEN 'applied'
    ELSE 'unknown'
END
FROM installed;
