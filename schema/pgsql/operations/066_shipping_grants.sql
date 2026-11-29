-- Supply three distinct roles. Operator/daemon roles cannot call carrier callbacks.
BEGIN;
GRANT USAGE ON SCHEMA public TO :"operator_role", :"worker_role", :"daemon_role";
GRANT EXECUTE ON FUNCTION public.mp_shipping_list(jsonb),public.mp_shipping_action(jsonb) TO :"operator_role";
GRANT EXECUTE ON FUNCTION public.mp_shipping_worker(jsonb) TO :"worker_role";
GRANT EXECUTE ON FUNCTION public.mp_shipping_print(jsonb) TO :"daemon_role";
-- No direct table/sequence grants. Functions have fixed search paths and fully qualified tables.
COMMIT;
