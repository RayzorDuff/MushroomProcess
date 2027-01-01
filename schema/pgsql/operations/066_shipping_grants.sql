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
-- Installed by migration 103.
SELECT to_regprocedure('public.mp_commerce_completion_status(text,text)') IS NOT NULL AS has_completion \gset
\if :has_completion
REVOKE ALL ON FUNCTION public.mp_commerce_completion_status(text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mp_commerce_completion_status(text, text) TO :"operator_role";
\endif
-- Installed by migration 123.
SELECT to_regprocedure('public.mp_shipping_carton(jsonb)') IS NOT NULL AS has_cartons \gset
\if :has_cartons
REVOKE ALL ON FUNCTION public.mp_shipping_carton(jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mp_shipping_carton(jsonb) TO :"operator_role";
\endif
-- Installed by migration 126.
SELECT to_regprocedure('public.mp_packing_slip(jsonb)') IS NOT NULL AS has_packing_slips \gset
\if :has_packing_slips
REVOKE ALL ON FUNCTION public.mp_packing_slip(jsonb), public.mp_packing_slip_print(jsonb), public.mp_packing_slip_worker(jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mp_packing_slip(jsonb) TO :"operator_role";
GRANT EXECUTE ON FUNCTION public.mp_packing_slip_print(jsonb), public.mp_packing_slip_worker(jsonb) TO :"daemon_role";
\endif
-- Installed by migration 127.
SELECT to_regprocedure('public.mp_delivery_photo(jsonb)') IS NOT NULL AS has_delivery_photos \gset
\if :has_delivery_photos
REVOKE ALL ON FUNCTION public.mp_delivery_photo(jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mp_delivery_photo(jsonb) TO :"operator_role";
\endif
-- No direct table/sequence grants. Functions have fixed search paths and fully qualified tables.
COMMIT;
