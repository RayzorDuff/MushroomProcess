-- Return exactly one state for the installed migration.
WITH method_attr AS (
    SELECT attnum
    FROM pg_attribute
    WHERE attrelid = to_regclass('public.mp_commerce_cash_deferrals')
      AND attname = 'shipping_method'
      AND NOT attisdropped
),
checks AS (
    SELECT c.conname, c.convalidated, pg_get_constraintdef(c.oid) AS def
    FROM pg_constraint c
    JOIN method_attr a ON c.conkey = ARRAY[a.attnum]
    WHERE c.conrelid = to_regclass('public.mp_commerce_cash_deferrals')
      AND c.contype = 'c'
),
summary AS (
    SELECT count(*) AS cnt,
           bool_and(convalidated) AS all_valid,
           min(conname) AS conname,
           min(def) AS def
    FROM checks
)
SELECT CASE
    WHEN to_regclass('public.mp_commerce_cash_deferrals') IS NULL
         OR to_regprocedure('public.mp_commerce_defer_cash(jsonb)') IS NULL
        THEN 'unknown'
    WHEN cnt = 1
         AND strpos(def, '^[a-z][a-z0-9_]{0,63}(:[0-9]{1,10})?$') > 0
        THEN 'pending'
    WHEN cnt = 1
         AND all_valid
         AND conname = 'mp_commerce_cash_deferrals_shipping_method_check'
         AND strpos(def, 'split_part(shipping_method') > 0
         AND strpos(def, '<= 64') > 0
         AND strpos(def, '^[a-z][a-z0-9]*([_-][a-z0-9]+)*(:[0-9]{1,10})?$') > 0
        THEN 'applied'
    ELSE 'unknown'
END
FROM summary;
