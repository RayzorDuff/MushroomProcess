-- Forward only. Retain the installed ingestion function's identity, grants and
-- commercial validation. Only preserve a previously admitted disabled line's
-- existing holds. Never use a disabled mapping to create new reservations.
BEGIN;
SET LOCAL lock_timeout='10s';
SELECT pg_advisory_xact_lock(520052);
DO $$
DECLARE
  original text := pg_get_functiondef('public.mp_commerce_ingest(jsonb)'::regprocedure);
  marker text := 'IF NOT coalesce(previous.fulfilled,false) THEN';
  replacement text := $body$
  IF NOT coalesce(previous.fulfilled,false) AND NOT (
    previous.external_order_id IS NOT NULL
    AND p->>'status' NOT IN ('cancelled','failed','refunded')
    AND EXISTS (
      SELECT 1 FROM jsonb_array_elements(previous.snapshot->'lines') x
      JOIN public.mp_catalog_mappings cm ON cm.ecommerce_id=(x->>'ecommerce_id')::bigint
      WHERE cm.lifecycle_state='disabled'
    )
  ) THEN$body$;
BEGIN
  IF to_regclass('public.mp_catalog_mappings') IS NULL
     OR NOT EXISTS (SELECT 1 FROM public.mp_commerce_059_backup
                    WHERE name::regprocedure='public.mp_commerce_ingest(jsonb)'::regprocedure
                      AND applied_definition=original)
     OR position(marker in original)=0
     OR position('Order line/currency/total edit requires manual reconciliation' in original)=0
  THEN RAISE EXCEPTION '077 requires 074 and the reviewed 059 ingestion definition'; END IF;
  EXECUTE replace(original,marker,replacement);
END $$;
COMMIT;
