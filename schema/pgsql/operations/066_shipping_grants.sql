-- Supply three distinct roles. Operator/daemon roles cannot call carrier callbacks.
BEGIN;
-- pg_dump --no-privileges omits REVOKEs too; reapply before any restored worker.
REVOKE ALL ON FUNCTION public.mp_shipping_list(jsonb),public.mp_shipping_action(jsonb),public.mp_shipping_worker(jsonb),public.mp_shipping_print(jsonb) FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO :"operator_role", :"worker_role", :"daemon_role";
GRANT EXECUTE ON FUNCTION public.mp_shipping_list(jsonb),public.mp_shipping_action(jsonb) TO :"operator_role";
GRANT EXECUTE ON FUNCTION public.mp_shipping_worker(jsonb) TO :"worker_role";
GRANT EXECUTE ON FUNCTION public.mp_shipping_print(jsonb) TO :"daemon_role";
-- Installed by migration 102.
SELECT to_regprocedure('public.mp_shipping_correct_manual(jsonb)') IS NOT NULL AS has_correction \gset
\if :has_correction
REVOKE ALL ON FUNCTION public.mp_shipping_correct_manual(jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mp_shipping_correct_manual(jsonb) TO :"operator_role";
\endif
-- No direct table/sequence grants. Functions have fixed search paths and fully qualified tables.
COMMIT;
