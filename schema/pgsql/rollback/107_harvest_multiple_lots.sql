-- Scoped rollback for 107_harvest_multiple_lots.sql.
-- Refuses to drop harvest provenance tables if any batch harvest rows have been recorded.

BEGIN;
SET LOCAL lock_timeout = '10s';

DO $$
BEGIN
  IF to_regclass('public.mp_harvest_batches') IS NOT NULL
     AND EXISTS (SELECT 1 FROM public.mp_harvest_batches LIMIT 1) THEN
    RAISE EXCEPTION 'Refusing to roll back 107_harvest_multiple_lots: recorded harvest batches exist';
  END IF;
END
$$;

DROP FUNCTION IF EXISTS public.mp_lots_harvest_create_tray_products_batch(jsonb);
DROP FUNCTION IF EXISTS public.mp_lots_harvest_preview(bigint[], numeric, integer, integer);
DROP FUNCTION IF EXISTS public.mp_lot_next_harvest_flush_no(bigint);
DROP FUNCTION IF EXISTS public.mp_lots_harvest_allocate_weights(numeric, integer);

ALTER TABLE public.products DROP COLUMN IF EXISTS harvest_batch_id;

DROP TABLE IF EXISTS public.mp_harvest_batch_lots;
DROP TABLE IF EXISTS public.mp_harvest_batches;
DROP FUNCTION IF EXISTS public.mp_harvest_batch_append_only();

COMMIT;
