\set ON_ERROR_STOP on
BEGIN;
DO $$
DECLARE
  ec bigint;
  inventory bigint;
  activation jsonb;
BEGIN
  UPDATE public.mp_catalog_channel_config SET tax_policy_digest=repeat('a',64)
    WHERE provider='woocommerce' AND site_key='danks.store';
  INSERT INTO public.items(item_id,name,category,active,default_unit_size)
    VALUES ('SYN-UP','Synthetic basket','substrate',true,'1 unit') RETURNING nocopk INTO inventory;
  INSERT INTO public.ecommerce(item_id,name,provider,site_key,external_sku,external_product_id,erp_item_code)
    VALUES (inventory,'Synthetic basket','woocommerce','danks.store','SYN-UP','98236','SYN-UP')
    RETURNING nocopk INTO ec;
  BEGIN
    INSERT INTO public.mp_catalog_mappings(ecommerce_id,lifecycle_state,source_key) VALUES (ec,'active','SYN-UP');
    RAISE EXCEPTION 'Unexpected active insert';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'Create a draft and complete commerce tax readiness before activation' THEN RAISE; END IF;
  END;
  INSERT INTO public.mp_catalog_mappings(ecommerce_id,lifecycle_state,source_key) VALUES (ec,'draft','SYN-UP');
  activation := jsonb_build_object('action','activate','acknowledged_warnings', '["tax_unverified", "tax_not_enforced", "visibility_undeclared", "woo_not_published", "erp_content_draft"]'::jsonb, 'operator','synthetic','reason','Reviewed synthetic mapping',
    'ecommerce_id',ec,'expected_revision',1,'confirmed_live_impact',true);
  BEGIN
    PERFORM public.mp_catalog_operator(activation);
    RAISE EXCEPTION 'Unverified activation';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'ERP, storefront and active checkout policy tax readiness required' THEN RAISE; END IF;
  END;
  PERFORM public.mp_catalog_tax_worker(jsonb_build_object('action','record','ecommerce_id',ec,
    'revision',1,'erp_item_code','SYN-UP','result',jsonb_build_object('review_id',repeat('d',64),
    'effective_from',CURRENT_DATE,'commercial_class','other_reviewed','gis_classification',1,
    'woo_tax_status','taxable','woo_tax_class','','policy_digest',repeat('a',64))));
  IF public.mp_catalog_operator(activation)->>'lifecycle_state' IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'Verified upsert failed';
  END IF;
END $$;
ROLLBACK;
