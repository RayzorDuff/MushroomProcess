-- Return exactly one state for the installed migration.
WITH installed AS (
    SELECT num_nonnulls(to_regclass('public.mp_commerce_cash_deferrals'),
                        to_regprocedure('public.mp_commerce_cash_received(text,text,text)'),
                        to_regprocedure('public.mp_commerce_defer_cash(jsonb)'),
                        to_regprocedure('public.mp_commerce_receive_cash(jsonb)'),
                        to_regprocedure('public.mp_commerce_cash_due(text,integer)'),
                        to_regprocedure('public.mp_commerce_cash_progress(jsonb)'),
                        to_regprocedure('public.mp_commerce_cash_state(text,text)'),
                        to_regprocedure('public.mp_shipping_guard_cash()'),
                        to_regprocedure('public.mp_commerce_guard_cash_dispatch()')) AS parts,
           (SELECT count(*) FROM pg_trigger WHERE tgenabled = 'O' AND (tgname, tgrelid) IN (
              ('mp_shipping_guard_cash', to_regclass('public.mp_shipping_boxes')),
              ('mp_commerce_guard_cash_dispatch', to_regclass('public.mp_commerce_shipment_delivery')))) AS guards
)
SELECT CASE
    WHEN to_regprocedure('public.mp_commerce_confirm_cash(uuid)') IS NULL THEN 'unknown'
    WHEN parts = 0 AND guards = 0 THEN 'pending'
    WHEN parts = 9 AND guards = 2 THEN 'applied'
    ELSE 'unknown'
END
FROM installed;
