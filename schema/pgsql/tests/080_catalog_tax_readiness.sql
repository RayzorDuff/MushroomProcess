\set ON_ERROR_STOP on
BEGIN;
DO $$
DECLARE
  ec bigint;
  packet jsonb;
  status jsonb;
BEGIN
  INSERT INTO public.ecommerce(name, provider, site_key, external_sku, external_product_id, erp_item_code)
  VALUES ('Synthetic tax mapping', 'woocommerce', 'danks.store', 'SYN-TAX-MAP', '98234', 'SYN-ERP-TAX')
  RETURNING nocopk INTO ec;
  INSERT INTO public.mp_catalog_mappings(ecommerce_id, lifecycle_state, source_key)
  VALUES (ec, 'active', 'synthetic-tax-map');
  UPDATE public.mp_catalog_channel_config SET tax_policy_digest = repeat('a', 64)
  WHERE provider = 'woocommerce' AND site_key = 'danks.store';
  IF (SELECT lifecycle_state FROM public.mp_catalog_mappings WHERE ecommerce_id = ec) <> 'active' THEN
    RAISE EXCEPTION 'Migration must not disable existing mappings';
  END IF;
  UPDATE public.mp_catalog_mappings SET lifecycle_state = 'disabled' WHERE ecommerce_id = ec;
  BEGIN
    UPDATE public.mp_catalog_mappings SET lifecycle_state = 'active' WHERE ecommerce_id = ec;
    RAISE EXCEPTION 'Activation unexpectedly succeeded';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'ERP, storefront and active checkout policy tax readiness required' THEN RAISE; END IF;
  END;
  IF has_function_privilege('mp_catalog_operator', 'public.mp_catalog_tax_worker(jsonb)', 'EXECUTE') THEN
    RAISE EXCEPTION 'Operator can forge tax readbacks';
  END IF;
  packet := jsonb_build_object('action','record','ecommerce_id',ec,'revision',1,'erp_item_code','SYN-ERP-TAX',
    'result',jsonb_build_object('review_id',repeat('b',64),'effective_from',CURRENT_DATE,'commercial_class','grocery_food',
      'gis_classification',623,'woo_tax_status','taxable','woo_tax_class','','policy_digest',repeat('a',64)));
  status := public.mp_catalog_tax_worker(packet);
  IF status->>'issue' IS NOT NULL THEN RAISE EXCEPTION 'Verified tax readback blocked'; END IF;
  UPDATE public.mp_catalog_mappings SET lifecycle_state = 'active' WHERE ecommerce_id = ec;
  UPDATE public.mp_catalog_mappings SET sync_paused = true WHERE ecommerce_id = ec;
  IF public.mp_catalog_tax_status(ec)->>'review_id' <> repeat('b',64) THEN
    RAISE EXCEPTION 'Pause lost the tax evidence';
  END IF;
  UPDATE public.ecommerce SET external_product_id = '98235' WHERE nocopk = ec;
  IF public.mp_catalog_tax_status(ec)->>'issue' <> 'readback_required' THEN
    RAISE EXCEPTION 'Identity change reused stale tax evidence';
  END IF;
END;
$$;
ROLLBACK;
