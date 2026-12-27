-- Return exactly one state for the installed migration.
WITH installed AS (
    SELECT num_nonnulls(to_regclass('public.mp_lc_specs'),
                        to_regclass('public.mp_lc_allocations'),
                        to_regclass('public.mp_lc_preparations'),
                        to_regprocedure('public.mp_lc_capacity(bigint)'),
                        to_regprocedure('public.mp_lc_admin(jsonb)'),
                        to_regprocedure('public.mp_lc_fulfillment(jsonb)')) AS parts,
           (SELECT count(*) FROM pg_trigger WHERE tgenabled = 'O'
              AND tgname IN ('mp_lc_reservation_changed', 'mp_lc_guard_flask', 'mp_lc_guard_pick')) AS guards,
           coalesce(position('mp_lc_capacity' IN pg_get_functiondef(
              to_regprocedure('public.mp_ecommerce_catalog_inventory()'))) > 0, false) AS counted
)
SELECT CASE
    WHEN to_regprocedure('public.mp_ecommerce_catalog_inventory()') IS NULL THEN 'unknown'
    WHEN parts = 0 AND guards = 0 AND NOT counted THEN 'pending'
    WHEN parts = 6 AND guards = 3 AND counted THEN 'applied'
    ELSE 'unknown'
END
FROM installed;
