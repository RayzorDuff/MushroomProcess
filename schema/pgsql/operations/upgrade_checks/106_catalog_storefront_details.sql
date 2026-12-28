WITH installed AS (
    SELECT num_nonnulls(to_regclass('public.mp_catalog_storefront_categories'),
                        to_regprocedure('public.mp_catalog_operator_105(jsonb)'),
                        to_regprocedure('public.mp_catalog_worker_105(jsonb)')) AS parts
)
SELECT CASE
    WHEN to_regprocedure('public.mp_catalog_operator(jsonb)') IS NULL
         OR to_regprocedure('public.mp_catalog_worker(jsonb)') IS NULL
         OR to_regprocedure('public.mp_catalog_publish_advance(uuid,boolean)') IS NULL THEN 'unknown'
    WHEN parts = 0 THEN 'pending'
    WHEN parts = 3
         AND pg_get_functiondef(coalesce(to_regprocedure('public.mp_catalog_operator_106(jsonb)'),  -- renamed by 117
                                         'public.mp_catalog_operator(jsonb)'::regprocedure)) LIKE '%mp_catalog_operator_105%'
         AND pg_get_functiondef('public.mp_catalog_worker(jsonb)'::regprocedure) LIKE '%mp_catalog_worker_105%'
         AND pg_get_functiondef('public.mp_catalog_publish_advance(uuid,boolean)'::regprocedure) LIKE '%woo_categories%'
         THEN 'applied'
    ELSE 'unknown'
END
FROM installed;
