-- Cash orders that are paid at pickup, on delivery, or before the order was entered (RootedOps #320).
-- Processing is an operating status, not proof of payment. Only an operator-recorded cash receipt is.
-- This migration records nothing, posts nothing and releases nothing by itself.
BEGIN;
SET LOCAL lock_timeout = '10s';
DO $$ BEGIN
 IF to_regprocedure('public.mp_commerce_confirm_cash(uuid)') IS NULL
    OR to_regprocedure('public.mp_commerce_completion_status(text,text)') IS NULL
    OR to_regprocedure('public.mp_commerce_assign_inventory(jsonb)') IS NULL THEN
  RAISE EXCEPTION 'Install migrations through 106 before 109';
 END IF;
END $$;

-- An order that may be prepared before it is paid, under a named RootedOps policy.
CREATE TABLE IF NOT EXISTS public.mp_commerce_cash_deferrals (
 provider text NOT NULL CHECK (provider = 'woocommerce'),
 site_key text NOT NULL,
 external_order_id text NOT NULL,
 shipping_method text NOT NULL CHECK (shipping_method ~ '^[a-z][a-z0-9_]{0,63}(:[0-9]{1,10})?$'),
 policy_id text NOT NULL CHECK (btrim(policy_id) <> ''),
 erp_site text NOT NULL,
 sales_order text NOT NULL,
 amount_due numeric(18,2) NOT NULL CHECK (amount_due > 0),
 currency text NOT NULL CHECK (currency = 'USD'),
 created_at timestamptz NOT NULL DEFAULT now(),
 PRIMARY KEY (provider, site_key, external_order_id),
 FOREIGN KEY (provider, site_key, external_order_id)
  REFERENCES public.mp_commerce_orders(provider, site_key, external_order_id)
);
ALTER TABLE public.mp_commerce_cash_receipts
 ADD COLUMN IF NOT EXISTS woo_acknowledged_at timestamptz,
 ADD COLUMN IF NOT EXISTS posting_attempts integer NOT NULL DEFAULT 0,
 ADD COLUMN IF NOT EXISTS last_error text,
 ADD COLUMN IF NOT EXISTS next_attempt_at timestamptz;
REVOKE ALL ON public.mp_commerce_cash_deferrals FROM PUBLIC;

-- True only for a recorded receipt of the full current order total.
CREATE OR REPLACE FUNCTION public.mp_commerce_cash_received(p_provider text, p_site text, p_order text) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, public AS $$
 SELECT EXISTS (
  SELECT 1 FROM public.mp_commerce_cash_receipts r
  JOIN public.mp_commerce_orders o USING (provider, site_key, external_order_id)
  WHERE (r.provider, r.site_key, r.external_order_id) = (p_provider, p_site, p_order)
    AND r.amount = (o.snapshot->>'total')::numeric AND r.currency = o.snapshot->>'currency')
$$;

-- Release preparation of an unpaid cash order. The draft ERPNext Sales Order is its only accounting document.
CREATE OR REPLACE FUNCTION public.mp_commerce_defer_cash(p jsonb) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE
 o public.mp_commerce_orders%ROWTYPE; l public.mp_commerce_erp_links%ROWTYPE;
 d public.mp_commerce_cash_deferrals%ROWTYPE;
BEGIN
 PERFORM pg_advisory_xact_lock(520052);
 SELECT * INTO o FROM public.mp_commerce_orders
  WHERE provider = 'woocommerce' AND site_key = p->>'site_key' AND external_order_id = p->>'external_order_id' FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Unknown order for deferred cash payment'; END IF;
 IF o.snapshot->>'payment_processor' IS DISTINCT FROM 'cash' OR o.status IS DISTINCT FROM 'processing'
    OR o.snapshot->'refunds' IS DISTINCT FROM '[]'::jsonb
    OR o.snapshot->>'currency' IS DISTINCT FROM 'USD' OR (o.snapshot->>'total')::numeric <= 0 THEN
  RAISE EXCEPTION 'Active unrefunded cash order required';
 END IF;
 SELECT * INTO l FROM public.mp_commerce_erp_links
  WHERE (provider, site_key, external_order_id) = (o.provider, o.site_key, o.external_order_id);
 IF l.sales_order IS NULL OR l.sales_order IS DISTINCT FROM p->>'sales_order' OR l.erp_site IS DISTINCT FROM p->>'erp_site' THEN
  RAISE EXCEPTION 'Staged ERP Sales Order required';
 END IF;
 SELECT * INTO d FROM public.mp_commerce_cash_deferrals
  WHERE (provider, site_key, external_order_id) = (o.provider, o.site_key, o.external_order_id);
 IF FOUND THEN
  IF (d.shipping_method, d.sales_order, d.amount_due) IS DISTINCT FROM
     (p->>'shipping_method', p->>'sales_order', (o.snapshot->>'total')::numeric(18,2)) THEN
   RAISE EXCEPTION 'Deferred cash payment changed: review required';
  END IF;
  RETURN 'duplicate';
 END IF;
 INSERT INTO public.mp_commerce_cash_deferrals
   (provider, site_key, external_order_id, shipping_method, policy_id, erp_site, sales_order, amount_due, currency)
 VALUES (o.provider, o.site_key, o.external_order_id, p->>'shipping_method', p->>'policy_id', l.erp_site, l.sales_order,
         (o.snapshot->>'total')::numeric, 'USD');
 UPDATE public.mp_commerce_orders SET reservation_confirmed = true
  WHERE (provider, site_key, external_order_id) = (o.provider, o.site_key, o.external_order_id);
 RETURN 'deferred';
END $$;

-- The operator's receipt for a WooCommerce order. mp_commerce_record_cash keeps the full-amount and identity checks.
CREATE OR REPLACE FUNCTION public.mp_commerce_receive_cash(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE v_status text;
BEGIN
 IF p->>'provider' IS DISTINCT FROM 'woocommerce' OR nullif(p->>'order_record_id', '') IS NOT NULL THEN
  RAISE EXCEPTION 'Exact Woo source identity required';
 END IF;
 SELECT status INTO v_status FROM public.mp_commerce_orders
  WHERE provider = 'woocommerce' AND site_key = p->>'site_key' AND external_order_id = p->>'external_order_id';
 IF v_status IS DISTINCT FROM 'processing' AND NOT public.mp_commerce_cash_received('woocommerce', p->>'site_key', p->>'external_order_id') THEN
  RAISE EXCEPTION 'The order must be admitted and Processing before cash is recorded';
 END IF;
 RETURN public.mp_commerce_record_cash(p);
END $$;

-- Receipts that still need ERPNext or WooCommerce, oldest attempt first.
CREATE OR REPLACE FUNCTION public.mp_commerce_cash_due(p_site text, p_limit integer DEFAULT 20) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, public AS $$
 SELECT coalesce(jsonb_agg(to_jsonb(q) ORDER BY q.received_at, q.receipt_id), '[]'::jsonb) FROM (
  SELECT r.receipt_id, r.external_order_id, r.amount::text AS amount, r.currency, r.received_at, r.operator,
         r.erp_references, l.erp_site, l.sales_order, o.revision
  FROM public.mp_commerce_cash_receipts r
  JOIN public.mp_commerce_orders o USING (provider, site_key, external_order_id)
  JOIN public.mp_commerce_erp_links l USING (provider, site_key, external_order_id)
  WHERE r.provider = 'woocommerce' AND r.site_key = p_site AND r.woo_acknowledged_at IS NULL
    AND o.status IN ('processing', 'completed') AND coalesce(r.next_attempt_at, now()) <= now()
  ORDER BY coalesce(r.next_attempt_at, r.received_at), r.receipt_id LIMIT least(greatest(p_limit, 1), 100)) q
$$;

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
  SELECT status INTO v_status FROM public.mp_commerce_orders
   WHERE (provider, site_key, external_order_id) = (r.provider, r.site_key, r.external_order_id);
  -- The payment stands even if the order was cancelled meanwhile; it is then reviewed, not released.
  IF v_status NOT IN ('processing', 'completed') THEN RETURN 'review'; END IF;
  RETURN public.mp_commerce_confirm_cash(r.receipt_id);
 ELSIF p->>'step' = 'woo' THEN
  IF r.erp_references IS NULL THEN RAISE EXCEPTION 'Posted cash receipt required'; END IF;
  UPDATE public.mp_commerce_cash_receipts SET woo_acknowledged_at = coalesce(woo_acknowledged_at, now()),
    posting_attempts = 0, last_error = NULL, next_attempt_at = NULL WHERE receipt_id = r.receipt_id;
  RETURN 'acknowledged';
 ELSIF p->>'step' = 'retry' AND coalesce(p->>'error', '') ~ '^[a-z][a-z0-9_:]{2,79}$' THEN
  UPDATE public.mp_commerce_cash_receipts SET posting_attempts = posting_attempts + 1, last_error = p->>'error',
    next_attempt_at = now() + make_interval(secs => least(3600, 30 * power(2, least(posting_attempts, 10)))::int)
   WHERE receipt_id = r.receipt_id;
  RETURN 'scheduled';
 END IF;
 RAISE EXCEPTION 'Unknown cash receipt step';
END $$;

-- Read-only payment state for the fulfillment page and the RootedOps worker. NULL when the order is not a cash order.
CREATE OR REPLACE FUNCTION public.mp_commerce_cash_state(p_site text, p_order text) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, public AS $$
 SELECT jsonb_build_object(
  'status', o.status, 'currency', o.snapshot->>'currency', 'total', o.snapshot->>'total',
  'amount_due', CASE WHEN public.mp_commerce_cash_received(o.provider, o.site_key, o.external_order_id) THEN '0.00' ELSE o.snapshot->>'total' END,
  'preparation_released', o.reservation_confirmed,
  'deferred', CASE WHEN d.policy_id IS NULL THEN NULL ELSE
    jsonb_build_object('shipping_method', d.shipping_method, 'policy_id', d.policy_id, 'at', d.created_at) END,
  'receipt', CASE WHEN r.receipt_id IS NULL THEN NULL ELSE jsonb_build_object(
    'receipt_id', r.receipt_id, 'amount', r.amount::text, 'currency', r.currency, 'received_at', r.received_at,
    'erp_references', r.erp_references, 'erp_acknowledged_at', r.erp_acknowledged_at,
    'woo_acknowledged_at', r.woo_acknowledged_at, 'attempts', r.posting_attempts,
    'last_error', r.last_error, 'next_attempt_at', r.next_attempt_at) END)
 FROM public.mp_commerce_orders o
 LEFT JOIN public.mp_commerce_cash_deferrals d USING (provider, site_key, external_order_id)
 LEFT JOIN public.mp_commerce_cash_receipts r USING (provider, site_key, external_order_id)
 WHERE o.provider = 'woocommerce' AND o.site_key = p_site AND o.external_order_id = p_order
   AND o.snapshot->>'payment_processor' = 'cash'
$$;

-- Goods leave for good only after the cash is recorded. A driver may take a local delivery out unpaid, because
-- the customer pays at the door; it cannot be marked delivered until the receipt exists. Applies to every page and worker.
CREATE OR REPLACE FUNCTION public.mp_shipping_guard_cash() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
BEGIN
 IF NEW.method = 'local_delivery' AND NEW.delivered_at IS NULL THEN RETURN NEW; END IF;
 IF NEW.method = 'pickup' AND NEW.handover_at IS NULL AND NEW.delivered_at IS NULL THEN RETURN NEW; END IF;
 IF TG_OP = 'UPDATE' AND (OLD.method, OLD.handover_at, OLD.delivered_at)
    IS NOT DISTINCT FROM (NEW.method, NEW.handover_at, NEW.delivered_at) THEN RETURN NEW; END IF;
 IF EXISTS (SELECT 1 FROM public.mp_commerce_orders o
     WHERE (o.provider, o.site_key, o.external_order_id) = (NEW.provider, NEW.site_key, NEW.external_order_id)
       AND o.provider = 'woocommerce' AND o.snapshot->>'payment_processor' = 'cash')
    AND NOT public.mp_commerce_cash_received(NEW.provider, NEW.site_key, NEW.external_order_id) THEN
  RAISE EXCEPTION '%', CASE WHEN NEW.method = 'shipping'
   THEN 'An unpaid cash order cannot be shipped by carrier. Record the full cash payment first.'
   ELSE 'Record the full cash payment before confirming delivery or collection.' END;
 END IF;
 RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS mp_shipping_guard_cash ON public.mp_shipping_boxes;
CREATE TRIGGER mp_shipping_guard_cash BEFORE INSERT OR UPDATE ON public.mp_shipping_boxes
 FOR EACH ROW EXECUTE FUNCTION public.mp_shipping_guard_cash();

-- The older package dispatch sends goods out without a shipping box, so it needs the receipt as well.
CREATE OR REPLACE FUNCTION public.mp_commerce_guard_cash_dispatch() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
BEGIN
 IF NOT EXISTS (SELECT 1 FROM public.mp_commerce_inventory_assignments a
     WHERE (a.provider, a.site_key, a.reference) = (NEW.provider, NEW.site_key, NEW.movement_reference))
    AND EXISTS (SELECT 1 FROM public.mp_commerce_shipments s JOIN public.mp_commerce_orders o USING (provider, site_key, external_order_id)
     WHERE (s.provider, s.site_key, s.movement_reference) = (NEW.provider, NEW.site_key, NEW.movement_reference)
       AND s.provider = 'woocommerce' AND o.snapshot->>'payment_processor' = 'cash'
       AND NOT public.mp_commerce_cash_received(s.provider, s.site_key, s.external_order_id)) THEN
  RAISE EXCEPTION 'Record the full cash payment before dispatching this package.';
 END IF;
 RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS mp_commerce_guard_cash_dispatch ON public.mp_commerce_shipment_delivery;
CREATE TRIGGER mp_commerce_guard_cash_dispatch BEFORE INSERT ON public.mp_commerce_shipment_delivery
 FOR EACH ROW EXECUTE FUNCTION public.mp_commerce_guard_cash_dispatch();

REVOKE ALL ON FUNCTION public.mp_commerce_cash_received(text, text, text), public.mp_commerce_defer_cash(jsonb),
 public.mp_commerce_receive_cash(jsonb), public.mp_commerce_cash_due(text, integer), public.mp_commerce_cash_progress(jsonb),
 public.mp_commerce_cash_state(text, text), public.mp_shipping_guard_cash(),
 public.mp_commerce_guard_cash_dispatch() FROM PUBLIC;

-- The order worker defers and reports progress. Roles that assign stock on the fulfillment page record receipts.
DO $$
DECLARE r record;
BEGIN
 FOR r IN SELECT DISTINCT f.oid::regprocedure::text AS source, g.rolname FROM pg_proc f, aclexplode(f.proacl) acl
   JOIN pg_roles g ON g.oid = acl.grantee
  WHERE f.oid IN ('public.mp_commerce_ingest(jsonb)'::regprocedure, 'public.mp_commerce_assign_inventory(jsonb)'::regprocedure)
    AND acl.privilege_type = 'EXECUTE' AND acl.grantee <> f.proowner
 LOOP
  EXECUTE format('GRANT EXECUTE ON FUNCTION public.mp_commerce_cash_state(text, text) TO %I', r.rolname);
  IF r.source LIKE '%mp_commerce_ingest(%' THEN
   EXECUTE format('GRANT EXECUTE ON FUNCTION public.mp_commerce_defer_cash(jsonb), public.mp_commerce_cash_due(text, integer),
     public.mp_commerce_cash_progress(jsonb) TO %I', r.rolname);
  ELSE
   EXECUTE format('GRANT EXECUTE ON FUNCTION public.mp_commerce_receive_cash(jsonb) TO %I', r.rolname);
  END IF;
 END LOOP;
END $$;
COMMIT;
