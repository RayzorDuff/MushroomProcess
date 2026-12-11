-- #127: legacy carrier records retain unknown provenance.
BEGIN;
ALTER TABLE public.mp_shipping_boxes
 ADD COLUMN carrier_environment text NOT NULL DEFAULT 'unknown'
  CHECK (carrier_environment IN ('unknown','tem','production','manual_actual')),
 ADD COLUMN carrier_receipt jsonb, ADD COLUMN quote_claim_id uuid;
ALTER TABLE public.mp_shipping_cost_events
 ADD COLUMN carrier_environment text NOT NULL DEFAULT 'unknown'
  CHECK (carrier_environment IN ('unknown','tem','production','manual_actual'));
ALTER TABLE public.mp_shipping_carrier_config
 ADD COLUMN environment text CHECK (environment IN ('tem','production')),
 ADD COLUMN heartbeat_at timestamptz,
 ADD COLUMN production_box_id uuid REFERENCES public.mp_shipping_boxes;
UPDATE public.mp_shipping_carrier_config SET enabled=false;
ALTER TABLE public.mp_shipping_carrier_config ADD CHECK (
 NOT enabled OR (environment IS NOT NULL AND (environment='tem' OR production_box_id IS NOT NULL))
);

CREATE OR REPLACE FUNCTION public.mp_shipping_carrier_enabled() RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT EXISTS (SELECT FROM public.mp_shipping_carrier_config
  WHERE enabled AND heartbeat_at > now()-interval '3 minutes');
$$;

CREATE FUNCTION public.mp_shipping_guard_carrier_box() RETURNS trigger LANGUAGE plpgsql
SET search_path=pg_catalog,pg_temp AS $$
BEGIN
 IF NEW.quote_requested AND NOT OLD.quote_requested AND NOT EXISTS (
  SELECT FROM public.mp_shipping_carrier_config c WHERE c.enabled
   AND c.heartbeat_at > now()-interval '3 minutes'
   AND (c.environment='tem' OR c.production_box_id=NEW.id)
 ) THEN RAISE EXCEPTION 'Carrier quote worker is unavailable for this box'; END IF;
 IF NEW.postage='approved' AND OLD.postage='none' THEN
  NEW.carrier_environment := NEW.quote->>'carrier_environment';
  IF NEW.carrier_environment IS NULL OR NEW.carrier_environment NOT IN ('tem','production')
   OR NOT EXISTS (SELECT FROM public.mp_shipping_carrier_config c
     WHERE c.enabled AND c.environment=NEW.carrier_environment
      AND (c.environment='tem' OR c.production_box_id=NEW.id))
   OR NOT public.mp_shipping_carrier_enabled() THEN
   RAISE EXCEPTION 'Fresh quote from the configured ready carrier worker required';
  END IF;
 ELSIF NEW.postage='manual' AND OLD.postage='none' THEN
  NEW.carrier_environment := 'manual_actual';
 ELSIF NEW.carrier_environment IS DISTINCT FROM OLD.carrier_environment AND NOT
  (OLD.postage='approved' AND NEW.postage='none' AND NEW.carrier_environment='unknown') THEN
  RAISE EXCEPTION 'Carrier environment is immutable after the purchase claim';
 END IF;
 IF OLD.carrier_receipt IS NOT NULL AND
  (NEW.carrier_receipt,NEW.label_sha256,NEW.label_pdf,NEW.purchase_id,NEW.carrier_reference,NEW.tracking,NEW.postage_amount)
  IS DISTINCT FROM
  (OLD.carrier_receipt,OLD.label_sha256,OLD.label_pdf,OLD.purchase_id,OLD.carrier_reference,OLD.tracking,OLD.postage_amount) THEN
  RAISE EXCEPTION 'Saved carrier purchase evidence is immutable';
 END IF;
 IF OLD.handover_at IS NULL AND NEW.handover_at IS NOT NULL AND NEW.method='shipping'
  AND NOT ((NEW.postage='purchased' AND NEW.carrier_environment='production' AND NEW.carrier_receipt IS NOT NULL AND NEW.last_error IS NULL)
    OR (NEW.postage='manual' AND NEW.carrier_environment='manual_actual')) THEN
  RAISE EXCEPTION 'Production postage or evidenced manual postage required for handover';
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER mp_shipping_guard_carrier_box BEFORE UPDATE ON public.mp_shipping_boxes
 FOR EACH ROW EXECUTE FUNCTION public.mp_shipping_guard_carrier_box();

