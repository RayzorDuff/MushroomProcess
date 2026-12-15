-- #175: Make fulfillment milestones and operator actions specific to commercial carrier
-- shipping, local delivery, and customer pickup without rewriting existing completed orders.
--
-- Additive, forward-only function updates over the existing provider-neutral shipment ledger:
-- - Commercial carrier shipping (`method = 'shipping'`): preserves postage, label, carrier
--   custody (`handover` / `bulk_handover`), USPS tracking, and verified carrier `delivered`.
-- - Local delivery (`method = 'local_delivery'`): explicit `start_local_delivery` (facility
--   departure) and `delivered` (recipient or authorized drop location), preserving distinct
--   actual event and recording timestamps with zero fictional carrier/tracking fields.
-- - Customer pickup (`method = 'pickup'`): explicit `confirm_customer_collection`, which
--   atomically completes physical fulfillment in one step (sets both collection/handoff and
--   completion timestamps and enqueues downstream Woo/ERP dispatch sync) without requiring
--   carrier handover or a separate delivery confirmation.
-- - Preserves backward compatibility for legacy `handover` / `delivered` actions and existing
--   completed production records (including historical order 214).
BEGIN;
SET LOCAL lock_timeout='10s';
SELECT pg_advisory_xact_lock(520052);

DO $$
BEGIN
    IF to_regprocedure('public.mp_shipping_bulk_handover(jsonb)') IS NULL THEN
        RAISE EXCEPTION 'Install 090_bulk_manual_custody_confirmation.sql before 091_method_specific_fulfillment_milestones.sql';
    END IF;
END $$;

CREATE OR REPLACE FUNCTION public.mp_shipping_box_milestone(b public.mp_shipping_boxes) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT CASE
        WHEN b.method = 'pickup' THEN
            CASE
                WHEN b.delivered_at IS NOT NULL THEN 'customer_collected'
                WHEN b.handover_at IS NOT NULL THEN 'customer_collected'
                WHEN b.preparation = 'ready' THEN 'ready_for_customer_pickup'
                ELSE 'draft'
            END
        WHEN b.method = 'local_delivery' THEN
            CASE
                WHEN b.delivered_at IS NOT NULL THEN 'local_delivery_completed'
                WHEN b.handover_at IS NOT NULL THEN 'out_for_local_delivery'
                WHEN b.preparation = 'ready' THEN 'ready_for_local_delivery'
                ELSE 'draft'
            END
        ELSE
            CASE
                WHEN b.delivered_at IS NOT NULL THEN 'carrier_delivered'
                WHEN b.handover_at IS NOT NULL THEN 'with_carrier'
                WHEN b.preparation = 'ready' THEN 'ready_for_carrier'
                ELSE 'draft'
            END
    END;
$$;

REVOKE ALL ON FUNCTION public.mp_shipping_box_milestone(public.mp_shipping_boxes) FROM PUBLIC;

