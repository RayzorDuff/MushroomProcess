\set ON_ERROR_STOP on
BEGIN;
DO $$
DECLARE
  ec bigint;
  packet jsonb;
  rev jsonb;
  a text := repeat('a',64);
  b text := repeat('b',64);
  c text := repeat('c',64);
  d text := repeat('d',64);
  e text := repeat('e',64);
BEGIN
  -- Strict role isolation on new revocation table and worker function.
  IF has_table_privilege('mp_catalog_operator', 'public.mp_catalog_tax_revocations', 'SELECT')
     OR has_table_privilege('mp_catalog_worker', 'public.mp_catalog_tax_revocations', 'SELECT')
     OR has_function_privilege('mp_catalog_operator', 'public.mp_catalog_tax_worker(jsonb)', 'EXECUTE') THEN
    RAISE EXCEPTION 'Unexpected catalog revocation privilege';
  END IF;

  -- Zero-active bootstrap: enrolled channel with only a draft mapping.
  INSERT INTO public.ecommerce(name,provider,site_key,external_sku,external_product_id,erp_item_code)
  VALUES ('Synthetic draft','woocommerce','danks.store','SYN-83','98301','SYN-83') RETURNING nocopk INTO ec;
  INSERT INTO public.mp_catalog_mappings(ecommerce_id,lifecycle_state,source_key) VALUES (ec,'draft','sync-draft-83');
  UPDATE public.mp_catalog_channel_config SET tax_policy_digest=a WHERE provider='woocommerce' AND site_key='danks.store';

  packet := jsonb_build_object('provider','woocommerce','site_key','danks.store','action','cohort');
  packet := packet || jsonb_build_object('action','commit','previous',a,'digest',b,'job',c,
    'observed',jsonb_build_object('checkout',b,'worker',b,'woo',b,'erp',b),
    'rows',public.mp_catalog_tax_worker(packet),
    'results',jsonb_build_object(ec::text,jsonb_build_object('review_id',d,
      'effective_from',CURRENT_DATE,'commercial_class','grocery_food','gis_classification',623,
      'woo_tax_status','taxable','woo_tax_class','','policy_digest',b)));

  PERFORM public.mp_catalog_tax_worker(packet);
  IF public.mp_catalog_tax_status(ec)->>'issue' IS NOT NULL THEN
    RAISE EXCEPTION 'Zero-active bootstrap should make draft ready';
  END IF;

  -- Revoke readiness on failed participant observation.
  rev := public.mp_catalog_tax_worker(jsonb_build_object(
    'action','revoke','provider','woocommerce','site_key','danks.store',
    'job',c,'digest',b,'reason','observation_failed'));
  IF (rev->>'affected')::int < 1
     OR public.mp_catalog_tax_status(ec)->>'issue' IS DISTINCT FROM 'policy_pending' THEN
    RAISE EXCEPTION 'Revocation did not mark readback policy_pending';
  END IF;

  -- Revoked draft cannot be activated until re-verified.
  BEGIN
    UPDATE public.mp_catalog_mappings SET lifecycle_state='active' WHERE ecommerce_id=ec;
    RAISE EXCEPTION 'Revoked mapping should not activate';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'ERP, storefront and active checkout policy tax readiness required' THEN RAISE; END IF;
  END;

  -- Immutable history: revocation rows cannot be deleted.
  BEGIN
    DELETE FROM public.mp_catalog_tax_revocations WHERE job=c;
    RAISE EXCEPTION 'Revocation history must be immutable';
  EXCEPTION WHEN raise_exception THEN
    NULL;
  END;

  -- Re-commit fresh verified policy e from b, then activate and verify disable -> re-enable guard.
  packet := jsonb_build_object('provider','woocommerce','site_key','danks.store','action','cohort');
  packet := packet || jsonb_build_object('action','commit','previous',b,'digest',e,'job',repeat('f',64),
    'observed',jsonb_build_object('checkout',e,'worker',e,'woo',e,'erp',e),
    'rows',public.mp_catalog_tax_worker(packet),
    'results',jsonb_build_object(ec::text,jsonb_build_object('review_id',d,
      'effective_from',CURRENT_DATE,'commercial_class','grocery_food','gis_classification',623,
      'woo_tax_status','taxable','woo_tax_class','','policy_digest',e)));
  PERFORM public.mp_catalog_tax_worker(packet);
  UPDATE public.mp_catalog_mappings SET lifecycle_state='active' WHERE ecommerce_id=ec;
  UPDATE public.mp_catalog_mappings SET lifecycle_state='disabled' WHERE ecommerce_id=ec;
  -- Revoke e, then verify disabled -> active re-enable is blocked until re-verified.
  PERFORM public.mp_catalog_tax_worker(jsonb_build_object(
    'action','revoke','provider','woocommerce','site_key','danks.store',
    'job',repeat('f',64),'digest',e,'reason','interrupted_rollout'));
  BEGIN
    UPDATE public.mp_catalog_mappings SET lifecycle_state='active' WHERE ecommerce_id=ec;
    RAISE EXCEPTION 'Disabled mapping with revoked readiness should not re-enable';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'ERP, storefront and active checkout policy tax readiness required' THEN RAISE; END IF;
  END;
END $$;
ROLLBACK;
