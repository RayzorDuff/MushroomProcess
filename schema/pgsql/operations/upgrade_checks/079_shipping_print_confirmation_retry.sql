-- State of 079_shipping_print_confirmation_retry: applied, pending, or unknown (partial or divergent; investigate).
SELECT CASE
  WHEN coalesce((SELECT md5(prosrc) FROM pg_proc WHERE oid=to_regprocedure('public.mp_shipping_action(jsonb)')) IN ('5b22111f8924ebe8e367f926ef4a99db','a28de3f659f32b87ed882aef73dda256','a7a012605f18601817694384abcee848','aa3cc14bb262b1e13f59f8fd7158fbb0'), false) THEN 'applied'
  WHEN coalesce((SELECT md5(prosrc) FROM pg_proc WHERE oid=to_regprocedure('public.mp_shipping_action(jsonb)')) IN ('0e8a4da218c369da4d6f308aba9c77ab','36f8043fffe83f82917420a6274775cb','b373337d85b65a749153c3a2205bc9a7'), false) THEN 'pending'
  ELSE 'unknown' END;
