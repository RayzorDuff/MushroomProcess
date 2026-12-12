-- Restore the 072 operator RPC. Shipment records and carrier evidence are retained.
BEGIN;
SET LOCAL lock_timeout='10s';
SELECT pg_advisory_xact_lock(520052);
DROP TRIGGER mp_shipping_clear_changed_quote ON public.mp_shipping_boxes;
DROP FUNCTION public.mp_shipping_clear_changed_quote();
CREATE OR REPLACE FUNCTION public.mp_shipping_list(p jsonb) RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER
SET search_path=pg_catalog,pg_temp AS $$
 SELECT jsonb_build_object('carrier_enabled',public.mp_shipping_carrier_enabled(),'carrier_readiness',(SELECT jsonb_build_object('environment',environment,'configured',enabled,'worker_heartbeat_at',heartbeat_at)
   FROM public.mp_shipping_carrier_config WHERE singleton),'assignments',(SELECT coalesce(jsonb_agg(to_jsonb(a)||public.mp_shipping_unit_display(a)||jsonb_build_object('box_id',u.box_id)),'[]')
  FROM public.mp_commerce_inventory_assignments a LEFT JOIN public.mp_shipping_box_units u
   ON (a.provider,a.site_key,a.reference)=(u.provider,u.site_key,u.assignment_reference)
  WHERE a.site_key=p->>'site_key' AND a.external_order_id=p->>'external_order_id' AND a.handoff_at IS NULL),
 'boxes',coalesce(jsonb_agg(to_jsonb(b)-'label_pdf'-'label_sha256'-'carrier_receipt'-'quote_claim_id' ||
  jsonb_build_object('units',(SELECT coalesce(jsonb_agg(public.mp_shipping_unit_display(a)||jsonb_build_object('product_code',a.product_code)),'[]') FROM public.mp_shipping_box_units u JOIN public.mp_commerce_inventory_assignments a ON (a.provider,a.site_key,a.reference)=(u.provider,u.site_key,u.assignment_reference) WHERE u.box_id=b.id),
  'internal_print', (SELECT jsonb_build_object('kind',f.kind,'status',q.print_status)
     FROM public.mp_shipping_internal_labels f JOIN public.mp_shipping_print_jobs j ON j.artifact_id=f.id
     JOIN public.print_queue q ON q.nocopk=j.queue_id WHERE f.box_id=b.id ORDER BY j.queue_id DESC LIMIT 1),
  'costs',(SELECT coalesce(jsonb_agg(to_jsonb(c)),'[]') FROM public.mp_shipping_cost_events c WHERE c.box_id=b.id),
  'audit',(SELECT coalesce(jsonb_agg(to_jsonb(a) ORDER BY a.id),'[]') FROM public.mp_shipping_audit a WHERE a.box_id=b.id),
  'sync',(SELECT coalesce(jsonb_agg(to_jsonb(d)),'[]') FROM public.mp_shipping_box_units u JOIN public.mp_commerce_shipment_delivery d
   ON (u.provider,u.site_key,u.assignment_reference)=(d.provider,d.site_key,d.movement_reference) WHERE u.box_id=b.id)) ORDER BY b.created_at DESC),'[]'))
 FROM public.mp_shipping_boxes b WHERE b.site_key=p->>'site_key'
 AND (coalesce(p->>'external_order_id','')='' OR b.external_order_id=p->>'external_order_id');
$$;
COMMIT;
