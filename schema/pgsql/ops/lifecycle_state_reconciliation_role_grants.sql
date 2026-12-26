-- Grant least-privilege lifecycle state reconciliation API access to a
-- dedicated non-owner PostgreSQL role without granting direct table writes (#208).
-- Apply as the database/migration owner:
--   psql -v ON_ERROR_STOP=1 -v app_role=<role> -f schema/pgsql/ops/lifecycle_state_reconciliation_role_grants.sql
\set ON_ERROR_STOP on
\if :{?app_role}
\else
  SELECT 1/0 AS supply_app_role;
\endif

BEGIN;
SELECT format('GRANT USAGE ON SCHEMA public TO %I', :'app_role') \gexec
SELECT format(
  'REVOKE ALL ON TABLE public.mp_reconciliation_location_state_policies, public.mp_reconciliation_location_state_policy_history, public.mp_lot_lifecycle_state_corrections FROM %I',
  :'app_role'
) \gexec
SELECT format(
  'REVOKE ALL ON FUNCTION public.mp_reconciliation_location_state_seed_defaults(text) FROM %I',
  :'app_role'
) \gexec
SELECT format(
  'GRANT SELECT ON TABLE public.v_reporting_lot_timestamp_provenance TO %I',
  :'app_role'
) \gexec
SELECT format(
  'GRANT EXECUTE ON FUNCTION public.mp_lifecycle_correction_is_authorized(text,text,boolean), public.mp_reconciliation_location_state_get(bigint), public.mp_reconciliation_location_state_list(boolean,boolean), public.mp_reconciliation_location_state_set(bigint,text,boolean,text,text,bigint,text), public.mp_reconciliation_location_state_delete(bigint,text,text,bigint), public.mp_reconciliation_location_state_history(bigint,integer), public.mp_reconciliation_location_state_admin_action(jsonb), public.mp_lot_evaluate_state_discrepancy(bigint,text,bigint), public.mp_lot_correct_lifecycle_state(jsonb), public.mp_lot_milestone_is_reliable_for_forecast(bigint,text) TO %I',
  :'app_role'
) \gexec
COMMIT;
