-- Read-only verification of restricted catalog operator and worker roles (#145).
\set ON_ERROR_STOP on
BEGIN READ ONLY;
\ir 074_catalog_verify_roles.inc
ROLLBACK;
