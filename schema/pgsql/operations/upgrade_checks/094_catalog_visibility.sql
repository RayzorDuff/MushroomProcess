WITH installed AS (
    SELECT
        to_regclass('public.mp_catalog_mappings') AS mappings,
        to_regclass('public.mp_catalog_visibility') AS visibility,
        to_regclass('public.mp_catalog_visibility_requests') AS requests,
        to_regprocedure('public.mp_catalog_visibility(jsonb)') AS operator_fn,
        to_regprocedure('public.mp_catalog_visibility_worker(jsonb)') AS worker_fn,
        to_regprocedure('public.mp_catalog_visibility_state(bigint)') AS state_fn,
        EXISTS (
            SELECT 1 FROM pg_trigger
            WHERE tgname = 'mp_catalog_visibility_activation_guard'
              AND tgrelid = to_regclass('public.mp_catalog_mappings')
        ) AS activation_guard,
        EXISTS (
            SELECT 1 FROM pg_trigger
            WHERE tgname = 'mp_catalog_visibility_creation_payload'
              AND tgrelid = to_regclass('public.mp_catalog_requests')
        ) AS creation_trigger
)
SELECT CASE
    WHEN mappings IS NULL THEN 'unknown'
    WHEN visibility IS NULL AND requests IS NULL AND operator_fn IS NULL
        AND worker_fn IS NULL AND state_fn IS NULL
        AND NOT activation_guard AND NOT creation_trigger
        THEN 'pending'
    WHEN visibility IS NOT NULL AND requests IS NOT NULL AND operator_fn IS NOT NULL
        AND worker_fn IS NOT NULL AND state_fn IS NOT NULL
        AND activation_guard AND creation_trigger
        THEN 'applied'
    ELSE 'unknown'
END
FROM installed;
