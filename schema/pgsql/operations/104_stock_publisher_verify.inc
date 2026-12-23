-- Effective permissions of the stock publisher, including those that arrive through PUBLIC or a role membership.
DO $$
DECLARE r pg_roles%ROWTYPE; extra text;
BEGIN
 SELECT * INTO r FROM pg_roles WHERE rolname = 'mp_stock_publisher';
 IF NOT FOUND THEN RAISE EXCEPTION 'mp_stock_publisher does not exist'; END IF;
 IF NOT r.rolcanlogin OR r.rolsuper OR r.rolcreatedb OR r.rolcreaterole OR r.rolreplication OR r.rolbypassrls THEN
  RAISE EXCEPTION 'Unexpected attributes of mp_stock_publisher';
 END IF;
 IF EXISTS (SELECT FROM pg_auth_members WHERE member = r.oid OR roleid = r.oid) THEN
  RAISE EXCEPTION 'mp_stock_publisher must not belong to another role or have members';
 END IF;
 IF NOT has_schema_privilege(r.oid, 'public', 'USAGE') OR NOT has_function_privilege(r.oid, 'public.mp_stock_publisher(jsonb)', 'EXECUTE') THEN
  RAISE EXCEPTION 'mp_stock_publisher cannot use its interface';
 END IF;
 IF has_database_privilege(r.oid, current_database(), 'CREATE') THEN
  RAISE EXCEPTION 'mp_stock_publisher can create schemas';
 END IF;
 SELECT string_agg(nspname, ', ') INTO extra FROM pg_namespace
  WHERE nspname !~ '^pg_' AND nspname <> 'information_schema' AND has_schema_privilege(r.oid, oid, 'CREATE');
 IF extra IS NOT NULL THEN RAISE EXCEPTION 'mp_stock_publisher can create objects in: %', extra; END IF;
 SELECT string_agg(p.oid::regprocedure::text, ', ') INTO extra FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE p.prosecdef AND n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'
    AND p.prorettype NOT IN ('trigger'::regtype, 'event_trigger'::regtype)
    AND has_schema_privilege(r.oid, n.oid, 'USAGE') AND has_function_privilege(r.oid, p.oid, 'EXECUTE')
    AND p.oid <> 'public.mp_stock_publisher(jsonb)'::regprocedure;
 IF extra IS NOT NULL THEN RAISE EXCEPTION 'mp_stock_publisher can execute other privileged functions: %', extra; END IF;
 SELECT string_agg(c.oid::regclass::text, ', ') INTO extra FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname !~ '^pg_' AND n.nspname <> 'information_schema' AND has_schema_privilege(r.oid, n.oid, 'USAGE')
    AND CASE WHEN c.relkind IN ('r', 'p', 'v', 'm', 'f') THEN
          has_table_privilege(r.oid, c.oid, 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER')
          OR has_any_column_privilege(r.oid, c.oid, 'SELECT, INSERT, UPDATE, REFERENCES')
         WHEN c.relkind = 'S' THEN has_sequence_privilege(r.oid, c.oid, 'USAGE, SELECT, UPDATE') ELSE false END;
 IF extra IS NOT NULL THEN RAISE EXCEPTION 'mp_stock_publisher has direct access to: %', left(extra, 400); END IF;
END $$;
