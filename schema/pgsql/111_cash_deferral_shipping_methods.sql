-- Allow valid hyphenated WooCommerce shipping method identifiers (such as szbd-shipping-method:5)
-- in deferred cash payment records, aligned with RootedOps #320 / PR #340.
-- Preserves existing cash deferral records, grants, triggers, and optional omission of :instance_id.
BEGIN;
SET LOCAL lock_timeout = '10s';
DO $$ BEGIN
 IF to_regclass('public.mp_commerce_cash_deferrals') IS NULL
    OR to_regprocedure('public.mp_commerce_defer_cash(jsonb)') IS NULL THEN
  RAISE EXCEPTION 'Install migration 109_cash_orders before 111_cash_deferral_shipping_methods';
 END IF;
END $$;

DO $$
DECLARE
 v_attnum smallint;
 v_con record;
BEGIN
 SELECT attnum INTO v_attnum
   FROM pg_attribute
  WHERE attrelid = 'public.mp_commerce_cash_deferrals'::regclass
    AND attname = 'shipping_method'
    AND NOT attisdropped;
 FOR v_con IN
  SELECT conname
    FROM pg_constraint
   WHERE conrelid = 'public.mp_commerce_cash_deferrals'::regclass
     AND contype = 'c'
     AND conkey = ARRAY[v_attnum]
 LOOP
  EXECUTE format('ALTER TABLE public.mp_commerce_cash_deferrals DROP CONSTRAINT %I', v_con.conname);
 END LOOP;
END $$;

ALTER TABLE public.mp_commerce_cash_deferrals
 ADD CONSTRAINT mp_commerce_cash_deferrals_shipping_method_check
 CHECK (
  length(split_part(shipping_method, ':', 1)) <= 64
  AND shipping_method ~ '^[a-z][a-z0-9]*([_-][a-z0-9]+)*(:[0-9]{1,10})?$'
 );
COMMIT;
