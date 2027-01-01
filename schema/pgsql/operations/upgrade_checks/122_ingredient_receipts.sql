-- Return exactly one state for the installed migration.
WITH installed AS (
    SELECT num_nonnulls(to_regclass('public.mp_ingredient_erp_items'),
                        to_regclass('public.mp_ingredient_uom_conversions'),
                        to_regclass('public.mp_ingredient_receipt_runs'),
                        to_regclass('public.mp_ingredient_receipts'),
                        to_regclass('public.mp_ingredient_inventory'),
                        to_regclass('public.mp_ingredient_receipt_events'),
                        to_regclass('public.v_mp_ingredient_inventory'),
                        to_regprocedure('public.mp_ingredient_purchasing_operator(text)'),
                        to_regprocedure('public.mp_ingredient_link_item(jsonb)'),
                        to_regprocedure('public.mp_ingredient_set_conversion(jsonb)'),
                        to_regprocedure('public.mp_ingredient_receipt_split(jsonb)'),
                        to_regprocedure('public.mp_ingredient_receipt_accept_source(jsonb)'),
                        to_regprocedure('public.mp_ingredient_receipt_run_begin(jsonb)'),
                        to_regprocedure('public.mp_ingredient_receipt_run_fail(uuid,integer,text)'),
                        to_regprocedure('public.mp_ingredient_receipt_evaluate(bigint,uuid,text,boolean)'),
                        to_regprocedure('public.mp_ingredient_receipts_project(uuid,integer,jsonb)')) AS parts,
           (SELECT count(*) FROM pg_trigger WHERE tgenabled = 'O'
              AND tgname = 'trg_mp_ingredient_receipt_events_append_only') AS guards
)
SELECT CASE
    WHEN to_regclass('public.ingredients') IS NULL
         OR to_regprocedure('public.mp_setting_has_permission(text,text)') IS NULL THEN 'unknown'
    WHEN parts = 0 AND guards = 0 THEN 'pending'
    WHEN parts = 16 AND guards = 1 THEN 'applied'
    ELSE 'unknown'
END
FROM installed;
