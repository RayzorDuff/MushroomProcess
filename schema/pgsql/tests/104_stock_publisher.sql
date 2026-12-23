-- The stock publisher identity: provisioning twice, one publication cycle through its interface, and everything it
-- must not reach, including rights that arrive through PUBLIC or a role membership. Needs 074..104.
\set ON_ERROR_STOP on
\ir ../operations/104_stock_publisher_provision.sql
\ir ../operations/104_stock_publisher_provision.sql
\ir ../operations/104_stock_publisher_verify.sql
BEGIN;
INSERT INTO public.locations(name, active, type) VALUES ('PUB-LOC', true, 'Storage');
INSERT INTO public.items(item_id, name, category, active, default_unit_size) VALUES ('PUB-ITEM', 'Synthetic publisher grain', 'grain', true, '3 lb');
INSERT INTO public.lots(lot_id, item_id, location_id, status, use_by, qty, unit_size)
 SELECT 'PUB-L' || n, i.nocopk, l.nocopk, 'Sterilized', CURRENT_DATE + 30, 1, 3
 FROM generate_series(1, 3) n, public.items i, public.locations l WHERE i.item_id = 'PUB-ITEM' AND l.name = 'PUB-LOC';
CREATE TEMP TABLE pub AS SELECT (public.mp_catalog_operator(jsonb_build_object('action', 'create_draft', 'operator', 'pub-op',
 'reason', 'Synthetic', 'name', 'Publisher item', 'item_id', (SELECT nocopk FROM public.items WHERE item_id = 'PUB-ITEM'), 'status', 'Sterilized',
 'provider', 'woocommerce', 'site_key', 'danks.store', 'external_sku', 'PUB-SKU', 'external_product_id', '7001',
 'erp_item_code', 'PUB-ERP', 'source_key', 'src:pub'))->>'ecommerce_id')::bigint AS ec;
UPDATE public.ecommerce SET sync_enabled = true WHERE nocopk = (SELECT ec FROM pub);
GRANT SELECT ON pub TO mp_stock_publisher;
CREATE FUNCTION pg_temp.call(p jsonb) RETURNS jsonb LANGUAGE sql AS $$
 SELECT public.mp_stock_publisher('{"provider":"woocommerce","site_key":"danks.store"}'::jsonb || p) $$;
