-- The restricted catalog login the Appsmith catalog datasource uses. Cluster-wide, so created once.
\set ON_ERROR_STOP on
SELECT format('CREATE ROLE mp_e2e_catalog LOGIN PASSWORD %L', :'password')
 WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'mp_e2e_catalog') \gexec
ALTER ROLE mp_e2e_catalog PASSWORD :'password';
GRANT mp_catalog_operator TO mp_e2e_catalog;
