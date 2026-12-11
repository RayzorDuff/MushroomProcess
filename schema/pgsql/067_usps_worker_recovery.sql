-- #127: additive carrier retrieval/replay support; does not reset pending purchases.
BEGIN;
ALTER TABLE public.mp_shipping_boxes ADD COLUMN IF NOT EXISTS refund_reference text;
CREATE OR REPLACE FUNCTION public.mp_shipping_worker(p jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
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
 IF act='inspect' THEN RETURN to_jsonb(b)-'label_pdf';
 ELSIF act='quote' THEN
  IF b.postage<>'none' OR b.version<>(p->>'version')::int THEN RAISE EXCEPTION 'Stale quote'; END IF;
  q:=p->'quote';
  IF coalesce(q->>'amount','') !~ '^[0-9]+(\.[0-9]{1,2})?$' OR coalesce(q->>'id','')='' OR q->>'service' IS DISTINCT FROM b.service THEN RAISE EXCEPTION 'Invalid carrier quote'; END IF;
  UPDATE public.mp_shipping_boxes SET quote=q||jsonb_build_object('version',b.version,'expires_at',now()+interval '10 minutes'),last_error=NULL WHERE id=b.id;
 ELSIF act='purchased' THEN
  IF b.postage='purchased' AND p->>'purchase_id'=b.purchase_id::text AND p->>'tracking'=b.tracking
   AND (p->>'amount')::numeric=b.postage_amount AND p->>'carrier_reference'=b.carrier_reference
   AND encode(public.digest(decode(p->>'pdf_base64','base64'),'sha256'),'hex')=b.label_sha256 THEN
   RETURN jsonb_build_object('ok',true,'duplicate',true);
  END IF;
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
  UPDATE public.mp_shipping_boxes SET last_error=CASE WHEN postage='purchased' THEN last_error ELSE left(p->>'error',500) END,postage=CASE WHEN postage='purchasing' THEN 'uncertain' ELSE postage END WHERE id=b.id;
 ELSE RAISE EXCEPTION 'Unsupported worker action'; END IF;
 INSERT INTO public.mp_shipping_audit(box_id,action,operator,detail) VALUES(b.id,act,'carrier-worker',p-'pdf_base64');
 RETURN jsonb_build_object('ok',true);
END $$;

REVOKE ALL ON FUNCTION public.mp_shipping_worker(jsonb) FROM PUBLIC;
COMMIT;
