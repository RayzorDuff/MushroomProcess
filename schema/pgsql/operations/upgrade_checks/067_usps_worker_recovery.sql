-- State of 067_usps_worker_recovery: applied, pending, or unknown (partial or divergent; investigate).
SELECT CASE
  WHEN EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_boxes') AND attname='refund_reference' AND NOT attisdropped) THEN 'applied'
  WHEN NOT (EXISTS(SELECT FROM pg_attribute WHERE attrelid=to_regclass('public.mp_shipping_boxes') AND attname='refund_reference' AND NOT attisdropped)) THEN 'pending'
  ELSE 'unknown' END;
