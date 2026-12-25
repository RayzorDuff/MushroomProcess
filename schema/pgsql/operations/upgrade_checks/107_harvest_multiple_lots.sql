-- 107 multiple-lot harvest batch provenance, flush derivation, preview and atomic RPC.
WITH installed AS (
    SELECT
        to_regprocedure('public.mp_lots_harvest_create_tray_products(bigint,bigint,numeric,integer,integer,integer,bigint,text,text,timestamp without time zone,text,bigint,bigint,bigint,bigint)') AS scalar_fn,
        to_regclass('public.mp_harvest_batches') AS batches_tbl,
        to_regclass('public.mp_harvest_batch_lots') AS batch_lots_tbl,
        EXISTS (
            SELECT 1 FROM pg_attribute
            WHERE attrelid = 'public.products'::regclass
              AND attname = 'harvest_batch_id'
              AND NOT attisdropped
        ) AS prod_batch_col,
        to_regprocedure('public.mp_lots_harvest_allocate_weights(numeric,integer)') AS alloc_fn,
        to_regprocedure('public.mp_lot_next_harvest_flush_no(bigint)') AS flush_fn,
        to_regprocedure('public.mp_lots_harvest_preview(bigint[],numeric,integer,integer)') AS preview_fn,
        to_regprocedure('public.mp_lots_harvest_create_tray_products_batch(jsonb)') AS batch_fn,
        EXISTS (
            SELECT 1 FROM pg_trigger
            WHERE tgname = 'mp_harvest_batch_append_only'
              AND tgrelid = to_regclass('public.mp_harvest_batches')
        ) AS batch_trigger
)
SELECT CASE
    WHEN scalar_fn IS NULL THEN 'unknown'
    WHEN batches_tbl IS NULL AND batch_lots_tbl IS NULL AND NOT prod_batch_col
         AND alloc_fn IS NULL AND flush_fn IS NULL AND preview_fn IS NULL AND batch_fn IS NULL
        THEN 'pending'
    WHEN batches_tbl IS NOT NULL AND batch_lots_tbl IS NOT NULL AND prod_batch_col
         AND alloc_fn IS NOT NULL AND flush_fn IS NOT NULL AND preview_fn IS NOT NULL
         AND batch_fn IS NOT NULL AND batch_trigger
        THEN 'applied'
    ELSE 'unknown'
END
FROM installed;
