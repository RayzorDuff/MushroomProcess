-- Read-only check of the stock publisher's effective permissions.
\set ON_ERROR_STOP on
BEGIN READ ONLY;
\ir 104_stock_publisher_verify.inc
ROLLBACK;
SELECT 'stock publisher identity verified';
