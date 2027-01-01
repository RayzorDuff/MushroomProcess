-- #169: Bulk manual carrier custody confirmation across orders, structured actual-event
-- time/precision/timezone/source provenance distinct from recorded-at time, and enhanced
-- mp_shipping_list exposing tracking URLs, tracking status/events, recipient and pickup grouping.
BEGIN;
SET LOCAL lock_timeout='10s';
SELECT pg_advisory_xact_lock(520052);

DO $$
BEGIN
    IF to_regprocedure('public.mp_shipping_tracking_worker(jsonb)') IS NULL THEN
        RAISE EXCEPTION 'Install 089_usps_tracking_and_custody.sql before 090_bulk_manual_custody_confirmation.sql';
    END IF;
END $$;

CREATE OR REPLACE FUNCTION public.mp_shipping_bulk_handover(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE
    who text := nullif(btrim(p->>'operator'), '');
    site text := nullif(btrim(p->>'site_key'), '');
    precision text := coalesce(nullif(btrim(p->>'time_precision'), ''), 'date_only');
    ev_source text := coalesce(nullif(btrim(p->>'evidence_source'), ''), '');
    ev_ref text := nullif(btrim(p->>'evidence_ref'), '');
    ev_tz text := coalesce(nullif(btrim(p->>'event_timezone'), ''), 'America/Denver');
    note_input text := nullif(btrim(p->>'reason'), '');
    atomic_mode boolean := coalesce((p->>'atomic')::boolean, false);
    occ_at timestamptz;
    occ_date date;
    effective_handover_at timestamptz;
    recorded_now timestamptz := now();
    batch_id uuid := gen_random_uuid();
    selected_ids uuid[];
    box_uuid uuid;
    b public.mp_shipping_boxes%ROWTYPE;
    o public.mp_commerce_orders%ROWTYPE;
    composed_note text;
    source_label text;
    err_reason text;
    confirmed_count integer := 0;
    duplicate_count integer := 0;
    rejected_count integer := 0;
    results jsonb := '[]'::jsonb;
BEGIN
    IF who IS NULL THEN
        RAISE EXCEPTION 'Authenticated operator required';
    END IF;
    IF site IS NULL THEN
        RAISE EXCEPTION 'Storefront site_key required';
    END IF;
    IF jsonb_typeof(p->'box_ids') IS DISTINCT FROM 'array'
       OR jsonb_array_length(p->'box_ids') NOT BETWEEN 1 AND 200 THEN
        RAISE EXCEPTION 'Select between 1 and 200 boxes for bulk custody confirmation';
    END IF;
    IF precision NOT IN ('exact', 'date_only') THEN
        RAISE EXCEPTION 'Choose exact date/time or date-only precision';
    END IF;
    IF ev_source NOT IN ('carrier_tracking', 'direct_observation', 'carrier_receipt', 'post_office_dropoff') THEN
        RAISE EXCEPTION 'Choose a supported evidence source (carrier_tracking, direct_observation, carrier_receipt, or post_office_dropoff)';
    END IF;

    IF precision = 'exact' THEN
        IF nullif(btrim(p->>'occurred_at'), '') IS NULL THEN
            RAISE EXCEPTION 'Enter actual carrier pickup date and time for exact precision';
        END IF;
        BEGIN
            occ_at := (p->>'occurred_at')::timestamptz;
        EXCEPTION WHEN OTHERS THEN
            RAISE EXCEPTION 'Enter a valid actual pickup timestamp with timezone';
        END;
        IF occ_at > recorded_now + interval '15 minutes' THEN
            RAISE EXCEPTION 'Actual carrier pickup timestamp cannot be in the future';
        END IF;
        occ_date := CASE
            WHEN nullif(btrim(p->>'occurred_date'), '') IS NOT NULL THEN (p->>'occurred_date')::date
            ELSE (occ_at AT TIME ZONE ev_tz)::date
        END;
        effective_handover_at := occ_at;
    ELSE
        IF coalesce(btrim(p->>'occurred_date'), '') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN
            RAISE EXCEPTION 'Enter a valid YYYY-MM-DD pickup date for date-only precision';
        END IF;
        BEGIN
            occ_date := (p->>'occurred_date')::date;
        EXCEPTION WHEN OTHERS THEN
            RAISE EXCEPTION 'Enter a valid calendar date for pickup';
        END;
        IF occ_date > (recorded_now AT TIME ZONE ev_tz)::date + 1 THEN
            RAISE EXCEPTION 'Actual carrier pickup date cannot be in the future';
        END IF;
        occ_at := NULL;
        effective_handover_at := recorded_now;
    END IF;

    source_label := CASE ev_source
        WHEN 'carrier_tracking' THEN 'Carrier tracking'
        WHEN 'direct_observation' THEN 'Direct carrier observation'
        WHEN 'carrier_receipt' THEN 'Carrier receipt'
        WHEN 'post_office_dropoff' THEN 'Post office drop-off'
    END;

    composed_note := left(concat_ws(' · ',
        source_label,
        CASE WHEN precision = 'exact'
             THEN to_char(occ_at AT TIME ZONE ev_tz, 'YYYY-MM-DD HH24:MI') || ' ' || ev_tz
             ELSE occ_date::text || ' (date only)' END,
        ev_ref,
        note_input
    ), 300);

    SELECT array_agg(DISTINCT value::uuid ORDER BY value::uuid)
    INTO selected_ids
    FROM jsonb_array_elements_text(p->'box_ids');

    -- Lock existing boxes in deterministic UUID order to prevent deadlocks.
    PERFORM 1 FROM public.mp_shipping_boxes WHERE id = ANY(selected_ids) ORDER BY id FOR UPDATE;

    FOREACH box_uuid IN ARRAY selected_ids LOOP
        SELECT * INTO b FROM public.mp_shipping_boxes WHERE id = box_uuid AND site_key = site;
        IF NOT FOUND THEN
            err_reason := 'Box not found in the active storefront';
            IF atomic_mode THEN RAISE EXCEPTION '% (%)', err_reason, box_uuid; END IF;
            rejected_count := rejected_count + 1;
            results := results || jsonb_build_array(jsonb_build_object(
                'id', box_uuid, 'status', 'rejected', 'reason', err_reason
            ));
            CONTINUE;
        END IF;

        -- Preserve existing custody evidence idempotently (never overwrite manual or tracking handover).
        IF b.handover_at IS NOT NULL THEN
            duplicate_count := duplicate_count + 1;
            results := results || jsonb_build_array(jsonb_build_object(
                'id', b.id, 'reference', b.reference, 'external_order_id', b.external_order_id,
                'status', 'duplicate', 'reason', 'Carrier custody was already confirmed for this box'
            ));
            CONTINUE;
        END IF;

        -- Server-side eligibility validation per box.
        err_reason := NULL;
        IF b.method <> 'shipping' THEN
            err_reason := 'Only shipping boxes can be confirmed in bulk carrier custody';
        ELSIF b.preparation <> 'ready' THEN
            err_reason := 'Box is not prepared (ready)';
        ELSIF b.last_error IS NOT NULL THEN
            err_reason := 'Box has an unresolved carrier or label error';
        ELSIF NOT EXISTS (SELECT 1 FROM public.mp_shipping_box_units u WHERE u.box_id = b.id) THEN
            err_reason := 'Box has no assigned physical units';
        ELSIF NOT (
            (b.postage = 'purchased' AND b.carrier_environment = 'production'
             AND b.carrier_receipt IS NOT NULL AND b.print_state = 'confirmed')
            OR (b.postage = 'manual' AND b.carrier_environment = 'manual_actual')
        ) THEN
            err_reason := 'Confirmed production carrier label or actual manual postage required';
        ELSIF EXISTS (
            SELECT 1 FROM public.mp_shipping_print_jobs j
            JOIN public.print_queue q ON q.nocopk = j.queue_id
            WHERE j.box_id = b.id AND j.artifact_id IS NOT NULL AND q.print_status IN ('Queued', 'Printing')
        ) THEN
            err_reason := 'Resolve the queued or in-progress internal print first';
        ELSE
            SELECT * INTO o FROM public.mp_commerce_orders
            WHERE (provider, site_key, external_order_id) = (b.provider, b.site_key, b.external_order_id) FOR UPDATE;
            IF NOT FOUND OR o.status NOT IN ('processing', 'completed')
               OR NOT o.reservation_confirmed
               OR jsonb_array_length(o.snapshot->'refunds') <> 0 THEN
                err_reason := 'Order is cancelled, refunded, or unconfirmed and needs review';
            END IF;
        END IF;

        IF err_reason IS NOT NULL THEN
            IF atomic_mode THEN RAISE EXCEPTION '% (% / order %)', err_reason, b.reference, b.external_order_id; END IF;
            rejected_count := rejected_count + 1;
            results := results || jsonb_build_array(jsonb_build_object(
                'id', b.id, 'reference', b.reference, 'external_order_id', b.external_order_id,
                'status', 'rejected', 'reason', err_reason
            ));
            CONTINUE;
        END IF;

        UPDATE public.mp_shipping_boxes
        SET handover_at = effective_handover_at,
            handover_recorded_at = recorded_now,
            handover_occurred_at = occ_at,
            handover_occurred_date = occ_date,
            handover_time_precision = precision,
            handover_timezone = ev_tz,
            handover_source = 'manual_operator',
            handover_evidence_ref = ev_ref,
            delivery_note = composed_note
        WHERE id = b.id;

        UPDATE public.mp_commerce_inventory_assignments assn
        SET handoff_at = coalesce(assn.handoff_at, effective_handover_at),
            carrier = b.carrier,
            tracking_number = b.tracking,
            label_reference = b.carrier_reference
        FROM public.mp_shipping_box_units u
        WHERE u.box_id = b.id
          AND (assn.provider, assn.site_key, assn.reference) = (u.provider, u.site_key, u.assignment_reference)
          AND assn.handoff_at IS NULL;

        UPDATE public.mp_commerce_packages k
        SET method = b.method,
            tracking = jsonb_build_object(
                'carrier', b.carrier,
                'service', b.service,
                'tracking_number', b.tracking,
                'label_status', b.postage,
                'tracking_url', public.mp_shipping_tracking_url(b.carrier, b.tracking)
            )
        FROM public.mp_shipping_box_units u
        WHERE u.box_id = b.id
          AND (k.provider, k.site_key, k.reference) = (u.provider, u.site_key, u.assignment_reference);

        INSERT INTO public.mp_commerce_shipment_delivery(provider, site_key, movement_reference, target)
        SELECT u.provider, u.site_key, u.assignment_reference, t.target
        FROM public.mp_shipping_box_units u
        CROSS JOIN (VALUES ('woo'), ('erp')) t(target)
        WHERE u.box_id = b.id
        ON CONFLICT DO NOTHING;

        INSERT INTO public.mp_shipping_audit(box_id, action, operator, detail)
        VALUES (b.id, 'bulk_handover', who, jsonb_strip_nulls(jsonb_build_object(
            'batch_id', batch_id,
            'selected_count', cardinality(selected_ids),
            'evidence_source', ev_source,
            'evidence_ref', ev_ref,
            'time_precision', precision,
            'occurred_at', occ_at,
            'occurred_date', occ_date,
            'event_timezone', ev_tz,
            'recorded_at', recorded_now,
            'reason', composed_note
        )));

        confirmed_count := confirmed_count + 1;
        results := results || jsonb_build_array(jsonb_build_object(
            'id', b.id, 'reference', b.reference, 'external_order_id', b.external_order_id,
            'status', 'confirmed', 'handover_at', effective_handover_at, 'recorded_at', recorded_now
        ));
    END LOOP;

    RETURN jsonb_build_object(
        'ok', (confirmed_count > 0 OR duplicate_count > 0),
        'batch_id', batch_id,
        'confirmed_count', confirmed_count,
        'duplicate_count', duplicate_count,
        'rejected_count', rejected_count,
        'results', results
    );
END $$;
REVOKE ALL ON FUNCTION public.mp_shipping_bulk_handover(jsonb) FROM PUBLIC;

-- Update mp_shipping_action to dispatch bulk_handover and persist structured provenance
-- on single-box handover/delivered while preserving 069 (ZIP+4) and 079 (idempotent confirm_print).
CREATE OR REPLACE FUNCTION public.mp_shipping_action(p jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path=pg_catalog,pg_temp AS $$
DECLARE b public.mp_shipping_boxes%ROWTYPE; a public.mp_commerce_inventory_assignments%ROWTYPE;
 o public.mp_commerce_orders%ROWTYPE; act text:=p->>'action'; who text:=btrim(p->>'operator');
 ref text; target_method text; artifact uuid; unit jsonb; qid bigint; detail jsonb:=p->'details';
 occ_at timestamptz; occ_date date; h_precision text; h_tz text; h_ref text; effective_ts timestamptz;
BEGIN
 PERFORM pg_advisory_xact_lock(520052);
 IF coalesce(who,'')='' THEN RAISE EXCEPTION 'Authenticated operator required'; END IF;
 IF act='bulk_handover' THEN
  RETURN public.mp_shipping_bulk_handover(p);
 END IF;
 IF act IN ('quote','approve') AND NOT public.mp_shipping_carrier_enabled() AND NOT (SELECT rolsuper FROM pg_roles WHERE rolname=session_user) THEN
  RAISE EXCEPTION 'USPS carrier integration is disabled';
 END IF;
 IF act='create' THEN
  SELECT * INTO STRICT o FROM public.mp_commerce_orders WHERE provider=p->>'provider' AND site_key=p->>'site_key'
   AND external_order_id=p->>'external_order_id' FOR UPDATE;
  IF NOT o.reservation_confirmed OR o.status NOT IN ('processing','completed') OR jsonb_array_length(o.snapshot->'refunds')<>0 THEN
   RAISE EXCEPTION 'Confirmed active unrefunded order required'; END IF;
  IF coalesce(p->>'reference','') !~ '^[A-Za-z0-9_.:-]{1,120}$' OR coalesce(p->>'method','') NOT IN ('shipping','pickup','local_delivery') THEN
   RAISE EXCEPTION 'Stable box reference and method required'; END IF;
  SELECT * INTO b FROM public.mp_shipping_boxes WHERE provider=o.provider AND site_key=o.site_key AND reference=p->>'reference';
  IF FOUND THEN
   IF b.external_order_id<>o.external_order_id OR b.method<>p->>'method' THEN RAISE EXCEPTION 'Box identity conflict'; END IF;
   IF p ? 'references' AND EXISTS (
     SELECT FROM jsonb_array_elements_text(p->'references') AS requested(reference)
     WHERE NOT EXISTS (SELECT FROM public.mp_shipping_box_units u
       WHERE u.box_id=b.id AND u.assignment_reference=requested.reference)
   ) THEN RAISE EXCEPTION 'Box reference already exists with different units'; END IF;
   RETURN jsonb_build_object('ok',true,'id',b.id,'duplicate',true);
  END IF;
  INSERT INTO public.mp_shipping_boxes(provider,site_key,external_order_id,reference,method,created_by)
   VALUES(o.provider,o.site_key,o.external_order_id,p->>'reference',p->>'method',who) RETURNING * INTO b;
 ELSE
  IF act='attempts' AND p ? 'queue_id' THEN
   SELECT bx.* INTO STRICT b FROM public.mp_shipping_print_jobs j
   JOIN public.mp_shipping_boxes bx ON bx.id=j.box_id
   WHERE j.queue_id=(p->>'queue_id')::bigint FOR UPDATE OF bx;
  ELSE
   SELECT * INTO STRICT b FROM public.mp_shipping_boxes WHERE id=(p->>'id')::uuid AND site_key=p->>'site_key' FOR UPDATE;
  END IF;
  IF act NOT IN ('note','delivered','confirm_print','reprint','attempts','recover_internal','confirm_internal','reprint_internal') THEN
   SELECT * INTO STRICT o FROM public.mp_commerce_orders WHERE (provider,site_key,external_order_id)=(b.provider,b.site_key,b.external_order_id) FOR UPDATE;
   IF o.status NOT IN ('processing','completed') OR NOT o.reservation_confirmed OR jsonb_array_length(o.snapshot->'refunds')<>0 THEN
    RAISE EXCEPTION 'Order now needs review'; END IF;
  END IF;
 END IF;
 IF act IN ('reprint','recover_print','confirm_print') AND p ? 'queue_id'
 AND (p->>'queue_id')::bigint IS DISTINCT FROM (
   SELECT max(j.queue_id) FROM public.mp_shipping_print_jobs j WHERE j.box_id=b.id AND j.artifact_id IS NULL
 ) THEN RAISE EXCEPTION 'Select the latest carrier attempt'; END IF;
 IF act IN ('change_method','add_units','units','prepare','reopen','release_box','handover')
 AND EXISTS (SELECT FROM public.mp_shipping_print_jobs j JOIN public.print_queue q ON q.nocopk=j.queue_id
   WHERE j.box_id=b.id AND j.artifact_id IS NOT NULL AND q.print_status IN ('Queued','Printing')) THEN
  RAISE EXCEPTION 'Resolve the queued or in-progress internal print in Print Queue first';
 END IF;
 IF act IN ('create','add_units','change_method') AND (act<>'create' OR p ? 'references') THEN
  IF b.preparation<>'draft' OR b.postage<>'none' OR b.handover_at IS NOT NULL THEN
   RAISE EXCEPTION 'Open an unpurchased draft box before changing its contents or method';
  END IF;
  IF act='change_method' THEN
   target_method:=p->>'method';
   IF coalesce(target_method,'') NOT IN ('shipping','pickup','local_delivery')
     OR nullif(btrim(p->>'reason'),'') IS NULL THEN
    RAISE EXCEPTION 'Choose a fulfillment method and enter a reason';
   END IF;
   UPDATE public.mp_commerce_inventory_assignments a0 SET delivery_method=target_method
   FROM public.mp_shipping_box_units u WHERE u.box_id=b.id
     AND (a0.provider,a0.site_key,a0.reference)=(u.provider,u.site_key,u.assignment_reference);
   UPDATE public.mp_shipping_boxes SET method=target_method,version=version+1,
     quote=NULL,quote_requested=false WHERE id=b.id;
   p:=p||jsonb_build_object('previous_method',b.method);
  ELSE
   IF jsonb_typeof(p->'references') IS DISTINCT FROM 'array'
     OR jsonb_array_length(p->'references')=0 THEN RAISE EXCEPTION 'Select assigned units'; END IF;
   FOR ref IN SELECT DISTINCT jsonb_array_elements_text(p->'references') LOOP
    SELECT * INTO STRICT a FROM public.mp_commerce_inventory_assignments
    WHERE provider=b.provider AND site_key=b.site_key AND reference=ref FOR UPDATE;
    IF a.external_order_id<>b.external_order_id OR a.handoff_at IS NOT NULL THEN
     RAISE EXCEPTION 'Select pending units from this order';
    END IF;
    IF EXISTS (SELECT FROM public.mp_shipping_box_units WHERE provider=b.provider
       AND site_key=b.site_key AND assignment_reference=ref AND box_id<>b.id) THEN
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
  IF b.postage<>'purchased' OR b.label_pdf IS NULL OR b.last_error IS NOT NULL OR b.handover_at IS NOT NULL THEN RAISE EXCEPTION 'Persisted valid label required'; END IF;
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
 ELSIF act='handover' THEN
  IF b.handover_at IS NOT NULL THEN RETURN jsonb_build_object('ok',true,'id',b.id,'duplicate',true); END IF;
  IF b.preparation<>'ready' OR NOT EXISTS (SELECT FROM public.mp_shipping_box_units WHERE box_id=b.id) OR (b.method='shipping' AND (b.postage NOT IN ('purchased','manual')
    OR (b.postage='purchased' AND b.print_state<>'confirmed'))) OR coalesce(btrim(p->>'reason'),'')='' THEN
   RAISE EXCEPTION 'Ready package, valid postage, confirmed print and actual handover evidence required'; END IF;
  h_precision := coalesce(nullif(btrim(p->>'time_precision'), ''), 'recorded_only');
  h_tz := nullif(btrim(p->>'event_timezone'), '');
  h_ref := nullif(btrim(p->>'evidence_ref'), '');
  IF h_precision = 'exact' AND nullif(btrim(p->>'occurred_at'), '') IS NOT NULL THEN
   occ_at := (p->>'occurred_at')::timestamptz;
   occ_date := coalesce(CASE WHEN nullif(btrim(p->>'occurred_date'),'') IS NOT NULL THEN (p->>'occurred_date')::date END, (occ_at AT TIME ZONE coalesce(h_tz,'UTC'))::date);
   effective_ts := occ_at;
  ELSIF h_precision = 'date_only' AND nullif(btrim(p->>'occurred_date'), '') IS NOT NULL THEN
   occ_at := NULL;
   occ_date := (p->>'occurred_date')::date;
   effective_ts := now();
  ELSE
   h_precision := 'recorded_only';
   occ_at := NULL;
   occ_date := NULL;
   effective_ts := now();
  END IF;
  UPDATE public.mp_shipping_boxes
  SET handover_at=effective_ts,
      handover_recorded_at=now(),
      handover_occurred_at=occ_at,
      handover_occurred_date=occ_date,
      handover_time_precision=h_precision,
      handover_timezone=h_tz,
      handover_source='manual_operator',
      handover_evidence_ref=h_ref,
      delivery_note=p->>'reason'
  WHERE id=b.id;
  UPDATE public.mp_commerce_inventory_assignments assn SET handoff_at=coalesce(assn.handoff_at, effective_ts),carrier=b.carrier,tracking_number=b.tracking,label_reference=b.carrier_reference
   FROM public.mp_shipping_box_units u WHERE u.box_id=b.id AND (assn.provider,assn.site_key,assn.reference)=(u.provider,u.site_key,u.assignment_reference);
  UPDATE public.mp_commerce_packages k SET method=b.method,tracking=jsonb_build_object('carrier',b.carrier,'service',b.service,'tracking_number',b.tracking,'label_status',b.postage,'tracking_url',public.mp_shipping_tracking_url(b.carrier,b.tracking))
   FROM public.mp_shipping_box_units u WHERE u.box_id=b.id AND (k.provider,k.site_key,k.reference)=(u.provider,u.site_key,u.assignment_reference);
  INSERT INTO public.mp_commerce_shipment_delivery(provider,site_key,movement_reference,target)
   SELECT u.provider,u.site_key,u.assignment_reference,t.target FROM public.mp_shipping_box_units u CROSS JOIN (VALUES('woo'),('erp')) t(target)
   WHERE u.box_id=b.id ON CONFLICT DO NOTHING;
 ELSIF act='delivered' THEN
  IF b.handover_at IS NULL OR coalesce(btrim(p->>'reason'),'')='' THEN RAISE EXCEPTION 'Actual handover and delivery/collection evidence required'; END IF;
  IF b.delivered_at IS NOT NULL THEN RETURN jsonb_build_object('ok',true,'id',b.id,'duplicate',true); END IF;
  UPDATE public.mp_shipping_boxes
  SET delivered_at=now(),
      delivered_recorded_at=now(),
      delivered_time_precision='recorded_only',
      delivered_source='manual_operator',
      delivery_note=p->>'reason'
  WHERE id=b.id;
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

-- Enhance mp_shipping_list to include tracking URL, tracking events, recipient name, and pickup summary.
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
       'carrier_scope_allowed', coalesce((SELECT public.mp_shipping_box_policy_allowed(b, c)
         FROM public.mp_shipping_carrier_config c WHERE c.singleton), false),
       'quote_processing', b.quote_claim_id IS NOT NULL AND b.postage = 'none'
         AND b.preparation = 'ready' AND NOT b.quote_requested AND b.last_error IS NULL,
       'carrier_artifact', b.label_pdf IS NOT NULL,
       'tracking_url', public.mp_shipping_tracking_url(b.carrier, b.tracking),
       'recipient_name', nullif(btrim(concat_ws(' ', b.details->'to_address'->>'firstName', b.details->'to_address'->>'lastName')), ''),
       'print_pending', EXISTS (
         SELECT FROM public.mp_shipping_print_jobs j JOIN public.print_queue q ON q.nocopk = j.queue_id
         WHERE j.box_id = b.id AND q.print_status IN ('Queued', 'Printing')
       ),
       'active_pickup', (
         SELECT jsonb_build_object(
           'id', pk.id, 'status', pk.status, 'environment', pk.environment,
           'requested_date', pk.requested_date, 'confirmed_date', pk.confirmed_date,
           'confirmation', pk.confirmation
         )
         FROM public.mp_carrier_pickup_boxes pb
         JOIN public.mp_carrier_pickups pk ON pk.id = pb.pickup_id
         WHERE pb.box_id = b.id AND pb.active
         LIMIT 1
       ),
       'tracking_events', (
         SELECT coalesce(jsonb_agg(to_jsonb(te) ORDER BY coalesce(te.occurred_at, te.recorded_at) DESC, te.id DESC), '[]')
         FROM (
           SELECT id, carrier_event_id, event_code, event_type, status_category, normalized_status,
                  occurred_at, occurred_date, time_precision, event_timezone, location, source, recorded_at
           FROM public.mp_shipping_tracking_events
           WHERE box_id = b.id
           ORDER BY coalesce(occurred_at, recorded_at) DESC, id DESC
           LIMIT 20
         ) te
       ),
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