CREATE FUNCTION public.mp_shipping_cost_provenance() RETURNS trigger LANGUAGE plpgsql
SET search_path=pg_catalog,pg_temp AS $$
BEGIN
 IF TG_OP='INSERT' THEN
  SELECT b.carrier_environment INTO STRICT NEW.carrier_environment FROM public.mp_shipping_boxes b WHERE b.id=NEW.box_id;
 ELSIF (NEW.carrier_environment,NEW.reference,NEW.box_id,NEW.kind,NEW.amount,NEW.currency,NEW.carrier_reference)
  IS DISTINCT FROM (OLD.carrier_environment,OLD.reference,OLD.box_id,OLD.kind,OLD.amount,OLD.currency,OLD.carrier_reference) THEN
  RAISE EXCEPTION 'Carrier cost evidence is immutable';
 END IF;
 IF NEW.acknowledged_at IS NOT NULL AND NEW.carrier_environment NOT IN ('production','manual_actual') THEN
  RAISE EXCEPTION 'Non-production postage cannot be acknowledged for accounting';
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER mp_shipping_cost_provenance BEFORE INSERT OR UPDATE ON public.mp_shipping_cost_events
 FOR EACH ROW EXECUTE FUNCTION public.mp_shipping_cost_provenance();

CREATE VIEW public.mp_shipping_actual_cost_events AS SELECT * FROM public.mp_shipping_cost_events
 WHERE carrier_environment IN ('production','manual_actual');
REVOKE ALL ON public.mp_shipping_actual_cost_events FROM PUBLIC;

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

