-- State of 069_shipping_zip_and_print_target: applied, pending, or unknown (partial or divergent; investigate).
SELECT CASE
  WHEN coalesce((SELECT md5(prosrc) FROM pg_proc WHERE oid=to_regprocedure('public.mp_shipping_validate_package(text,jsonb)')) IN ('d6a1850ee9125d707af5b4f9a6fedb5d'), false) THEN 'applied'
  WHEN coalesce((SELECT md5(prosrc) FROM pg_proc WHERE oid=to_regprocedure('public.mp_shipping_validate_package(text,jsonb)')) IN ('4b2553a921744e33a208b368a46626a1'), false) THEN 'pending'
  ELSE 'unknown' END;
