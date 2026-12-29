-- Cash collection at the door and at pickup (RootedOps #320, #144, #170, #175): what the customer gave, the change,
-- entries made after the fact, retry after a repair, and one fulfillment state for every page.
-- This migration records no receipt, posts nothing and changes no existing receipt, delivery or admission.
BEGIN;
SET LOCAL lock_timeout = '10s';
DO $$ BEGIN
 IF to_regprocedure('public.mp_commerce_cash_state(text,text)') IS NULL
    OR to_regprocedure('public.mp_shipping_box_milestone(public.mp_shipping_boxes)') IS NULL
    OR NOT EXISTS (SELECT FROM pg_constraint WHERE conrelid = 'public.mp_commerce_cash_deferrals'::regclass
                   AND conname = 'mp_commerce_cash_deferrals_shipping_method_check') THEN
  RAISE EXCEPTION 'Install migrations through 111 before 114';
 END IF;
END $$;

-- Columns stay empty on receipts from before this migration: nobody recorded those facts.
ALTER TABLE public.mp_commerce_cash_receipts
 ADD COLUMN IF NOT EXISTS tendered numeric(18,2),
 ADD COLUMN IF NOT EXISTS change_given numeric(18,2),
 ADD COLUMN IF NOT EXISTS entry_kind text,
 ADD COLUMN IF NOT EXISTS occurred_on date,
 ADD COLUMN IF NOT EXISTS evidence text,
 ADD COLUMN IF NOT EXISTS recorded_at timestamptz;
ALTER TABLE public.mp_commerce_cash_receipts ALTER COLUMN recorded_at SET DEFAULT now();
ALTER TABLE public.mp_commerce_cash_receipts
 DROP CONSTRAINT IF EXISTS mp_commerce_cash_tender_check,
 DROP CONSTRAINT IF EXISTS mp_commerce_cash_entry_check;
ALTER TABLE public.mp_commerce_cash_receipts
 ADD CONSTRAINT mp_commerce_cash_tender_check CHECK (
  (tendered IS NULL AND change_given IS NULL)
  OR (tendered IS NOT NULL AND change_given IS NOT NULL AND change_given >= 0 AND tendered - change_given = amount)),
 ADD CONSTRAINT mp_commerce_cash_entry_check CHECK (
  (entry_kind IS NULL AND occurred_on IS NULL)
  OR (entry_kind IS NOT NULL AND entry_kind = 'live' AND occurred_on IS NULL)
  OR (entry_kind IS NOT NULL AND entry_kind = 'historical' AND occurred_on IS NOT NULL AND evidence IS NOT NULL AND btrim(evidence) <> ''));

CREATE TABLE IF NOT EXISTS public.mp_commerce_cash_events (
 id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
 receipt_id uuid NOT NULL REFERENCES public.mp_commerce_cash_receipts(receipt_id),
 event text NOT NULL CHECK (event IN ('recorded', 'erp_posted', 'woo_acknowledged', 'failed', 'resumed')),
 code text, operator text, note text,
 created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS mp_commerce_cash_events_receipt ON public.mp_commerce_cash_events (receipt_id, id);
REVOKE ALL ON public.mp_commerce_cash_events FROM PUBLIC;

CREATE OR REPLACE FUNCTION public.mp_commerce_cash_progress(p jsonb) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE r public.mp_commerce_cash_receipts%ROWTYPE; v_status text;
BEGIN
 PERFORM pg_advisory_xact_lock(520052);
 SELECT * INTO r FROM public.mp_commerce_cash_receipts
  WHERE receipt_id = (p->>'receipt_id')::uuid AND provider = 'woocommerce' FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Unknown cash receipt'; END IF;
 IF p->>'step' = 'erp' THEN
  PERFORM public.mp_commerce_ack_cash(r.receipt_id, p->'references');
  UPDATE public.mp_commerce_cash_receipts SET posting_attempts = 0, last_error = NULL, next_attempt_at = NULL
   WHERE receipt_id = r.receipt_id;
  IF r.erp_references IS NULL THEN INSERT INTO public.mp_commerce_cash_events(receipt_id, event) VALUES (r.receipt_id, 'erp_posted'); END IF;
  SELECT status INTO v_status FROM public.mp_commerce_orders
   WHERE (provider, site_key, external_order_id) = (r.provider, r.site_key, r.external_order_id);
  -- The payment stands even if the order was cancelled meanwhile; it is then reviewed, not released.
  IF v_status NOT IN ('processing', 'completed') THEN RETURN 'review'; END IF;
  RETURN public.mp_commerce_confirm_cash(r.receipt_id);
 ELSIF p->>'step' = 'woo' THEN
  IF r.erp_references IS NULL THEN RAISE EXCEPTION 'Posted cash receipt required'; END IF;
  UPDATE public.mp_commerce_cash_receipts SET woo_acknowledged_at = coalesce(woo_acknowledged_at, now()),
    posting_attempts = 0, last_error = NULL, next_attempt_at = NULL WHERE receipt_id = r.receipt_id;
  IF r.woo_acknowledged_at IS NULL THEN INSERT INTO public.mp_commerce_cash_events(receipt_id, event) VALUES (r.receipt_id, 'woo_acknowledged'); END IF;
  RETURN 'acknowledged';
 ELSIF p->>'step' = 'retry' AND coalesce(p->>'error', '') ~ '^[a-z][a-z0-9_:]{2,79}$' THEN
  UPDATE public.mp_commerce_cash_receipts SET posting_attempts = posting_attempts + 1, last_error = p->>'error',
    next_attempt_at = now() + make_interval(secs => least(3600, 30 * power(2, least(posting_attempts, 10)))::int)
   WHERE receipt_id = r.receipt_id;
  -- One row for each new problem, not for each retry of the same one.
  IF r.last_error IS DISTINCT FROM p->>'error' THEN
   INSERT INTO public.mp_commerce_cash_events(receipt_id, event, code) VALUES (r.receipt_id, 'failed', p->>'error');
  END IF;
  RETURN 'scheduled';
 END IF;
 RAISE EXCEPTION 'Unknown cash receipt step';
END $$;

-- Payment state for the pages and the worker. NULL when the order is not a cash order.
-- Collecting the money and posting it are separate: 'collected' never waits for ERPNext or WooCommerce.
CREATE OR REPLACE FUNCTION public.mp_commerce_cash_state(p_site text, p_order text) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, public AS $$
 SELECT jsonb_build_object(
  'status', o.status, 'currency', o.snapshot->>'currency', 'total', o.snapshot->>'total',
  'amount_due', CASE WHEN public.mp_commerce_cash_received(o.provider, o.site_key, o.external_order_id) THEN '0.00' ELSE o.snapshot->>'total' END,
  'preparation_released', o.reservation_confirmed,
  'collection', CASE
    WHEN public.mp_commerce_cash_received(o.provider, o.site_key, o.external_order_id) THEN 'collected'
    WHEN r.receipt_id IS NOT NULL THEN 'review'
    WHEN o.status IN ('processing', 'completed') AND o.snapshot->'refunds' = '[]'::jsonb THEN 'due'
    ELSE 'not_collectable' END,
  'accounting', CASE
    WHEN r.receipt_id IS NULL THEN 'not_started'
    WHEN r.woo_acknowledged_at IS NOT NULL THEN 'complete'
    WHEN o.status NOT IN ('processing', 'completed') THEN 'needs_administrator'
    WHEN r.last_error ~ '^erp:' AND r.last_error !~ '^erp:(transport|invalid_response|http_error)$' OR r.posting_attempts >= 6 THEN 'needs_administrator'
    WHEN r.last_error IS NOT NULL THEN 'retrying'
    WHEN r.erp_references IS NOT NULL THEN 'erp_posted'
    ELSE 'pending' END,
  'deferred', CASE WHEN d.policy_id IS NULL THEN NULL ELSE
    jsonb_build_object('shipping_method', d.shipping_method, 'policy_id', d.policy_id, 'at', d.created_at) END,
  'receipt', CASE WHEN r.receipt_id IS NULL THEN NULL ELSE jsonb_build_object(
    'receipt_id', r.receipt_id, 'amount', r.amount::text, 'currency', r.currency, 'received_at', r.received_at,
    'operator', r.operator, 'tendered', r.tendered::text, 'change_given', r.change_given::text,
    'entry_kind', r.entry_kind, 'occurred_on', r.occurred_on, 'recorded_at', r.recorded_at,
    'erp_references', r.erp_references, 'erp_acknowledged_at', r.erp_acknowledged_at,
    'woo_acknowledged_at', r.woo_acknowledged_at, 'attempts', r.posting_attempts,
    'last_error', r.last_error, 'next_attempt_at', r.next_attempt_at) END)
 FROM public.mp_commerce_orders o
 LEFT JOIN public.mp_commerce_cash_deferrals d USING (provider, site_key, external_order_id)
 LEFT JOIN public.mp_commerce_cash_receipts r USING (provider, site_key, external_order_id)
 WHERE o.provider = 'woocommerce' AND o.site_key = p_site AND o.external_order_id = p_order
   AND o.snapshot->>'payment_processor' = 'cash'
$$;

-- Record the cash an employee counted. The receipt is always the exact order total; tendered and change are its evidence.
-- Every refusal is an answer with a sentence for the employee, not a database error.
CREATE OR REPLACE FUNCTION public.mp_commerce_collect_cash(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE
 o public.mp_commerce_orders%ROWTYPE; v_total numeric(18,2); v_tendered numeric(18,2); v_change numeric(18,2);
 v_kind text := coalesce(p->>'entry_kind', 'live'); v_on date; v_note text := nullif(btrim(p->>'evidence'), '');
 v_operator text := nullif(btrim(p->>'operator'), ''); v_result jsonb; v_receipt uuid;
 v_site text := p->>'site_key'; v_order text := p->>'external_order_id';
BEGIN
 PERFORM pg_advisory_xact_lock(520052);
 SELECT * INTO o FROM public.mp_commerce_orders
  WHERE provider = 'woocommerce' AND site_key = v_site AND external_order_id = v_order FOR UPDATE;
 IF NOT FOUND OR o.snapshot->>'payment_processor' IS DISTINCT FROM 'cash' THEN
  RETURN jsonb_build_object('ok', false, 'code', 'not_cash_order', 'message', 'This is not an admitted cash order. Nothing was recorded.');
 END IF;
 IF public.mp_commerce_cash_received('woocommerce', v_site, v_order) THEN
  RETURN jsonb_build_object('ok', true, 'status', 'duplicate', 'cash', public.mp_commerce_cash_state(v_site, v_order),
   'message', 'The cash for this order was already recorded. Do not collect it again.');
 END IF;
 IF v_operator IS NULL OR v_operator = 'system' THEN
  RETURN jsonb_build_object('ok', false, 'code', 'operator_required', 'message', 'Sign in with your own account to record cash.');
 END IF;
 IF v_kind NOT IN ('live', 'historical') THEN
  RETURN jsonb_build_object('ok', false, 'code', 'invalid_entry', 'message', 'Choose a payment received now or one received earlier.');
 END IF;
 IF NOT (o.status = 'processing' OR (o.status = 'completed' AND v_kind = 'historical')) OR o.snapshot->'refunds' IS DISTINCT FROM '[]'::jsonb THEN
  RETURN jsonb_build_object('ok', false, 'code', 'not_collectable',
   'message', 'The order is ' || o.status || '. Do not collect cash for it; ask an administrator.');
 END IF;
 v_total := (o.snapshot->>'total')::numeric;
 IF coalesce(p->>'expected_due', '') !~ '^[0-9]{1,9}(\.[0-9]{1,2})?$' OR (p->>'expected_due')::numeric <> v_total THEN
  RETURN jsonb_build_object('ok', false, 'code', 'amount_changed',
   'message', 'The amount due is $' || v_total || '. Refresh the order and count again.');
 END IF;
 IF coalesce(p->>'tendered', '') !~ '^[0-9]{1,9}(\.[0-9]{1,2})?$' THEN
  RETURN jsonb_build_object('ok', false, 'code', 'invalid_amount', 'message', 'Enter the cash you were given in dollars and cents, such as 20.00.');
 END IF;
 v_tendered := (p->>'tendered')::numeric; v_change := v_tendered - v_total;
 IF v_change < 0 THEN
  RETURN jsonb_build_object('ok', false, 'code', 'insufficient',
   'message', 'The order total is $' || v_total || '. $' || -v_change || ' is missing. The full amount must be collected.');
 END IF;
 IF p->'cash_received' IS DISTINCT FROM 'true'::jsonb THEN
  RETURN jsonb_build_object('ok', false, 'code', 'not_confirmed', 'message', 'Confirm that you have the cash in hand.');
 END IF;
 -- No accounting policy exists for money above the total, so it is never kept, booked or called a tip here.
 IF v_change > 0 AND p->'change_returned' IS DISTINCT FROM 'true'::jsonb THEN
  RETURN jsonb_build_object('ok', false, 'code', 'change_not_returned',
   'message', 'Give $' || v_change || ' change and confirm it. Money above the order total cannot be kept.');
 END IF;
 IF v_kind = 'historical' THEN
  IF coalesce(p->>'occurred_on', '') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR v_note IS NULL THEN
   RETURN jsonb_build_object('ok', false, 'code', 'history_required', 'message', 'Enter the day the cash was received and how you know it.');
  END IF;
  v_on := (p->>'occurred_on')::date;
  IF v_on > (now() AT TIME ZONE 'UTC')::date THEN
   RETURN jsonb_build_object('ok', false, 'code', 'future_date', 'message', 'The day the cash was received cannot be in the future.');
  END IF;
 END IF;
 -- received_at stays the time of recording. It decides the posting day, so an earlier day is evidence and never backdates.
 v_result := public.mp_commerce_record_cash(jsonb_build_object('provider', 'woocommerce', 'site_key', v_site,
  'external_order_id', v_order, 'amount', v_total::text, 'currency', o.snapshot->>'currency', 'cash_received', true, 'operator', v_operator));
 v_receipt := (v_result->>'receipt_id')::uuid;
 UPDATE public.mp_commerce_cash_receipts SET tendered = v_tendered, change_given = v_change, entry_kind = v_kind,
   occurred_on = v_on, evidence = v_note WHERE receipt_id = v_receipt;
 INSERT INTO public.mp_commerce_cash_events(receipt_id, event, code, operator, note) VALUES (v_receipt, 'recorded', v_kind, v_operator, v_note);
 RETURN jsonb_build_object('ok', true, 'status', 'cash_received', 'cash', public.mp_commerce_cash_state(v_site, v_order),
  'message', 'Cash recorded: $' || v_total || '.' || CASE WHEN v_change > 0 THEN ' Change given: $' || v_change || '.' ELSE '' END);
EXCEPTION
 WHEN datetime_field_overflow OR invalid_datetime_format THEN
  RETURN jsonb_build_object('ok', false, 'code', 'history_required', 'message', 'Enter a valid day.');
 WHEN raise_exception THEN
  RETURN jsonb_build_object('ok', false, 'code', 'refused', 'message', SQLERRM || '. Nothing was recorded.');
END $$;

-- After the cause of a failure was repaired: try the recorded receipt again now. It never creates a second receipt.
CREATE OR REPLACE FUNCTION public.mp_commerce_cash_resume(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE r public.mp_commerce_cash_receipts%ROWTYPE; v_operator text := nullif(btrim(p->>'operator'), '');
BEGIN
 PERFORM pg_advisory_xact_lock(520052);
 SELECT * INTO r FROM public.mp_commerce_cash_receipts WHERE provider = 'woocommerce'
  AND site_key = p->>'site_key' AND external_order_id = p->>'external_order_id' FOR UPDATE;
 IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'code', 'no_receipt', 'message', 'No cash is recorded for this order.'); END IF;
 IF r.woo_acknowledged_at IS NOT NULL THEN RETURN jsonb_build_object('ok', true, 'status', 'complete', 'message', 'This receipt is already in ERPNext and WooCommerce.'); END IF;
 IF v_operator IS NULL THEN RETURN jsonb_build_object('ok', false, 'code', 'operator_required', 'message', 'Sign in with your own account.'); END IF;
 UPDATE public.mp_commerce_cash_receipts SET next_attempt_at = NULL, posting_attempts = 0 WHERE receipt_id = r.receipt_id;
 INSERT INTO public.mp_commerce_cash_events(receipt_id, event, code, operator, note)
  VALUES (r.receipt_id, 'resumed', r.last_error, v_operator, nullif(btrim(p->>'reason'), ''));
 RETURN jsonb_build_object('ok', true, 'status', 'scheduled', 'receipt_id', r.receipt_id,
  'message', 'The recorded receipt is tried again in the next few minutes.');
END $$;

-- WooCommerce method identifiers, with or without their instance number, as one of the three operating methods.
CREATE OR REPLACE FUNCTION public.mp_commerce_method_of(p_identifier text) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog AS $$
 SELECT CASE
  WHEN lower(btrim(p_identifier)) ~ '^(pickup$|pickup_location|local_pickup)' THEN 'pickup'
  WHEN lower(btrim(p_identifier)) ~ '^(local_delivery|szbd-shipping-method)' THEN 'local_delivery'
  WHEN lower(btrim(p_identifier)) = 'shipping' THEN 'shipping' END
$$;

-- One answer for every page: how the order leaves, how far it is, and what comes next.
-- Boxes decide first, then assigned units, then the checkout method of an accepted unpaid order.
CREATE OR REPLACE FUNCTION public.mp_commerce_operator_state(p_site text, p_order text) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, public AS $$
 WITH o AS (
  SELECT * FROM public.mp_commerce_orders WHERE provider = 'woocommerce' AND site_key = p_site AND external_order_id = p_order
 ), box AS (
  SELECT b.*, public.mp_shipping_box_milestone(b) AS milestone FROM public.mp_shipping_boxes b JOIN o USING (provider, site_key, external_order_id)
  WHERE EXISTS (SELECT FROM public.mp_shipping_box_units u WHERE u.box_id = b.id)
 ), unit AS (
  SELECT a.delivery_method, a.handoff_at, u.box_id FROM public.mp_commerce_inventory_assignments a JOIN o USING (provider, site_key, external_order_id)
  LEFT JOIN public.mp_shipping_box_units u ON (u.provider, u.site_key, u.assignment_reference) = (a.provider, a.site_key, a.reference)
 ), facts AS (
  SELECT o.status, o.reservation_confirmed,
   (SELECT coalesce(sum((l->>'quantity')::int), 0) FROM jsonb_array_elements(o.snapshot->'lines') l) AS ordered,
   (SELECT count(*) FROM public.mp_commerce_shipped_units s WHERE (s.provider, s.site_key, s.external_order_id) = (o.provider, o.site_key, o.external_order_id)) AS assigned,
   (SELECT count(*) FROM unit WHERE box_id IS NULL AND handoff_at IS NULL) AS unboxed,
   coalesce((SELECT CASE WHEN count(DISTINCT method) > 1 THEN 'mixed' ELSE min(method) END FROM box),
            (SELECT CASE WHEN count(DISTINCT delivery_method) > 1 THEN 'mixed' ELSE min(delivery_method) END FROM unit),
            (SELECT public.mp_commerce_method_of(d.shipping_method) FROM public.mp_commerce_cash_deferrals d
              WHERE (d.provider, d.site_key, d.external_order_id) = (o.provider, o.site_key, o.external_order_id))) AS method,
   public.mp_commerce_cash_state(o.site_key, o.external_order_id) AS cash
  FROM o
 )
 SELECT jsonb_build_object('delivery_method', f.method, 'cash', f.cash,
  'units', jsonb_build_object('ordered', f.ordered, 'assigned', f.assigned, 'unboxed', f.unboxed),
  'boxes', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', id, 'reference', reference, 'method', method, 'preparation', preparation,
     'milestone', milestone) ORDER BY created_at, id), '[]') FROM box),
  'next_step', CASE
   WHEN f.status NOT IN ('processing', 'completed') THEN 'review'
   WHEN NOT f.reservation_confirmed AND f.assigned = 0 THEN CASE WHEN f.cash->>'collection' = 'due' THEN 'collect_cash_first' ELSE 'await_admission' END
   WHEN f.assigned < f.ordered THEN 'assign'
   WHEN f.unboxed > 0 THEN 'pack'
   WHEN EXISTS (SELECT FROM box WHERE handover_at IS NULL AND delivered_at IS NULL AND preparation <> 'ready') THEN 'prepare'
   WHEN EXISTS (SELECT FROM box WHERE method = 'shipping' AND handover_at IS NULL) THEN
    CASE WHEN f.cash->>'collection' = 'due' THEN 'collect_cash'
         WHEN EXISTS (SELECT FROM box WHERE method = 'shipping' AND handover_at IS NULL
           AND NOT (postage = 'manual' OR (postage = 'purchased' AND print_state = 'confirmed'))) THEN 'postage'
         ELSE 'carrier_handover' END
   WHEN EXISTS (SELECT FROM box WHERE method = 'local_delivery' AND handover_at IS NULL) THEN 'start_delivery'
   WHEN EXISTS (SELECT FROM box WHERE method = 'pickup' AND delivered_at IS NULL) THEN
    CASE WHEN f.cash->>'collection' = 'due' THEN 'collect_cash' ELSE 'confirm_collection' END
   WHEN EXISTS (SELECT FROM box WHERE method = 'local_delivery' AND delivered_at IS NULL) THEN
    CASE WHEN f.cash->>'collection' = 'due' THEN 'collect_cash' ELSE 'confirm_delivery' END
   WHEN EXISTS (SELECT FROM box WHERE delivered_at IS NULL) THEN 'in_transit'
   ELSE 'done' END)
 FROM facts f
