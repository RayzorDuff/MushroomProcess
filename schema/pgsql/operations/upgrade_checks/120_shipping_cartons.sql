-- Return exactly one state for the installed migration.
WITH installed AS (
    SELECT num_nonnulls(to_regprocedure('public.mp_shipping_carton(jsonb)'),
                        to_regprocedure('public.mp_shipping_carton_suggestion(uuid)'),
                        to_regprocedure('public.mp_shipping_carton_fits(jsonb,numeric,numeric,numeric)'),
                        to_regprocedure('public.mp_shipping_carton_number(jsonb,text,text,numeric,numeric)')) AS routines,
           num_nonnulls(to_regclass('public.mp_shipping_cartons'), to_regclass('public.mp_shipping_packed_sizes'),
                        to_regclass('public.mp_shipping_box_cartons'), to_regclass('public.mp_shipping_carton_events')) AS tables,
           (SELECT count(*) FROM pg_trigger WHERE tgenabled = 'O' AND tgname = 'mp_shipping_carton_events_immutable') AS guards
)
SELECT CASE
    WHEN to_regprocedure('public.mp_shipping_correct_manual(jsonb)') IS NULL THEN 'unknown'
    WHEN routines = 0 AND tables = 0 AND guards = 0 THEN 'pending'
    WHEN routines = 4 AND tables = 4 AND guards = 1 THEN 'applied'
    ELSE 'unknown'
END
FROM installed;
