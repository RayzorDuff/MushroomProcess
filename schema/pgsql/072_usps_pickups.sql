-- Grouped USPS TEM pickup scheduling, independent of dispatch and accounting.
BEGIN;
CREATE TABLE public.mp_pickup_facilities (
 site_key text PRIMARY KEY, origin text NOT NULL, address jsonb, checked_at timestamptz,
 worker_at timestamptz NOT NULL DEFAULT now(), dates jsonb NOT NULL DEFAULT '[]', error text
);
CREATE TABLE public.mp_carrier_pickups (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 site_key text NOT NULL REFERENCES public.mp_pickup_facilities,
 environment text NOT NULL DEFAULT 'tem' CHECK (environment='tem'),
 origin text NOT NULL, address jsonb NOT NULL,
 requested_date date NOT NULL, confirmed_date date, next_available boolean NOT NULL,
 packages jsonb NOT NULL, weight_lb numeric NOT NULL CHECK (weight_lb>0),
 confirmation text UNIQUE CHECK (confirmation ~ '^[A-Za-z0-9-]{1,64}$'),
 status text NOT NULL DEFAULT 'queued' CHECK (status IN ('queued','running','scheduled','cancelled','uncertain','absent')),
 operation text NOT NULL DEFAULT 'schedule' CHECK (operation IN ('schedule','reschedule','cancel','inquire')),
 unresolved text, claim uuid, claimed_at timestamptz, error text, created_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE public.mp_carrier_pickup_boxes (
 pickup_id uuid NOT NULL REFERENCES public.mp_carrier_pickups,
 box_id uuid NOT NULL REFERENCES public.mp_shipping_boxes,
 service text NOT NULL, weight_oz numeric NOT NULL, active boolean NOT NULL DEFAULT true,
 PRIMARY KEY(pickup_id,box_id)
);
CREATE UNIQUE INDEX mp_carrier_pickup_one_active_box ON public.mp_carrier_pickup_boxes(box_id) WHERE active;
CREATE TABLE public.mp_carrier_pickup_audit (
 id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, pickup_id uuid NOT NULL REFERENCES public.mp_carrier_pickups,
 actor text NOT NULL, action text NOT NULL, detail jsonb NOT NULL, at timestamptz NOT NULL DEFAULT now()
);
REVOKE ALL ON public.mp_pickup_facilities,public.mp_carrier_pickups,public.mp_carrier_pickup_boxes,
 public.mp_carrier_pickup_audit FROM PUBLIC;

CREATE FUNCTION public.mp_pickup_box_eligible(b public.mp_shipping_boxes) RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT coalesce(b.method='shipping' AND b.preparation='ready' AND b.postage='purchased'
  AND b.carrier='USPS' AND b.print_state='confirmed' AND b.label_pdf IS NOT NULL
  AND b.handover_at IS NULL AND b.delivered_at IS NULL AND b.last_error IS NULL
  AND b.service IN ('USPS_GROUND_ADVANTAGE','PRIORITY_MAIL','PRIORITY_MAIL_EXPRESS')
  AND (CASE WHEN to_jsonb(b) ? 'carrier_environment' THEN to_jsonb(b)->>'carrier_environment'
            ELSE b.quote->>'pickup_label_environment' END)='tem'
  AND CASE WHEN b.details->>'weight_oz' ~ '^[0-9]+(\.[0-9]+)?$'
           THEN (b.details->>'weight_oz')::numeric BETWEEN 0.01 AND 1120 ELSE false END
  AND EXISTS(SELECT FROM public.mp_commerce_orders o WHERE
    (o.provider,o.site_key,o.external_order_id)=(b.provider,b.site_key,b.external_order_id)
    AND o.reservation_confirmed AND o.status IN ('processing','completed')
    AND jsonb_array_length(o.snapshot->'refunds')=0)
  AND EXISTS(SELECT FROM public.mp_shipping_box_units WHERE box_id=b.id), false);
$$;

CREATE FUNCTION public.mp_pickup_guard_box() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
 IF (OLD.quote->>'pickup_label_environment'='tem' OR to_jsonb(OLD)->>'carrier_environment'='tem')
     AND OLD.handover_at IS NULL AND NEW.handover_at IS NOT NULL THEN
  RAISE EXCEPTION 'A USPS TEM label is ineligible for actual handover';
 END IF;
 IF (OLD.postage,OLD.print_state,OLD.details,OLD.service,OLD.preparation)
    IS DISTINCT FROM (NEW.postage,NEW.print_state,NEW.details,NEW.service,NEW.preparation)
    AND EXISTS(SELECT FROM public.mp_carrier_pickup_boxes WHERE box_id=OLD.id AND active) THEN
  RAISE EXCEPTION 'Resolve the active TEM pickup before changing the selected box';
 END IF;
 RETURN NEW;
END;
$$;
CREATE TRIGGER mp_pickup_guard_box BEFORE UPDATE ON public.mp_shipping_boxes
FOR EACH ROW EXECUTE FUNCTION public.mp_pickup_guard_box();

CREATE FUNCTION public.mp_pickup_operator(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
 site text:=p->>'site_key'; act text:=p->>'action'; who text:=nullif(btrim(p->>'operator'),'');
 f public.mp_pickup_facilities%ROWTYPE; r public.mp_carrier_pickups%ROWTYPE;
 selected uuid[]; wanted date; total_oz numeric; counts jsonb; n bigint;
 reason text:=nullif(btrim(p->>'reason'),'');
BEGIN
 IF nullif(site,'') IS NULL THEN RETURN '{}'::jsonb; END IF;
 IF act='list' THEN
  SELECT * INTO f FROM public.mp_pickup_facilities WHERE site_key=site;
  RETURN jsonb_build_object(
   'ready',coalesce(f.address IS NOT NULL AND f.worker_at>now()-interval '5 minutes'
           AND f.checked_at>now()-interval '15 minutes',false),
   'dates',coalesce(f.dates,'[]'),'error',f.error,
   'boxes',coalesce((SELECT jsonb_agg(jsonb_build_object('id',b.id,'reference',b.reference,
    'order_number',b.external_order_id,'service',b.service,'weight_oz',b.details->>'weight_oz') ORDER BY b.reference)
    FROM public.mp_shipping_boxes b WHERE b.site_key=site AND public.mp_pickup_box_eligible(b)
    AND NOT EXISTS(SELECT FROM public.mp_carrier_pickup_boxes x WHERE x.box_id=b.id AND x.active)),'[]'),
   'requests',coalesce((SELECT jsonb_agg((to_jsonb(q)-'origin'-'address'-'claim') || jsonb_build_object(
    'boxes',(SELECT string_agg(b.reference,', ' ORDER BY b.reference) FROM public.mp_carrier_pickup_boxes x
             JOIN public.mp_shipping_boxes b ON b.id=x.box_id WHERE x.pickup_id=q.id),
    'audit',(SELECT jsonb_agg(to_jsonb(h) ORDER BY h.id) FROM public.mp_carrier_pickup_audit h WHERE h.pickup_id=q.id))
    ORDER BY q.created_at DESC) FROM (SELECT * FROM public.mp_carrier_pickups WHERE site_key=site
    ORDER BY (status IN ('cancelled','absent')),created_at DESC LIMIT 100) q),'[]'));
 END IF;
 IF who IS NULL THEN RAISE EXCEPTION 'Operator identity required'; END IF;
 PERFORM pg_advisory_xact_lock(520052);
 SELECT * INTO STRICT f FROM public.mp_pickup_facilities WHERE site_key=site;
 IF act IN ('schedule','reschedule') THEN
  wanted:=(p->>'date')::date;
  IF f.address IS NULL OR f.worker_at<=now()-interval '5 minutes' OR f.checked_at<=now()-interval '15 minutes'
     OR wanted IS NULL OR NOT (f.dates ? wanted::text) THEN
   RAISE EXCEPTION 'Select a current candidate date after USPS eligibility succeeds';
  END IF;
 END IF;
 IF act='schedule' THEN
  IF jsonb_typeof(p->'boxes') IS DISTINCT FROM 'array' OR jsonb_array_length(p->'boxes') NOT BETWEEN 1 AND 1000
   THEN RAISE EXCEPTION 'Select 1 to 1000 boxes'; END IF;
  SELECT array_agg(DISTINCT value::uuid ORDER BY value::uuid) INTO selected FROM jsonb_array_elements_text(p->'boxes');
  PERFORM FROM public.mp_shipping_boxes WHERE id=ANY(selected) ORDER BY id FOR UPDATE;
  SELECT coalesce(sum(qty),0),sum(ounces),
   jsonb_agg(jsonb_build_object('packageType',service,'packageCount',qty) ORDER BY service)
   INTO n,total_oz,counts FROM (
    SELECT b.service,count(*) qty,sum((b.details->>'weight_oz')::numeric) ounces
    FROM public.mp_shipping_boxes b WHERE b.id=ANY(selected) AND b.site_key=site
    AND public.mp_pickup_box_eligible(b) GROUP BY b.service
   ) grouped;
  IF n<>cardinality(selected) THEN
   RAISE EXCEPTION 'Each box requires eligible USPS TEM postage, measured weight and physical print confirmation';
  END IF;
  SELECT q.* INTO r FROM public.mp_carrier_pickups q WHERE q.site_key=site
   AND q.requested_date=wanted AND q.next_available=coalesce((p->>'next_available')::boolean,false)
   AND selected=(SELECT array_agg(x.box_id ORDER BY x.box_id) FROM public.mp_carrier_pickup_boxes x
                 WHERE x.pickup_id=q.id AND x.active);
  IF FOUND THEN RETURN jsonb_build_object('ok',true,'id',r.id,'duplicate',true); END IF;
  IF EXISTS(SELECT FROM public.mp_carrier_pickup_boxes WHERE active AND box_id=ANY(selected)) THEN
   RAISE EXCEPTION 'A selected box already belongs to an active pickup';
  END IF;
  INSERT INTO public.mp_carrier_pickups(site_key,origin,address,requested_date,next_available,packages,weight_lb)
   VALUES(site,f.origin,f.address,wanted,coalesce((p->>'next_available')::boolean,false),counts,ceil(total_oz/16))
   RETURNING * INTO r;
  INSERT INTO public.mp_carrier_pickup_boxes(pickup_id,box_id,service,weight_oz)
   SELECT r.id,b.id,b.service,(b.details->>'weight_oz')::numeric FROM public.mp_shipping_boxes b WHERE b.id=ANY(selected);
 ELSE
  SELECT * INTO STRICT r FROM public.mp_carrier_pickups WHERE id=(p->>'id')::uuid AND site_key=site FOR UPDATE;
  IF act IN ('reschedule','cancel') AND r.status='scheduled' THEN
   UPDATE public.mp_carrier_pickups SET status='queued',operation=act,
    requested_date=coalesce(wanted,requested_date),next_available=CASE WHEN act='reschedule'
     THEN coalesce((p->>'next_available')::boolean,false) ELSE next_available END,error=NULL WHERE id=r.id;
  ELSIF act='inquire' AND (r.status IN ('scheduled','uncertain')
      OR (r.status='running' AND r.claimed_at<now()-interval '10 minutes')) THEN
   IF r.status<>'scheduled' AND reason IS NULL THEN RAISE EXCEPTION 'Enter USPS reconciliation evidence'; END IF;
   IF coalesce(r.confirmation,p->>'confirmation','') !~ '^[A-Za-z0-9-]{1,64}$' THEN
    RAISE EXCEPTION 'Enter the confirmation number recovered from USPS';
   END IF;
   UPDATE public.mp_carrier_pickups SET status='queued',operation='inquire',
    unresolved=coalesce(unresolved,r.operation),confirmation=coalesce(confirmation,p->>'confirmation'),
    claim=NULL,error=NULL WHERE id=r.id;
  ELSIF (act='withdraw' AND r.status='queued' AND r.operation='schedule')
     OR (act='release_uncertain' AND reason IS NOT NULL AND
       (r.status='uncertain' OR (r.status='running' AND r.claimed_at<now()-interval '10 minutes'))) THEN
   UPDATE public.mp_carrier_pickups SET status=CASE WHEN act='withdraw' THEN 'cancelled' ELSE 'absent' END,
    claim=NULL WHERE id=r.id;
   UPDATE public.mp_carrier_pickup_boxes SET active=false WHERE pickup_id=r.id;
  ELSE
   RAISE EXCEPTION 'Pickup cannot perform this action in its current state';
  END IF;
 END IF;
 INSERT INTO public.mp_carrier_pickup_audit(pickup_id,actor,action,detail) VALUES
  (r.id,who,act,jsonb_strip_nulls(jsonb_build_object('requested_date',wanted,'reason',reason,
        'next_available',p->'next_available','recovered_confirmation',p->'confirmation')));
 RETURN jsonb_build_object('ok',true,'id',r.id);
END;
$$;

CREATE FUNCTION public.mp_pickup_worker(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
 act text:=p->>'action'; site text:=p->>'site_key'; origin_key text:=p->>'origin';
 f public.mp_pickup_facilities%ROWTYPE; r public.mp_carrier_pickups%ROWTYPE; outcome text:=p->>'status';
BEGIN
 IF act='heartbeat' THEN
  INSERT INTO public.mp_pickup_facilities AS facility(site_key,origin) VALUES(site,origin_key)
  ON CONFLICT (site_key) DO UPDATE SET worker_at=now() WHERE facility.origin=excluded.origin;
  IF NOT FOUND THEN RAISE EXCEPTION 'Pickup site is bound to a different private origin'; END IF;
  SELECT * INTO STRICT f FROM public.mp_pickup_facilities WHERE site_key=site;
  RETURN jsonb_build_object('refresh',f.checked_at IS NULL OR
   f.checked_at<now()-CASE WHEN f.address IS NULL THEN interval '5 minutes' ELSE interval '10 minutes' END);
 ELSIF act='eligibility' THEN
  UPDATE public.mp_pickup_facilities SET checked_at=now(),address=p->'address',error=p->>'error'
   WHERE site_key=site AND origin=origin_key;
  RETURN '{}'::jsonb;
 ELSIF act='next' THEN
  PERFORM pg_advisory_xact_lock(520052);
  UPDATE public.mp_pickup_facilities SET dates=p->'dates' WHERE site_key=site AND origin=origin_key RETURNING * INTO STRICT f;
  SELECT * INTO r FROM public.mp_carrier_pickups WHERE site_key=site AND origin=origin_key AND status='queued'
   AND (operation IN ('cancel','inquire') OR (f.address IS NOT NULL AND f.checked_at>now()-interval '15 minutes'))
   ORDER BY created_at LIMIT 1 FOR UPDATE;
  IF NOT FOUND THEN RETURN NULL; END IF;
  IF r.operation IN ('schedule','reschedule') AND
    (r.address IS DISTINCT FROM f.address OR NOT (f.dates ? r.requested_date::text) OR EXISTS(
      SELECT FROM public.mp_carrier_pickup_boxes x JOIN public.mp_shipping_boxes b ON b.id=x.box_id
      WHERE x.pickup_id=r.id AND NOT public.mp_pickup_box_eligible(b))) THEN
   UPDATE public.mp_carrier_pickups SET status=CASE WHEN r.operation='schedule' THEN 'absent' ELSE 'scheduled' END,
    error='Candidate date, facility address or selected box became ineligible before submission' WHERE id=r.id;
   IF r.operation='schedule' THEN UPDATE public.mp_carrier_pickup_boxes SET active=false WHERE pickup_id=r.id; END IF;
   INSERT INTO public.mp_carrier_pickup_audit(pickup_id,actor,action,detail)
    VALUES(r.id,'usps-tem-worker','ineligible',jsonb_build_object('operation',r.operation));
   RETURN NULL;
  END IF;
  UPDATE public.mp_carrier_pickups SET status='running',claim=gen_random_uuid(),claimed_at=now()
   WHERE id=r.id RETURNING * INTO r;
  INSERT INTO public.mp_carrier_pickup_audit(pickup_id,actor,action,detail)
   VALUES(r.id,'usps-tem-worker','claimed',jsonb_build_object('operation',r.operation));
  RETURN to_jsonb(r);
 ELSIF act='finish' THEN
  PERFORM pg_advisory_xact_lock(520052);
  SELECT * INTO r FROM public.mp_carrier_pickups WHERE id=(p->>'id')::uuid AND status='running'
   AND claim=(p->>'claim')::uuid FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('stale',true); END IF;
  IF outcome='scheduled' THEN
   IF coalesce(p->>'confirmation','') !~ '^[A-Za-z0-9-]{1,64}$' OR p->>'confirmed_date' IS NULL
     OR (r.confirmation IS NOT NULL AND r.confirmation<>p->>'confirmation')
     OR EXISTS(SELECT FROM public.mp_carrier_pickups WHERE confirmation=p->>'confirmation' AND id<>r.id)
    THEN
     outcome:='uncertain';
     p:=(p-'confirmation'-'confirmed_date')||jsonb_build_object('error','Conflicting USPS confirmation');
   ELSIF (SELECT jsonb_object_agg(x->>'packageType',x->'packageCount') FROM jsonb_array_elements(r.packages) x)
          IS DISTINCT FROM p->'counts' THEN
     outcome:='uncertain';
     p:=p||jsonb_build_object('error','USPS package counts differ from selected boxes');
   END IF;
  ELSIF NOT coalesce(outcome='uncertain' OR (outcome='cancelled' AND r.operation='cancel')
     OR (outcome='absent' AND r.operation='inquire' AND r.unresolved='cancel'),false) THEN
   RAISE EXCEPTION 'Unexpected pickup receipt';
  END IF;
  UPDATE public.mp_carrier_pickups SET status=outcome,claim=NULL,error=p->>'error',
   confirmation=coalesce(p->>'confirmation',confirmation),
   confirmed_date=coalesce((p->>'confirmed_date')::date,confirmed_date),
   unresolved=CASE WHEN outcome='uncertain' THEN coalesce(unresolved,r.operation) END WHERE id=r.id;
  IF outcome IN ('cancelled','absent') THEN UPDATE public.mp_carrier_pickup_boxes SET active=false WHERE pickup_id=r.id; END IF;
  INSERT INTO public.mp_carrier_pickup_audit(pickup_id,actor,action,detail)
   VALUES(r.id,'usps-tem-worker',outcome,p-'id'-'claim'-'action');
  RETURN jsonb_build_object('ok',true);
 END IF;
 RAISE EXCEPTION 'Unknown pickup worker action';
END;
$$;

REVOKE ALL ON FUNCTION public.mp_pickup_box_eligible(public.mp_shipping_boxes), public.mp_pickup_guard_box(),
 public.mp_pickup_operator(jsonb), public.mp_pickup_worker(jsonb) FROM PUBLIC;
DO $$
BEGIN
 IF EXISTS(SELECT FROM pg_roles WHERE rolname='mp_shipping_operator') THEN
  GRANT EXECUTE ON FUNCTION public.mp_pickup_operator(jsonb) TO mp_shipping_operator;
 END IF;
 IF EXISTS(SELECT FROM pg_roles WHERE rolname='mp_shipping_worker') THEN
  GRANT EXECUTE ON FUNCTION public.mp_pickup_worker(jsonb) TO mp_shipping_worker;
 END IF;
END;
$$;
COMMIT;
