-- Grant least-privilege application settings API access to a dedicated non-owner
-- PostgreSQL role without granting direct table writes or admin-provisioning rights (#91).
-- Apply as the database/migration owner:
--   psql -v ON_ERROR_STOP=1 -v app_role=<role> -f schema/pgsql/ops/settings_role_grants.sql
\set ON_ERROR_STOP on
\if :{?app_role}
\else
  SELECT 1/0 AS supply_app_role;
\endif

BEGIN;
SELECT format('GRANT USAGE ON SCHEMA public TO %I', :'app_role') \gexec
SELECT format(
  'REVOKE ALL ON TABLE public.application_settings, public.application_setting_history, public.mp_setting_administrators FROM %I',
  :'app_role'
) \gexec
SELECT format(
  'REVOKE ALL ON FUNCTION public.mp_setting_register(text,text,text,text,text,jsonb,jsonb,numeric,numeric,jsonb,boolean,boolean,integer,text,text), public.mp_setting_grant_admin(text,text,text), public.mp_setting_revoke_admin(text) FROM %I',
  :'app_role'
) \gexec
SELECT format(
  'GRANT EXECUTE ON FUNCTION public.mp_setting_has_permission(text,text), public.mp_setting_get_boolean(text,boolean), public.mp_setting_get_integer(text,integer), public.mp_setting_get_numeric(text,numeric), public.mp_setting_get_text(text,text), public.mp_setting_get_json(text,jsonb), public.mp_setting_set(text,jsonb,text,text,bigint), public.mp_setting_reset(text,text,text,bigint), public.mp_settings_admin_list(text,text,text), public.mp_settings_admin_history(text,integer), public.mp_settings_admin_action(jsonb) TO %I',
  :'app_role'
) \gexec
COMMIT;
