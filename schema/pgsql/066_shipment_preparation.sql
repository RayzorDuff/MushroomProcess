-- #127: physical boxes reference existing inventory assignments, never stock again.
BEGIN;
CREATE TABLE public.mp_shipping_boxes (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 provider text NOT NULL, site_key text NOT NULL, external_order_id text NOT NULL,
 reference text NOT NULL, method text NOT NULL CHECK(method IN ('shipping','pickup','local_delivery')),
 preparation text NOT NULL DEFAULT 'draft' CHECK(preparation IN ('draft','ready')),
 details jsonb NOT NULL DEFAULT '{}', version integer NOT NULL DEFAULT 1,
 quote_requested boolean NOT NULL DEFAULT false, quote jsonb,
 postage text NOT NULL DEFAULT 'none' CHECK(postage IN ('none','approved','purchasing','uncertain','purchased','manual','cancel_requested','refund_pending','cancelled','refunded')),
 purchase_id uuid NOT NULL DEFAULT gen_random_uuid(), approved_by text, approved_at timestamptz,
 carrier text, service text, tracking text, postage_amount numeric(12,2), carrier_reference text,
 label_pdf bytea, label_sha256 text, print_state text NOT NULL DEFAULT 'unqueued',
 handover_at timestamptz, delivered_at timestamptz, delivery_note text,
 pickup_note text, last_error text, created_by text NOT NULL, created_at timestamptz NOT NULL DEFAULT now(),
 UNIQUE(provider,site_key,reference), UNIQUE(carrier,tracking),
 FOREIGN KEY(provider,site_key,external_order_id) REFERENCES public.mp_commerce_orders
);
CREATE TABLE public.mp_shipping_box_units (
 box_id uuid NOT NULL REFERENCES public.mp_shipping_boxes,
 provider text NOT NULL, site_key text NOT NULL, assignment_reference text NOT NULL,
 PRIMARY KEY(provider,site_key,assignment_reference),
 FOREIGN KEY(provider,site_key,assignment_reference) REFERENCES public.mp_commerce_inventory_assignments(provider,site_key,reference)
);
CREATE TABLE public.mp_shipping_audit (
 id bigserial PRIMARY KEY, box_id uuid NOT NULL REFERENCES public.mp_shipping_boxes,
 action text NOT NULL, operator text NOT NULL, detail jsonb NOT NULL, created_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE public.mp_shipping_print_jobs (
 queue_id bigint PRIMARY KEY REFERENCES public.print_queue, box_id uuid NOT NULL REFERENCES public.mp_shipping_boxes,
 token uuid, claimed_by text, result text, created_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE public.mp_shipping_cost_events (
 reference text PRIMARY KEY, box_id uuid NOT NULL REFERENCES public.mp_shipping_boxes,
 kind text NOT NULL CHECK(kind IN ('postage','refund')), amount numeric(12,2) NOT NULL CHECK(amount>=0),
 currency text NOT NULL DEFAULT 'USD', carrier_reference text NOT NULL,
 acknowledged_at timestamptz, attempts integer NOT NULL DEFAULT 0, last_error text
);
REVOKE ALL ON public.mp_shipping_boxes,public.mp_shipping_box_units,public.mp_shipping_audit,
 public.mp_shipping_print_jobs,public.mp_shipping_cost_events FROM PUBLIC;

-- No label bytes in an operator-facing read. Queues are facility-wide or scoped to an order.
CREATE FUNCTION public.mp_shipping_list(p jsonb) RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER
SET search_path=pg_catalog,pg_temp AS $$
 SELECT jsonb_build_object('assignments',(SELECT coalesce(jsonb_agg(to_jsonb(a)||jsonb_build_object('box_id',u.box_id)),'[]')
  FROM public.mp_commerce_inventory_assignments a LEFT JOIN public.mp_shipping_box_units u
   ON (a.provider,a.site_key,a.reference)=(u.provider,u.site_key,u.assignment_reference)
  WHERE a.site_key=p->>'site_key' AND a.external_order_id=p->>'external_order_id' AND a.handoff_at IS NULL),
 'boxes',coalesce(jsonb_agg(to_jsonb(b)-'label_pdf'-'label_sha256' ||
  jsonb_build_object('units',(SELECT coalesce(jsonb_agg(to_jsonb(u)),'[]') FROM public.mp_shipping_box_units u WHERE u.box_id=b.id),
  'costs',(SELECT coalesce(jsonb_agg(to_jsonb(c)),'[]') FROM public.mp_shipping_cost_events c WHERE c.box_id=b.id),
  'audit',(SELECT coalesce(jsonb_agg(to_jsonb(a) ORDER BY a.id),'[]') FROM public.mp_shipping_audit a WHERE a.box_id=b.id),
  'sync',(SELECT coalesce(jsonb_agg(to_jsonb(d)),'[]') FROM public.mp_shipping_box_units u JOIN public.mp_commerce_shipment_delivery d
   ON (u.provider,u.site_key,u.assignment_reference)=(d.provider,d.site_key,d.movement_reference) WHERE u.box_id=b.id)) ORDER BY b.created_at DESC),'[]'))
 FROM public.mp_shipping_boxes b WHERE b.site_key=p->>'site_key'
 AND (coalesce(p->>'external_order_id','')='' OR b.external_order_id=p->>'external_order_id');
$$;

CREATE FUNCTION public.mp_shipping_action(p jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,pg_temp AS $$
DECLARE b public.mp_shipping_boxes%ROWTYPE; a public.mp_commerce_inventory_assignments%ROWTYPE;
 o public.mp_commerce_orders%ROWTYPE; act text:=p->>'action'; who text:=btrim(p->>'operator');
 ref text; unit jsonb; qid bigint; detail jsonb:=p->'details';
BEGIN
 PERFORM pg_advisory_xact_lock(520052);
 IF coalesce(who,'')='' THEN RAISE EXCEPTION 'Authenticated operator required'; END IF;
 IF act='create' THEN
  SELECT * INTO STRICT o FROM public.mp_commerce_orders WHERE provider=p->>'provider' AND site_key=p->>'site_key'
   AND external_order_id=p->>'external_order_id' FOR UPDATE;
  IF NOT o.reservation_confirmed OR o.status NOT IN ('processing','completed') OR jsonb_array_length(o.snapshot->'refunds')<>0 THEN
   RAISE EXCEPTION 'Confirmed active unrefunded order required'; END IF;
  IF coalesce(p->>'reference','') !~ '^[A-Za-z0-9_.:-]{1,120}$' OR p->>'method' NOT IN ('shipping','pickup','local_delivery') THEN
   RAISE EXCEPTION 'Stable box reference and method required'; END IF;
  SELECT * INTO b FROM public.mp_shipping_boxes WHERE provider=o.provider AND site_key=o.site_key AND reference=p->>'reference';
  IF FOUND THEN
   IF b.external_order_id<>o.external_order_id OR b.method<>p->>'method' THEN RAISE EXCEPTION 'Box identity conflict'; END IF;
   RETURN jsonb_build_object('ok',true,'id',b.id,'duplicate',true);
  END IF;
  INSERT INTO public.mp_shipping_boxes(provider,site_key,external_order_id,reference,method,created_by)
   VALUES(o.provider,o.site_key,o.external_order_id,p->>'reference',p->>'method',who) RETURNING * INTO b;
 ELSE
  SELECT * INTO STRICT b FROM public.mp_shipping_boxes WHERE id=(p->>'id')::uuid AND site_key=p->>'site_key' FOR UPDATE;
  IF act NOT IN ('note','delivered','confirm_print','reprint') THEN
   SELECT * INTO STRICT o FROM public.mp_commerce_orders WHERE (provider,site_key,external_order_id)=(b.provider,b.site_key,b.external_order_id) FOR UPDATE;
   IF o.status NOT IN ('processing','completed') OR NOT o.reservation_confirmed OR jsonb_array_length(o.snapshot->'refunds')<>0 THEN
    RAISE EXCEPTION 'Order now needs review'; END IF;
  END IF;
 END IF;
 IF act='release_box' THEN
  IF b.handover_at IS NOT NULL OR b.postage NOT IN ('none','cancelled','refunded') OR coalesce(btrim(p->>'reason'),'')='' THEN
   RAISE EXCEPTION 'Unused box, confirmed cancellation/refund and replacement/repack reason required'; END IF;
  DELETE FROM public.mp_shipping_box_units WHERE box_id=b.id;
  UPDATE public.mp_shipping_boxes SET preparation='draft',quote=NULL,quote_requested=false,version=version+1 WHERE id=b.id;
 ELSIF act='reopen' THEN
  IF b.postage<>'none' OR b.handover_at IS NOT NULL THEN RAISE EXCEPTION 'Only unpurchased boxes can reopen'; END IF;
  UPDATE public.mp_shipping_boxes SET preparation='draft',quote=NULL,version=version+1 WHERE id=b.id;
 ELSIF act='units' THEN
  IF b.preparation<>'draft' OR b.postage<>'none' THEN RAISE EXCEPTION 'Only draft boxes can change units'; END IF;
  IF jsonb_typeof(p->'references') IS DISTINCT FROM 'array' OR jsonb_array_length(p->'references')=0 THEN
   RAISE EXCEPTION 'Select assigned units'; END IF;
  DELETE FROM public.mp_shipping_box_units WHERE box_id=b.id;
  FOR ref IN SELECT jsonb_array_elements_text(p->'references') LOOP
   SELECT * INTO STRICT a FROM public.mp_commerce_inventory_assignments WHERE provider=b.provider AND site_key=b.site_key AND reference=ref FOR UPDATE;
   IF a.external_order_id<>b.external_order_id OR a.delivery_method<>b.method OR a.handoff_at IS NOT NULL THEN
    RAISE EXCEPTION 'Assignment does not belong to this order, method or pending handover'; END IF;
   INSERT INTO public.mp_shipping_box_units VALUES(b.id,b.provider,b.site_key,ref);
  END LOOP;
 ELSIF act='prepare' THEN
  IF b.postage<>'none' OR b.handover_at IS NOT NULL THEN RAISE EXCEPTION 'Postage already approved or purchased'; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.mp_shipping_box_units WHERE box_id=b.id) THEN RAISE EXCEPTION 'Assign physical units to the box first'; END IF;
  IF b.method='shipping' THEN
   IF coalesce(detail->>'weight_oz','') !~ '^[0-9]+(\.[0-9]+)?$' OR (detail->>'weight_oz')::numeric<=0
    OR (detail->>'weight_oz')::numeric>1120 OR coalesce(detail->>'length','') !~ '^[0-9]+(\.[0-9]+)?$'
    OR coalesce(detail->>'width','') !~ '^[0-9]+(\.[0-9]+)?$' OR coalesce(detail->>'height','') !~ '^[0-9]+(\.[0-9]+)?$'
    OR (detail->>'length')::numeric<=0 OR (detail->>'width')::numeric<=0 OR (detail->>'height')::numeric<=0
    OR coalesce(detail->>'service','') NOT IN ('USPS_GROUND_ADVANTAGE','PRIORITY_MAIL','PRIORITY_MAIL_EXPRESS','MANUAL')
    OR coalesce(detail->'to_address'->>'ZIPCode','') !~ '^[0-9]{5}$'
    OR coalesce(detail->'to_address'->>'streetAddress','')='' OR coalesce(detail->'to_address'->>'state','') !~ '^[A-Z]{2}$'
    OR coalesce(detail->'to_address'->>'city','')='' OR coalesce(detail->'to_address'->>'firstName','')=''
    OR coalesce(detail->>'checkout_charge','') !~ '^[0-9]+(\.[0-9]{1,2})?$'
    OR coalesce(detail->>'address_source','')='' THEN RAISE EXCEPTION 'Domestic address, source, checkout charge, service and measured dimensions/weight required'; END IF;
  END IF;
  UPDATE public.mp_shipping_boxes SET details=detail,service=detail->>'service',preparation='ready',version=version+1,quote=NULL,quote_requested=false WHERE id=b.id;
 ELSIF act='quote' THEN
  IF b.method<>'shipping' OR b.preparation<>'ready' OR b.postage<>'none' OR b.service NOT IN ('USPS_GROUND_ADVANTAGE','PRIORITY_MAIL','PRIORITY_MAIL_EXPRESS') THEN RAISE EXCEPTION 'Prepared shipping box without postage required'; END IF;
  UPDATE public.mp_shipping_boxes SET quote_requested=true,last_error=NULL WHERE id=b.id;
 ELSIF act='approve' THEN
  IF b.postage NOT IN ('none','approved') OR b.quote IS NULL OR (b.quote->>'expires_at')::timestamptz<now()
   OR (b.quote->>'version')::int<>b.version OR p->>'quote_id' IS DISTINCT FROM b.quote->>'id'
   OR p->>'amount' IS DISTINCT FROM b.quote->>'amount' OR p->>'service' IS DISTINCT FROM b.service
   OR p->>'reviewed_rate_difference' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'Review fresh quote, service and actual amount before approval'; END IF;
  IF b.postage='approved' THEN RETURN jsonb_build_object('ok',true,'id',b.id,'duplicate',true); END IF;
  UPDATE public.mp_shipping_boxes SET postage='approved',approved_by=who,approved_at=now(),carrier='USPS' WHERE id=b.id;
 ELSIF act='manual' THEN
  IF b.postage='manual' AND (b.carrier,b.tracking,b.postage_amount)=(p->>'carrier',p->>'tracking',(p->>'amount')::numeric) THEN
   RETURN jsonb_build_object('ok',true,'id',b.id,'duplicate',true); END IF;
  IF b.postage<>'none' OR b.preparation<>'ready' OR b.method<>'shipping' OR coalesce(btrim(p->>'carrier'),'')=''
   OR coalesce(btrim(p->>'tracking'),'')='' OR coalesce(p->>'amount','') !~ '^[0-9]+(\.[0-9]{1,2})?$'
   OR coalesce(btrim(p->>'purchase_reference'),'')='' THEN RAISE EXCEPTION 'Prepared box and manual purchase receipt required'; END IF;
  UPDATE public.mp_shipping_boxes SET postage='manual',carrier=p->>'carrier',service=coalesce(nullif(p->>'service',''),service),tracking=p->>'tracking',postage_amount=(p->>'amount')::numeric,
   carrier_reference=p->>'purchase_reference' WHERE id=b.id;
  INSERT INTO public.mp_shipping_cost_events(reference,box_id,kind,amount,carrier_reference)
   VALUES(b.purchase_id::text,b.id,'postage',(p->>'amount')::numeric,p->>'purchase_reference');
 ELSIF act IN ('print','reprint') THEN
  IF b.postage<>'purchased' OR b.label_pdf IS NULL OR b.handover_at IS NOT NULL THEN RAISE EXCEPTION 'Persisted valid label required'; END IF;
  IF EXISTS(SELECT 1 FROM public.mp_shipping_print_jobs j JOIN public.print_queue q ON q.nocopk=j.queue_id
    WHERE j.box_id=b.id AND q.print_status IN ('Queued','Printing')) THEN RAISE EXCEPTION 'Print already queued or in flight; inspect before reprint'; END IF;
  IF act='reprint' AND coalesce(btrim(p->>'reason'),'')='' THEN RAISE EXCEPTION 'Operator reprint reason required'; END IF;
  IF act='print' AND b.print_state<>'unqueued' THEN RAISE EXCEPTION 'Use deliberate reprint with reason'; END IF;
  INSERT INTO public.print_queue(print_id,source_kind,label_type,print_status,created_at)
   VALUES('SHIP-'||gen_random_uuid()::text,'shipping','Shipping_4x6','Queued',now()) RETURNING nocopk INTO qid;
  INSERT INTO public.mp_shipping_print_jobs(queue_id,box_id) VALUES(qid,b.id);
  UPDATE public.mp_shipping_boxes SET print_state='queued' WHERE id=b.id;
 ELSIF act='recover_print' THEN
  IF p->>'operator_confirmed_idle' IS DISTINCT FROM 'true' OR coalesce(btrim(p->>'reason'),'')='' THEN RAISE EXCEPTION 'Check printer idle and actual output, then record recovery reason'; END IF;
  UPDATE public.print_queue q SET print_status='Error',error_msg=p->>'reason' FROM public.mp_shipping_print_jobs j
   WHERE j.box_id=b.id AND q.nocopk=j.queue_id AND q.print_status='Printing';
  UPDATE public.mp_shipping_print_jobs SET result='failed' WHERE box_id=b.id AND result IS NULL AND token IS NOT NULL;
  UPDATE public.mp_shipping_boxes SET print_state='failed' WHERE id=b.id;
 ELSIF act='accept_variance' THEN
  IF b.postage<>'purchased' OR coalesce(btrim(p->>'reason'),'')='' THEN RAISE EXCEPTION 'Purchased label and variance review reason required'; END IF;
  UPDATE public.mp_shipping_boxes SET last_error=NULL WHERE id=b.id;
 ELSIF act='confirm_print' THEN
  IF b.print_state<>'submitted' THEN RAISE EXCEPTION 'Driver submission required; resolve failures first'; END IF;
  UPDATE public.mp_shipping_boxes SET print_state='confirmed' WHERE id=b.id;
 ELSIF act='handover' THEN
  IF b.handover_at IS NOT NULL THEN RETURN jsonb_build_object('ok',true,'id',b.id,'duplicate',true); END IF;
  IF b.preparation<>'ready' OR (b.method='shipping' AND (b.postage NOT IN ('purchased','manual')
    OR (b.postage='purchased' AND b.print_state<>'confirmed'))) OR coalesce(btrim(p->>'reason'),'')='' THEN
   RAISE EXCEPTION 'Ready package, valid postage, confirmed print and actual handover evidence required'; END IF;
  UPDATE public.mp_shipping_boxes SET handover_at=now(),delivery_note=p->>'reason' WHERE id=b.id;
  UPDATE public.mp_commerce_inventory_assignments assn SET handoff_at=now(),carrier=b.carrier,tracking_number=b.tracking,label_reference=b.carrier_reference
   FROM public.mp_shipping_box_units u WHERE u.box_id=b.id AND (assn.provider,assn.site_key,assn.reference)=(u.provider,u.site_key,u.assignment_reference);
  UPDATE public.mp_commerce_packages k SET tracking=jsonb_build_object('carrier',b.carrier,'service',b.service,'tracking_number',b.tracking,'label_status',b.postage)
   FROM public.mp_shipping_box_units u WHERE u.box_id=b.id AND (k.provider,k.site_key,k.reference)=(u.provider,u.site_key,u.assignment_reference);
  INSERT INTO public.mp_commerce_shipment_delivery(provider,site_key,movement_reference,target)
   SELECT u.provider,u.site_key,u.assignment_reference,t.target FROM public.mp_shipping_box_units u CROSS JOIN (VALUES('woo'),('erp')) t(target)
   WHERE u.box_id=b.id ON CONFLICT DO NOTHING;
 ELSIF act='delivered' THEN
  IF b.handover_at IS NULL OR coalesce(btrim(p->>'reason'),'')='' THEN RAISE EXCEPTION 'Actual handover and delivery/collection evidence required'; END IF;
  UPDATE public.mp_shipping_boxes SET delivered_at=coalesce(delivered_at,now()),delivery_note=p->>'reason' WHERE id=b.id;
 ELSIF act='note' THEN
  IF coalesce(btrim(p->>'reason'),'')='' THEN RAISE EXCEPTION 'Pickup confirmation, drop-off or exception note required'; END IF;
  UPDATE public.mp_shipping_boxes SET pickup_note=p->>'reason' WHERE id=b.id;
 ELSIF act='cancel' THEN
  IF b.handover_at IS NOT NULL OR b.postage<>'purchased' OR coalesce(btrim(p->>'reason'),'')='' THEN RAISE EXCEPTION 'Unused purchased label and cancellation reason required'; END IF;
  IF EXISTS(SELECT 1 FROM public.mp_shipping_print_jobs j JOIN public.print_queue q ON q.nocopk=j.queue_id WHERE j.box_id=b.id AND q.print_status='Printing') THEN
   RAISE EXCEPTION 'Resolve in-flight print before cancellation'; END IF;
  UPDATE public.print_queue q SET print_status='Error',error_msg='Label cancellation requested' FROM public.mp_shipping_print_jobs j WHERE j.box_id=b.id AND q.nocopk=j.queue_id AND q.print_status='Queued';
  UPDATE public.mp_shipping_boxes SET postage='cancel_requested' WHERE id=b.id;
 ELSIF act NOT IN ('create','units') THEN RAISE EXCEPTION 'Unsupported shipping action';
 END IF;
 INSERT INTO public.mp_shipping_audit(box_id,action,operator,detail) VALUES(b.id,act,who,p-'pdf_base64');
 RETURN jsonb_build_object('ok',true,'id',b.id);
END $$;

-- Server-only worker callbacks. API failure after a claim cannot make a purchase retryable.
CREATE FUNCTION public.mp_shipping_worker(p jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,pg_temp AS $$
DECLARE b public.mp_shipping_boxes%ROWTYPE; act text:=p->>'action'; bytes bytea; q jsonb;
BEGIN
 IF act='next' THEN
  SELECT * INTO b FROM public.mp_shipping_boxes WHERE quote_requested OR postage IN ('approved','cancel_requested') ORDER BY created_at FOR UPDATE SKIP LOCKED LIMIT 1;
  IF NOT FOUND THEN RETURN '{}'::jsonb; END IF;
  -- Recheck order at purchase boundary; approval is not permission after cancellation.
  IF b.postage='approved' AND NOT EXISTS(SELECT 1 FROM public.mp_commerce_orders o WHERE
   (o.provider,o.site_key,o.external_order_id)=(b.provider,b.site_key,b.external_order_id) AND o.reservation_confirmed
    AND o.status IN ('processing','completed') AND jsonb_array_length(o.snapshot->'refunds')=0) THEN
   UPDATE public.mp_shipping_boxes SET postage='none',quote=NULL,last_error='Order changed; review required' WHERE id=b.id;
   RETURN '{}'::jsonb;
  END IF;
  IF b.postage='approved' THEN
   IF (b.quote->>'expires_at')::timestamptz<now() THEN
    UPDATE public.mp_shipping_boxes SET postage='none',quote=NULL,last_error='Quote expired; quote and approve again' WHERE id=b.id;
    RETURN '{}'::jsonb;
   END IF;
   UPDATE public.mp_shipping_boxes SET postage='purchasing' WHERE id=b.id;
  ELSIF b.postage='cancel_requested' THEN
   UPDATE public.mp_shipping_boxes SET postage='refund_pending' WHERE id=b.id;
  ELSE UPDATE public.mp_shipping_boxes SET quote_requested=false WHERE id=b.id;
  END IF;
  RETURN to_jsonb(b)-'label_pdf';
 END IF;
 SELECT * INTO STRICT b FROM public.mp_shipping_boxes WHERE id=(p->>'id')::uuid FOR UPDATE;
 IF act='quote' THEN
  IF b.postage<>'none' OR b.version<>(p->>'version')::int THEN RAISE EXCEPTION 'Stale quote'; END IF;
  q:=p->'quote';
  IF coalesce(q->>'amount','') !~ '^[0-9]+(\.[0-9]{1,2})?$' OR coalesce(q->>'id','')='' OR q->>'service' IS DISTINCT FROM b.service THEN RAISE EXCEPTION 'Invalid carrier quote'; END IF;
  UPDATE public.mp_shipping_boxes SET quote=q||jsonb_build_object('version',b.version,'expires_at',now()+interval '10 minutes'),last_error=NULL WHERE id=b.id;
 ELSIF act='purchased' THEN
  IF b.postage NOT IN ('purchasing','uncertain') OR p->>'purchase_id' IS DISTINCT FROM b.purchase_id::text THEN RAISE EXCEPTION 'Purchase identity/state mismatch'; END IF;
  bytes:=decode(p->>'pdf_base64','base64');
  IF length(bytes)>2097152 OR substring(bytes FROM 1 FOR 5)<>decode('255044462d','hex')
   OR coalesce(p->>'tracking','')='' OR coalesce(p->>'carrier_reference','')=''
   OR coalesce(p->>'amount','') !~ '^[0-9]+(\.[0-9]{1,2})?$' THEN RAISE EXCEPTION 'Valid persisted PDF and carrier receipt required'; END IF;
  UPDATE public.mp_shipping_boxes SET postage='purchased',carrier='USPS',tracking=p->>'tracking',carrier_reference=p->>'carrier_reference',
   postage_amount=(p->>'amount')::numeric,label_pdf=bytes,label_sha256=encode(public.digest(bytes,'sha256'),'hex'),
   last_error=CASE WHEN (p->>'amount')::numeric<>(b.quote->>'amount')::numeric THEN 'Carrier charged a different amount; review before printing' ELSE NULL END WHERE id=b.id;
  INSERT INTO public.mp_shipping_cost_events(reference,box_id,kind,amount,carrier_reference)
   VALUES(b.purchase_id::text,b.id,'postage',(p->>'amount')::numeric,p->>'carrier_reference') ON CONFLICT DO NOTHING;
 ELSIF act='cancelled' THEN
  IF b.postage<>'refund_pending' THEN RAISE EXCEPTION 'Cancellation not pending'; END IF;
  IF p->>'status'='CANCELED' THEN UPDATE public.mp_shipping_boxes SET postage='cancelled' WHERE id=b.id;
  ELSE UPDATE public.mp_shipping_boxes SET last_error='Refund pending carrier confirmation',carrier_reference=coalesce(p->>'disputeId',carrier_reference) WHERE id=b.id; END IF;
 ELSIF act='refund_confirmed' THEN
  IF b.postage NOT IN ('refund_pending','cancelled','refunded') OR coalesce(p->>'carrier_reference','')=''
   OR (p->>'amount')::numeric IS DISTINCT FROM b.postage_amount THEN RAISE EXCEPTION 'Confirmed full carrier refund evidence required'; END IF;
  INSERT INTO public.mp_shipping_cost_events(reference,box_id,kind,amount,carrier_reference)
   VALUES(b.purchase_id::text||':refund',b.id,'refund',b.postage_amount,p->>'carrier_reference') ON CONFLICT DO NOTHING;
  UPDATE public.mp_shipping_boxes SET postage='refunded' WHERE id=b.id;
 ELSIF act='error' THEN
  UPDATE public.mp_shipping_boxes SET last_error=left(p->>'error',500),postage=CASE WHEN postage='purchasing' THEN 'uncertain' ELSE postage END WHERE id=b.id;
 ELSE RAISE EXCEPTION 'Unsupported worker action'; END IF;
 INSERT INTO public.mp_shipping_audit(box_id,action,operator,detail) VALUES(b.id,act,'carrier-worker',p-'pdf_base64');
 RETURN jsonb_build_object('ok',true);
END $$;

-- Same print_queue and daemon, with atomic shipping claim and immutable artifact.
CREATE FUNCTION public.mp_shipping_print(p jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,pg_temp AS $$
DECLARE job public.mp_shipping_print_jobs%ROWTYPE; b public.mp_shipping_boxes%ROWTYPE; claim_token uuid;
BEGIN
 IF coalesce(p->>'daemon','')='' THEN RAISE EXCEPTION 'Daemon identity required'; END IF;
 IF p->>'action'='claim' THEN
  SELECT j.* INTO job FROM public.mp_shipping_print_jobs j JOIN public.print_queue q ON q.nocopk=j.queue_id
   JOIN public.mp_shipping_boxes bx ON bx.id=j.box_id WHERE q.print_status='Queued' AND bx.postage='purchased' AND bx.last_error IS NULL
   ORDER BY j.queue_id FOR UPDATE OF j,q SKIP LOCKED LIMIT 1;
  IF NOT FOUND THEN RETURN '{}'::jsonb; END IF;
  claim_token:=gen_random_uuid();
  UPDATE public.mp_shipping_print_jobs SET token=claim_token,claimed_by=p->>'daemon' WHERE queue_id=job.queue_id;
  UPDATE public.print_queue SET print_status='Printing',claimed_by=p->>'daemon',claimed_at=now() WHERE nocopk=job.queue_id;
  UPDATE public.mp_shipping_boxes SET print_state='claimed' WHERE id=job.box_id RETURNING * INTO b;
  RETURN jsonb_build_object('queue_id',job.queue_id,'token',claim_token,'pdf_base64',encode(b.label_pdf,'base64'),'sha256',b.label_sha256);
 END IF;
 SELECT * INTO STRICT job FROM public.mp_shipping_print_jobs WHERE queue_id=(p->>'queue_id')::bigint AND token=(p->>'token')::uuid AND claimed_by=p->>'daemon' FOR UPDATE;
 IF job.result IS NOT NULL THEN RETURN jsonb_build_object('ok',true,'duplicate',true); END IF;
 IF p->>'result' NOT IN ('submitted','failed') THEN RAISE EXCEPTION 'Print result required'; END IF;
 UPDATE public.mp_shipping_print_jobs SET result=p->>'result' WHERE queue_id=job.queue_id;
 UPDATE public.print_queue SET print_status=CASE WHEN p->>'result'='submitted' THEN 'Printed' ELSE 'Error' END,
  error_msg=p->>'error',printed_by=p->>'daemon',printed_at=now() WHERE nocopk=job.queue_id;
 UPDATE public.mp_shipping_boxes SET print_state=p->>'result' WHERE id=job.box_id;
 INSERT INTO public.mp_shipping_audit(box_id,action,operator,detail) VALUES(job.box_id,'print',p->>'daemon',p-'pdf_base64');
 RETURN jsonb_build_object('ok',true);
END $$;
CREATE FUNCTION public.mp_shipping_guard_queue_retry() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
 IF OLD.source_kind='shipping' AND NEW.print_status='Queued' AND OLD.print_status IS DISTINCT FROM NEW.print_status THEN
  RAISE EXCEPTION 'Use Shipment Preparation deliberate reprint for carrier labels; inspect previous physical output first';
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER mp_shipping_queue_retry BEFORE UPDATE OF print_status ON public.print_queue
 FOR EACH ROW EXECUTE FUNCTION public.mp_shipping_guard_queue_retry();
REVOKE ALL ON FUNCTION public.mp_shipping_list(jsonb),public.mp_shipping_action(jsonb),public.mp_shipping_worker(jsonb),public.mp_shipping_print(jsonb) FROM PUBLIC;
COMMIT;
