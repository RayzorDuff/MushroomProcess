-- 110 lifecycle state reconciliation policies, shared correction operation,
-- and timestamp provenance contract (#208).
WITH installed AS (
    SELECT num_nonnulls(
        to_regclass('public.mp_reconciliation_location_state_policies'),
        to_regclass('public.mp_reconciliation_location_state_policy_history'),
        to_regclass('public.mp_lot_lifecycle_state_corrections'),
        to_regclass('public.v_reporting_lot_timestamp_provenance'),
        to_regprocedure('public.mp_lifecycle_normalize_token(text)'),
        to_regprocedure('public.mp_lifecycle_canonical_reconciliation_state(text)'),
        to_regprocedure('public.mp_lifecycle_is_terminal_status(text)'),
        to_regprocedure('public.mp_lifecycle_is_terminal_location(text)'),
        to_regprocedure('public.mp_lifecycle_correction_is_authorized(text,text,boolean)'),
        to_regprocedure('public.mp_reconciliation_location_state_get(bigint)'),
        to_regprocedure('public.mp_reconciliation_location_state_list(boolean,boolean)'),
        to_regprocedure('public.mp_reconciliation_location_state_set(bigint,text,boolean,text,text,bigint,text)'),
        to_regprocedure('public.mp_reconciliation_location_state_delete(bigint,text,text,bigint)'),
        to_regprocedure('public.mp_reconciliation_location_state_history(bigint,integer)'),
        to_regprocedure('public.mp_reconciliation_location_state_admin_action(jsonb)'),
        to_regprocedure('public.mp_reconciliation_location_state_seed_defaults(text)'),
        to_regprocedure('public.mp_lot_lifecycle_correction_eligibility(bigint,text,text)'),
        to_regprocedure('public.mp_lot_evaluate_state_discrepancy(bigint,text,bigint)'),
        to_regprocedure('public.mp_lot_correct_lifecycle_state(jsonb)'),
        to_regprocedure('public.mp_lot_milestone_is_reliable_for_forecast(bigint,text)')
    ) AS parts
)
SELECT CASE
    WHEN to_regclass('public.application_settings') IS NULL
         OR to_regclass('public.v_reporting_lot_lifecycle') IS NULL
         OR to_regprocedure('public.mp_setting_register(text,text,text,text,text,jsonb,jsonb,numeric,numeric,jsonb,boolean,boolean,integer,text,text)') IS NULL
        THEN 'unknown'
    WHEN parts = 0 THEN 'pending'
    WHEN parts = 20
         AND EXISTS (
             SELECT 1 FROM pg_trigger
             WHERE tgname = 'trg_mp_reconciliation_location_state_policies_validate'
               AND tgrelid = to_regclass('public.mp_reconciliation_location_state_policies')
         )
         AND EXISTS (
             SELECT 1 FROM pg_trigger
             WHERE tgname = 'trg_mp_reconciliation_location_state_policy_history_append_only'
               AND tgrelid = to_regclass('public.mp_reconciliation_location_state_policy_history')
         )
         AND EXISTS (
             SELECT 1 FROM pg_trigger
             WHERE tgname = 'trg_mp_lot_lifecycle_state_corrections_append_only'
               AND tgrelid = to_regclass('public.mp_lot_lifecycle_state_corrections')
         )
         AND EXISTS (
             SELECT 1 FROM public.application_settings
             WHERE setting_key = 'reconciliation.location_state_check_enabled'
         )
        THEN 'applied'
    ELSE 'unknown'
END
FROM installed;
