-- Return exactly one state for the installed migration.
SELECT CASE WHEN ((to_regprocedure('public.mp_shipping_box_milestone(public.mp_shipping_boxes)') IS NOT NULL)::text) = 'true' THEN 'applied' ELSE 'pending' END;
