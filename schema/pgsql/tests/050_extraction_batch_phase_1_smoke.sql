\set ON_ERROR_STOP on

-- 050_extraction_batch_phase_1_smoke.sql
-- Structural and behavioral smoke test; the transaction is rolled back.

BEGIN;

DO $$
DECLARE
  v_item_id bigint;
  v_location_id bigint;
  v_consumed_location_id bigint;
  v_source_product_id bigint;
  v_lot_id bigint;
  v_lot record;
  v_event_count integer;
  v_print_count integer;
  v_strain_id bigint;
  v_expected_strain text;
BEGIN
  SELECT nocopk INTO v_item_id FROM public.items WHERE item_id='EXTRACTION-BATCH';
  IF v_item_id IS NULL THEN RAISE EXCEPTION 'EXTRACTION-BATCH item was not seeded'; END IF;

  IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='lots' AND column_name='source_product_id') THEN RAISE EXCEPTION 'lots.source_product_id missing'; END IF;
  IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='lots' AND column_name='material_weight_g') THEN RAISE EXCEPTION 'lots.material_weight_g missing'; END IF;
  IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='lots' AND column_name='solvent_volume_ml') THEN RAISE EXCEPTION 'lots.solvent_volume_ml missing'; END IF;

  SELECT nocopk INTO v_location_id FROM public.locations WHERE lower(btrim(name)) IN ('products storage','product storage') ORDER BY nocopk LIMIT 1;
  SELECT nocopk INTO v_consumed_location_id FROM public.locations WHERE lower(btrim(name))='consumed' ORDER BY nocopk LIMIT 1;
  IF v_location_id IS NULL THEN
    INSERT INTO public.locations(name,active,type) VALUES ('Products Storage',true,'Storage') RETURNING nocopk INTO v_location_id;
  END IF;
  IF v_consumed_location_id IS NULL THEN
    INSERT INTO public.locations(name,active,type) VALUES ('Consumed',true,'Terminal') RETURNING nocopk INTO v_consumed_location_id;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.items WHERE item_id='TRAY-FREEZE') THEN
    INSERT INTO public.items(item_id,name,category,active) VALUES ('TRAY-FREEZE','Synthetic Freezer Tray','freezer_tray',true);
  END IF;

  SELECT nocopk, species_strain INTO v_strain_id, v_expected_strain
  FROM public.strains WHERE species_strain IS NOT NULL ORDER BY nocopk LIMIT 1;
  IF v_strain_id IS NULL THEN
    INSERT INTO public.strains(strain_id,species_strain,active) VALUES ('SYNTHETIC-EXTRACTION-050','Synthetic extraction strain',true)
      RETURNING nocopk,species_strain INTO v_strain_id,v_expected_strain;
  END IF;

  INSERT INTO public.products(product_id,item_id,name_mat,item_category_mat,net_weight_g,net_weight_oz,tray_state,storage_location_id,origin_lot_ids_json,strain_id)
  VALUES ('TEST-EXTRACT-TRAY',(SELECT nocopk FROM public.items WHERE item_id='TRAY-FREEZE'),'Freezer Tray','freezer_tray',125,125/28.349523125,'freezer_tray',v_location_id,'[]',v_strain_id)
  RETURNING nocopk INTO v_source_product_id;

  v_lot_id := public.mp_products_start_extraction_batch(v_source_product_id,125,'Ethanol',500,'test','Products',now()::timestamp,'phase 1 smoke',200);
  SELECT * INTO v_lot FROM public.lots WHERE nocopk=v_lot_id;

  IF v_lot.lot_id !~ '^LOT-[0-9]{6}-[A-Z0-9]{4}(-[0-9]+)?$' THEN RAISE EXCEPTION 'Unexpected extraction Lot ID: %', v_lot.lot_id; END IF;
  IF v_lot.source_product_id <> v_source_product_id THEN RAISE EXCEPTION 'Source Product relationship missing'; END IF;
  IF v_lot.material_weight_g <> 125 THEN RAISE EXCEPTION 'Material weight not persisted'; END IF;
  IF v_lot.solvent_volume_ml <> 500 OR v_lot.solvent_type <> 'Ethanol' OR v_lot.solvent_proof <> 200 THEN RAISE EXCEPTION 'Solvent data not persisted'; END IF;
  IF v_lot.label_template <> 'Extraction_Batch' THEN RAISE EXCEPTION 'Extraction label template not persisted'; END IF;
  IF v_strain_id IS NOT NULL THEN
    IF v_lot.strain_id IS DISTINCT FROM v_strain_id THEN
      RAISE EXCEPTION 'Extraction strain reference not propagated';
    END IF;
    IF v_lot.strain_species_strain_mat IS DISTINCT FROM v_expected_strain THEN
      RAISE EXCEPTION 'Extraction materialized strain not populated';
    END IF;
  END IF;

  SELECT count(*) INTO v_event_count FROM public.events WHERE lot_id=v_lot_id AND product_id=v_source_product_id AND type='ExtractionStarted';
  IF v_event_count <> 1 THEN RAISE EXCEPTION 'ExtractionStarted event missing or not linked to both entities'; END IF;

  SELECT count(*) INTO v_print_count FROM public.print_queue WHERE lot_id=v_lot_id AND source_kind='lot' AND label_type='Extraction_Batch';
  IF v_print_count <> 1 THEN RAISE EXCEPTION 'Extraction Lot print job missing'; END IF;

  PERFORM 1 FROM public.products WHERE nocopk=v_source_product_id AND net_weight_g=0 AND tray_state='empty_tray' AND storage_location_id=v_consumed_location_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Source Product was not transitioned to terminal state'; END IF;
