-- Return exactly one state for the installed migration.
WITH installed AS (
    SELECT to_regprocedure('public.mp_commerce_completion_evidence(text,text)') IS NOT NULL AS evidence,
           to_regprocedure('public.mp_commerce_record_completion(jsonb)') IS NOT NULL AS record,
           to_regprocedure('public.mp_commerce_completion_status(text,text)') IS NOT NULL AS status,
           to_regclass('public.mp_commerce_order_completions') IS NOT NULL
             AND to_regclass('public.mp_commerce_order_completion_audit') IS NOT NULL AS tables
)
SELECT CASE
    WHEN to_regclass('public.mp_commerce_zero_balance_receipts') IS NULL THEN 'unknown'
    WHEN evidence AND record AND status AND tables THEN 'applied'
    WHEN NOT evidence AND NOT record AND NOT status AND NOT tables THEN 'pending'
    ELSE 'unknown'
END
FROM installed;
