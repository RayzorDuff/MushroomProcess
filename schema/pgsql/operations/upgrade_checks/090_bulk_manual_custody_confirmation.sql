-- Return exactly one state for the installed migration.
SELECT CASE WHEN ((to_regprocedure('public.mp_shipping_bulk_handover(jsonb)') IS NOT NULL)::text) = 'true' THEN 'applied' ELSE 'pending' END;
