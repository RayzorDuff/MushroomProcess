WITH installed AS (
    SELECT num_nonnulls(
        to_regclass('public.application_settings'),
        to_regclass('public.application_setting_history'),
        to_regclass('public.mp_setting_administrators'),
        to_regprocedure('public.mp_setting_has_permission(text,text)'),
        to_regprocedure('public.mp_setting_validate_value(text,jsonb,jsonb,numeric,numeric,jsonb)'),
        to_regprocedure('public.mp_setting_register(text,text,text,text,text,jsonb,jsonb,numeric,numeric,jsonb,boolean,boolean,integer,text,text)'),
        to_regprocedure('public.mp_setting_get_boolean(text,boolean)'),
        to_regprocedure('public.mp_setting_get_integer(text,integer)'),
        to_regprocedure('public.mp_setting_get_numeric(text,numeric)'),
        to_regprocedure('public.mp_setting_get_text(text,text)'),
        to_regprocedure('public.mp_setting_get_json(text,jsonb)'),
        to_regprocedure('public.mp_setting_set(text,jsonb,text,text,bigint)'),
        to_regprocedure('public.mp_setting_reset(text,text,text,bigint)'),
        to_regprocedure('public.mp_settings_admin_list(text,text,text)'),
        to_regprocedure('public.mp_settings_admin_history(text,integer)'),
        to_regprocedure('public.mp_settings_admin_action(jsonb)')
    ) AS parts
)
SELECT CASE
    WHEN to_regclass('public.personnel_review_subjects') IS NULL
         OR to_regprocedure('public.mp_normalize_operator_identity(text)') IS NULL THEN 'unknown'
    WHEN parts = 0 THEN 'pending'
    WHEN parts = 16
         AND EXISTS (
             SELECT 1 FROM pg_trigger
             WHERE tgname = 'trg_application_setting_history_append_only'
               AND tgrelid = to_regclass('public.application_setting_history')
         )
         AND EXISTS (
             SELECT 1 FROM pg_trigger
             WHERE tgname = 'trg_application_settings_validate_row'
               AND tgrelid = to_regclass('public.application_settings')
         )
         THEN 'applied'
    ELSE 'unknown'
END
FROM installed;
