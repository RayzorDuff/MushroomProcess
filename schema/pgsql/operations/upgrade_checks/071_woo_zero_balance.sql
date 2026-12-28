-- State of 071_woo_zero_balance: applied, pending, or unknown (partial or divergent; investigate).
SELECT CASE
  WHEN to_regprocedure('public.mp_commerce_confirm_zero_balance(jsonb)') IS NOT NULL AND
    to_regprocedure('public.mp_commerce_guard_zero_balance_revision()') IS NOT NULL AND
    to_regclass('public.mp_commerce_zero_balance_receipts_erp_site_erp_receipt_key') IS NOT NULL AND
    to_regclass('public.mp_commerce_zero_balance_receipts_pkey') IS NOT NULL AND
    to_regclass('public.mp_commerce_zero_balance_receipts') IS NOT NULL AND
    EXISTS(SELECT FROM pg_trigger WHERE tgrelid=to_regclass('public.mp_commerce_orders') AND tgname='mp_commerce_guard_zero_balance_revision' AND NOT tgisinternal) THEN 'applied'
  WHEN NOT (to_regprocedure('public.mp_commerce_confirm_zero_balance(jsonb)') IS NOT NULL) AND
    NOT (to_regprocedure('public.mp_commerce_guard_zero_balance_revision()') IS NOT NULL) AND
    NOT (to_regclass('public.mp_commerce_zero_balance_receipts_erp_site_erp_receipt_key') IS NOT NULL) AND
    NOT (to_regclass('public.mp_commerce_zero_balance_receipts_pkey') IS NOT NULL) AND
    NOT (to_regclass('public.mp_commerce_zero_balance_receipts') IS NOT NULL) AND
    NOT (EXISTS(SELECT FROM pg_trigger WHERE tgrelid=to_regclass('public.mp_commerce_orders') AND tgname='mp_commerce_guard_zero_balance_revision' AND NOT tgisinternal)) THEN 'pending'
  ELSE 'unknown' END;
