-- Supply the reviewed RootedOps commerce worker role with psql -v worker_role=...
\set ON_ERROR_STOP on
\if :{?worker_role}
\else
 SELECT 1/0 AS supply_worker_role;
\endif
SELECT format('GRANT EXECUTE ON FUNCTION public.mp_commerce_confirm_zero_balance(jsonb) TO %I',
              :'worker_role') \gexec
