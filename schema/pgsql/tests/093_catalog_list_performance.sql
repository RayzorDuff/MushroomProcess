\set ON_ERROR_STOP on

BEGIN;

SET LOCAL jit = on;
SET LOCAL statement_timeout = '60s';

DO $$
DECLARE
    result jsonb;
    include_zero boolean;
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM pg_proc
        WHERE oid = to_regprocedure(
            'public.mp_catalog_operator(jsonb)'
        )
        AND 'jit=off' = ANY(proconfig)
    ) THEN
        RAISE EXCEPTION
            'Catalog operator JIT configuration missing';
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_proc
        WHERE oid = to_regprocedure(
            'public.mp_inventory_ecwid_order_units()'
        )
        AND 'jit=off' = ANY(proconfig)
        AND pg_get_functiondef(oid) LIKE '%cached_specs%'
        AND pg_get_functiondef(oid) LIKE '%cached_dispatches%'
    ) THEN
        RAISE EXCEPTION
            'Historical inventory optimization missing';
    END IF;

    FOREACH include_zero IN ARRAY ARRAY[false, true]
    LOOP
        result := public.mp_catalog_operator(
            jsonb_build_object(
                'action', 'list',
                'include_zero_stock', include_zero
            )
        );

        IF jsonb_typeof(result) IS DISTINCT FROM 'object'
        THEN
            RAISE EXCEPTION 'Invalid catalog response';
        END IF;

        IF jsonb_typeof(result->'mappings')
            IS DISTINCT FROM 'array'
        THEN
            RAISE EXCEPTION 'Invalid catalog mappings';
        END IF;

        IF current_setting('jit') <> 'on' THEN
            RAISE EXCEPTION
                'Catalog operator changed session JIT';
        END IF;
    END LOOP;

    RAISE NOTICE '093 catalog regression passed';
END;
$$;

ROLLBACK;
