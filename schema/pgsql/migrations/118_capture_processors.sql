-- #85, RootedOps #375: accept verified card payments of processors other than Clover.
--
-- Additive and forward-only. No order, payment or receipt is rewritten, and no processor is enabled here.
--  * An account other than Clover must be listed and enabled. Clover needs no entry and is checked as before.
--  * mp_commerce_capture_processors() tells the order worker what can be matched, before ERPNext posts anything.
--  * An admitted order keeps its tender. Changing cash to card, or one processor to another, stops for review, so
--    money is not collected twice and no payment is posted that this ledger cannot record.
--  * Cash and a card payment cannot both be recorded for one order.
BEGIN;
SET LOCAL lock_timeout = '10s';
SELECT pg_advisory_xact_lock(520052);

DO $$
BEGIN
 IF to_regprocedure('public.mp_commerce_match_payment(jsonb)') IS NULL OR to_regclass('public.mp_commerce_cash_receipts') IS NULL
    OR to_regprocedure('public.mp_commerce_collect_cash(jsonb)') IS NULL THEN
  RAISE EXCEPTION '118 requires migration 114';
 END IF;
END $$;

CREATE TABLE IF NOT EXISTS public.mp_commerce_capture_accounts (
 processor text NOT NULL CHECK (processor ~ '^[a-z][a-z0-9_]{1,31}$'
  AND processor NOT IN ('clover', 'cash', 'manual_unpaid', 'no_payment_required')),
 provider_environment text NOT NULL CHECK (provider_environment IN ('sandbox', 'production')),
 merchant_id text NOT NULL CHECK (merchant_id <> '' AND merchant_id = btrim(merchant_id)),
 enabled boolean NOT NULL DEFAULT false,
 review_reference text NOT NULL CHECK (btrim(review_reference) <> ''),
 created_at timestamptz NOT NULL DEFAULT now(),
 PRIMARY KEY (processor, provider_environment, merchant_id)
);
CREATE UNIQUE INDEX IF NOT EXISTS mp_commerce_capture_accounts_one_enabled
 ON public.mp_commerce_capture_accounts (processor) WHERE enabled;
COMMENT ON TABLE public.mp_commerce_capture_accounts IS
 'Reviewed card processor accounts other than Clover. A disabled account takes no new orders but still matches payments of orders already admitted.';

CREATE OR REPLACE FUNCTION public.mp_commerce_capture_processors() RETURNS text[]
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, public AS $$
 SELECT ARRAY['clover'] || ARRAY(SELECT processor FROM public.mp_commerce_capture_accounts WHERE enabled ORDER BY processor)
$$;

-- Runs after mp_commerce_guard_zero_balance_revision, which keeps its own answers for orders without payment.
CREATE OR REPLACE FUNCTION public.mp_commerce_tender_guard() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE
 v_new text := NEW.snapshot->>'payment_processor';
 v_old text := CASE WHEN TG_OP = 'UPDATE' THEN OLD.snapshot->>'payment_processor' END;
BEGIN
 IF v_new IS NOT DISTINCT FROM v_old THEN RETURN NEW; END IF;
 -- mp_commerce_ingest writes INSERT .. ON CONFLICT DO UPDATE: for an admitted order the update is judged, not the insert.
 IF TG_OP = 'INSERT' AND EXISTS (SELECT 1 FROM public.mp_commerce_orders o
     WHERE (o.provider, o.site_key, o.external_order_id) = (NEW.provider, NEW.site_key, NEW.external_order_id)) THEN
  RETURN NEW;
 END IF;
 IF coalesce(v_old, 'manual_unpaid') <> 'manual_unpaid' THEN
  RAISE EXCEPTION 'The payment method changed from % to % after admission. Reconcile the payments before continuing.',
   v_old, coalesce(v_new, 'none');
 END IF;
 IF v_new NOT IN ('cash', 'manual_unpaid', 'no_payment_required')
    AND NOT v_new = ANY (public.mp_commerce_capture_processors()) THEN
  RAISE EXCEPTION 'Payments of processor % are not accepted here', v_new;
 END IF;
 RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS mp_commerce_tender_guard ON public.mp_commerce_orders;
CREATE TRIGGER mp_commerce_tender_guard BEFORE INSERT OR UPDATE OF snapshot ON public.mp_commerce_orders
 FOR EACH ROW EXECUTE FUNCTION public.mp_commerce_tender_guard();

-- Covers every writer of a match, also for an order whose tender had changed before this migration.
CREATE OR REPLACE FUNCTION public.mp_commerce_payment_match_guard() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
BEGIN
 IF NEW.processor = 'cash' THEN RETURN NEW; END IF;
 IF EXISTS (SELECT 1 FROM public.mp_commerce_cash_receipts r
     WHERE (r.provider, r.site_key, r.external_order_id) = (NEW.provider, NEW.site_key, NEW.external_order_id)) THEN
  RAISE EXCEPTION 'Cash was already received for this order. Reconcile it before recording a card payment.';
 END IF;
 IF NEW.processor <> 'clover' AND NOT EXISTS (SELECT 1 FROM public.mp_commerce_capture_accounts a
     WHERE (a.processor, a.provider_environment, a.merchant_id)
         = (NEW.processor, NEW.evidence->>'provider_environment', NEW.evidence->>'merchant_id')) THEN
  RAISE EXCEPTION 'The payment does not come from a reviewed processor account';
 END IF;
 RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS mp_commerce_payment_match_guard ON public.mp_commerce_payment_matches;
