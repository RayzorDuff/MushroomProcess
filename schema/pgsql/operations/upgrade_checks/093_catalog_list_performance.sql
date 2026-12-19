WITH installed AS (
    SELECT
        to_regprocedure(
            'public.mp_catalog_operator(jsonb)'
        ) AS catalog_oid,
        to_regprocedure(
            'public.mp_inventory_ecwid_order_units()'
        ) AS history_oid
),
definitions AS (
    SELECT
        i.*,
        c.proconfig AS catalog_config,
        h.proconfig AS history_config,
        pg_get_functiondef(h.oid) AS history_definition
    FROM installed i
    LEFT JOIN pg_proc c ON c.oid=i.catalog_oid
    LEFT JOIN pg_proc h ON h.oid=i.history_oid
)
SELECT CASE
    WHEN catalog_oid IS NULL OR history_oid IS NULL
        THEN 'unknown'
    WHEN 'jit=off' = ANY(catalog_config)
        AND 'jit=off' = ANY(history_config)
        AND history_definition LIKE '%cached_specs%'
        AND history_definition LIKE '%cached_dispatches%'
        THEN 'applied'
    WHEN history_definition LIKE '%INTO shipped_count%'
        AND history_definition LIKE '%mp_inventory_specs()%'
        AND history_definition NOT LIKE '%cached_dispatches%'
        THEN 'pending'
    ELSE 'unknown'
END
FROM definitions;
