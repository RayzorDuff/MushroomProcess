-- Verified no-payment-required evidence has its own identity and confirmation path.
BEGIN;
SET LOCAL lock_timeout='10s';
SELECT pg_advisory_xact_lock(520052);

CREATE TABLE public.mp_commerce_zero_balance_receipts (
 provider text NOT NULL CHECK (provider='woocommerce'),
 site_key text NOT NULL,
 external_order_id text NOT NULL,
 erp_site text NOT NULL,
 erp_receipt text NOT NULL,
 evidence jsonb NOT NULL,
 verified_at timestamptz NOT NULL DEFAULT now(),
 PRIMARY KEY (provider,site_key,external_order_id),
 UNIQUE (erp_site,erp_receipt),
 FOREIGN KEY (provider,site_key,external_order_id)
   REFERENCES public.mp_commerce_orders(provider,site_key,external_order_id)
);

CREATE FUNCTION public.mp_commerce_confirm_zero_balance(p jsonb) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public AS $$
DECLARE
 o public.mp_commerce_orders%ROWTYPE;
 l public.mp_commerce_erp_links%ROWTYPE;
 previous jsonb;
 proof jsonb := p-'revision';
BEGIN
 PERFORM pg_advisory_xact_lock(520052);
 SELECT * INTO STRICT o FROM public.mp_commerce_orders
 WHERE (provider,site_key,external_order_id)=(p->>'provider',p->>'site_key',p->>'external_order_id')
 FOR UPDATE;
 SELECT * INTO STRICT l FROM public.mp_commerce_erp_links
 WHERE (provider,site_key,external_order_id)=(o.provider,o.site_key,o.external_order_id);
 IF o.provider <> 'woocommerce' OR o.status NOT IN ('processing','completed')
    OR o.revision IS DISTINCT FROM (p->>'revision')::bigint
    OR o.snapshot->>'payment_processor' IS DISTINCT FROM 'no_payment_required'
    OR o.snapshot->>'processor_payment_id' IS NOT NULL
    OR o.snapshot->'refunds' IS DISTINCT FROM '[]'::jsonb
    OR (o.snapshot->>'total')::numeric IS DISTINCT FROM 0
    OR p->>'classification' IS DISTINCT FROM 'verified_no_payment_required'
    OR coalesce(p->>'commercial_sha256','') !~ '^[0-9a-f]{64}$'
    OR p->>'commercial_sha256' IS DISTINCT FROM o.snapshot->>'commercial_sha256'
    OR coalesce(p->>'treatment','') NOT IN ('owner_distribution','promotional_expense')
    OR coalesce(btrim(p->>'review_reference'),'')=''
    OR coalesce(btrim(p->>'erp_receipt'),'')=''
    OR l.erp_site IS DISTINCT FROM p->>'erp_site'
    OR l.sales_order IS DISTINCT FROM p->>'sales_order'
    OR coalesce(btrim(p->>'sales_invoice'),'')=''
    OR (l.sales_invoice IS NOT NULL AND l.sales_invoice IS DISTINCT FROM p->>'sales_invoice')
    OR l.payment_entry IS NOT NULL
    OR EXISTS (SELECT 1 FROM public.mp_commerce_payment_matches
        WHERE (provider,site_key,external_order_id)=(o.provider,o.site_key,o.external_order_id))
 THEN
  RAISE EXCEPTION 'Current active Woo zero-balance order and reviewed ERP evidence required';
 END IF;
 SELECT evidence INTO previous FROM public.mp_commerce_zero_balance_receipts
 WHERE (provider,site_key,external_order_id)=(o.provider,o.site_key,o.external_order_id);
 IF FOUND THEN
  IF previous IS DISTINCT FROM proof THEN
   RAISE EXCEPTION 'Zero-balance evidence identity drift';
  END IF;
 ELSE
  INSERT INTO public.mp_commerce_zero_balance_receipts
    (provider,site_key,external_order_id,erp_site,erp_receipt,evidence)
  VALUES (o.provider,o.site_key,o.external_order_id,l.erp_site,p->>'erp_receipt',proof);
 END IF;
 UPDATE public.mp_commerce_erp_links SET sales_invoice=p->>'sales_invoice'
 WHERE (provider,site_key,external_order_id)=(o.provider,o.site_key,o.external_order_id);
 UPDATE public.mp_commerce_orders SET reservation_confirmed=true
 WHERE (provider,site_key,external_order_id)=(o.provider,o.site_key,o.external_order_id);
 RETURN 'confirmed';
END $$;

CREATE FUNCTION public.mp_commerce_guard_zero_balance_revision() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog,public AS $$
BEGIN
 IF OLD.snapshot->>'payment_processor'='no_payment_required' AND
    (NEW.snapshot->>'payment_processor' IS DISTINCT FROM OLD.snapshot->>'payment_processor'
     OR NEW.snapshot->>'commercial_sha256' IS DISTINCT FROM OLD.snapshot->>'commercial_sha256'
     OR NEW.snapshot->>'processor_payment_id' IS NOT NULL
     OR NEW.snapshot->'refunds' IS DISTINCT FROM '[]'::jsonb)
 THEN
  RAISE EXCEPTION 'Woo zero-balance revision requires manual reconciliation';
 END IF;
 IF NEW.snapshot->>'payment_processor'='no_payment_required'
    AND OLD.snapshot->>'payment_processor' IS DISTINCT FROM 'no_payment_required'
    AND OLD.reservation_confirmed
 THEN
  RAISE EXCEPTION 'Previously confirmed payment requires manual reconciliation';
 END IF;
 RETURN NEW;
END $$;

CREATE TRIGGER mp_commerce_guard_zero_balance_revision
BEFORE UPDATE OF snapshot ON public.mp_commerce_orders
FOR EACH ROW EXECUTE FUNCTION public.mp_commerce_guard_zero_balance_revision();
REVOKE ALL ON public.mp_commerce_zero_balance_receipts FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mp_commerce_confirm_zero_balance(jsonb),
 public.mp_commerce_guard_zero_balance_revision() FROM PUBLIC;
COMMIT;
