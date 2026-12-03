-- Empty staging uninstall only. Preserve all purchased-label and audit history.
BEGIN;
DO $$ BEGIN
 IF EXISTS(SELECT 1 FROM public.mp_shipping_boxes) THEN
  RAISE EXCEPTION 'Shipping records exist: disable workers/UI and preserve tables; do not delete postage/audit evidence';
 END IF;
END $$;
DROP TRIGGER mp_shipping_queue_retry ON public.print_queue;
DROP FUNCTION public.mp_shipping_guard_queue_retry();
DROP FUNCTION public.mp_shipping_print(jsonb),public.mp_shipping_worker(jsonb),public.mp_shipping_action(jsonb),public.mp_shipping_list(jsonb);
DROP TABLE public.mp_shipping_print_jobs,public.mp_shipping_cost_events,public.mp_shipping_audit,public.mp_shipping_box_units,public.mp_shipping_boxes;
COMMIT;