CREATE FUNCTION pg_temp.refused(q text, expected text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
 BEGIN EXECUTE q; EXCEPTION WHEN OTHERS THEN
  IF SQLERRM NOT LIKE expected THEN RAISE EXCEPTION 'Unexpected refusal of %: %', q, SQLERRM; END IF;
  RETURN;
 END;
 RAISE EXCEPTION 'Not refused: %', q;
END $$;

SET LOCAL ROLE mp_stock_publisher;
DO $$
DECLARE target bigint; r jsonb; m jsonb; rev bigint; q text;
BEGIN
 SELECT ec INTO target FROM pub;
 IF pg_temp.call('{"action":"active_cohort"}')->'cohort_revision' IS NULL THEN RAISE EXCEPTION 'Cohort'; END IF;
 r := pg_temp.call(jsonb_build_object('action', 'inventory', 'ecommerce_ids', jsonb_build_array(target)));
 rev := (r->>'revision')::bigint; m := r->'products'->0;
 IF jsonb_array_length(r->'products') <> 1 OR (m->>'available')::int <> 3 OR m->>'external_sku' <> 'PUB-SKU'
    OR (m->>'is_owner')::boolean IS NOT TRUE OR m->'represented' <> '[]' THEN RAISE EXCEPTION 'Inventory %', r; END IF;
 IF (pg_temp.call('{"action":"inventory","ecommerce_ids":[]}')->>'revision')::bigint <= rev THEN RAISE EXCEPTION 'Revision'; END IF;
 IF jsonb_array_length(public.mp_stock_publisher(jsonb_build_object('provider', 'woocommerce', 'site_key', 'other.test', 'action', 'inventory',
    'ecommerce_ids', jsonb_build_array(target)))->'products') <> 0 THEN RAISE EXCEPTION 'Other site'; END IF;

 q := format('SELECT pg_temp.call(%L)', jsonb_build_object('action', 'confirm_stock', 'revision', rev + 1000000, 'results', '[]'::jsonb));
 PERFORM pg_temp.refused(q, 'Unknown publication revision');
 q := format('SELECT pg_temp.call(%L)', jsonb_build_object('action', 'confirm_stock', 'revision', rev, 'results',
  jsonb_build_array(jsonb_build_object('ecommerce_id', target, 'mapping_revision', 999, 'woo_stock', 3))));
 PERFORM pg_temp.refused(q, 'Missing or stale catalog mapping readback');
 PERFORM pg_temp.call(jsonb_build_object('action', 'confirm_stock', 'revision', rev, 'results', jsonb_build_array(jsonb_build_object(
  'ecommerce_id', target, 'mapping_revision', 1, 'woo_stock', 3, 'woo_status', 'publish', 'woo_title', 'Publisher item',
  'erp_public_title', 'INJECTED', 'erp_channel_mapping_name', 'INJECTED', 'erp_editorial_hash', 'INJECTED'))));
 q := format('SELECT pg_temp.call(%L)', jsonb_build_object('action', 'confirm_stock', 'revision', rev, 'results',
  jsonb_build_array(jsonb_build_object('ecommerce_id', target, 'mapping_revision', 1, 'woo_stock', 3))));
 PERFORM pg_temp.refused(q, 'Invalid or stale stock readback');
 PERFORM pg_temp.call(jsonb_build_object('action', 'record_visibility', 'results', jsonb_build_array(jsonb_build_object(
  'ecommerce_id', target, 'woo_product_id', '7001', 'catalog_visibility', 'visible', 'product_type', 'simple', 'status', 'publish', 'purchasable', true))));

 -- Every other action of the two general workers, orders, payments, fulfillment, inventory and catalog administration.
 FOREACH q IN ARRAY ARRAY['bootstrap_cohort', 'record_sync_readback', 'claim_request', 'complete_request', 'claim_publication',
   'record_item_groups', 'recover_stale', 'claim_visibility', 'claim', 'record_automation_run', 'activate', 'disable', ''] LOOP
  PERFORM pg_temp.refused(format('SELECT pg_temp.call(%L)', jsonb_build_object('action', q)), 'Unsupported stock publisher action');
 END LOOP;
 PERFORM pg_temp.refused('SELECT public.mp_stock_publisher(''{"action":"active_cohort","provider":"ecwid","site_key":"danks.store"}'')', 'WooCommerce site required');
 FOREACH q IN ARRAY ARRAY['SELECT public.mp_catalog_worker(''{"action":"active_cohort"}'')', 'SELECT public.mp_catalog_visibility_worker(''{"action":"claim"}'')',
   'SELECT public.mp_catalog_operator(''{"action":"list"}'')', 'SELECT public.mp_commerce_ingest(''{}'')', 'SELECT public.mp_shipping_action(''{}'')',
   'SELECT public.mp_commerce_record_completion(''{}'')', 'SELECT nextval(''public.mp_commerce_inventory_revision'')',
   'SELECT FROM public.ecommerce', 'SELECT FROM public.mp_commerce_orders', 'UPDATE public.products SET notes = notes',
   'UPDATE public.lots SET qty = 0', 'DELETE FROM public.mp_catalog_mappings', 'INSERT INTO public.mp_commerce_reservations DEFAULT VALUES'] LOOP
  PERFORM pg_temp.refused(q, 'permission denied%');
 END LOOP;
 PERFORM pg_temp.refused('CREATE TABLE public.publisher_table(x int)', 'permission denied%');
 PERFORM pg_temp.refused('CREATE ROLE publisher_other', '%permission denied%');
END $$;
RESET ROLE;
DO $$ BEGIN
 IF NOT EXISTS (SELECT FROM public.mp_catalog_mappings WHERE ecommerce_id = (SELECT ec FROM pub) AND last_verified_stock = 3
   AND erp_public_title IS DISTINCT FROM 'INJECTED' AND erp_channel_mapping_name IS DISTINCT FROM 'INJECTED'
   AND erp_editorial_hash IS DISTINCT FROM 'INJECTED') THEN RAISE EXCEPTION 'Confirmation'; END IF;
END $$;
ROLLBACK;

-- The check notices rights that were not granted to the role itself. Each case is rolled back.
\set ON_ERROR_STOP off
BEGIN; GRANT SELECT ON public.mp_commerce_orders TO PUBLIC;
\ir ../operations/104_stock_publisher_verify.inc
ROLLBACK;
SELECT :'LAST_ERROR_MESSAGE' AS e1 \gset
BEGIN; GRANT EXECUTE ON FUNCTION public.mp_catalog_worker(jsonb) TO PUBLIC;
\ir ../operations/104_stock_publisher_verify.inc
ROLLBACK;
SELECT :'LAST_ERROR_MESSAGE' AS e2 \gset
BEGIN; CREATE ROLE mp_104_group; GRANT mp_104_group TO mp_stock_publisher;
\ir ../operations/104_stock_publisher_verify.inc
ROLLBACK;
SELECT :'LAST_ERROR_MESSAGE' AS e3 \gset
BEGIN; ALTER ROLE mp_stock_publisher CREATEROLE;
\ir ../operations/104_stock_publisher_verify.inc
ROLLBACK;
SELECT :'LAST_ERROR_MESSAGE' AS e4 \gset
\set ON_ERROR_STOP on
SELECT set_config('pub.errors', concat_ws('|', :'e1', :'e2', :'e3', :'e4'), false) \gset
DO $$ BEGIN
 IF current_setting('pub.errors') NOT LIKE '%direct access to: %mp_commerce_orders%|%other privileged functions: %mp_catalog_worker(jsonb)%|%must not belong to another role%|Unexpected attributes%' THEN
  RAISE EXCEPTION 'Undetected privilege: %', current_setting('pub.errors'); END IF;
END $$;
-- Provisioning again removes a direct grant.
GRANT SELECT ON public.mp_commerce_orders TO mp_stock_publisher;
\ir ../operations/104_stock_publisher_provision.sql
DROP OWNED BY mp_stock_publisher; DROP ROLE mp_stock_publisher;
SELECT '104 stock publisher identity passed';
