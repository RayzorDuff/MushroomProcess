\set ON_ERROR_STOP on
BEGIN;
-- Apply after the usual shipping role provisioning. Leave login policy to the host.
GRANT EXECUTE ON FUNCTION public.mp_pickup_operator(jsonb) TO mp_shipping_operator;
GRANT EXECUTE ON FUNCTION public.mp_pickup_worker(jsonb) TO mp_shipping_worker;
DO $$
BEGIN
 IF has_function_privilege('mp_shipping_operator','public.mp_pickup_worker(jsonb)','EXECUTE')
 OR has_function_privilege('mp_shipping_worker','public.mp_pickup_operator(jsonb)','EXECUTE')
 OR has_function_privilege('mp_shipping_print','public.mp_pickup_worker(jsonb)','EXECUTE')
 OR has_function_privilege('mp_shipping_print','public.mp_pickup_operator(jsonb)','EXECUTE')
 OR has_table_privilege('mp_shipping_operator','public.mp_carrier_pickups','SELECT,INSERT,UPDATE,DELETE')
 OR has_table_privilege('mp_shipping_worker','public.mp_carrier_pickups','SELECT,INSERT,UPDATE,DELETE') THEN
  RAISE EXCEPTION 'Unexpected pickup permission inheritance';
 END IF;
END;
$$;
COMMIT;
