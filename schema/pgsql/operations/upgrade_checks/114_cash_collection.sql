-- Return exactly one state for the installed migration.
WITH installed AS (
    SELECT num_nonnulls(to_regclass('public.mp_commerce_cash_events'),
                        to_regprocedure('public.mp_commerce_collect_cash(jsonb)'),
                        to_regprocedure('public.mp_commerce_cash_resume(jsonb)'),
                        to_regprocedure('public.mp_commerce_method_of(text)'),
                        to_regprocedure('public.mp_commerce_operator_state(text,text)'),
                        to_regprocedure('public.mp_shipping_guard_occurrence()')) AS parts,
           (SELECT count(*) FROM pg_attribute WHERE attrelid = to_regclass('public.mp_commerce_cash_receipts') AND NOT attisdropped
              AND attname IN ('tendered', 'change_given', 'entry_kind', 'occurred_on', 'evidence', 'recorded_at')) AS columns,
           (SELECT count(*) FROM pg_trigger WHERE tgenabled = 'O' AND tgname = 'mp_shipping_guard_occurrence'
              AND tgrelid = to_regclass('public.mp_shipping_boxes')) AS guards,
           (SELECT count(*) FROM pg_proc WHERE oid IN (to_regprocedure('public.mp_commerce_cash_state(text,text)'),
              to_regprocedure('public.mp_shipping_list(jsonb)')) AND (strpos(prosrc, '''accounting''') > 0
              OR strpos(prosrc, 'mp_commerce_cash_state(b.site_key') > 0)) AS updated
)
SELECT CASE
    WHEN to_regprocedure('public.mp_commerce_cash_state(text,text)') IS NULL THEN 'unknown'
    WHEN parts = 0 AND columns = 0 AND guards = 0 AND updated = 0 THEN 'pending'
    WHEN parts = 6 AND columns = 6 AND guards = 1 AND updated = 2 THEN 'applied'
    ELSE 'unknown'
END
FROM installed;