END $$;

-- Refusals leave no trace; vendor and lineage come from the origin Lot while the
-- Product stays the direct source (#97).
DO $$
DECLARE
  v_tray_item bigint;
  v_location_id bigint;
  v_origin_id bigint;
  v_source_id bigint;
  v_other_id bigint;
  v_extraction_id bigint;
  v_lot public.lots%ROWTYPE;
  v_before bigint[];
  v_after bigint[];
  v_case record;
BEGIN
  SELECT nocopk INTO v_tray_item FROM public.items WHERE item_id='TRAY-FREEZE';
  SELECT nocopk INTO v_location_id FROM public.locations WHERE lower(btrim(name)) IN ('products storage','product storage') ORDER BY nocopk LIMIT 1;

  INSERT INTO public.lots(lot_id,vendor_name,vendor_batch,qty)
  VALUES ('TEST-EXTRACT-ORIGIN','Synthetic Vendor','SV-1',1)
  RETURNING nocopk INTO v_origin_id;

  INSERT INTO public.products(product_id,item_id,name_mat,item_category_mat,net_weight_g,tray_state,storage_location_id,origin_lot_ids_json)
  VALUES ('TEST-EXTRACT-VENDOR',v_tray_item,'Freezer Tray','freezer_tray',80,'freezer_tray',v_location_id,jsonb_build_array(v_origin_id)::text)
  RETURNING nocopk INTO v_source_id;

  INSERT INTO public.products(product_id,item_id,name_mat,item_category_mat,net_weight_g,tray_state,storage_location_id,origin_lot_ids_json)
  VALUES ('TEST-EXTRACT-NOTTRAY',v_tray_item,'Fresh Tray','fresh_tray',80,'fresh_tray',v_location_id,'[]')
  RETURNING nocopk INTO v_other_id;

  SELECT ARRAY[(SELECT count(*) FROM public.lots),(SELECT count(*) FROM public.events),(SELECT count(*) FROM public.print_queue)] INTO v_before;
  FOR v_case IN
    SELECT * FROM (VALUES
      (v_source_id, 79::numeric, 'requires the full source Product weight'),
      (v_other_id, 80::numeric, 'freezer_tray Products only')
    ) c(product_id, weight, expected)
  LOOP
    BEGIN
      PERFORM public.mp_products_start_extraction_batch(v_case.product_id,v_case.weight,'Ethanol',100,'test');
      RAISE EXCEPTION 'Extraction was not refused: %', v_case.expected;
    EXCEPTION WHEN raise_exception THEN
      IF position(v_case.expected IN SQLERRM) = 0 THEN RAISE; END IF;
    END;
  END LOOP;
  SELECT ARRAY[(SELECT count(*) FROM public.lots),(SELECT count(*) FROM public.events),(SELECT count(*) FROM public.print_queue)] INTO v_after;
  IF v_after <> v_before THEN RAISE EXCEPTION 'Refused extraction changed data: % -> %', v_before, v_after; END IF;
  PERFORM 1 FROM public.products WHERE nocopk=v_source_id AND net_weight_g=80 AND tray_state='freezer_tray' AND storage_location_id=v_location_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Refused extraction changed the source Product'; END IF;

  -- Called once: in a WHERE clause the volatile function would run for every row.
  v_extraction_id := public.mp_products_start_extraction_batch(v_source_id,80,'Ethanol',100,'test');
  SELECT * INTO v_lot FROM public.lots WHERE nocopk=v_extraction_id;
  IF v_lot.source_product_id IS DISTINCT FROM v_source_id THEN RAISE EXCEPTION 'Direct source is not the Product'; END IF;
  IF v_lot.vendor_name IS DISTINCT FROM 'Synthetic Vendor' OR v_lot.vendor_name_mat IS DISTINCT FROM 'Synthetic Vendor'
     OR v_lot.vendor_batch IS DISTINCT FROM 'SV-1' THEN RAISE EXCEPTION 'Vendor provenance not propagated'; END IF;
  IF v_lot.parents_json::jsonb IS DISTINCT FROM jsonb_build_array(v_origin_id) THEN RAISE EXCEPTION 'Origin lineage not preserved: %', v_lot.parents_json; END IF;
END $$;

ROLLBACK;
