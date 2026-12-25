-- Scoped rollback for 108_application_settings.sql (#91).
-- Refuses to drop the registry if administrator-modified settings or non-seed
-- audit history rows exist. Always take a pg_dump backup before rolling back.

BEGIN;
SET LOCAL lock_timeout = '10s';

DO $$
BEGIN
  IF to_regclass('public.application_setting_history') IS NOT NULL
     AND EXISTS (
       SELECT 1 FROM public.application_setting_history
       WHERE action IN ('set', 'reset')
       LIMIT 1
     ) THEN
    RAISE EXCEPTION 'Refusing to roll back 108_application_settings: administrator setting change history exists';
  END IF;

  IF to_regclass('public.application_settings') IS NOT NULL
     AND EXISTS (
       SELECT 1 FROM public.application_settings
       WHERE value_json IS DISTINCT FROM default_value_json
       LIMIT 1
     ) THEN
    RAISE EXCEPTION 'Refusing to roll back 108_application_settings: customized application settings exist';
  END IF;
END
$$;

DROP FUNCTION IF EXISTS public.mp_settings_admin_action(jsonb);
DROP FUNCTION IF EXISTS public.mp_settings_admin_history(text, integer);
DROP FUNCTION IF EXISTS public.mp_settings_admin_list(text, text, text);
DROP FUNCTION IF EXISTS public.mp_setting_reset(text, text, text, bigint);
DROP FUNCTION IF EXISTS public.mp_setting_set(text, jsonb, text, text, bigint);
DROP FUNCTION IF EXISTS public.mp_setting_get_json(text, jsonb);
DROP FUNCTION IF EXISTS public.mp_setting_get_text(text, text);
DROP FUNCTION IF EXISTS public.mp_setting_get_numeric(text, numeric);
DROP FUNCTION IF EXISTS public.mp_setting_get_integer(text, integer);
DROP FUNCTION IF EXISTS public.mp_setting_get_boolean(text, boolean);
DROP FUNCTION IF EXISTS public.mp_setting_register(
  text, text, text, text, text, jsonb, jsonb, numeric, numeric, jsonb, boolean, boolean, integer, text, text
);
DROP FUNCTION IF EXISTS public.mp_setting_revoke_admin(text);
DROP FUNCTION IF EXISTS public.mp_setting_grant_admin(text, text, text);
DROP FUNCTION IF EXISTS public.mp_setting_has_permission(text, text);
DROP FUNCTION IF EXISTS public.mp_setting_resolve_subject_id(text);

DROP TRIGGER IF EXISTS trg_application_settings_validate_row ON public.application_settings;
DROP FUNCTION IF EXISTS public.mp_application_settings_validate_row();
DROP FUNCTION IF EXISTS public.mp_setting_validate_value(text, jsonb, jsonb, numeric, numeric, jsonb);

DROP TRIGGER IF EXISTS trg_application_setting_history_append_only ON public.application_setting_history;
DROP FUNCTION IF EXISTS public.mp_application_setting_history_append_only();

DROP TABLE IF EXISTS public.mp_setting_administrators;
DROP TABLE IF EXISTS public.application_setting_history;
DROP TABLE IF EXISTS public.application_settings;

COMMIT;
