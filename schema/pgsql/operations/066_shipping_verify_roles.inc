DO $$
DECLARE
    shipping_role pg_roles%ROWTYPE;
    expected record;
    endpoint record;
    function_oid regprocedure;
BEGIN
    FOR expected IN SELECT * FROM (VALUES
        ('mp_shipping_operator', ARRAY['list', 'action']),
        ('mp_shipping_print', ARRAY['print']),
        ('mp_shipping_worker', ARRAY['worker'])
    ) AS roles(name, endpoints) LOOP
        SELECT * INTO STRICT shipping_role FROM pg_roles WHERE rolname = expected.name;
        IF shipping_role.rolsuper OR shipping_role.rolcreatedb OR shipping_role.rolcreaterole
            OR shipping_role.rolreplication OR shipping_role.rolbypassrls
            OR (expected.name = 'mp_shipping_worker' AND shipping_role.rolcanlogin)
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
