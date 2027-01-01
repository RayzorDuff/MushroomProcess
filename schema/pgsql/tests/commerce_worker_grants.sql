\set ON_ERROR_STOP on
-- The order worker with only its maintained grants admits an order and a later change to it. Creates two roles, applies the real grant files, and removes everything again.
CREATE ROLE mp_grant_worker; CREATE ROLE mp_grant_fulfillment;
\set worker_role mp_grant_worker
\set fulfillment_role mp_grant_fulfillment
\ir ../ops/commerce_role_grants.sql
\ir ../ops/commerce_stock_read_grants.sql
BEGIN;
INSERT INTO public.items(item_id, name, category, active) VALUES ('GRANT-1', 'Synthetic grant item', 'grain', true);
INSERT INTO public.locations(name, active, type) VALUES ('GRANT-LOC', true, 'Storage');
INSERT INTO public.products(product_id, item_id, storage_location_id, package_size, use_by)
 SELECT 'PROD-GRANT-' || n, i.nocopk, l.nocopk, '1 lb', CURRENT_DATE + 30
 FROM generate_series(1, 2) n, public.items i, public.locations l WHERE i.item_id = 'GRANT-1' AND l.name = 'GRANT-LOC';
INSERT INTO public.ecommerce(name, item_id, provider, site_key, external_sku, erp_item_code, sync_enabled, status)
 SELECT 'Grant item', nocopk, 'woocommerce', 'danks.store', 'SKU-GRANT', 'ERP-GRANT', true, 'Sterilized' FROM public.items WHERE item_id = 'GRANT-1';
CREATE FUNCTION pg_temp.packet(p_revision integer) RETURNS jsonb LANGUAGE sql AS $$
 SELECT jsonb_build_object('schema_version',1,'provider','woocommerce','site_key','danks.store','external_order_id','993077',
  'event_id','grant-' || p_revision,'revision',p_revision,'status','processing','currency','USD','total','10.00','refunds','[]'::jsonb,
  'lines',jsonb_build_array(jsonb_build_object('line_id','1','name','Grant item','ecommerce_id',e.nocopk,'erp_item_code','ERP-GRANT','quantity',2)))
 FROM public.ecommerce e WHERE e.external_sku = 'SKU-GRANT'
$$;
SET LOCAL ROLE mp_grant_worker;
SELECT public.mp_commerce_ingest(pg_temp.packet(1));
SELECT public.mp_commerce_ingest(pg_temp.packet(2));
SELECT 1 / (public.mp_commerce_capture_processors() = ARRAY['clover'])::int AS only_clover_by_default;
ROLLBACK;
DROP OWNED BY mp_grant_worker, mp_grant_fulfillment; DROP ROLE mp_grant_worker; DROP ROLE mp_grant_fulfillment;
SELECT 'commerce worker grants cover order admission and later changes';
