\set ON_ERROR_STOP on
BEGIN;
DO $$
DECLARE
  ec bigint;
  packet jsonb;
  a text := repeat('a',64);
  b text := repeat('b',64);
BEGIN
  IF has_function_privilege('mp_catalog_operator','public.mp_catalog_tax_worker(jsonb)','EXECUTE')
     OR has_function_privilege('mp_catalog_worker','public.mp_catalog_tax_projection(jsonb)','EXECUTE') THEN
    RAISE EXCEPTION 'Unexpected catalog capability';
  END IF;
  INSERT INTO public.ecommerce(name,provider,site_key,external_sku,external_product_id,erp_item_code)
  VALUES ('Synthetic basket','woocommerce','danks.store','SYN-82','98235','SYN-82') RETURNING nocopk INTO ec;
  INSERT INTO public.mp_catalog_mappings(ecommerce_id,lifecycle_state,source_key) VALUES (ec,'active','sync-basket');
  packet := jsonb_build_object('provider','woocommerce','site_key','danks.store','action','cohort');
  packet := packet || jsonb_build_object('action','commit','previous',a,'digest',b,'job',repeat('c',64),
    'observed',jsonb_build_object('checkout',b,'worker',b,'woo',b,'erp',b),
    'rows',public.mp_catalog_tax_worker(packet),
    'results',jsonb_build_object(ec::text,jsonb_build_object('review_id',repeat('d',64),
      'effective_from',CURRENT_DATE,'commercial_class','grocery_food','gis_classification',623,
      'woo_tax_status','taxable','woo_tax_class','','policy_digest',b)));
  BEGIN
    PERFORM public.mp_catalog_tax_worker(packet);
    RAISE EXCEPTION 'Enrolled channel';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'Channel enrollment required' THEN RAISE; END IF; END;
  UPDATE public.mp_catalog_channel_config SET tax_policy_digest=a WHERE provider='woocommerce' AND site_key='danks.store';
  BEGIN
    PERFORM public.mp_catalog_tax_worker(packet - 'results');
    RAISE EXCEPTION 'Missed active mapping';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'Incomplete catalog readback' THEN RAISE; END IF; END;
  IF EXISTS (SELECT FROM public.mp_catalog_channel_config WHERE tax_policy_digest=b) THEN
    RAISE EXCEPTION 'Partial commit';
  END IF;
  BEGIN
    PERFORM public.mp_catalog_tax_worker(packet || '{"rows":[]}');
    RAISE EXCEPTION 'Missed stale snapshot';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'Stale catalog or policy' THEN RAISE; END IF; END;
  PERFORM public.mp_catalog_tax_worker(packet);
  PERFORM public.mp_catalog_tax_worker(packet);
  IF public.mp_catalog_tax_status(ec)->>'issue' IS NOT NULL OR
     (SELECT count(*) FROM public.mp_catalog_tax_commits WHERE job=repeat('c',64)) <> 1 THEN
    RAISE EXCEPTION 'Expected a single verified publication';
  END IF;
END $$;
ROLLBACK;
