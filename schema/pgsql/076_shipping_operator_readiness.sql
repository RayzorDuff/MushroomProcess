-- #144: Surface operator readiness without returning claims, configuration IDs, or label bytes.
BEGIN;
SET LOCAL lock_timeout='10s';
SELECT pg_advisory_xact_lock(520052);
DO $$
BEGIN
 IF to_regprocedure('public.mp_shipping_list(jsonb)') IS NULL OR
    NOT EXISTS (SELECT FROM pg_catalog.pg_attribute
      WHERE attrelid=to_regclass('public.mp_shipping_boxes') AND attname='quote_claim_id' AND NOT attisdropped) THEN
   RAISE EXCEPTION 'Install 072_usps_carrier_provenance.sql before shipping operator readiness';
 END IF;
END $$;

-- Package edits supersede queued and claimed quotes. A late quote still fails
-- the existing worker's version and claim checks.
CREATE FUNCTION public.mp_shipping_clear_changed_quote() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
 NEW.quote_claim_id := NULL;
 NEW.quote_requested := false;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.mp_shipping_clear_changed_quote() FROM PUBLIC;
CREATE TRIGGER mp_shipping_clear_changed_quote BEFORE UPDATE OF version ON public.mp_shipping_boxes
 FOR EACH ROW WHEN (NEW.version IS DISTINCT FROM OLD.version)
 EXECUTE FUNCTION public.mp_shipping_clear_changed_quote();

CREATE OR REPLACE FUNCTION public.mp_shipping_list(p jsonb) RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER
SET search_path=pg_catalog,pg_temp AS $$
 SELECT jsonb_build_object('carrier_enabled',public.mp_shipping_carrier_enabled(),'carrier_readiness',(SELECT jsonb_build_object('environment',environment,'configured',enabled,'worker_heartbeat_at',heartbeat_at)
   FROM public.mp_shipping_carrier_config WHERE singleton),'assignments',(SELECT coalesce(jsonb_agg(to_jsonb(a)||public.mp_shipping_unit_display(a)||jsonb_build_object('box_id',u.box_id)),'[]')
  FROM public.mp_commerce_inventory_assignments a LEFT JOIN public.mp_shipping_box_units u
   ON (a.provider,a.site_key,a.reference)=(u.provider,u.site_key,u.assignment_reference)
  WHERE a.site_key=p->>'site_key' AND a.external_order_id=p->>'external_order_id' AND a.handoff_at IS NULL),
 'boxes',coalesce(jsonb_agg(to_jsonb(b)-'label_pdf'-'label_sha256'-'carrier_receipt'-'quote_claim_id' ||
  jsonb_build_object(
  'carrier_scope_allowed',coalesce((SELECT c.environment='tem' OR c.production_box_id=b.id
    FROM public.mp_shipping_carrier_config c WHERE c.singleton),false),
  'quote_processing',b.quote_claim_id IS NOT NULL AND b.postage='none'
    AND b.preparation='ready' AND NOT b.quote_requested AND b.last_error IS NULL,
  'carrier_artifact',b.label_pdf IS NOT NULL,
  'print_pending',EXISTS (SELECT FROM public.mp_shipping_print_jobs j JOIN public.print_queue q
    ON q.nocopk=j.queue_id WHERE j.box_id=b.id AND q.print_status IN ('Queued','Printing')),
  'units',(SELECT coalesce(jsonb_agg(public.mp_shipping_unit_display(a)||jsonb_build_object('product_code',a.product_code)),'[]') FROM public.mp_shipping_box_units u JOIN public.mp_commerce_inventory_assignments a ON (a.provider,a.site_key,a.reference)=(u.provider,u.site_key,u.assignment_reference) WHERE u.box_id=b.id),
  'internal_print', (SELECT jsonb_build_object('kind',f.kind,'status',q.print_status)
     FROM public.mp_shipping_internal_labels f JOIN public.mp_shipping_print_jobs j ON j.artifact_id=f.id
     JOIN public.print_queue q ON q.nocopk=j.queue_id WHERE f.box_id=b.id ORDER BY j.queue_id DESC LIMIT 1),
  'costs',(SELECT coalesce(jsonb_agg(to_jsonb(c)),'[]') FROM public.mp_shipping_cost_events c WHERE c.box_id=b.id),
  'audit',(SELECT coalesce(jsonb_agg(to_jsonb(a) ORDER BY a.id DESC),'[]') FROM public.mp_shipping_audit a WHERE a.box_id=b.id),
  'sync',(SELECT coalesce(jsonb_agg(to_jsonb(d)),'[]') FROM public.mp_shipping_box_units u JOIN public.mp_commerce_shipment_delivery d
   ON (u.provider,u.site_key,u.assignment_reference)=(d.provider,d.site_key,d.movement_reference) WHERE u.box_id=b.id)) ORDER BY b.created_at DESC),'[]'))
 FROM public.mp_shipping_boxes b WHERE b.site_key=p->>'site_key'
 AND (coalesce(p->>'external_order_id','')='' OR b.external_order_id=p->>'external_order_id');
$$;
COMMIT;
