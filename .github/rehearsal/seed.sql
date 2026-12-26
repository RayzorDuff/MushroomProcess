\set ON_ERROR_STOP on
BEGIN;
CREATE FUNCTION pg_temp.id(o text) RETURNS jsonb LANGUAGE sql AS $$ SELECT jsonb_build_object('provider','woocommerce','site_key','danks.store','external_order_id',o,'operator','seed@example.com') $$;
CREATE FUNCTION pg_temp.admit(o text, processor text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
 PERFORM public.mp_commerce_ingest((SELECT pg_temp.id(o) - 'operator' || jsonb_build_object('schema_version',1,'event_id',o||'-1','revision',1,'status','processing','currency','USD',
  'total','20.00','refunds','[]'::jsonb,'payment_processor',processor,'processor_payment_id',NULL,
  'lines',jsonb_build_array(jsonb_build_object('line_id','1','name','Cash item','ecommerce_id',e.nocopk,'erp_item_code','ERP-320','quantity',1))) FROM public.ecommerce e WHERE external_sku='SKU-320'));
 PERFORM public.mp_commerce_link_erp(pg_temp.id(o) || jsonb_build_object('erp_site','synthetic','sales_order','SO-'||o));
END $$;
DO $$
DECLARE
  v_item bigint; v_loc bigint; ref text; b uuid;
  v_strain bigint; v_fb_item bigint; v_ft_item bigint; v_frt_item bigint;
  v_dark bigint; v_fruit bigint; v_fridge bigint; v_freezer bigint; v_fulfill bigint; v_missing bigint;
BEGIN
 -- Cash-order synthetic fixtures (#320 / 109)
 INSERT INTO public.items(item_id, name, category, active) VALUES ('CASH-320', 'Synthetic gourmet item', 'grain', true) RETURNING nocopk INTO v_item;
 INSERT INTO public.locations(name, active, type) VALUES ('CASH-LOC-320', true, 'Storage') RETURNING nocopk INTO v_loc;
 IF NOT EXISTS (SELECT FROM public.locations WHERE active AND regexp_replace(lower(name),'[^a-z0-9]','','g')='shipped') THEN INSERT INTO public.locations(name, active, type) VALUES ('Shipped', true, 'Terminal'); END IF;
 INSERT INTO public.products(product_id, item_id, storage_location_id, package_size, use_by) SELECT 'PROD-320-' || n, v_item, v_loc, '1 lb', CURRENT_DATE + 30 FROM generate_series(1, 5) n;
 INSERT INTO public.ecommerce(name, item_id, provider, site_key, external_sku, erp_item_code, sync_enabled, status) VALUES ('Cash item', v_item, 'woocommerce', 'danks.store', 'SKU-320', 'ERP-320', true, 'Sterilized');
 PERFORM pg_temp.admit('320001','cash'); PERFORM pg_temp.admit('320002','cash'); PERFORM pg_temp.admit('320003','clover');
 PERFORM public.mp_commerce_defer_cash(pg_temp.id('320001') || '{"erp_site":"synthetic","sales_order":"SO-320001","shipping_method":"pickup_location","policy_id":"synthetic-policy"}');
 ref := public.mp_commerce_assign_inventory(pg_temp.id('320001') || '{"method":"pickup","line_id":"1","product_code":"PROD-320-1"}')->>'reference';
 b := (public.mp_shipping_action(pg_temp.id('320001') || jsonb_build_object('action','create','method','pickup','reference','BOX-320-1','references',jsonb_build_array(ref)))->>'id')::uuid;
 PERFORM public.mp_shipping_action(pg_temp.id('320001') || jsonb_build_object('action','prepare','id',b,'details','{}'::jsonb));
 BEGIN
  PERFORM public.mp_shipping_action(pg_temp.id('320001') || jsonb_build_object('action','confirm_customer_collection','id',b,'reason','Collected'));
  RAISE EXCEPTION 'Unpaid collection was accepted';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM NOT LIKE 'Record the full cash payment%' THEN RAISE; END IF; END;

 -- Personnel & Settings write admin (#91 / 108)
 INSERT INTO public.personnel_review_subjects(full_name, appsmith_email, appsmith_name, active, can_login)
 VALUES
   ('Rehearsal Admin', 'ro320-admin@example.com', 'Rehearsal Admin', true, true),
   ('Rehearsal Operator', 'ro320-op@example.com', 'Rehearsal Operator', true, true)
 ON CONFLICT DO NOTHING;
 PERFORM public.mp_setting_grant_admin('ro320-admin@example.com', 'rehearsal', 'Authorized admin for native Appsmith rehearsal');

 -- Canonical cultivation locations & default 110 policy seeding (#102 / #204 / #208)
 SELECT nocopk INTO v_dark FROM public.locations WHERE lower(btrim(name)) = 'dark room' ORDER BY nocopk LIMIT 1;
 IF v_dark IS NULL THEN INSERT INTO public.locations(name, active, type) VALUES ('Dark Room', true, 'Production') RETURNING nocopk INTO v_dark; END IF;
 SELECT nocopk INTO v_fruit FROM public.locations WHERE lower(btrim(name)) = 'fruiting chamber' ORDER BY nocopk LIMIT 1;
 IF v_fruit IS NULL THEN INSERT INTO public.locations(name, active, type) VALUES ('Fruiting Chamber', true, 'Production') RETURNING nocopk INTO v_fruit; END IF;
 SELECT nocopk INTO v_fridge FROM public.locations WHERE lower(btrim(name)) = 'fridge' ORDER BY nocopk LIMIT 1;
 IF v_fridge IS NULL THEN INSERT INTO public.locations(name, active, type) VALUES ('Fridge', true, 'Storage') RETURNING nocopk INTO v_fridge; END IF;
 SELECT nocopk INTO v_freezer FROM public.locations WHERE lower(btrim(name)) = 'freezer' ORDER BY nocopk LIMIT 1;
 IF v_freezer IS NULL THEN INSERT INTO public.locations(name, active, type) VALUES ('Freezer', true, 'Storage') RETURNING nocopk INTO v_freezer; END IF;
 SELECT nocopk INTO v_fulfill FROM public.locations WHERE lower(btrim(name)) = 'fulfillment' ORDER BY nocopk LIMIT 1;
 IF v_fulfill IS NULL THEN INSERT INTO public.locations(name, active, type) VALUES ('Fulfillment', true, 'Storage') RETURNING nocopk INTO v_fulfill; END IF;
 SELECT nocopk INTO v_missing FROM public.locations WHERE lower(btrim(name)) = 'missing or lost' ORDER BY nocopk LIMIT 1;
 IF v_missing IS NULL THEN INSERT INTO public.locations(name, active, type) VALUES ('Missing or Lost', true, 'Exception') RETURNING nocopk INTO v_missing; END IF;

 PERFORM public.mp_reconciliation_location_state_seed_defaults('rehearsal-seed');

 INSERT INTO public.strains(strain_id, species_strain, active, regulated)
 VALUES ('REH-ST-1', 'Synthetic Blue Oyster', true, false) RETURNING nocopk INTO v_strain;
 INSERT INTO public.items(item_id, name, category, active)
 VALUES ('REH-FB-1', 'Synthetic Fruiting Block', 'fruiting_block', true) RETURNING nocopk INTO v_fb_item;
 INSERT INTO public.items(item_id, name, category, active)
 VALUES ('REH-FT-1', 'Synthetic Freezer Tray', 'freezer_tray', true) RETURNING nocopk INTO v_ft_item;
 INSERT INTO public.items(item_id, name, category, active)
 VALUES ('REH-FRT-1', 'Synthetic Fresh Tray', 'fresh_tray', true) RETURNING nocopk INTO v_frt_item;

 -- Synthetic lots for Inventory Reconciliation (#208), Harvest (#102 + #208), and QR scanning (#204 + #208)
 INSERT INTO public.lots(lot_id, item_id, item_name_mat, item_category_mat, strain_id, strain_species_strain_mat, status, location_id, qty, created_at, inoculated_at, spawned_at)
 VALUES
   ('LOT-REH-REC1', v_fb_item, 'Synthetic Fruiting Block', 'fruiting_block', v_strain, 'Synthetic Blue Oyster', 'Colonizing', v_dark, 1, '2026-12-01 08:00:00', '2026-12-01 08:00:00', '2026-12-05 08:00:00'),
   ('LOT-REH-REC2', v_fb_item, 'Synthetic Fruiting Block', 'fruiting_block', v_strain, 'Synthetic Blue Oyster', 'Colonizing', v_dark, 1, '2026-12-01 08:00:00', '2026-12-01 08:00:00', '2026-12-05 08:00:00'),
   ('LOT-REH-HARV1', v_fb_item, 'Synthetic Fruiting Block', 'fruiting_block', v_strain, 'Synthetic Blue Oyster', 'Colonizing', v_dark, 1, '2026-12-01 08:00:00', '2026-12-01 08:00:00', '2026-12-05 08:00:00'),
   ('LOT-REH-HARV2', v_fb_item, 'Synthetic Fruiting Block', 'fruiting_block', v_strain, 'Synthetic Blue Oyster', 'Fruiting', v_fruit, 1, '2026-12-01 08:00:00', '2026-12-01 08:00:00', '2026-12-05 08:00:00'),
   ('LOT-REH-HARVQR', v_fb_item, 'Synthetic Fruiting Block', 'fruiting_block', v_strain, 'Synthetic Blue Oyster', 'Colonizing', v_dark, 1, '2026-12-01 08:00:00', '2026-12-01 08:00:00', '2026-12-05 08:00:00');
END $$;
COMMIT;
\echo unpaid collection refused before the receipt; combined 107-110 synthetic fixtures seeded
