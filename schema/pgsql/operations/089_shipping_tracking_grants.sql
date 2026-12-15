\set ON_ERROR_STOP on
BEGIN;
REVOKE ALL ON FUNCTION public.mp_shipping_tracking_worker(jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mp_shipping_tracking_worker(jsonb) TO mp_shipping_worker;
COMMIT;
