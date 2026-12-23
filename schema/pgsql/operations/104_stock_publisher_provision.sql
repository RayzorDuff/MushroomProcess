-- Create or reconcile the dedicated stock publisher login (#145). Run as the migration owner after migration 104.
-- Sets no password: RootedOps scripts/provision_stock_publisher.py stores and applies the credential. Repeatable.
\set ON_ERROR_STOP on
BEGIN;
DO $$
DECLARE s text;
BEGIN
 IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'mp_stock_publisher') THEN
  CREATE ROLE mp_stock_publisher;
 END IF;
 IF EXISTS (SELECT FROM pg_shdepend d JOIN pg_roles r ON r.oid = d.refobjid
            WHERE r.rolname = 'mp_stock_publisher' AND d.refclassid = 'pg_authid'::regclass AND d.deptype = 'o') THEN
  RAISE EXCEPTION 'mp_stock_publisher owns database objects; review them before provisioning';
 END IF;
 ALTER ROLE mp_stock_publisher LOGIN NOINHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS CONNECTION LIMIT 10;
 EXECUTE format('GRANT CONNECT ON DATABASE %I TO mp_stock_publisher', current_database());
 -- Remove anything granted to it earlier, then grant exactly one function.
 FOR s IN SELECT nspname FROM pg_namespace WHERE nspname !~ '^pg_' AND nspname <> 'information_schema' LOOP
  EXECUTE format('REVOKE ALL ON SCHEMA %1$I FROM mp_stock_publisher; REVOKE ALL ON ALL TABLES IN SCHEMA %1$I FROM mp_stock_publisher;
   REVOKE ALL ON ALL SEQUENCES IN SCHEMA %1$I FROM mp_stock_publisher; REVOKE ALL ON ALL ROUTINES IN SCHEMA %1$I FROM mp_stock_publisher', s);
 END LOOP;
END $$;
GRANT USAGE ON SCHEMA public TO mp_stock_publisher;
GRANT EXECUTE ON FUNCTION public.mp_stock_publisher(jsonb) TO mp_stock_publisher;
\ir 104_stock_publisher_verify.inc
COMMIT;
SELECT 'stock publisher identity verified';
