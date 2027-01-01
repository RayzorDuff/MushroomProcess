-- Return exactly one state for the installed migration.
WITH installed AS (
    SELECT num_nonnulls(to_regclass('public.mp_commerce_capture_accounts'),
                        to_regprocedure('public.mp_commerce_capture_processors()'),
                        to_regprocedure('public.mp_commerce_tender_guard()'),
                        to_regprocedure('public.mp_commerce_payment_match_guard()'),
                        to_regprocedure('public.mp_commerce_cash_receipt_guard()')) AS parts,
           (SELECT count(*) FROM pg_trigger WHERE tgenabled = 'O' AND (tgname, tgrelid) IN (
              ('mp_commerce_tender_guard', to_regclass('public.mp_commerce_orders')),
              ('mp_commerce_payment_match_guard', to_regclass('public.mp_commerce_payment_matches')),
              ('mp_commerce_cash_receipt_guard', to_regclass('public.mp_commerce_cash_receipts')))) AS guards,
           (SELECT count(*) FROM pg_proc WHERE oid = to_regprocedure('public.mp_commerce_match_payment(jsonb)')
              AND strpos(prosrc, 'IS DISTINCT FROM ''clover''') = 0) AS updated
)
SELECT CASE
    WHEN to_regprocedure('public.mp_commerce_match_payment(jsonb)') IS NULL THEN 'unknown'
    WHEN parts = 0 AND guards = 0 AND updated = 0 THEN 'pending'
    WHEN parts = 5 AND guards = 3 AND updated = 1 THEN 'applied'
    ELSE 'unknown'
END
FROM installed;