CREATE OR REPLACE FUNCTION public.mp_shipping_action(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
 act text:=coalesce(p->>'action','');
 who text:=nullif(btrim(p->>'operator'),'');
 b public.mp_shipping_boxes%ROWTYPE;
 a public.mp_commerce_inventory_assignments%ROWTYPE;
 detail jsonb:=coalesce(p->'details','{}'::jsonb);
 ref text;
 qid bigint;
 next_method text;
 h_precision text;
 h_tz text;
 h_ref text;
 occ_at timestamptz;
 occ_date date;
 effective_ts timestamptz;
 recorded_now timestamptz := now();
 pkg_tracking jsonb;
BEGIN
 IF who IS NULL THEN RAISE EXCEPTION 'Authenticated operator required'; END IF;
 IF act='bulk_handover' THEN
  RETURN public.mp_shipping_bulk_handover(p);
 END IF;
 PERFORM pg_advisory_xact_lock(520052);
 IF act='create' THEN
  IF coalesce(p->>'provider','')<>'woocommerce' OR coalesce(p->>'site_key','')='' OR coalesce(p->>'external_order_id','')=''
   OR coalesce(p->>'method','') NOT IN ('shipping','pickup','local_delivery') OR coalesce(btrim(p->>'reference'),'')='' THEN
   RAISE EXCEPTION 'Order, method and unique box reference required'; END IF;
  IF NOT EXISTS (SELECT FROM public.mp_commerce_orders WHERE provider=p->>'provider' AND site_key=p->>'site_key'
    AND external_order_id=p->>'external_order_id' AND reservation_confirmed AND status IN ('processing','completed')) THEN
   RAISE EXCEPTION 'Confirmed order required before creating a box'; END IF;
  INSERT INTO public.mp_shipping_boxes(provider,site_key,external_order_id,reference,method,details,created_by)
   VALUES(p->>'provider',p->>'site_key',p->>'external_order_id',btrim(p->>'reference'),p->>'method',detail,who)
   RETURNING * INTO b;
  IF jsonb_typeof(p->'references')='array' THEN
   FOR ref IN SELECT jsonb_array_elements_text(p->'references') LOOP
    SELECT * INTO STRICT a FROM public.mp_commerce_inventory_assignments WHERE provider=b.provider AND site_key=b.site_key AND reference=ref FOR UPDATE;
    IF a.external_order_id<>b.external_order_id OR a.delivery_method<>b.method OR a.handoff_at IS NOT NULL THEN
     RAISE EXCEPTION 'Assignment does not belong to this order, method or pending handover'; END IF;
    INSERT INTO public.mp_shipping_box_units VALUES(b.id,b.provider,b.site_key,ref);
   END LOOP;
  END IF;
 ELSE
  SELECT * INTO STRICT b FROM public.mp_shipping_boxes WHERE id=(p->>'id')::uuid AND site_key=p->>'site_key' FOR UPDATE;
 END IF;

 IF act='change_method' THEN
  next_method := coalesce(p->>'method', '');
  IF next_method NOT IN ('shipping', 'pickup', 'local_delivery') THEN
   RAISE EXCEPTION 'Valid fulfillment method required';
  END IF;
  IF b.handover_at IS NOT NULL OR b.delivered_at IS NOT NULL OR b.postage NOT IN ('none', 'cancelled', 'refunded') THEN
   RAISE EXCEPTION 'Cannot change method after postage approval or fulfillment dispatch';
  END IF;
  IF EXISTS (SELECT FROM public.mp_shipping_print_jobs j JOIN public.print_queue q ON q.nocopk=j.queue_id
    WHERE j.box_id=b.id AND q.print_status IN ('Queued', 'Printing')) THEN
   RAISE EXCEPTION 'Resolve active print jobs before changing method';
  END IF;
  IF coalesce(btrim(p->>'reason'), '') = '' THEN
   RAISE EXCEPTION 'Operator reason required to change fulfillment method';
  END IF;
  IF b.method <> next_method THEN
   UPDATE public.mp_shipping_boxes
   SET method=next_method, preparation='draft', quote=NULL, quote_requested=false,
       quote_claim_id=NULL, service=NULL, last_error=NULL, version=version+1
   WHERE id=b.id;
   UPDATE public.mp_commerce_inventory_assignments a
   SET delivery_method=next_method
   FROM public.mp_shipping_box_units u
   WHERE u.box_id=b.id AND (a.provider,a.site_key,a.reference)=(u.provider,u.site_key,u.assignment_reference);
  END IF;
 ELSIF act='add_units' THEN
  IF b.postage<>'none' OR b.handover_at IS NOT NULL OR b.delivered_at IS NOT NULL THEN
   RAISE EXCEPTION 'Only unpurchased, undispatched boxes can add units';
  END IF;
  IF jsonb_typeof(p->'references') IS DISTINCT FROM 'array' OR jsonb_array_length(p->'references')=0 THEN
   RAISE EXCEPTION 'Select assigned units';
  END IF;
  IF EXISTS (SELECT FROM public.mp_shipping_box_units WHERE box_id=b.id AND assignment_reference IN (SELECT jsonb_array_elements_text(p->'references')))
   AND NOT EXISTS (SELECT FROM jsonb_array_elements_text(p->'references') r(ref)
     WHERE NOT EXISTS (SELECT FROM public.mp_shipping_box_units WHERE box_id=b.id AND assignment_reference=r.ref)) THEN
   RETURN jsonb_build_object('ok',true,'id',b.id,'duplicate',true);
  END IF;
  IF b.preparation='draft' OR b.preparation='ready' THEN
   FOR ref IN SELECT jsonb_array_elements_text(p->'references') LOOP
    SELECT * INTO STRICT a FROM public.mp_commerce_inventory_assignments WHERE provider=b.provider AND site_key=b.site_key AND reference=ref FOR UPDATE;
    IF a.external_order_id<>b.external_order_id OR a.handoff_at IS NOT NULL THEN
     RAISE EXCEPTION 'Assignment does not belong to this order or pending fulfillment';
    END IF;
    IF EXISTS (SELECT FROM public.mp_shipping_box_units WHERE provider=b.provider AND site_key=b.site_key AND assignment_reference=ref AND box_id<>b.id) THEN
     RAISE EXCEPTION 'A selected unit already belongs to another box';
    END IF;
    IF a.delivery_method<>b.method THEN
     INSERT INTO public.mp_shipping_audit(box_id,action,operator,detail)
     VALUES(b.id,'change_unit_method',who,jsonb_build_object('unit',a.product_code,
       'previous_method',a.delivery_method,'method',b.method));
     UPDATE public.mp_commerce_inventory_assignments SET delivery_method=b.method
     WHERE (provider,site_key,reference)=(a.provider,a.site_key,a.reference);
    END IF;
    INSERT INTO public.mp_shipping_box_units VALUES(b.id,b.provider,b.site_key,ref)
    ON CONFLICT DO NOTHING;
   END LOOP;
   UPDATE public.mp_shipping_boxes SET version=version+1 WHERE id=b.id;
  END IF;
 ELSIF act IN ('internal_label','reprint_internal','recover_internal','confirm_internal','attempts') THEN
  RETURN public.mp_shipping_internal_action(b.id,p);
 ELSIF act='release_box' THEN
  IF b.handover_at IS NOT NULL OR b.delivered_at IS NOT NULL OR b.postage NOT IN ('none','cancelled','refunded') OR coalesce(btrim(p->>'reason'),'')='' THEN
   RAISE EXCEPTION 'Unused box, confirmed cancellation/refund and replacement/repack reason required'; END IF;
  DELETE FROM public.mp_shipping_box_units WHERE box_id=b.id;
  UPDATE public.mp_shipping_boxes SET preparation='draft',quote=NULL,quote_requested=false,version=version+1 WHERE id=b.id;
 ELSIF act='reopen' THEN
  IF b.postage<>'none' OR b.handover_at IS NOT NULL OR b.delivered_at IS NOT NULL THEN RAISE EXCEPTION 'Only unpurchased, undispatched boxes can reopen'; END IF;
  UPDATE public.mp_shipping_boxes SET preparation='draft',quote=NULL,version=version+1 WHERE id=b.id;
 ELSIF act='units' THEN
  IF b.preparation<>'draft' OR b.postage<>'none' THEN RAISE EXCEPTION 'Only draft boxes can change units'; END IF;
  IF jsonb_typeof(p->'references') IS DISTINCT FROM 'array' OR jsonb_array_length(p->'references')=0 THEN
   RAISE EXCEPTION 'Select assigned units'; END IF;
  DELETE FROM public.mp_shipping_box_units WHERE box_id=b.id;
  FOR ref IN SELECT jsonb_array_elements_text(p->'references') LOOP
   SELECT * INTO STRICT a FROM public.mp_commerce_inventory_assignments WHERE provider=b.provider AND site_key=b.site_key AND reference=ref FOR UPDATE;
   IF a.external_order_id<>b.external_order_id OR a.delivery_method<>b.method OR a.handoff_at IS NOT NULL THEN
    RAISE EXCEPTION 'Assignment does not belong to this order, method or pending fulfillment'; END IF;
   INSERT INTO public.mp_shipping_box_units VALUES(b.id,b.provider,b.site_key,ref);
  END LOOP;
 ELSIF act='prepare' THEN
  IF b.postage<>'none' OR b.handover_at IS NOT NULL OR b.delivered_at IS NOT NULL THEN RAISE EXCEPTION 'Postage already approved or package already dispatched'; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.mp_shipping_box_units WHERE box_id=b.id) THEN RAISE EXCEPTION 'Assign physical units to the box first'; END IF;
  IF b.method='shipping' AND NOT (detail ? 'pounds' OR detail ? 'ounces')
    AND coalesce(detail->>'weight_oz','') ~ '^[0-9]+(\.[0-9]+)?$' THEN
   detail:=detail||jsonb_build_object('pounds',trunc((detail->>'weight_oz')::numeric/16),
     'ounces',mod((detail->>'weight_oz')::numeric,16));
  END IF;
  PERFORM public.mp_shipping_validate_package(b.method, detail);
   detail:=detail || jsonb_strip_nulls(jsonb_build_object(
     'checkout_service', b.details->'checkout_service', 'checkout_charge', b.details->'checkout_charge'));
  IF b.method='shipping' THEN
   IF coalesce(detail->>'weight_oz','') !~ '^[0-9]+(\.[0-9]+)?$' OR (detail->>'weight_oz')::numeric<=0
    OR (detail->>'weight_oz')::numeric>1120 OR coalesce(detail->>'length','') !~ '^[0-9]+(\.[0-9]+)?$'
    OR coalesce(detail->>'width','') !~ '^[0-9]+(\.[0-9]+)?$' OR coalesce(detail->>'height','') !~ '^[0-9]+(\.[0-9]+)?$'
    OR (detail->>'length')::numeric<=0 OR (detail->>'width')::numeric<=0 OR (detail->>'height')::numeric<=0
    OR coalesce(detail->>'service','') NOT IN ('USPS_GROUND_ADVANTAGE','PRIORITY_MAIL','PRIORITY_MAIL_EXPRESS','MANUAL')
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
  IF b.method<>'shipping' THEN RAISE EXCEPTION 'Postage approval only applies to commercial shipping boxes'; END IF;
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
  IF b.method<>'shipping' OR b.postage<>'purchased' OR b.label_pdf IS NULL OR b.last_error IS NOT NULL OR b.handover_at IS NOT NULL THEN RAISE EXCEPTION 'Persisted valid label required'; END IF;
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
  IF NOT EXISTS (SELECT FROM public.mp_shipping_print_jobs j JOIN public.print_queue q ON q.nocopk=j.queue_id WHERE j.box_id=b.id AND j.artifact_id IS NULL AND q.print_status='Printing') THEN RAISE EXCEPTION 'No interrupted carrier print for this box'; END IF;
  UPDATE public.print_queue q SET print_status='Error',error_msg=p->>'reason' FROM public.mp_shipping_print_jobs j
   WHERE j.box_id=b.id AND j.artifact_id IS NULL AND q.nocopk=j.queue_id AND q.print_status='Printing';
  UPDATE public.mp_shipping_print_jobs SET result='failed' WHERE box_id=b.id AND artifact_id IS NULL AND result IS NULL AND token IS NOT NULL;
  UPDATE public.mp_shipping_boxes SET print_state='failed' WHERE id=b.id;
 ELSIF act='accept_variance' THEN
  IF b.postage<>'purchased' OR coalesce(btrim(p->>'reason'),'')='' THEN RAISE EXCEPTION 'Purchased label and variance review reason required'; END IF;
  UPDATE public.mp_shipping_boxes SET last_error=NULL WHERE id=b.id;
 ELSIF act='confirm_print' THEN
  IF b.print_state='confirmed' THEN
   RETURN jsonb_build_object('ok',true,'id',b.id,'duplicate',true);
  END IF;
  IF b.print_state<>'submitted' THEN RAISE EXCEPTION 'Driver submission required; resolve failures first'; END IF;
  UPDATE public.mp_shipping_boxes SET print_state='confirmed' WHERE id=b.id;
 ELSIF act IN ('handover', 'start_local_delivery', 'confirm_customer_collection') THEN
  IF act='start_local_delivery' AND b.method<>'local_delivery' THEN
   RAISE EXCEPTION 'Start local delivery only applies to local delivery packages';
  END IF;
  IF act='confirm_customer_collection' AND b.method<>'pickup' THEN
   RAISE EXCEPTION 'Confirm customer collection only applies to customer pickup packages';
  END IF;
  -- Customer pickup completes physical fulfillment atomically in a single step.
  IF act='confirm_customer_collection' THEN
   IF b.handover_at IS NOT NULL AND b.delivered_at IS NOT NULL THEN
    RETURN jsonb_build_object('ok',true,'id',b.id,'duplicate',true,'milestone','customer_collected');
   END IF;
  ELSE
   IF b.handover_at IS NOT NULL THEN
    RETURN jsonb_build_object('ok',true,'id',b.id,'duplicate',true,'milestone',public.mp_shipping_box_milestone(b));
   END IF;
  END IF;
  IF b.preparation<>'ready' OR NOT EXISTS (SELECT FROM public.mp_shipping_box_units WHERE box_id=b.id) THEN
   RAISE EXCEPTION 'Prepared package with assigned physical units required';
  END IF;
  IF b.method='shipping' AND (b.postage NOT IN ('purchased','manual')
    OR (b.postage='purchased' AND b.print_state<>'confirmed')) THEN
   RAISE EXCEPTION 'Ready package, valid postage, confirmed print and actual carrier handover evidence required';
  END IF;
  IF coalesce(btrim(p->>'reason'),'')='' THEN
   IF b.method='local_delivery' THEN
    RAISE EXCEPTION 'Local delivery departure note required';
   ELSIF b.method='pickup' THEN
    RAISE EXCEPTION 'Customer collection evidence required';
   ELSE
    RAISE EXCEPTION 'Actual carrier handover evidence required';
   END IF;
  END IF;
  h_precision := coalesce(nullif(btrim(p->>'time_precision'), ''), 'recorded_only');
  h_tz := nullif(btrim(p->>'event_timezone'), '');
  h_ref := nullif(btrim(p->>'evidence_ref'), '');
  IF h_precision = 'exact' AND nullif(btrim(p->>'occurred_at'), '') IS NOT NULL THEN
   occ_at := (p->>'occurred_at')::timestamptz;
   IF occ_at > recorded_now + interval '15 minutes' THEN
    RAISE EXCEPTION 'Actual event timestamp cannot be in the future';
   END IF;
   occ_date := coalesce(CASE WHEN nullif(btrim(p->>'occurred_date'),'') IS NOT NULL THEN (p->>'occurred_date')::date END, (occ_at AT TIME ZONE coalesce(h_tz,'UTC'))::date);
   effective_ts := occ_at;
  ELSIF h_precision = 'date_only' AND nullif(btrim(p->>'occurred_date'), '') IS NOT NULL THEN
   occ_at := NULL;
   occ_date := (p->>'occurred_date')::date;
   effective_ts := recorded_now;
  ELSE
   h_precision := 'recorded_only';
   occ_at := NULL;
   occ_date := NULL;
   effective_ts := recorded_now;
  END IF;

  IF b.method='pickup' AND act='confirm_customer_collection' THEN
   UPDATE public.mp_shipping_boxes
   SET handover_at=coalesce(handover_at, effective_ts),
       handover_recorded_at=coalesce(handover_recorded_at, recorded_now),
       handover_occurred_at=coalesce(handover_occurred_at, occ_at),
       handover_occurred_date=coalesce(handover_occurred_date, occ_date),
       handover_time_precision=coalesce(handover_time_precision, h_precision),
       handover_timezone=coalesce(handover_timezone, h_tz),
       handover_source=coalesce(handover_source, 'manual_operator'),
       handover_evidence_ref=coalesce(handover_evidence_ref, h_ref),
       delivered_at=effective_ts,
       delivered_recorded_at=recorded_now,
       delivered_occurred_at=occ_at,
       delivered_occurred_date=occ_date,
       delivered_time_precision=h_precision,
       delivered_timezone=h_tz,
       delivered_source='manual_operator',
       delivered_evidence_ref=h_ref,
       delivery_note=p->>'reason'
   WHERE id=b.id;
  ELSE
   UPDATE public.mp_shipping_boxes
   SET handover_at=effective_ts,
       handover_recorded_at=recorded_now,
       handover_occurred_at=occ_at,
       handover_occurred_date=occ_date,
       handover_time_precision=h_precision,
       handover_timezone=h_tz,
       handover_source='manual_operator',
       handover_evidence_ref=h_ref,
       delivery_note=p->>'reason'
   WHERE id=b.id;
  END IF;

  IF b.method='shipping' THEN
   pkg_tracking := jsonb_build_object(
     'carrier', b.carrier, 'service', b.service, 'tracking_number', b.tracking,
     'label_status', b.postage, 'tracking_url', public.mp_shipping_tracking_url(b.carrier, b.tracking)
   );
   UPDATE public.mp_commerce_inventory_assignments assn
   SET handoff_at=coalesce(assn.handoff_at, effective_ts),
       carrier=b.carrier, tracking_number=b.tracking, label_reference=b.carrier_reference
   FROM public.mp_shipping_box_units u
   WHERE u.box_id=b.id AND (assn.provider,assn.site_key,assn.reference)=(u.provider,u.site_key,u.assignment_reference);
  ELSE
   -- Local delivery and customer pickup carry no fictional carrier or tracking fields.
   pkg_tracking := '{}'::jsonb;
   UPDATE public.mp_commerce_inventory_assignments assn
   SET handoff_at=coalesce(assn.handoff_at, effective_ts),
       carrier=NULL, tracking_number=NULL, label_reference=NULL
   FROM public.mp_shipping_box_units u
   WHERE u.box_id=b.id AND (assn.provider,assn.site_key,assn.reference)=(u.provider,u.site_key,u.assignment_reference);
  END IF;

  UPDATE public.mp_commerce_packages k SET method=b.method, tracking=pkg_tracking
  FROM public.mp_shipping_box_units u
  WHERE u.box_id=b.id AND (k.provider,k.site_key,k.reference)=(u.provider,u.site_key,u.assignment_reference);

  INSERT INTO public.mp_commerce_shipment_delivery(provider,site_key,movement_reference,target)
   SELECT u.provider,u.site_key,u.assignment_reference,t.target FROM public.mp_shipping_box_units u CROSS JOIN (VALUES('woo'),('erp')) t(target)
   WHERE u.box_id=b.id ON CONFLICT DO NOTHING;
 ELSIF act='delivered' THEN
  IF b.method='pickup' AND b.handover_at IS NULL THEN
   RAISE EXCEPTION 'Use confirm customer collection to complete a customer pickup package';
  END IF;
  IF b.handover_at IS NULL THEN
   IF b.method='local_delivery' THEN
    RAISE EXCEPTION 'Start local delivery before confirming local delivery completion';
   ELSE
    RAISE EXCEPTION 'Actual carrier handover required before recording verified delivery';
   END IF;
  END IF;
  IF coalesce(btrim(p->>'reason'),'')='' THEN
   IF b.method='local_delivery' THEN
    RAISE EXCEPTION 'Recipient or authorized drop-location delivery evidence required';
   ELSE
    RAISE EXCEPTION 'Verified delivery evidence required';
   END IF;
  END IF;
  IF b.delivered_at IS NOT NULL THEN RETURN jsonb_build_object('ok',true,'id',b.id,'duplicate',true,'milestone',public.mp_shipping_box_milestone(b)); END IF;
  h_precision := coalesce(nullif(btrim(p->>'time_precision'), ''), 'recorded_only');
  h_tz := nullif(btrim(p->>'event_timezone'), '');
  h_ref := nullif(btrim(p->>'evidence_ref'), '');
  IF h_precision = 'exact' AND nullif(btrim(p->>'occurred_at'), '') IS NOT NULL THEN
   occ_at := (p->>'occurred_at')::timestamptz;
   IF occ_at > recorded_now + interval '15 minutes' THEN
    RAISE EXCEPTION 'Actual delivery timestamp cannot be in the future';
   END IF;
   occ_date := coalesce(CASE WHEN nullif(btrim(p->>'occurred_date'),'') IS NOT NULL THEN (p->>'occurred_date')::date END, (occ_at AT TIME ZONE coalesce(h_tz,'UTC'))::date);
   effective_ts := occ_at;
  ELSIF h_precision = 'date_only' AND nullif(btrim(p->>'occurred_date'), '') IS NOT NULL THEN
   occ_at := NULL;
   occ_date := (p->>'occurred_date')::date;
   effective_ts := recorded_now;
  ELSE
   h_precision := 'recorded_only';
   occ_at := NULL;
   occ_date := NULL;
   effective_ts := recorded_now;
  END IF;
  UPDATE public.mp_shipping_boxes
  SET delivered_at=effective_ts,
      delivered_recorded_at=recorded_now,
      delivered_occurred_at=occ_at,
      delivered_occurred_date=occ_date,
      delivered_time_precision=h_precision,
      delivered_timezone=h_tz,
      delivered_source='manual_operator',
      delivered_evidence_ref=h_ref,
      delivery_note=p->>'reason'
  WHERE id=b.id;
 ELSIF act='note' THEN
  IF coalesce(btrim(p->>'reason'),'')='' THEN RAISE EXCEPTION 'Note or exception details required'; END IF;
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
 SELECT * INTO b FROM public.mp_shipping_boxes WHERE id=b.id;
 RETURN jsonb_build_object('ok',true,'id',b.id,'milestone',public.mp_shipping_box_milestone(b));
