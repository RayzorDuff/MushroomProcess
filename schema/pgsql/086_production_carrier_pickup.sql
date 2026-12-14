-- #127 / Release B: Extend grouped USPS Carrier Pickup to support both TEM and Production
-- environments, expose active scheduled pickups on boxes in mp_shipping_list, and keep
-- pickup scheduling strictly separate from actual carrier handover / order completion.
BEGIN;
SET LOCAL lock_timeout='10s';
SELECT pg_advisory_xact_lock(520052);

DO $$
DECLARE
    constraint_name text;
BEGIN
    IF to_regclass('public.mp_carrier_pickups') IS NULL THEN
        RAISE EXCEPTION 'Install 073_usps_pickups.sql before production carrier pickup';
    END IF;
    ALTER TABLE public.mp_pickup_facilities
        ADD COLUMN IF NOT EXISTS environment text NOT NULL DEFAULT 'tem'
            CHECK (environment IN ('tem', 'production'));

    FOR constraint_name IN
        SELECT conname FROM pg_constraint
        WHERE conrelid = 'public.mp_carrier_pickups'::regclass
          AND contype = 'c'
          AND pg_get_constraintdef(oid) LIKE '%environment%'
    LOOP
        EXECUTE format('ALTER TABLE public.mp_carrier_pickups DROP CONSTRAINT %I', constraint_name);
    END LOOP;

    ALTER TABLE public.mp_carrier_pickups
        ADD CONSTRAINT mp_carrier_pickups_environment_chk CHECK (environment IN ('tem', 'production'));
END $$;

CREATE OR REPLACE FUNCTION public.mp_pickup_box_eligible(b public.mp_shipping_boxes) RETURNS boolean
LANGUAGE sql STABLE SET search_path=pg_catalog,pg_temp AS $$
 SELECT coalesce(
   b.method = 'shipping'
   AND b.preparation = 'ready'
   AND b.postage = 'purchased'
   AND b.carrier = 'USPS'
   AND b.print_state = 'confirmed'
   AND b.label_pdf IS NOT NULL
   AND b.handover_at IS NULL
   AND b.delivered_at IS NULL
   AND b.last_error IS NULL
   AND b.service IN ('USPS_GROUND_ADVANTAGE', 'PRIORITY_MAIL', 'PRIORITY_MAIL_EXPRESS')
   AND b.carrier_receipt IS NOT NULL
   AND EXISTS (
     SELECT FROM public.mp_shipping_carrier_config c
     WHERE c.singleton AND c.enabled AND NOT c.paused
       AND c.environment IN ('tem', 'production')
       AND b.carrier_environment = c.environment
   )
   AND CASE WHEN b.details->>'weight_oz' ~ '^[0-9]+(\.[0-9]+)?$'
            THEN (b.details->>'weight_oz')::numeric BETWEEN 0.01 AND 1120 ELSE false END
   AND EXISTS (
     SELECT FROM public.mp_commerce_orders o
     WHERE (o.provider, o.site_key, o.external_order_id) = (b.provider, b.site_key, b.external_order_id)
       AND o.reservation_confirmed
       AND o.status IN ('processing', 'completed')
       AND o.snapshot->'refunds' = '[]'::jsonb
   )
   AND EXISTS (SELECT FROM public.mp_shipping_box_units WHERE box_id = b.id),
   false
 );
$$;

