-- State of 076_shipping_operator_readiness: applied, pending, or unknown (partial or divergent; investigate).
SELECT CASE
  WHEN to_regprocedure('public.mp_shipping_clear_changed_quote()') IS NOT NULL AND
    EXISTS(SELECT FROM pg_trigger WHERE tgrelid=to_regclass('public.mp_shipping_boxes') AND tgname='mp_shipping_clear_changed_quote' AND NOT tgisinternal) THEN 'applied'
  WHEN NOT (to_regprocedure('public.mp_shipping_clear_changed_quote()') IS NOT NULL) AND
    NOT (EXISTS(SELECT FROM pg_trigger WHERE tgrelid=to_regclass('public.mp_shipping_boxes') AND tgname='mp_shipping_clear_changed_quote' AND NOT tgisinternal)) THEN 'pending'
  ELSE 'unknown' END;
