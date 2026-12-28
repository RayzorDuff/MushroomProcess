-- Synthetic lawful gourmet and functional fixtures for the disposable Appsmith browser check.
-- Apply only to a disposable database built from the migration manifest.
\set ON_ERROR_STOP on
BEGIN;
INSERT INTO public.strains(strain_id, species_strain, active) VALUES
 ('E2E-REISHI', 'E2E Reishi', true), ('E2E-TURKEY', 'E2E Turkey Tail', true), ('E2E-OYSTER', 'E2E Blue Oyster', true);
INSERT INTO public.items(item_id, name, category, active) VALUES
 ('E2E-BAG-25', 'E2E grow bag 2.5 lb', 'fruiting_block', true),
 ('E2E-BAG-50', 'E2E grow bag 5 lb', 'fruiting_block', true),
 ('E2E-SYRINGE', 'E2E LC syringe', 'lc_syringe', true),
 ('E2E-FLASK', 'E2E LC flask', 'lc_flask', true);
INSERT INTO public.locations(name, active, type) VALUES ('E2E-STORE', true, 'Storage');
INSERT INTO public.locations(name, active, type) SELECT 'Shipped', true, 'Terminal'
 WHERE NOT EXISTS (SELECT 1 FROM public.locations
                   WHERE active AND regexp_replace(lower(name), '[^a-z0-9]', '', 'g') = 'shipped');

-- One packaged bag exists; the other bag has none. The culture has a flask and no syringes.
INSERT INTO public.products(product_id, item_id, strain_id, storage_location_id, use_by, net_weight_oz)
 SELECT 'E2E-PRODUCT-1', i.nocopk, s.nocopk, l.nocopk, CURRENT_DATE + 30, 80
 FROM public.items i, public.strains s, public.locations l
 WHERE i.item_id = 'E2E-BAG-50' AND s.strain_id = 'E2E-TURKEY' AND l.name = 'E2E-STORE';
INSERT INTO public.lots(lot_id, item_id, strain_id, item_category_mat, status, location_id, remaining_volume_ml,
  total_volume_ml, use_by, qty, created_at)
 SELECT 'E2E-FLASK-1', i.nocopk, s.nocopk, 'lc_flask', 'Fridge', l.nocopk, 55, 55, CURRENT_DATE + 40, 1, now()
 FROM public.items i, public.strains s, public.locations l
 WHERE i.item_id = 'E2E-FLASK' AND s.strain_id = 'E2E-OYSTER' AND l.name = 'E2E-STORE';

-- The manager holds the existing administrator permission; the ordinary operator does not.
SELECT public.mp_setting_grant_admin('e2e-manager@example.com', 'e2e-fixture');

-- Three already linked store listings, as an operator would have them before grouping them.
DO $$
DECLARE r record;
BEGIN
 FOR r IN SELECT * FROM (VALUES
   ('E2E Reishi bag 2.5', 'E2E-BAG-25', 'E2E-REISHI', 'E2E-RE-25', '990001', '990011'),
   ('E2E Turkey Tail bag 5', 'E2E-BAG-50', 'E2E-TURKEY', 'E2E-TT-50', '990001', '990012'),
   ('E2E Blue Oyster culture', 'E2E-SYRINGE', 'E2E-OYSTER', 'E2E-LC-OY', '990002', '990021'))
   AS v(name, item, strain, sku, product, variation) LOOP
  PERFORM public.mp_catalog_operator(jsonb_build_object('action', 'create_draft', 'operator', 'e2e-fixture',
    'reason', 'Synthetic fixture', 'name', r.name,
    'item_id', (SELECT nocopk FROM public.items WHERE item_id = r.item),
    'strain_id', (SELECT nocopk FROM public.strains WHERE strain_id = r.strain),
    'status', '', 'provider', 'woocommerce', 'site_key', 'danks.store', 'external_sku', r.sku,
    'external_product_id', r.product, 'external_variation_id', r.variation, 'erp_item_code', r.sku,
    'source_key', 'src:' || r.sku));
  UPDATE public.ecommerce SET sync_enabled = true WHERE external_sku = r.sku;
 END LOOP;
END $$;
COMMIT;
