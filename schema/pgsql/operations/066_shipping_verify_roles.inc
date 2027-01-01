DO $$
DECLARE
    shipping_role pg_roles%ROWTYPE;
    expected record;
    endpoint record;
    function_oid regprocedure;
    worker_login_profile text := coalesce(nullif(current_setting('mp.shipping_worker_login_profile', true), ''), 'nologin');
BEGIN
    IF worker_login_profile NOT IN ('nologin', 'reviewed_direct_login') THEN
        RAISE EXCEPTION 'Unsupported shipping worker login profile: %', worker_login_profile;
    END IF;
    FOR expected IN SELECT * FROM (VALUES
        ('mp_shipping_operator', ARRAY['list', 'action']),
        ('mp_shipping_print', ARRAY['print']),
        ('mp_shipping_worker', ARRAY['worker'])
    ) AS roles(name, endpoints) LOOP
        SELECT * INTO STRICT shipping_role FROM pg_roles WHERE rolname = expected.name;
        IF shipping_role.rolsuper OR shipping_role.rolcreatedb OR shipping_role.rolcreaterole
            OR shipping_role.rolreplication OR shipping_role.rolbypassrls
            OR (expected.name = 'mp_shipping_worker' AND (
                (worker_login_profile = 'nologin' AND shipping_role.rolcanlogin)
                OR (worker_login_profile = 'reviewed_direct_login' AND (NOT shipping_role.rolcanlogin OR shipping_role.rolinherit))
            ))
            OR EXISTS (SELECT FROM pg_auth_members WHERE member = shipping_role.oid OR roleid = shipping_role.oid)
        THEN
            RAISE EXCEPTION 'Unexpected role attributes or membership for %', expected.name;
        END IF;
        FOR endpoint IN SELECT unnest(ARRAY['list', 'action', 'print', 'worker']) AS name LOOP
            function_oid := format('public.mp_shipping_%s(jsonb)', endpoint.name)::regprocedure;
            IF has_function_privilege(shipping_role.oid, function_oid, 'EXECUTE')
                IS DISTINCT FROM (endpoint.name = ANY(expected.endpoints))
            THEN
                RAISE EXCEPTION 'Unexpected execute privilege for % on %', expected.name, function_oid;
            END IF;
        END LOOP;
        IF has_schema_privilege(shipping_role.oid, 'public', 'CREATE') OR EXISTS (
            SELECT FROM pg_proc p
            WHERE p.prosecdef AND p.prorettype NOT IN ('trigger'::regtype, 'event_trigger'::regtype)
              AND has_schema_privilege(shipping_role.oid, p.pronamespace, 'USAGE')
              AND has_function_privilege(shipping_role.oid, p.oid, 'EXECUTE')
              AND NOT (
                  p.pronamespace = 'public'::regnamespace
                  AND (
                      (p.proname = ANY(ARRAY(SELECT 'mp_shipping_' || name FROM unnest(expected.endpoints) AS name))
                       AND p.oid = to_regprocedure(format('public.%I(jsonb)', p.proname)))
                      OR (expected.name = 'mp_shipping_operator'
                          AND p.oid IN (
                              to_regprocedure('public.mp_pickup_operator(jsonb)'),
                              to_regprocedure('public.mp_shipping_correct_manual(jsonb)'),
                              to_regprocedure('public.mp_shipping_carton(jsonb)'),
                              to_regprocedure('public.mp_packing_slip(jsonb)'),
                              to_regprocedure('public.mp_delivery_photo(jsonb)'),
                              to_regprocedure('public.mp_commerce_completion_status(text,text)'),
                              to_regprocedure('public.mp_commerce_cash_state(text,text)'),
                              to_regprocedure('public.mp_commerce_operator_state(text,text)'),
                              to_regprocedure('public.mp_commerce_collect_cash(jsonb)'),
                              to_regprocedure('public.mp_commerce_cash_resume(jsonb)')
                          ))
                      OR (expected.name = 'mp_shipping_print'
                          AND p.oid IN (
                              to_regprocedure('public.mp_packing_slip_print(jsonb)'),
                              to_regprocedure('public.mp_packing_slip_worker(jsonb)')
                          ))
                      OR (expected.name = 'mp_shipping_worker'
                          AND p.oid IN (
                              to_regprocedure('public.mp_pickup_worker(jsonb)'),
                              to_regprocedure('public.mp_shipping_tracking_worker(jsonb)')
                          ))
                  )
              )
        ) THEN
            RAISE EXCEPTION 'Unexpected schema creation or privileged routine access for %', expected.name;
        END IF;
        IF EXISTS (
            SELECT FROM pg_class
            WHERE relnamespace = 'public'::regnamespace
              AND CASE
                  WHEN relkind IN ('r', 'p', 'v', 'm', 'f') THEN
                      has_table_privilege(shipping_role.oid, oid, 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER')
                      OR has_any_column_privilege(shipping_role.oid, oid, 'SELECT, INSERT, UPDATE, REFERENCES')
                  WHEN relkind = 'S' THEN
                      has_sequence_privilege(shipping_role.oid, oid, 'USAGE, SELECT, UPDATE')
                  ELSE false
              END
        ) THEN
            RAISE EXCEPTION 'Unexpected direct relation privilege for %', expected.name;
        END IF;
    END LOOP;
END $$;
