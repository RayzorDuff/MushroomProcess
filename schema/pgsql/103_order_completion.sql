-- Decide from recorded evidence whether a no-payment-required order can be completed in
-- WooCommerce, and keep an audited completion record per order (#127, RootedOps #235).
-- This migration completes nothing. RootedOps completes orders only under a separately
-- reviewed and activated policy.
BEGIN;
SET LOCAL lock_timeout = '10s';
DO $$ BEGIN
 IF to_regclass('public.mp_commerce_zero_balance_receipts') IS NULL
    OR to_regprocedure('public.mp_shipping_correct_manual(jsonb)') IS NULL THEN
  RAISE EXCEPTION 'Install migrations through 102 before 103';
 END IF;
END $$;

CREATE TABLE IF NOT EXISTS public.mp_commerce_order_completions (
 provider text NOT NULL CHECK (provider = 'woocommerce'),
 site_key text NOT NULL,
 external_order_id text NOT NULL,
 state text NOT NULL CHECK (state IN ('waiting', 'authorized', 'completed', 'review')),
 reason text CHECK (reason ~ '^[a-z][a-z0-9_]{2,63}$'),
 policy_id text,
 policy_sha256 text CHECK (policy_sha256 ~ '^[0-9a-f]{64}$'),
 evidence_sha256 text CHECK (evidence_sha256 ~ '^[0-9a-f]{64}$'),
 created_at timestamptz NOT NULL DEFAULT now(),
 updated_at timestamptz NOT NULL DEFAULT now(),
 PRIMARY KEY (provider, site_key, external_order_id),
 FOREIGN KEY (provider, site_key, external_order_id)
  REFERENCES public.mp_commerce_orders(provider, site_key, external_order_id),
 CHECK (state NOT IN ('authorized', 'completed')
        OR (policy_id IS NOT NULL AND policy_sha256 IS NOT NULL AND evidence_sha256 IS NOT NULL))
);
CREATE TABLE IF NOT EXISTS public.mp_commerce_order_completion_audit (
 id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
 provider text NOT NULL, site_key text NOT NULL, external_order_id text NOT NULL,
 state text NOT NULL, reason text, policy_id text, policy_sha256 text, evidence_sha256 text,
 reviewer text, reference text,
 recorded_by text NOT NULL DEFAULT session_user,
 created_at timestamptz NOT NULL DEFAULT now()
);
REVOKE ALL ON public.mp_commerce_order_completions, public.mp_commerce_order_completion_audit FROM PUBLIC;

-- The first unmet requirement, or ready. Every check reads evidence that another step has already
-- verified: the ERPNext zero-balance receipt, the reservation, unit assignment, delivery or
-- collection, and both shipment acknowledgments.
CREATE OR REPLACE FUNCTION public.mp_commerce_completion_evidence(p_site text, p_order text) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE
 o public.mp_commerce_orders%ROWTYPE;
 l public.mp_commerce_erp_links%ROWTYPE;
 z public.mp_commerce_zero_balance_receipts%ROWTYPE;
 ordered jsonb; delivered jsonb; movements jsonb; reason text;
BEGIN
 SELECT * INTO o FROM public.mp_commerce_orders
  WHERE provider = 'woocommerce' AND site_key = p_site AND external_order_id = p_order;
 IF NOT FOUND THEN RETURN jsonb_build_object('ready', false, 'reason', 'order_not_admitted'); END IF;
 SELECT * INTO l FROM public.mp_commerce_erp_links
  WHERE (provider, site_key, external_order_id) = (o.provider, o.site_key, o.external_order_id);
 SELECT * INTO z FROM public.mp_commerce_zero_balance_receipts
  WHERE (provider, site_key, external_order_id) = (o.provider, o.site_key, o.external_order_id);

 SELECT coalesce(jsonb_object_agg(line_id, quantity), '{}') INTO ordered FROM (
  SELECT x.value->>'line_id' AS line_id, sum((x.value->>'quantity')::int) AS quantity
  FROM jsonb_array_elements(o.snapshot->'lines') x GROUP BY 1) q;
 SELECT coalesce(jsonb_object_agg(line_id, quantity), '{}') INTO delivered FROM (
  SELECT a.line_id, count(*) AS quantity
  FROM public.mp_commerce_inventory_assignments a
  JOIN public.mp_shipping_box_units u
    ON (u.provider, u.site_key, u.assignment_reference) = (a.provider, a.site_key, a.reference)
  JOIN public.mp_shipping_boxes b ON b.id = u.box_id
  WHERE (a.provider, a.site_key, a.external_order_id) = (o.provider, o.site_key, o.external_order_id)
    AND b.external_order_id = o.external_order_id AND b.preparation = 'ready'
    AND b.delivered_at IS NOT NULL AND coalesce(btrim(b.delivery_note), '') <> ''
    AND (b.method = 'pickup' OR b.handover_at IS NOT NULL)
  GROUP BY a.line_id) q;
 SELECT coalesce(jsonb_agg(jsonb_build_object('reference', a.reference, 'target', t.target,
          'acknowledged', d.delivered_at IS NOT NULL AND d.last_error IS NULL) ORDER BY a.reference, t.target), '[]')
  INTO movements
  FROM public.mp_commerce_inventory_assignments a CROSS JOIN (VALUES ('erp'), ('woo')) t(target)
  LEFT JOIN public.mp_commerce_shipment_delivery d
    ON (d.provider, d.site_key, d.movement_reference, d.target) = (a.provider, a.site_key, a.reference, t.target)
  WHERE (a.provider, a.site_key, a.external_order_id) = (o.provider, o.site_key, o.external_order_id);

 reason := CASE
  WHEN o.status NOT IN ('processing', 'completed') THEN 'order_status_review'
  WHEN o.snapshot->>'payment_processor' IS DISTINCT FROM 'no_payment_required' THEN 'payment_evidence_required'
  WHEN o.snapshot->>'processor_payment_id' IS NOT NULL OR l.payment_entry IS NOT NULL
    OR EXISTS (SELECT 1 FROM public.mp_commerce_payment_matches m
       WHERE (m.provider, m.site_key, m.external_order_id) = (o.provider, o.site_key, o.external_order_id))
   THEN 'unexpected_payment_evidence'
  WHEN o.snapshot->'refunds' IS DISTINCT FROM '[]'::jsonb
    OR coalesce(o.snapshot->>'disputed', 'false') <> 'false'
    OR coalesce(o.snapshot->>'chargeback', 'false') <> 'false' THEN 'refund_or_dispute_review'
  WHEN o.snapshot->>'currency' IS DISTINCT FROM 'USD' OR o.snapshot->>'total' IS DISTINCT FROM '0.00'
    OR o.snapshot->'commercial'->>'tax' IS DISTINCT FROM '0.00'
    OR o.snapshot->'commercial'->>'shipping' IS DISTINCT FROM '0.00' THEN 'order_totals_review'
  WHEN z.erp_receipt IS NULL OR l.sales_order IS NULL OR l.sales_invoice IS NULL THEN 'erp_financial_evidence'
  WHEN z.erp_site IS DISTINCT FROM l.erp_site
    OR z.evidence->>'sales_order' IS DISTINCT FROM l.sales_order
    OR z.evidence->>'sales_invoice' IS DISTINCT FROM l.sales_invoice
    OR coalesce(z.evidence->>'commercial_sha256', '') !~ '^[0-9a-f]{64}$'
    OR z.evidence->>'commercial_sha256' IS DISTINCT FROM o.snapshot->>'commercial_sha256'
    OR coalesce(z.evidence->>'treatment', '') NOT IN ('owner_distribution', 'promotional_expense')
    OR coalesce(btrim(z.evidence->>'review_reference'), '') = '' THEN 'erp_financial_mismatch'
  WHEN o.reservation_confirmed IS NOT TRUE THEN 'reservation_confirmation'
  WHEN ordered = '{}'::jsonb OR delivered IS DISTINCT FROM ordered
    OR EXISTS (SELECT 1 FROM public.mp_shipping_boxes b
       WHERE (b.provider, b.site_key, b.external_order_id) = (o.provider, o.site_key, o.external_order_id)
         AND b.delivered_at IS NULL) THEN 'delivery_or_collection'
  WHEN EXISTS (SELECT 1 FROM jsonb_array_elements(movements) m
       WHERE m->>'target' = 'erp' AND m->>'acknowledged' <> 'true') THEN 'erp_shipment_acknowledgment'
  WHEN EXISTS (SELECT 1 FROM jsonb_array_elements(movements) m
       WHERE m->>'target' = 'woo' AND m->>'acknowledged' <> 'true') THEN 'woo_shipment_acknowledgment'
 END;
 RETURN jsonb_build_object('ready', reason IS NULL, 'reason', reason, 'evidence', jsonb_build_object(
  'erp_site', l.erp_site, 'erp_receipt', z.erp_receipt, 'sales_order', l.sales_order, 'sales_invoice', l.sales_invoice,
  'treatment', z.evidence->>'treatment', 'commercial_sha256', o.snapshot->>'commercial_sha256',
  'currency', o.snapshot->>'currency', 'total', o.snapshot->>'total', 'tax', o.snapshot->'commercial'->>'tax',
  'shipping', o.snapshot->'commercial'->>'shipping', 'revision', o.revision,
  'lines', ordered, 'movements', movements));
END $$;

-- Append-only history plus the current state. A completed order never returns to an earlier state.
CREATE OR REPLACE FUNCTION public.mp_commerce_record_completion(p jsonb) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE
 previous public.mp_commerce_order_completions%ROWTYPE; check_result jsonb;
BEGIN
 PERFORM 1 FROM public.mp_commerce_orders
  WHERE (provider, site_key, external_order_id) = (p->>'provider', p->>'site_key', p->>'external_order_id') FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Unknown order for completion'; END IF;
 SELECT * INTO previous FROM public.mp_commerce_order_completions
  WHERE (provider, site_key, external_order_id) = (p->>'provider', p->>'site_key', p->>'external_order_id');
 IF previous.state = 'completed' THEN
  IF p->>'state' = 'completed' AND p->>'evidence_sha256' IS NOT DISTINCT FROM previous.evidence_sha256 THEN
   RETURN 'unchanged';
  END IF;
  RAISE EXCEPTION 'Order completion is already recorded';
 END IF;
 IF p->>'state' = 'authorized' THEN
  check_result := public.mp_commerce_completion_evidence(p->>'site_key', p->>'external_order_id');
  IF (check_result->>'ready')::boolean IS NOT TRUE THEN
   RAISE EXCEPTION 'Completion evidence is not complete: %', check_result->>'reason';
  END IF;
 ELSIF p->>'state' = 'completed' AND (previous.state IS DISTINCT FROM 'authorized' AND previous.state IS DISTINCT FROM 'review'
       OR previous.evidence_sha256 IS DISTINCT FROM p->>'evidence_sha256') THEN
  RAISE EXCEPTION 'Completion was not authorized with this evidence';
 END IF;
 IF (previous.state, previous.reason, previous.policy_sha256, previous.evidence_sha256)
    IS NOT DISTINCT FROM (p->>'state', p->>'reason', p->>'policy_sha256', p->>'evidence_sha256') THEN
  RETURN 'unchanged';
 END IF;
 INSERT INTO public.mp_commerce_order_completions
   (provider, site_key, external_order_id, state, reason, policy_id, policy_sha256, evidence_sha256)
 VALUES (p->>'provider', p->>'site_key', p->>'external_order_id', p->>'state', p->>'reason',
         p->>'policy_id', p->>'policy_sha256', p->>'evidence_sha256')
 ON CONFLICT (provider, site_key, external_order_id) DO UPDATE SET state = excluded.state, reason = excluded.reason,
   policy_id = excluded.policy_id, policy_sha256 = excluded.policy_sha256,
   evidence_sha256 = excluded.evidence_sha256, updated_at = now();
 INSERT INTO public.mp_commerce_order_completion_audit
   (provider, site_key, external_order_id, state, reason, policy_id, policy_sha256, evidence_sha256, reviewer, reference)
 VALUES (p->>'provider', p->>'site_key', p->>'external_order_id', p->>'state', p->>'reason', p->>'policy_id',
         p->>'policy_sha256', p->>'evidence_sha256', p->>'reviewer', p->>'reference');
 RETURN 'recorded';
END $$;

-- Read-only status for the shipping pages and the RootedOps worker: one order, or every order that is not complete.
CREATE OR REPLACE FUNCTION public.mp_commerce_completion_status(p_site text, p_order text DEFAULT NULL) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, public AS $$
 SELECT coalesce(jsonb_agg(jsonb_build_object('order_id', c.external_order_id, 'state', c.state, 'reason', c.reason,
          'policy_id', c.policy_id, 'policy_sha256', c.policy_sha256, 'evidence_sha256', c.evidence_sha256, 'updated_at', c.updated_at)
          ORDER BY (c.state = 'review') DESC, c.updated_at DESC), '[]'::jsonb)
 FROM (SELECT * FROM public.mp_commerce_order_completions
       WHERE provider = 'woocommerce' AND site_key = p_site
         AND CASE WHEN nullif(p_order, '') IS NULL THEN state <> 'completed' ELSE external_order_id = p_order END
       ORDER BY (state = 'review') DESC, updated_at DESC LIMIT 100) c
$$;
REVOKE ALL ON FUNCTION public.mp_commerce_completion_evidence(text, text), public.mp_commerce_record_completion(jsonb),
 public.mp_commerce_completion_status(text, text) FROM PUBLIC;

-- Roles that already open the shipping pages can read the completion status.
DO $$
DECLARE r record;
BEGIN
 FOR r IN SELECT DISTINCT g.rolname FROM pg_proc f, aclexplode(f.proacl) acl JOIN pg_roles g ON g.oid = acl.grantee
  WHERE f.oid = 'public.mp_shipping_list(jsonb)'::regprocedure AND acl.privilege_type = 'EXECUTE' AND acl.grantee <> f.proowner
 LOOP
  EXECUTE format('GRANT EXECUTE ON FUNCTION public.mp_commerce_completion_status(text, text) TO %I', r.rolname);
 END LOOP;
 -- Since migration 077, admitting a change to a partly fulfilled order reads the catalog mapping. A worker with
 -- only the maintained grants could not do that, so the change was retried and then dropped.
 FOR r IN SELECT DISTINCT g.rolname FROM pg_proc f, aclexplode(f.proacl) acl JOIN pg_roles g ON g.oid = acl.grantee
  WHERE f.oid = 'public.mp_commerce_ingest(jsonb)'::regprocedure AND acl.privilege_type = 'EXECUTE' AND acl.grantee <> f.proowner
 LOOP
  EXECUTE format('GRANT SELECT ON public.mp_catalog_mappings TO %I', r.rolname);
 END LOOP;
END $$;
COMMIT;
