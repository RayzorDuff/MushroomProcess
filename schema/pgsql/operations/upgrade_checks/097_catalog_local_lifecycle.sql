WITH installed AS (
    SELECT
        to_regclass('public.mp_catalog_erp_item_group_snapshots') AS snapshots,
        to_regprocedure('public.mp_catalog_operator_096(jsonb)') AS operator_096,
        to_regprocedure('public.mp_catalog_worker_096(jsonb)') AS worker_096,
        to_regprocedure('public.mp_catalog_local_only_evidence(bigint)') AS evidence,
        to_regprocedure('public.mp_catalog_item_groups(text,text,bigint)') AS item_groups,
        to_regprocedure('public.mp_catalog_readiness_097(bigint)') AS readiness_097
)
SELECT CASE
    WHEN to_regprocedure('public.mp_catalog_operator(jsonb)') IS NULL
         OR to_regprocedure('public.mp_catalog_worker(jsonb)') IS NULL
         OR to_regprocedure('public.mp_catalog_operator_074(jsonb)') IS NULL THEN 'unknown'
    WHEN snapshots IS NULL AND operator_096 IS NULL AND worker_096 IS NULL AND evidence IS NULL
         AND item_groups IS NULL AND readiness_097 IS NULL THEN 'pending'
    WHEN snapshots IS NOT NULL AND operator_096 IS NOT NULL AND worker_096 IS NOT NULL AND evidence IS NOT NULL
         AND item_groups IS NOT NULL AND readiness_097 IS NOT NULL
         -- 098 renames the 097 wrappers to *_097 behind new wrappers.
         AND pg_get_functiondef(coalesce(to_regprocedure('public.mp_catalog_operator_097(jsonb)'),
                                         'public.mp_catalog_operator(jsonb)'::regprocedure)) LIKE '%mp_catalog_operator_096%'
         AND pg_get_functiondef(coalesce(to_regprocedure('public.mp_catalog_worker_097(jsonb)'),
                                         'public.mp_catalog_worker(jsonb)'::regprocedure)) LIKE '%mp_catalog_worker_096%'
         THEN 'applied'
    ELSE 'unknown'
END
FROM installed;
