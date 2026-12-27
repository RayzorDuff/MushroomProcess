-- Scoped rollback for 113_lc_package_to_order.sql (#152, #153).
-- Refuses while the feature holds commitments or packaging history. Disable specifications and keep the
-- migration installed in that case: a disabled specification adds no availability.
-- Take a pg_dump backup first and stop order intake and the stock publisher while this runs.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL lock_timeout = '10s';
SELECT pg_advisory_xact_lock(520052);
DO $$
DECLARE definition text; updated text;
BEGIN
 IF EXISTS (SELECT 1 FROM public.mp_lc_allocations) OR EXISTS (SELECT 1 FROM public.mp_lc_preparations) THEN
  RAISE EXCEPTION 'Refusing to roll back 113: flask holds or syringe preparation history exist';
 END IF;
 SELECT pg_get_functiondef('public.mp_ecommerce_catalog_inventory()'::regprocedure) INTO definition;
 updated := regexp_replace(definition, '\s*\+\s*public\.mp_lc_capacity\(e\.nocopk\)', '', 'g');
 IF updated = definition THEN RAISE EXCEPTION 'Unrecognized mp_ecommerce_catalog_inventory definition'; END IF;
 EXECUTE updated;
END $$;
DROP TRIGGER mp_lc_reservation_changed ON public.mp_commerce_reservations;
DROP TRIGGER mp_lc_guard_flask ON public.lots;
DROP TRIGGER mp_lc_guard_pick ON public.mp_commerce_picks;
DROP FUNCTION public.mp_lc_fulfillment(jsonb), public.mp_lc_queue(jsonb), public.mp_lc_admin(jsonb),
 public.mp_lc_guard_pick(), public.mp_lc_guard_flask(), public.mp_lc_reservation_changed(),
 public.mp_lc_reconcile_line(text, text, text, text), public.mp_lc_capacity(bigint), public.mp_lc_flasks(bigint);
DROP TABLE public.mp_lc_preparations, public.mp_lc_allocations, public.mp_lc_spec_history, public.mp_lc_specs;
COMMIT;