CREATE OR REPLACE FUNCTION public.mp_shipping_worker(p jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,pg_temp AS $$
DECLARE b public.mp_shipping_boxes%ROWTYPE; act text:=p->>'action'; bytes bytea; q jsonb;
 env text:=p->>'environment'; cfg public.mp_shipping_carrier_config%ROWTYPE;
BEGIN
 IF env IS NULL OR env NOT IN ('tem','production') THEN RAISE EXCEPTION 'Explicit carrier environment required'; END IF;
 SELECT * INTO cfg FROM public.mp_shipping_carrier_config WHERE singleton;
 IF act IN ('next','heartbeat','quote') AND
  (cfg.enabled IS DISTINCT FROM true OR cfg.environment IS DISTINCT FROM env) THEN
  RAISE EXCEPTION 'Carrier worker disabled or environment mismatch';
 END IF;
 IF act='heartbeat' THEN
  UPDATE public.mp_shipping_carrier_config SET heartbeat_at=clock_timestamp()
   WHERE singleton AND enabled AND environment=env;
  RETURN jsonb_build_object('ok',true);
 END IF;
 IF act='next' THEN
  SELECT * INTO b FROM public.mp_shipping_boxes WHERE (env='tem' OR id=cfg.production_box_id)
   AND ((quote_requested AND postage='none' AND preparation='ready' AND method='shipping')
    OR (postage IN ('approved','cancel_requested') AND carrier_environment=env))
   ORDER BY created_at FOR UPDATE SKIP LOCKED LIMIT 1;
  IF NOT FOUND THEN RETURN '{}'::jsonb; END IF;
  -- Recheck order at purchase boundary; approval is not permission after cancellation.
  IF b.postage='approved' THEN
   PERFORM 1 FROM public.mp_commerce_orders o
    WHERE (o.provider,o.site_key,o.external_order_id)=(b.provider,b.site_key,b.external_order_id) FOR UPDATE;
  END IF;
  IF b.postage='approved' AND NOT EXISTS(SELECT 1 FROM public.mp_commerce_orders o WHERE
   (o.provider,o.site_key,o.external_order_id)=(b.provider,b.site_key,b.external_order_id) AND o.reservation_confirmed
    AND o.status IN ('processing','completed') AND o.snapshot->'refunds'='[]'::jsonb) THEN
   UPDATE public.mp_shipping_boxes SET postage='none',carrier_environment='unknown',quote=NULL,last_error='Order changed; review required' WHERE id=b.id;
   RETURN '{}'::jsonb;
  END IF;
  IF b.postage='approved' THEN
   IF b.preparation<>'ready' OR b.method<>'shipping' OR b.approved_at IS NULL
    OR b.quote->>'carrier_environment' IS DISTINCT FROM env
    OR (b.quote->>'version')::integer IS DISTINCT FROM b.version
    OR b.quote->>'service' IS DISTINCT FROM b.service
    OR b.quote->>'expires_at' IS NULL OR (b.quote->>'expires_at')::timestamptz<=now() THEN
    UPDATE public.mp_shipping_boxes SET postage='none',carrier_environment='unknown',quote=NULL,last_error='Quote expired; quote and approve again' WHERE id=b.id;
    RETURN '{}'::jsonb;
   END IF;
   UPDATE public.mp_shipping_boxes SET postage='purchasing' WHERE id=b.id;
  ELSIF b.postage='cancel_requested' THEN
   UPDATE public.mp_shipping_boxes SET postage='refund_pending' WHERE id=b.id;
  ELSE
   UPDATE public.mp_shipping_boxes SET quote_requested=false,quote_claim_id=gen_random_uuid()
    WHERE id=b.id RETURNING * INTO b;
  END IF;
  RETURN to_jsonb(b)-'label_pdf'-'carrier_receipt';
 END IF;
 SELECT * INTO STRICT b FROM public.mp_shipping_boxes WHERE id=(p->>'id')::uuid FOR UPDATE;
 IF act='quote' AND env='production' AND cfg.production_box_id IS DISTINCT FROM b.id THEN
  RAISE EXCEPTION 'Production box is outside the authorized scope';
 END IF;
 IF (act NOT IN ('quote','error') OR b.postage<>'none') AND b.carrier_environment IS DISTINCT FROM env THEN
  RAISE EXCEPTION 'Carrier operation environment mismatch';
 END IF;
 IF act <> 'inspect' AND p->>'purchase_id' IS DISTINCT FROM b.purchase_id::text THEN
  RAISE EXCEPTION 'Carrier operation identity mismatch';
 END IF;
 IF act='inspect' THEN RETURN to_jsonb(b)-'label_pdf'-'carrier_receipt';
 ELSIF act='quote' THEN
  IF b.postage<>'none' OR b.version IS DISTINCT FROM (p->>'version')::int OR b.preparation<>'ready' OR b.quote_requested
   OR b.quote_claim_id IS NULL OR p->>'quote_claim_id' IS DISTINCT FROM b.quote_claim_id::text THEN RAISE EXCEPTION 'Stale quote'; END IF;
  q:=p->'quote';
  IF coalesce(q->>'amount','') !~ '^[0-9]+(\.[0-9]{1,2})?$' OR coalesce(q->>'id','')='' OR q->>'service' IS DISTINCT FROM b.service THEN RAISE EXCEPTION 'Invalid carrier quote'; END IF;
  UPDATE public.mp_shipping_boxes SET quote=q||jsonb_build_object('version',b.version,'carrier_environment',env,'expires_at',now()+interval '10 minutes'),quote_claim_id=NULL,last_error=NULL WHERE id=b.id;
 ELSIF act='purchased' THEN
  IF b.postage='purchased' AND p->>'purchase_id'=b.purchase_id::text AND p->>'tracking'=b.tracking
   AND (p->>'amount')::numeric=b.postage_amount AND p->>'carrier_reference'=b.carrier_reference
   AND p->'carrier_receipt'=b.carrier_receipt
   AND encode(public.digest(decode(p->>'pdf_base64','base64'),'sha256'),'hex')=b.label_sha256 THEN
   RETURN jsonb_build_object('ok',true,'duplicate',true);
  END IF;
  IF b.postage NOT IN ('purchasing','uncertain') OR p->>'purchase_id' IS DISTINCT FROM b.purchase_id::text THEN RAISE EXCEPTION 'Purchase identity/state mismatch'; END IF;
  bytes:=decode(p->>'pdf_base64','base64');
  IF bytes IS NULL OR jsonb_typeof(p->'carrier_receipt') IS DISTINCT FROM 'object'
   OR p->'carrier_receipt'->>'trackingNumber' IS DISTINCT FROM p->>'tracking'
   OR (p->'carrier_receipt'->>'postage')::numeric IS DISTINCT FROM (p->>'amount')::numeric
   OR length(bytes)>2097152 OR substring(bytes FROM 1 FOR 5)<>decode('255044462d','hex')
   OR coalesce(p->>'tracking','')='' OR coalesce(p->>'carrier_reference','')=''
   OR coalesce(p->>'amount','') !~ '^[0-9]+(\.[0-9]{1,2})?$' THEN RAISE EXCEPTION 'Valid persisted PDF and carrier receipt required'; END IF;
  UPDATE public.mp_shipping_boxes SET postage='purchased',carrier='USPS',tracking=p->>'tracking',carrier_reference=p->>'carrier_reference',
   postage_amount=(p->>'amount')::numeric,carrier_receipt=p->'carrier_receipt',label_pdf=bytes,label_sha256=encode(public.digest(bytes,'sha256'),'hex'),
   last_error=CASE WHEN (p->>'amount')::numeric<>(b.quote->>'amount')::numeric THEN 'Carrier charged a different amount; review before printing' ELSE NULL END WHERE id=b.id;
  INSERT INTO public.mp_shipping_cost_events(reference,box_id,kind,amount,carrier_reference)
   VALUES(b.purchase_id::text,b.id,'postage',(p->>'amount')::numeric,p->>'carrier_reference') ON CONFLICT DO NOTHING;
 ELSIF act='cancelled' THEN
  IF b.postage='cancelled' AND p->>'status'='CANCELED' THEN RETURN jsonb_build_object('ok',true,'duplicate',true); END IF;
  IF b.postage<>'refund_pending' THEN RAISE EXCEPTION 'Cancellation not pending'; END IF;
  IF p->>'status'='CANCELED' THEN UPDATE public.mp_shipping_boxes SET postage='cancelled' WHERE id=b.id;
  ELSE UPDATE public.mp_shipping_boxes SET last_error='Refund pending carrier confirmation',refund_reference=coalesce(p->>'disputeId',refund_reference) WHERE id=b.id; END IF;
 ELSIF act='refund_confirmed' THEN
  IF b.postage NOT IN ('refund_pending','cancelled','refunded') OR coalesce(p->>'carrier_reference','')=''
   OR (p->>'amount')::numeric IS DISTINCT FROM b.postage_amount THEN RAISE EXCEPTION 'Confirmed full carrier refund evidence required'; END IF;
  INSERT INTO public.mp_shipping_cost_events(reference,box_id,kind,amount,carrier_reference)
   VALUES(b.purchase_id::text||':refund',b.id,'refund',b.postage_amount,p->>'carrier_reference') ON CONFLICT DO NOTHING;
  UPDATE public.mp_shipping_boxes SET postage='refunded' WHERE id=b.id;
 ELSIF act='error' THEN
  IF b.postage='none' AND (b.quote_claim_id IS NULL OR p->>'quote_claim_id' IS DISTINCT FROM b.quote_claim_id::text) THEN
   RETURN jsonb_build_object('ok',true,'stale',true);
  END IF;
  UPDATE public.mp_shipping_boxes SET last_error=CASE WHEN postage='purchased' THEN last_error ELSE left(p->>'error',500) END,postage=CASE WHEN postage='purchasing' THEN 'uncertain' ELSE postage END WHERE id=b.id;
 ELSE RAISE EXCEPTION 'Unsupported worker action'; END IF;
 INSERT INTO public.mp_shipping_audit(box_id,action,operator,detail) VALUES(b.id,act,'carrier-worker',p-'pdf_base64'-'carrier_receipt');
 RETURN jsonb_build_object('ok',true);
END $$;

REVOKE ALL ON FUNCTION public.mp_shipping_worker(jsonb) FROM PUBLIC;

COMMIT;