END $$;

-- Expose additive fulfillment_milestone on mp_shipping_list while keeping all existing fields intact.
CREATE OR REPLACE FUNCTION public.mp_shipping_list(p jsonb) RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER
SET search_path=pg_catalog,pg_temp AS $$
 SELECT jsonb_build_object(
   'carrier_enabled', public.mp_shipping_carrier_enabled(),
   'carrier_readiness', (
     SELECT jsonb_build_object(
       'environment', environment,
       'configured', enabled,
       'policy_mode', production_policy_mode,
       'allowed_site_key', allowed_site_key,
       'paused', paused,
       'pause_reason', pause_reason,
       'max_box_postage_cents', max_box_postage_cents,
       'max_daily_postage_cents', max_daily_postage_cents,
       'daily_spend_cents', public.mp_shipping_daily_production_spend_cents(),
       'worker_heartbeat_at', heartbeat_at
     )
     FROM public.mp_shipping_carrier_config WHERE singleton
   ),
   'assignments', (
     SELECT coalesce(jsonb_agg(to_jsonb(a) || public.mp_shipping_unit_display(a) || jsonb_build_object('box_id', u.box_id)), '[]')
     FROM public.mp_commerce_inventory_assignments a
     LEFT JOIN public.mp_shipping_box_units u
       ON (a.provider, a.site_key, a.reference) = (u.provider, u.site_key, u.assignment_reference)
     WHERE a.site_key = p->>'site_key' AND a.external_order_id = p->>'external_order_id' AND a.handoff_at IS NULL
   ),
   'boxes', coalesce(jsonb_agg(to_jsonb(b) - 'label_pdf' - 'label_sha256' - 'carrier_receipt' - 'quote_claim_id' ||
     jsonb_build_object(
       'fulfillment_milestone', public.mp_shipping_box_milestone(b),
       'carrier_scope_allowed', coalesce((SELECT public.mp_shipping_box_policy_allowed(b, c)
         FROM public.mp_shipping_carrier_config c WHERE c.singleton), false),
       'quote_processing', b.quote_claim_id IS NOT NULL AND b.postage = 'none'
         AND b.preparation = 'ready' AND NOT b.quote_requested AND b.last_error IS NULL,
       'carrier_artifact', b.label_pdf IS NOT NULL,
       'tracking_url', CASE WHEN b.method = 'shipping' THEN public.mp_shipping_tracking_url(b.carrier, b.tracking) ELSE NULL END,
       'recipient_name', nullif(btrim(concat_ws(' ', b.details->'to_address'->>'firstName', b.details->'to_address'->>'lastName')), ''),
       'print_pending', EXISTS (
         SELECT FROM public.mp_shipping_print_jobs j JOIN public.print_queue q ON q.nocopk = j.queue_id
         WHERE j.box_id = b.id AND q.print_status IN ('Queued', 'Printing')
       ),
       'active_pickup', CASE WHEN b.method = 'shipping' THEN (
         SELECT jsonb_build_object(
           'id', pk.id, 'status', pk.status, 'environment', pk.environment,
           'requested_date', pk.requested_date, 'confirmed_date', pk.confirmed_date,
           'confirmation', pk.confirmation
         )
         FROM public.mp_carrier_pickup_boxes pb
         JOIN public.mp_carrier_pickups pk ON pk.id = pb.pickup_id
         WHERE pb.box_id = b.id AND pb.active
         LIMIT 1
       ) ELSE NULL END,
       'tracking_events', CASE WHEN b.method = 'shipping' THEN (
         SELECT coalesce(jsonb_agg(to_jsonb(te) ORDER BY coalesce(te.occurred_at, te.recorded_at) DESC, te.id DESC), '[]')
         FROM (
           SELECT id, carrier_event_id, event_code, event_type, status_category, normalized_status,
                  occurred_at, occurred_date, time_precision, event_timezone, location, source, recorded_at
           FROM public.mp_shipping_tracking_events
           WHERE box_id = b.id
           ORDER BY coalesce(occurred_at, recorded_at) DESC, id DESC
           LIMIT 20
         ) te
       ) ELSE '[]'::jsonb END,
       'units', (
         SELECT coalesce(jsonb_agg(public.mp_shipping_unit_display(a) || jsonb_build_object('product_code', a.product_code)), '[]')
         FROM public.mp_shipping_box_units u
         JOIN public.mp_commerce_inventory_assignments a
           ON (a.provider, a.site_key, a.reference) = (u.provider, u.site_key, u.assignment_reference)
         WHERE u.box_id = b.id
       ),
       'internal_print', (
         SELECT jsonb_build_object('kind', f.kind, 'status', q.print_status)
         FROM public.mp_shipping_internal_labels f
         JOIN public.mp_shipping_print_jobs j ON j.artifact_id = f.id
         JOIN public.print_queue q ON q.nocopk = j.queue_id
         WHERE f.box_id = b.id ORDER BY j.queue_id DESC LIMIT 1
       ),
       'costs', (SELECT coalesce(jsonb_agg(to_jsonb(c)), '[]') FROM public.mp_shipping_cost_events c WHERE c.box_id = b.id),
       'audit', (SELECT coalesce(jsonb_agg(to_jsonb(a) ORDER BY a.id DESC), '[]') FROM public.mp_shipping_audit a WHERE a.box_id = b.id),
       'sync', (
         SELECT coalesce(jsonb_agg(to_jsonb(d)), '[]')
         FROM public.mp_shipping_box_units u
         JOIN public.mp_commerce_shipment_delivery d
           ON (u.provider, u.site_key, u.assignment_reference) = (d.provider, d.site_key, d.movement_reference)
         WHERE u.box_id = b.id
       )
     ) ORDER BY b.created_at DESC), '[]')
 )
 FROM public.mp_shipping_boxes b
 WHERE b.site_key = p->>'site_key'
   AND (coalesce(p->>'external_order_id', '') = '' OR b.external_order_id = p->>'external_order_id');
$$;

COMMIT;
