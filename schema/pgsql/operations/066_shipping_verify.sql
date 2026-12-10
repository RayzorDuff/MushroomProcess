\set ON_ERROR_STOP on
BEGIN READ ONLY;

DO $$
DECLARE
    object_name text;
    signature regprocedure;
BEGIN
    FOREACH object_name IN ARRAY ARRAY[
        'mp_shipping_boxes', 'mp_shipping_box_units', 'mp_shipping_audit',
        'mp_shipping_print_jobs', 'mp_shipping_cost_events'
    ] LOOP
        IF to_regclass('public.' || object_name) IS NULL THEN
            RAISE EXCEPTION 'Missing migration 066 table %', object_name;
        END IF;
    END LOOP;

    FOREACH object_name IN ARRAY ARRAY['list', 'action', 'worker', 'print'] LOOP
        signature := to_regprocedure('public.mp_shipping_' || object_name || '(jsonb)');
        IF signature IS NULL OR NOT EXISTS (
            SELECT FROM pg_proc
            WHERE oid = signature AND prosecdef AND prorettype = 'jsonb'::regtype
              AND EXISTS (
                  SELECT FROM unnest(proconfig) AS setting
                  WHERE replace(setting, ' ', '') = 'search_path=pg_catalog,pg_temp'
              )
        ) THEN
            RAISE EXCEPTION 'Missing or unexpected migration 066 function %', object_name;
        END IF;
        IF has_function_privilege('public', signature, 'EXECUTE') THEN
            RAISE EXCEPTION 'PUBLIC may execute %', signature;
        END IF;
    END LOOP;

    IF NOT EXISTS (
        SELECT FROM pg_trigger
        WHERE tgrelid = 'public.print_queue'::regclass
          AND tgname = 'mp_shipping_queue_retry'
          AND tgfoid = 'public.mp_shipping_guard_queue_retry()'::regprocedure
          AND tgenabled IN ('O', 'A')
          AND NOT tgisinternal
    ) THEN
        RAISE EXCEPTION 'Shipping queue retry guard is missing or disabled';
    END IF;

    IF (SELECT count(*) FROM public.locations
        WHERE active AND regexp_replace(lower(name), '[^a-z0-9]', '', 'g') = 'shipped') <> 1 THEN
        RAISE EXCEPTION 'One active Shipped location required';
    END IF;
END $$;

ROLLBACK;
