\set ON_ERROR_STOP on
BEGIN READ ONLY;

DO $$
DECLARE
    object_name text;
    signature regprocedure;
    expected record;
BEGIN
    FOR expected IN SELECT * FROM (VALUES
        ('mp_shipping_boxes', 2, 1, 3),
        ('mp_shipping_box_units', 0, 2, 0),
        ('mp_shipping_audit', 0, 1, 0),
        ('mp_shipping_print_jobs', 0, 2, 0),
        ('mp_shipping_cost_events', 0, 1, 2)
    ) AS tables(name, unique_count, foreign_count, check_count) LOOP
        IF NOT EXISTS (
            SELECT FROM pg_class
            WHERE oid = to_regclass('public.' || expected.name) AND relkind = 'r'
        ) THEN
            RAISE EXCEPTION 'Missing migration 066 table %', expected.name;
        END IF;
        IF NOT EXISTS (
            SELECT FROM pg_constraint
            WHERE conrelid = to_regclass('public.' || expected.name) AND convalidated
            HAVING count(*) FILTER (WHERE contype = 'p') = 1
              AND count(*) FILTER (WHERE contype = 'u') >= expected.unique_count
              AND count(*) FILTER (WHERE contype = 'f') >= expected.foreign_count
              AND count(*) FILTER (WHERE contype = 'c') >= expected.check_count
        ) THEN
            RAISE EXCEPTION 'Missing validated migration 066 constraints on %', expected.name;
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
    IF EXISTS (
        SELECT FROM public.mp_shipping_boxes
        WHERE provider = 'synthetic' OR site_key IN ('synthetic-shipping', 'print-acceptance', 'synthetic-066-concurrency')
    ) OR EXISTS (
        SELECT FROM public.print_queue q
        WHERE q.source_kind = 'shipping' AND NOT EXISTS (
            SELECT FROM public.mp_shipping_print_jobs j WHERE j.queue_id = q.nocopk
        )
    ) OR EXISTS (
        SELECT FROM public.mp_shipping_print_jobs j JOIN public.print_queue q ON q.nocopk = j.queue_id
        WHERE q.source_kind IS DISTINCT FROM 'shipping'
    ) THEN
        RAISE EXCEPTION 'Unexpected synthetic boxes or unmatched shipping queue records';
    END IF;
END $$;

SELECT (SELECT count(*) FROM public.mp_shipping_boxes) AS shipping_boxes,
       (SELECT count(*) FROM public.mp_shipping_print_jobs) AS print_attempts,
       (SELECT count(*) FROM public.mp_shipping_cost_events) AS shipping_cost_events;

ROLLBACK;