$$;

-- An operator can enter an earlier day for a step that already happened. It cannot be a future day, or before departure.
CREATE OR REPLACE FUNCTION public.mp_shipping_guard_occurrence() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, public AS $$
BEGIN
 IF NEW.method <> 'shipping' AND greatest(NEW.handover_occurred_date, NEW.delivered_occurred_date) > (now() AT TIME ZONE 'UTC')::date THEN
  RAISE EXCEPTION 'The day this happened cannot be in the future.';
 END IF;
 IF NEW.method = 'local_delivery' AND NEW.delivered_occurred_date < NEW.handover_occurred_date THEN
  RAISE EXCEPTION 'The delivery cannot be earlier than the departure.';
 END IF;
 RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS mp_shipping_guard_occurrence ON public.mp_shipping_boxes;
CREATE TRIGGER mp_shipping_guard_occurrence BEFORE INSERT OR UPDATE OF handover_occurred_date, delivered_occurred_date ON public.mp_shipping_boxes
 FOR EACH ROW EXECUTE FUNCTION public.mp_shipping_guard_occurrence();

-- As in 091, plus the payment state of each box, and the open units of every order in the facility queue.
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
     WHERE a.site_key = p->>'site_key' AND a.handoff_at IS NULL
       AND (coalesce(p->>'external_order_id', '') = '' OR a.external_order_id = p->>'external_order_id')
   ),
   'boxes', coalesce(jsonb_agg(to_jsonb(b) - 'label_pdf' - 'label_sha256' - 'carrier_receipt' - 'quote_claim_id' ||
     jsonb_build_object(
       'fulfillment_milestone', public.mp_shipping_box_milestone(b),
       'cash', public.mp_commerce_cash_state(b.site_key, b.external_order_id),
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

REVOKE ALL ON FUNCTION public.mp_commerce_collect_cash(jsonb), public.mp_commerce_cash_resume(jsonb), public.mp_commerce_method_of(text),
 public.mp_commerce_operator_state(text, text), public.mp_shipping_guard_occurrence() FROM PUBLIC;

-- The fulfillment pages record cash and see its state; so do the shipping pages, where drivers and the counter work.
DO $$
DECLARE r record;
BEGIN
 FOR r IN SELECT DISTINCT f.oid = 'public.mp_commerce_ingest(jsonb)'::regprocedure AS worker, g.rolname FROM pg_proc f, aclexplode(f.proacl) acl
   JOIN pg_roles g ON g.oid = acl.grantee
  WHERE f.oid IN ('public.mp_commerce_ingest(jsonb)'::regprocedure, 'public.mp_commerce_assign_inventory(jsonb)'::regprocedure,
                  'public.mp_shipping_action(jsonb)'::regprocedure)
    AND acl.privilege_type = 'EXECUTE' AND acl.grantee <> f.proowner
 LOOP
  EXECUTE format('GRANT EXECUTE ON FUNCTION public.mp_commerce_cash_state(text, text), public.mp_commerce_cash_resume(jsonb) TO %I', r.rolname);
  IF NOT r.worker THEN
   EXECUTE format('GRANT EXECUTE ON FUNCTION public.mp_commerce_collect_cash(jsonb), public.mp_commerce_operator_state(text, text) TO %I', r.rolname);
  END IF;
 END LOOP;
END $$;
COMMIT;
