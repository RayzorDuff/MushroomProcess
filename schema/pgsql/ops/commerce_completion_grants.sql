-- Let the RootedOps notifications login check and record order completion (migration 103).
-- Apply as the migration owner: psql -v ON_ERROR_STOP=1 -v notifications_role=<login> -f this_file
\set ON_ERROR_STOP on
\if :{?notifications_role}
\else
 SELECT 1/0 AS supply_notifications_role;
\endif
BEGIN;
SELECT format('GRANT EXECUTE ON FUNCTION public.mp_commerce_completion_evidence(text, text),
 public.mp_commerce_record_completion(jsonb), public.mp_commerce_completion_status(text, text) TO %I', :'notifications_role') \gexec
COMMIT;