CREATE TRIGGER mp_commerce_payment_match_guard BEFORE INSERT OR UPDATE ON public.mp_commerce_payment_matches
 FOR EACH ROW EXECUTE FUNCTION public.mp_commerce_payment_match_guard();

CREATE OR REPLACE FUNCTION public.mp_commerce_cash_receipt_guard() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
BEGIN
 IF EXISTS (SELECT 1 FROM public.mp_commerce_payment_matches m
     WHERE (m.provider, m.site_key, m.external_order_id) = (NEW.provider, NEW.site_key, NEW.external_order_id)
       AND m.processor <> 'cash') THEN
  RAISE EXCEPTION 'A card payment is already recorded for this order. Do not collect cash';
 END IF;
 RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS mp_commerce_cash_receipt_guard ON public.mp_commerce_cash_receipts;
CREATE TRIGGER mp_commerce_cash_receipt_guard BEFORE INSERT ON public.mp_commerce_cash_receipts
 FOR EACH ROW EXECUTE FUNCTION public.mp_commerce_cash_receipt_guard();

-- As in 052, except that the order's own processor replaces the literal clover.
CREATE OR REPLACE FUNCTION public.mp_commerce_match_payment(p jsonb) RETURNS text LANGUAGE plpgsql AS $$
DECLARE o public.mp_commerce_orders%ROWTYPE; old_match public.mp_commerce_payment_matches%ROWTYPE;
BEGIN
  PERFORM pg_advisory_xact_lock(520052);
  SELECT * INTO STRICT o FROM public.mp_commerce_orders
    WHERE provider=p->>'provider' AND site_key=p->>'site_key' AND external_order_id=p->>'external_order_id' FOR UPDATE;
  IF coalesce(p->>'processor','') IN ('','cash','manual_unpaid','no_payment_required')
     OR o.snapshot->>'payment_processor' IS DISTINCT FROM p->>'processor'
     OR p->>'verification' IS DISTINCT FROM 'verified_adapter'
     OR p->>'state' IS DISTINCT FROM 'captured'
     OR coalesce(p->>'payment_id','')='' OR p->>'payment_id' IS DISTINCT FROM o.snapshot->>'processor_payment_id'
     OR p->>'currency' IS DISTINCT FROM o.snapshot->>'currency'
     OR coalesce(p->>'captured_amount','') !~ '^[0-9]+(\.[0-9]+)?$'
     OR coalesce(p->>'refunded_amount','') !~ '^[0-9]+(\.[0-9]+)?$' THEN
    RAISE EXCEPTION 'Invalid verified payment evidence';
  END IF;
  IF (p->>'captured_amount')::numeric<>(o.snapshot->>'total')::numeric
     OR (p->>'refunded_amount')::numeric<>(SELECT coalesce(sum((value->>'amount')::numeric),0)
       FROM jsonb_array_elements(o.snapshot->'refunds')) THEN
    RAISE EXCEPTION 'Capture/refund reconciliation mismatch';
  END IF;
  SELECT * INTO old_match FROM public.mp_commerce_payment_matches
    WHERE processor=p->>'processor' AND site_key=p->>'site_key' AND payment_id=p->>'payment_id';
  IF FOUND AND (old_match.provider<>p->>'provider' OR old_match.external_order_id<>p->>'external_order_id') THEN
    RAISE EXCEPTION 'Payment already belongs to another order';
  END IF;
  INSERT INTO public.mp_commerce_payment_matches VALUES(p->>'processor',p->>'site_key',p->>'payment_id',
    p->>'provider',p->>'external_order_id',p)
    ON CONFLICT(processor,site_key,payment_id) DO UPDATE SET evidence=excluded.evidence;
  RETURN 'matched';
END $$;

REVOKE ALL ON public.mp_commerce_capture_accounts FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mp_commerce_capture_processors(), public.mp_commerce_tender_guard(),
 public.mp_commerce_payment_match_guard(), public.mp_commerce_cash_receipt_guard() FROM PUBLIC;

-- The roles that admit orders may ask which processors can be matched. None of them may change the list.
DO $$
DECLARE r record;
BEGIN
 FOR r IN SELECT DISTINCT g.rolname FROM pg_proc f, aclexplode(f.proacl) acl JOIN pg_roles g ON g.oid = acl.grantee
  WHERE f.oid = 'public.mp_commerce_ingest(jsonb)'::regprocedure AND acl.privilege_type = 'EXECUTE' AND acl.grantee <> f.proowner
 LOOP
  EXECUTE format('GRANT EXECUTE ON FUNCTION public.mp_commerce_capture_processors() TO %I', r.rolname);
 END LOOP;
END $$;
COMMIT;