CREATE OR REPLACE FUNCTION public.mp_pickup_guard_box() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
 IF (OLD.postage, OLD.print_state, OLD.details, OLD.service, OLD.preparation)
    IS DISTINCT FROM (NEW.postage, NEW.print_state, NEW.details, NEW.service, NEW.preparation)
    AND EXISTS (SELECT FROM public.mp_carrier_pickup_boxes WHERE box_id = OLD.id AND active) THEN
  RAISE EXCEPTION 'Resolve the active carrier pickup before changing the selected box';
 END IF;
 RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.mp_pickup_operator(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
 site text := p->>'site_key';
 act text := p->>'action';
 who text := nullif(btrim(p->>'operator'), '');
 cfg public.mp_shipping_carrier_config%ROWTYPE;
 env text;
 f public.mp_pickup_facilities%ROWTYPE;
 r public.mp_carrier_pickups%ROWTYPE;
 selected uuid[];
 wanted date;
 total_oz numeric;
 counts jsonb;
 n bigint;
 reason text := nullif(btrim(p->>'reason'), '');
BEGIN
 IF nullif(site, '') IS NULL THEN RETURN '{}'::jsonb; END IF;
 SELECT * INTO cfg FROM public.mp_shipping_carrier_config WHERE singleton;
 env := coalesce(cfg.environment, 'tem');
 IF act = 'list' THEN
  SELECT * INTO f FROM public.mp_pickup_facilities WHERE site_key = site AND environment = env;
  RETURN jsonb_build_object(
   'environment', env,
   'ready', coalesce(cfg.enabled AND NOT cfg.paused
           AND f.address IS NOT NULL
           AND f.worker_at > now() - interval '5 minutes'
           AND f.checked_at > now() - interval '15 minutes', false),
   'dates', coalesce(f.dates, '[]'),
   'error', f.error,
   'boxes', coalesce((
     SELECT jsonb_agg(jsonb_build_object(
       'id', b.id, 'reference', b.reference, 'order_number', b.external_order_id,
       'service', b.service, 'weight_oz', b.details->>'weight_oz'
     ) ORDER BY b.reference)
     FROM public.mp_shipping_boxes b
     WHERE b.site_key = site AND public.mp_pickup_box_eligible(b)
       AND NOT EXISTS (SELECT FROM public.mp_carrier_pickup_boxes x WHERE x.box_id = b.id AND x.active)
   ), '[]'),
   'requests', coalesce((
     SELECT jsonb_agg((to_jsonb(q) - 'origin' - 'address' - 'claim') || jsonb_build_object(
       'boxes', (
         SELECT string_agg(b.reference, ', ' ORDER BY b.reference)
         FROM public.mp_carrier_pickup_boxes x
         JOIN public.mp_shipping_boxes b ON b.id = x.box_id
         WHERE x.pickup_id = q.id
       ),
       'audit', (
         SELECT jsonb_agg(to_jsonb(h) ORDER BY h.id)
         FROM public.mp_carrier_pickup_audit h
         WHERE h.pickup_id = q.id
       )
     ) ORDER BY q.created_at DESC)
     FROM (
       SELECT * FROM public.mp_carrier_pickups
       WHERE site_key = site AND environment = env
       ORDER BY (status IN ('cancelled', 'absent')), created_at DESC LIMIT 100
     ) q
   ), '[]')
  );
 END IF;
 IF who IS NULL THEN RAISE EXCEPTION 'Operator identity required'; END IF;
 IF cfg.enabled IS DISTINCT FROM true OR cfg.paused OR cfg.environment NOT IN ('tem', 'production') THEN
  RAISE EXCEPTION 'Carrier pickup requires an enabled, unpaused carrier configuration';
 END IF;
 PERFORM pg_advisory_xact_lock(520052);
 SELECT * INTO STRICT f FROM public.mp_pickup_facilities WHERE site_key = site AND environment = env;
 IF act IN ('schedule', 'reschedule') THEN
  wanted := (p->>'date')::date;
  IF f.address IS NULL OR f.worker_at <= now() - interval '5 minutes' OR f.checked_at <= now() - interval '15 minutes'
     OR wanted IS NULL OR NOT (f.dates ? wanted::text) THEN
   RAISE EXCEPTION 'Select a current candidate date after USPS eligibility succeeds';
  END IF;
 END IF;
 IF act = 'schedule' THEN
  IF jsonb_typeof(p->'boxes') IS DISTINCT FROM 'array' OR jsonb_array_length(p->'boxes') NOT BETWEEN 1 AND 1000 THEN
   RAISE EXCEPTION 'Select 1 to 1000 boxes';
  END IF;
  SELECT array_agg(DISTINCT value::uuid ORDER BY value::uuid) INTO selected FROM jsonb_array_elements_text(p->'boxes');
  PERFORM FROM public.mp_shipping_boxes WHERE id = ANY(selected) ORDER BY id FOR UPDATE;
  SELECT coalesce(sum(qty), 0), sum(ounces),
   jsonb_agg(jsonb_build_object('packageType', service, 'packageCount', qty) ORDER BY service)
   INTO n, total_oz, counts FROM (
    SELECT b.service, count(*) qty, sum((b.details->>'weight_oz')::numeric) ounces
    FROM public.mp_shipping_boxes b
    WHERE b.id = ANY(selected) AND b.site_key = site AND public.mp_pickup_box_eligible(b)
    GROUP BY b.service
   ) grouped;
  IF n <> cardinality(selected) THEN
   RAISE EXCEPTION 'Each box requires eligible USPS postage for the active environment, measured weight and physical print confirmation';
  END IF;
  SELECT q.* INTO r FROM public.mp_carrier_pickups q
  WHERE q.site_key = site AND q.environment = env
    AND q.requested_date = wanted
    AND q.next_available = coalesce((p->>'next_available')::boolean, false)
    AND selected = (
      SELECT array_agg(x.box_id ORDER BY x.box_id)
      FROM public.mp_carrier_pickup_boxes x
      WHERE x.pickup_id = q.id AND x.active
    );
  IF FOUND THEN RETURN jsonb_build_object('ok', true, 'id', r.id, 'duplicate', true); END IF;
  IF EXISTS (SELECT FROM public.mp_carrier_pickup_boxes WHERE active AND box_id = ANY(selected)) THEN
   RAISE EXCEPTION 'A selected box already belongs to an active pickup';
  END IF;
  INSERT INTO public.mp_carrier_pickups(site_key, environment, origin, address, requested_date, next_available, packages, weight_lb)
   VALUES (site, env, f.origin, f.address, wanted, coalesce((p->>'next_available')::boolean, false), counts, ceil(total_oz / 16))
   RETURNING * INTO r;
  INSERT INTO public.mp_carrier_pickup_boxes(pickup_id, box_id, service, weight_oz)
   SELECT r.id, b.id, b.service, (b.details->>'weight_oz')::numeric
   FROM public.mp_shipping_boxes b WHERE b.id = ANY(selected);
 ELSE
  SELECT * INTO STRICT r FROM public.mp_carrier_pickups WHERE id = (p->>'id')::uuid AND site_key = site AND environment = env FOR UPDATE;
  IF act IN ('reschedule', 'cancel') AND r.status = 'scheduled' THEN
   UPDATE public.mp_carrier_pickups
   SET status = 'queued', operation = act,
       requested_date = coalesce(wanted, requested_date),
       next_available = CASE WHEN act = 'reschedule' THEN coalesce((p->>'next_available')::boolean, false) ELSE next_available END,
       error = NULL
   WHERE id = r.id;
  ELSIF act = 'inquire' AND (r.status IN ('scheduled', 'uncertain')
      OR (r.status = 'running' AND r.claimed_at < now() - interval '10 minutes')) THEN
   IF r.status <> 'scheduled' AND reason IS NULL THEN RAISE EXCEPTION 'Enter USPS reconciliation evidence'; END IF;
   IF coalesce(r.confirmation, p->>'confirmation', '') !~ '^[A-Za-z0-9-]{1,64}$' THEN
    RAISE EXCEPTION 'Enter the confirmation number recovered from USPS';
   END IF;
   UPDATE public.mp_carrier_pickups
   SET status = 'queued', operation = 'inquire',
       unresolved = coalesce(unresolved, r.operation),
       confirmation = coalesce(confirmation, p->>'confirmation'),
       claim = NULL, error = NULL
   WHERE id = r.id;
  ELSIF (act = 'withdraw' AND r.status = 'queued' AND r.operation = 'schedule')
     OR (act = 'release_uncertain' AND reason IS NOT NULL AND
       (r.status = 'uncertain' OR (r.status = 'running' AND r.claimed_at < now() - interval '10 minutes'))) THEN
   UPDATE public.mp_carrier_pickups
   SET status = CASE WHEN act = 'withdraw' THEN 'cancelled' ELSE 'absent' END, claim = NULL
   WHERE id = r.id;
   UPDATE public.mp_carrier_pickup_boxes SET active = false WHERE pickup_id = r.id;
  ELSE
   RAISE EXCEPTION 'Pickup cannot perform this action in its current state';
  END IF;
 END IF;
 INSERT INTO public.mp_carrier_pickup_audit(pickup_id, actor, action, detail) VALUES
  (r.id, who, act, jsonb_strip_nulls(jsonb_build_object(
    'environment', env, 'requested_date', wanted, 'reason', reason,
    'next_available', p->'next_available', 'recovered_confirmation', p->'confirmation'
  )));
 RETURN jsonb_build_object('ok', true, 'id', r.id);
END;
$$;

CREATE OR REPLACE FUNCTION public.mp_pickup_worker(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE
 act text := p->>'action';
 site text := p->>'site_key';
 origin_key text := p->>'origin';
 env text := coalesce(nullif(p->>'environment', ''), 'tem');
 actor_name text := 'usps-' || env || '-worker';
 cfg public.mp_shipping_carrier_config%ROWTYPE;
 f public.mp_pickup_facilities%ROWTYPE;
 r public.mp_carrier_pickups%ROWTYPE;
 outcome text := p->>'status';
BEGIN
 IF env NOT IN ('tem', 'production') THEN
  RAISE EXCEPTION 'Explicit carrier pickup environment required';
 END IF;
 SELECT * INTO cfg FROM public.mp_shipping_carrier_config WHERE singleton;
 IF act <> 'finish' AND (cfg.enabled IS DISTINCT FROM true OR cfg.environment IS DISTINCT FROM env) THEN
  RAISE EXCEPTION 'Carrier pickup worker disabled or environment mismatch';
 END IF;
 IF act = 'heartbeat' THEN
  INSERT INTO public.mp_pickup_facilities AS facility(site_key, environment, origin)
  VALUES (site, env, origin_key)
  ON CONFLICT (site_key) DO UPDATE
    SET worker_at = now(), environment = excluded.environment
    WHERE facility.origin = excluded.origin AND facility.environment = excluded.environment;
  IF NOT FOUND THEN RAISE EXCEPTION 'Pickup site is bound to a different private origin or environment'; END IF;
  SELECT * INTO STRICT f FROM public.mp_pickup_facilities WHERE site_key = site;
  RETURN jsonb_build_object('refresh', f.checked_at IS NULL OR
   f.checked_at < now() - CASE WHEN f.address IS NULL THEN interval '5 minutes' ELSE interval '10 minutes' END);
 ELSIF act = 'eligibility' THEN
  UPDATE public.mp_pickup_facilities SET checked_at = now(), address = p->'address', error = p->>'error'
   WHERE site_key = site AND origin = origin_key AND environment = env;
  RETURN '{}'::jsonb;
 ELSIF act = 'next' THEN
  PERFORM pg_advisory_xact_lock(520052);
  UPDATE public.mp_pickup_facilities SET dates = p->'dates'
   WHERE site_key = site AND origin = origin_key AND environment = env
   RETURNING * INTO STRICT f;
  IF cfg.paused THEN
   SELECT * INTO r FROM public.mp_carrier_pickups
   WHERE site_key = site AND origin = origin_key AND environment = env
     AND status = 'queued' AND operation IN ('cancel', 'inquire')
   ORDER BY created_at LIMIT 1 FOR UPDATE;
  ELSE
   SELECT * INTO r FROM public.mp_carrier_pickups
   WHERE site_key = site AND origin = origin_key AND environment = env AND status = 'queued'
     AND (operation IN ('cancel', 'inquire') OR (f.address IS NOT NULL AND f.checked_at > now() - interval '15 minutes'))
   ORDER BY created_at LIMIT 1 FOR UPDATE;
  END IF;
  IF NOT FOUND THEN RETURN NULL; END IF;
  IF r.operation IN ('schedule', 'reschedule') AND
    (r.address IS DISTINCT FROM f.address OR NOT (f.dates ? r.requested_date::text) OR EXISTS (
      SELECT FROM public.mp_carrier_pickup_boxes x JOIN public.mp_shipping_boxes b ON b.id = x.box_id
      WHERE x.pickup_id = r.id AND NOT public.mp_pickup_box_eligible(b))) THEN
   UPDATE public.mp_carrier_pickups
   SET status = CASE WHEN r.operation = 'schedule' THEN 'absent' ELSE 'scheduled' END,
       error = 'Candidate date, facility address or selected box became ineligible before submission'
   WHERE id = r.id;
   IF r.operation = 'schedule' THEN UPDATE public.mp_carrier_pickup_boxes SET active = false WHERE pickup_id = r.id; END IF;
   INSERT INTO public.mp_carrier_pickup_audit(pickup_id, actor, action, detail)
    VALUES (r.id, actor_name, 'ineligible', jsonb_build_object('operation', r.operation));
   RETURN NULL;
  END IF;
  UPDATE public.mp_carrier_pickups SET status = 'running', claim = gen_random_uuid(), claimed_at = now()
   WHERE id = r.id RETURNING * INTO r;
  INSERT INTO public.mp_carrier_pickup_audit(pickup_id, actor, action, detail)
   VALUES (r.id, actor_name, 'claimed', jsonb_build_object('operation', r.operation));
  RETURN to_jsonb(r);
 ELSIF act = 'finish' THEN
  PERFORM pg_advisory_xact_lock(520052);
  SELECT * INTO r FROM public.mp_carrier_pickups
   WHERE id = (p->>'id')::uuid AND status = 'running' AND claim = (p->>'claim')::uuid FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('stale', true); END IF;
  actor_name := 'usps-' || r.environment || '-worker';
  IF outcome = 'scheduled' THEN
   IF coalesce(p->>'confirmation', '') !~ '^[A-Za-z0-9-]{1,64}$' OR p->>'confirmed_date' IS NULL
     OR (r.confirmation IS NOT NULL AND r.confirmation <> p->>'confirmation')
     OR EXISTS (SELECT FROM public.mp_carrier_pickups WHERE confirmation = p->>'confirmation' AND id <> r.id) THEN
    outcome := 'uncertain';
    p := (p - 'confirmation' - 'confirmed_date') || jsonb_build_object('error', 'Conflicting USPS confirmation');
   ELSIF (SELECT jsonb_object_agg(x->>'packageType', x->'packageCount') FROM jsonb_array_elements(r.packages) x)
          IS DISTINCT FROM p->'counts' THEN
    outcome := 'uncertain';
    p := p || jsonb_build_object('error', 'USPS package counts differ from selected boxes');
   END IF;
  ELSIF NOT coalesce(outcome = 'uncertain' OR (outcome = 'cancelled' AND r.operation = 'cancel')
     OR (outcome = 'absent' AND r.operation = 'inquire' AND r.unresolved = 'cancel'), false) THEN
   RAISE EXCEPTION 'Unexpected pickup receipt';
  END IF;
  UPDATE public.mp_carrier_pickups
  SET status = outcome, claim = NULL, error = p->>'error',
      confirmation = coalesce(p->>'confirmation', confirmation),
      confirmed_date = coalesce((p->>'confirmed_date')::date, confirmed_date),
      unresolved = CASE WHEN outcome = 'uncertain' THEN coalesce(unresolved, r.operation) END
  WHERE id = r.id;
  IF outcome IN ('cancelled', 'absent') THEN
   UPDATE public.mp_carrier_pickup_boxes SET active = false WHERE pickup_id = r.id;
  END IF;
  INSERT INTO public.mp_carrier_pickup_audit(pickup_id, actor, action, detail)
   VALUES (r.id, actor_name, outcome, p - 'id' - 'claim' - 'action');
  RETURN jsonb_build_object('ok', true);
 END IF;
 RAISE EXCEPTION 'Unknown pickup worker action';
END;
$$;

-- Expose active scheduled pickup summary on each box in mp_shipping_list without conflating with handover.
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
