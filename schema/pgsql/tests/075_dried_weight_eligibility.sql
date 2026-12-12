\set ON_ERROR_STOP on
BEGIN;
DO $$
DECLARE source_id bigint; legacy_id bigint; other_source bigint; other_legacy bigint;
 strain bigint; loc bigint; badloc bigint; listing bigint; other_listing bigint;
 target_pool text; other_pool text; product bigint; grams numeric; expected boolean; actual boolean;
BEGIN
 INSERT INTO public.items(item_id,name,category,active) VALUES('MUSH-DRIED','Synthetic dried source','freezedriedmushrooms',true)
 ON CONFLICT (item_id) DO NOTHING;
 SELECT nocopk INTO STRICT source_id FROM public.items WHERE item_id='MUSH-DRIED';
 INSERT INTO public.items(item_id,name,category) VALUES('T075-LEGACY','Synthetic legacy ounce','freezedriedmushrooms') RETURNING nocopk INTO legacy_id;
 INSERT INTO public.items(item_id,name,category,active) VALUES('T075-OTHER','Synthetic unrelated source','freezedriedmushrooms',true) RETURNING nocopk INTO other_source;
 INSERT INTO public.items(item_id,name,category) VALUES('T075-OTHER-OLD','Synthetic unrelated ounce','freezedriedmushrooms') RETURNING nocopk INTO other_legacy;
 INSERT INTO public.mp_inventory_item_rules VALUES
 ('T075-LEGACY','MUSH-DRIED','oz',1,ARRAY[]::text[]),
 ('T075-OTHER-OLD','T075-OTHER','oz',1,ARRAY[]::text[]);
 INSERT INTO public.strains(strain_id,species_strain) VALUES('T075-STRAIN','Synthetic dried strain') RETURNING nocopk INTO strain;
 INSERT INTO public.locations(name,active,type) VALUES('T075 Storage',true,'Storage') RETURNING nocopk INTO loc;
 INSERT INTO public.locations(name,active,type) VALUES('T075 Quarantine',true,'Exception') RETURNING nocopk INTO badloc;
 INSERT INTO public.ecommerce(name,item_id,strain_id,provider,site_key,external_sku,external_product_id,sync_enabled)
 VALUES('Synthetic dried ounce',legacy_id,strain,'woocommerce','t075','T075-DRIED','900751',true) RETURNING nocopk INTO listing;
 INSERT INTO public.ecommerce(name,item_id,strain_id,provider,site_key,external_sku,external_product_id,sync_enabled)
 VALUES('Synthetic unrelated ounce',other_legacy,strain,'woocommerce','t075','T075-OTHER','900752',true) RETURNING nocopk INTO other_listing;
 SELECT pool_key INTO STRICT target_pool FROM public.mp_inventory_specs() WHERE ecommerce_id=listing;
 SELECT pool_key INTO STRICT other_pool FROM public.mp_inventory_specs() WHERE ecommerce_id=other_listing;
 FOR grams,expected IN SELECT * FROM (VALUES (28::numeric,true),(30,true),(28.349523125-0.5,true),(28.349523125+2,true),(27.8,false),(30.4,false)) AS v(g,e) LOOP
  INSERT INTO public.products(item_id,strain_id,net_weight_g,storage_location_id,use_by)
  VALUES(legacy_id,strain,grams,loc,CURRENT_DATE+90) RETURNING nocopk INTO product;
  SELECT EXISTS(SELECT 1 FROM public.mp_inventory_units() WHERE pool_key=target_pool AND kind='product' AND unit_id=product AND eligible) INTO actual;
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'Legacy dried grams %, expected %, actual %',grams,expected,actual; END IF;
 END LOOP;
 INSERT INTO public.products(item_id,strain_id,net_weight_g,storage_location_id,use_by)
 VALUES(other_legacy,strain,30,loc,CURRENT_DATE+90) RETURNING nocopk INTO product;
 IF EXISTS(SELECT 1 FROM public.mp_inventory_units() WHERE pool_key=other_pool AND kind='product' AND unit_id=product AND eligible) THEN RAISE EXCEPTION 'Unrelated ounce rule widened'; END IF;
 INSERT INTO public.products(item_id,strain_id,net_weight_g,storage_location_id,use_by)
 VALUES(legacy_id,strain,30,badloc,CURRENT_DATE+90) RETURNING nocopk INTO product;
 IF EXISTS(SELECT 1 FROM public.mp_inventory_units() WHERE pool_key=target_pool AND kind='product' AND unit_id=product AND eligible) THEN RAISE EXCEPTION 'Quarantine became eligible'; END IF;
 INSERT INTO public.products(item_id,strain_id,net_weight_g,storage_location_id,use_by)
 VALUES(legacy_id,strain,30,loc,CURRENT_DATE-1) RETURNING nocopk INTO product;
 IF EXISTS(SELECT 1 FROM public.mp_inventory_units() WHERE pool_key=target_pool AND kind='product' AND unit_id=product AND eligible) THEN RAISE EXCEPTION 'Expired product became eligible'; END IF;
 RAISE NOTICE '075 scoped legacy dried weight and exclusion regressions passed';
END $$;
ROLLBACK;
