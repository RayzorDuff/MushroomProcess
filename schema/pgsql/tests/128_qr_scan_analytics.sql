\set ON_ERROR_STOP on

-- Isolated rollback-only regression for Issue #81 (128_qr_scan_analytics.sql).
-- Synthetic lawful gourmet fixtures and synthetic request metadata only; no
-- real visitor, address or location is used, and everything is rolled back.
-- Covers:
--  1. The existing resolver logging contract still records successes and
--     failures with their scan-time snapshot (#81 phase A, verified here).
--  2. The minimized projection carries no visitor address, coordinates,
--     postal code, request ray, user agent, referrer, language or raw query.
--  3. Summary totals, product and lot split, success and failure, and the
--     failure and route breakdown.
--  4. Scans over time by bucket, and a refused bucket.
--  5. Breakdown by every supported dimension, and a refused dimension.
--  6. Small geography groups are suppressed, not listed.
--  7. The shared filter contract: date range, entity, company, item, strain,
--     identifier, route, status, geography and client filters.
--  8. A report keeps the scan-time snapshot after the inventory moves.
--  9. The detail list is bounded and masks the client network.
-- 10. The visitor address is refused without the administrator boundary and
--     released with it.
-- 11. Retention: a dry run changes nothing, a real run removes only the
--     identifying detail, record deletion obeys its own setting, every run is
--     recorded, and the record is append-only.

BEGIN;

DO $$
DECLARE
  v_strain bigint;
  v_item bigint;
  v_loc bigint;
  v_loc_other bigint;
  v_product bigint;
  v_lot bigint;
  v_i integer;
  v_id bigint;
  v_json jsonb;
  v_rows jsonb;
  v_before bigint;
  v_admin text := 'qr121-admin@example.invalid';
  v_now timestamptz := now();
BEGIN
  INSERT INTO public.strains(strain_id, species_strain, active)
  VALUES ('TEST122-STRAIN', 'Test 122 gourmet strain', true) RETURNING nocopk INTO v_strain;
  INSERT INTO public.items(item_id, name, category, active)
  VALUES ('TEST122-ITEM', 'Test 122 packaged item', 'freezer_tray', true) RETURNING nocopk INTO v_item;
  INSERT INTO public.locations(name, active, type)
  VALUES ('Test 122 storage', true, 'Storage') RETURNING nocopk INTO v_loc;
  INSERT INTO public.locations(name, active, type)
  VALUES ('Test 122 cold room', true, 'Storage') RETURNING nocopk INTO v_loc_other;

  INSERT INTO public.products(product_id, item_id, strain_id, item_category_mat, storage_location_id,
                              tray_state, pack_date)
  VALUES ('PROD-T122-0001', v_item, v_strain, 'freezer_tray', v_loc, 'freezer_tray', current_date)
  RETURNING nocopk INTO v_product;
  INSERT INTO public.lots(lot_id, item_id, strain_id, status, location_id, item_category_mat, created_at)
  VALUES ('LOT-T122-0001', v_item, v_strain, 'Fruiting', v_loc, 'fruiting_block', localtimestamp)
  RETURNING nocopk INTO v_lot;

  -- 1. The resolver logging contract of #81 phase A ---------------------------
  -- Eight synthetic requests: six successful Product scans from two countries,
  -- one Lot scan and one failure for an identifier that does not exist.
  FOR v_i IN 1..6 LOOP
    v_id := public.mp_qr_log_scan(jsonb_build_object(
      'inventory_id', 'PROD-T122-0001',
      'entity_type', 'product',
      'entity_nocopk', v_product,
      'status', 'ok',
      'route_kind', 'product_internal',
      'response_code', 302,
      'success', true,
      'destination_url', 'https://example.invalid/products?product=PROD-T122-0001',
      'company_key', 'test122',
      'company_name', 'Test 122 Company',
      'provider', 'woocommerce',
      'site_key', 'example.invalid',
      'client_ip', CASE WHEN v_i <= 5 THEN '203.0.113.' || v_i ELSE '198.51.100.7' END,
      'forwarded_for', '203.0.113.' || v_i || ', 10.0.0.1',
      'cf_country', CASE WHEN v_i <= 5 THEN 'US' ELSE 'CA' END,
      'cf_region', CASE WHEN v_i <= 5 THEN 'Colorado' ELSE 'Ontario' END,
      'cf_city', CASE WHEN v_i <= 5 THEN 'Denver' ELSE 'Kingston' END,
      'cf_postal_code', '80202',
      'cf_latitude', '39.7392',
      'cf_longitude', '-104.9903',
      'cf_ray', 'ray-t122-' || v_i,
      'cf_timezone', 'America/Denver',
      'user_agent', 'Mozilla/5.0 (synthetic test 122)',
      'browser_name', 'Chrome',
      'os_name', 'Android',
      'device_type', 'mobile',
      'referer', 'https://example.invalid/',
      'accept_language', 'en-US',
      'request_host', 'qr.example.invalid',
      'request_method', 'GET',
      'request_path', '/r',
      'query_json', jsonb_build_object('i', 'PROD-T122-0001'),
      'source', 'qr'));
    UPDATE public.qr_scan_log SET requested_at = v_now - make_interval(days => v_i * 10)
    WHERE nocopk = v_id;
  END LOOP;

  v_id := public.mp_qr_log_scan(jsonb_build_object(
    'inventory_id', 'LOT-T122-0001', 'entity_type', 'lot', 'entity_nocopk', v_lot,
    'status', 'ok', 'route_kind', 'lot_app', 'response_code', 302, 'success', true,
    'company_key', 'test122', 'company_name', 'Test 122 Company',
    'client_ip', '2001:db8::1', 'cf_country', 'US', 'cf_region', 'Colorado', 'cf_city', 'Denver',
    'browser_name', 'Firefox', 'os_name', 'Windows', 'device_type', 'desktop', 'source', 'qr'));
  UPDATE public.qr_scan_log SET requested_at = v_now - interval '2 days' WHERE nocopk = v_id;

  v_id := public.mp_qr_log_scan(jsonb_build_object(
    'inventory_id', 'PROD-T122-NOPE', 'entity_type', 'product', 'status', 'not_found',
    'response_code', 404, 'success', false,
    'cf_country', 'US', 'cf_region', 'Colorado', 'cf_city', 'Boulder',
    'browser_name', 'Safari', 'os_name', 'iOS', 'device_type', 'mobile', 'source', 'qr'));
  UPDATE public.qr_scan_log SET requested_at = v_now - interval '1 day' WHERE nocopk = v_id;

  IF (SELECT count(*) FROM public.qr_scan_log WHERE inventory_id LIKE '%T122%') <> 8 THEN
    RAISE EXCEPTION 'The resolver log did not record every synthetic request';
  END IF;
  IF (SELECT item_name FROM public.qr_scan_log WHERE inventory_id = 'LOT-T122-0001')
     IS DISTINCT FROM 'Test 122 packaged item' THEN
    RAISE EXCEPTION 'The scan-time inventory snapshot was not recorded';
  END IF;

  -- 2. The minimized projection ------------------------------------------------
  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'v_qr_scan_analytics'
      AND column_name IN ('client_ip', 'forwarded_for', 'cf_latitude', 'cf_longitude',
                          'cf_postal_code', 'cf_ray', 'user_agent', 'referer',
                          'accept_language', 'query_json', 'destination_url', 'metadata')
  ) THEN
    RAISE EXCEPTION 'The analytics projection exposes request detail it should minimize away';
  END IF;
  IF (SELECT client_network FROM public.v_qr_scan_analytics
      WHERE inventory_id = 'LOT-T122-0001') <> '2001:db8::/48' THEN
    RAISE EXCEPTION 'An IPv6 client network was not masked to /48';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.v_qr_scan_analytics WHERE client_network = '203.0.113.0/24') THEN
    RAISE EXCEPTION 'An IPv4 client network was not masked to /24';
  END IF;

  -- 3. Summary --------------------------------------------------------------------
  v_json := public.mp_qr_analytics_summary(v_now - interval '365 days', v_now + interval '1 day');
  IF (v_json ->> 'total_scans')::bigint <> 8
     OR (v_json ->> 'product_scans')::bigint <> 7
     OR (v_json ->> 'lot_scans')::bigint <> 1
     OR (v_json ->> 'successful_scans')::bigint <> 7
     OR (v_json ->> 'failed_scans')::bigint <> 1
     OR (v_json ->> 'unique_identifiers')::bigint <> 3 THEN
    RAISE EXCEPTION 'Unexpected QR summary: %', v_json;
  END IF;
  IF (v_json -> 'failure_breakdown' ->> 'not_found')::bigint <> 1 THEN
    RAISE EXCEPTION 'The failure breakdown lost the unresolved request: %', v_json;
  END IF;
  IF (v_json -> 'route_breakdown' ->> 'product_internal')::bigint <> 6 THEN
    RAISE EXCEPTION 'The route breakdown is wrong: %', v_json;
  END IF;

  -- 4. Scans over time ---------------------------------------------------------------
  v_json := public.mp_qr_analytics_series('day', v_now - interval '365 days', v_now + interval '1 day');
  IF v_json ->> 'bucket' <> 'day' OR jsonb_array_length(v_json -> 'points') <> 8 THEN
    RAISE EXCEPTION 'Unexpected daily QR series: %', v_json;
  END IF;
  v_json := public.mp_qr_analytics_series('month', v_now - interval '365 days', v_now + interval '1 day');
  IF jsonb_array_length(v_json -> 'points') >= 8 THEN
    RAISE EXCEPTION 'Monthly buckets did not aggregate the daily points: %', v_json;
  END IF;
  BEGIN
    PERFORM public.mp_qr_analytics_series('fortnight');
    RAISE EXCEPTION 'An unsupported bucket was accepted';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;

  -- 5. Breakdowns ----------------------------------------------------------------------
  v_json := public.mp_qr_analytics_breakdown('device_type', v_now - interval '365 days', v_now + interval '1 day');
  IF (SELECT r ->> 'scans' FROM jsonb_array_elements(v_json -> 'rows') r
      WHERE r ->> 'label' = 'mobile')::bigint <> 7 THEN
    RAISE EXCEPTION 'Device breakdown is wrong: %', v_json;
  END IF;
  v_json := public.mp_qr_analytics_breakdown('strain', v_now - interval '365 days', v_now + interval '1 day');
  IF (SELECT r ->> 'scans' FROM jsonb_array_elements(v_json -> 'rows') r
      WHERE r ->> 'label' = 'Test 122 gourmet strain')::bigint <> 7 THEN
    RAISE EXCEPTION 'Strain breakdown is wrong: %', v_json;
  END IF;
  FOR v_i IN 1..1 LOOP
    PERFORM public.mp_qr_analytics_breakdown(d)
    FROM unnest(ARRAY['entity_type', 'company', 'item', 'strain', 'inventory_id', 'route_kind',
                      'resolution_status', 'provider', 'country', 'region', 'city', 'timezone',
                      'browser', 'os', 'device_type']) AS d;
  END LOOP;
  BEGIN
    PERFORM public.mp_qr_analytics_breakdown('visitor_name');
    RAISE EXCEPTION 'An unsupported breakdown dimension was accepted';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;

  -- 6. Small geography groups are suppressed ---------------------------------------------
  PERFORM public.mp_setting_grant_admin(v_admin, 'dba-test', 'Synthetic test grant');
  PERFORM public.mp_setting_set('qr_analytics.min_geography_group_size', '3'::jsonb, v_admin, 'test 122');
  v_json := public.mp_qr_analytics_breakdown('city', v_now - interval '365 days', v_now + interval '1 day');
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_json -> 'rows') r WHERE r ->> 'label' = 'Kingston') THEN
    RAISE EXCEPTION 'A one-scan city was listed individually: %', v_json;
  END IF;
  IF (v_json ->> 'suppressed_scans')::bigint < 2 OR (v_json ->> 'suppressed_groups')::bigint < 2 THEN
    RAISE EXCEPTION 'Suppressed geography was not reported: %', v_json;
  END IF;
  IF (SELECT r ->> 'scans' FROM jsonb_array_elements(v_json -> 'rows') r
      WHERE r ->> 'label' = 'Denver')::bigint <> 6 THEN
    RAISE EXCEPTION 'A large enough city group was suppressed: %', v_json;
  END IF;
  -- Suppression applies to geography, not to operational dimensions.
  v_json := public.mp_qr_analytics_breakdown('resolution_status', v_now - interval '365 days', v_now + interval '1 day');
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_json -> 'rows') r WHERE r ->> 'label' = 'not_found') THEN
    RAISE EXCEPTION 'A single failure was suppressed out of the failure breakdown: %', v_json;
  END IF;
  PERFORM public.mp_setting_reset('qr_analytics.min_geography_group_size', v_admin, 'test 122');

  -- 7. The shared filter contract -----------------------------------------------------------
  IF ((public.mp_qr_analytics_summary(v_now - interval '365 days', v_now + interval '1 day', 'lot'))
       ->> 'total_scans')::bigint <> 1 THEN
    RAISE EXCEPTION 'The entity filter did not apply';
  END IF;
  IF ((public.mp_qr_analytics_summary(v_now - interval '365 days', v_now + interval '1 day',
        NULL, 'Test 122 Company')) ->> 'total_scans')::bigint <> 7 THEN
    RAISE EXCEPTION 'The company filter did not apply';
  END IF;
  IF ((public.mp_qr_analytics_summary(v_now - interval '365 days', v_now + interval '1 day',
        NULL, NULL, NULL, NULL, 'prod-t122-0001')) ->> 'total_scans')::bigint <> 6 THEN
    RAISE EXCEPTION 'The identifier filter is not exact and case-insensitive';
  END IF;
  IF ((public.mp_qr_analytics_summary(v_now - interval '365 days', v_now + interval '1 day',
        NULL, NULL, NULL, NULL, NULL, NULL, NULL, false)) ->> 'total_scans')::bigint <> 1 THEN
    RAISE EXCEPTION 'The success filter did not apply';
  END IF;
  IF ((public.mp_qr_analytics_summary(v_now - interval '365 days', v_now + interval '1 day',
        NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, 'CA')) ->> 'total_scans')::bigint <> 1 THEN
    RAISE EXCEPTION 'The country filter did not apply';
  END IF;
  IF ((public.mp_qr_analytics_summary(v_now - interval '3 days', v_now + interval '1 day'))
       ->> 'total_scans')::bigint <> 2 THEN
    RAISE EXCEPTION 'The date range did not apply';
  END IF;
  BEGIN
    PERFORM public.mp_qr_analytics_summary(v_now, v_now - interval '1 day');
    RAISE EXCEPTION 'A reversed date range was accepted';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;

  -- 8. History keeps the scan-time snapshot --------------------------------------------------
  UPDATE public.products SET storage_location_id = v_loc_other WHERE nocopk = v_product;
  IF (SELECT count(DISTINCT location_name) FROM public.v_qr_scan_analytics
      WHERE inventory_id = 'PROD-T122-0001') <> 1
     OR (SELECT DISTINCT location_name FROM public.v_qr_scan_analytics
         WHERE inventory_id = 'PROD-T122-0001') <> 'Test 122 storage' THEN
    RAISE EXCEPTION 'Moving the Product rewrote its scan history';
  END IF;

  -- 9. The bounded detail list ------------------------------------------------------------------
  v_json := public.mp_qr_analytics_recent(NULL, 3);
  IF (v_json ->> 'row_count')::integer <> 3 OR (v_json ->> 'includes_raw_ip')::boolean THEN
    RAISE EXCEPTION 'Unexpected detail list: %', v_json;
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_json -> 'rows') r WHERE (r ->> 'client_ip') IS NOT NULL) THEN
    RAISE EXCEPTION 'The default detail list released a visitor address';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_json -> 'rows') r WHERE (r ->> 'client_network') IS NOT NULL) THEN
    RAISE EXCEPTION 'The detail list lost the masked client network';
  END IF;
  PERFORM public.mp_setting_set('qr_analytics.detail_rows_max', '2'::jsonb, v_admin, 'test 122');
  IF ((public.mp_qr_analytics_recent(NULL, 50)) ->> 'row_count')::integer <> 2 THEN
    RAISE EXCEPTION 'The configured detail maximum was exceeded';
  END IF;
  PERFORM public.mp_setting_reset('qr_analytics.detail_rows_max', v_admin, 'test 122');

  -- 10. The visitor address needs the administrator boundary -------------------------------------
  BEGIN
    PERFORM public.mp_qr_analytics_recent('not.an.admin@example.invalid', 5, true);
    RAISE EXCEPTION 'An unauthorized operator read raw visitor addresses';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    PERFORM public.mp_qr_analytics_recent(NULL, 5, true);
    RAISE EXCEPTION 'A missing operator read raw visitor addresses';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  v_json := public.mp_qr_analytics_recent(v_admin, 5, true);
  IF NOT (v_json ->> 'includes_raw_ip')::boolean
     OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_json -> 'rows') r WHERE (r ->> 'client_ip') IS NOT NULL) THEN
    RAISE EXCEPTION 'The administrator boundary did not release the address it permits: %', v_json;
  END IF;

  -- 11. Retention ------------------------------------------------------------------------------------
  BEGIN
    PERFORM public.mp_qr_log_apply_retention('not.an.admin@example.invalid', false);
    RAISE EXCEPTION 'An unauthorized operator applied retention';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    PERFORM public.mp_qr_log_apply_retention('   ', true);
    RAISE EXCEPTION 'A blank operator applied retention';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;

  SELECT count(*) INTO v_before FROM public.qr_scan_log WHERE client_ip IS NOT NULL;
  v_json := public.mp_qr_log_apply_retention(v_admin);
  IF NOT (v_json ->> 'dry_run')::boolean OR (v_json ->> 'redacted_rows')::bigint < 3 THEN
    RAISE EXCEPTION 'The dry run did not report what it would redact: %', v_json;
  END IF;
  IF (SELECT count(*) FROM public.qr_scan_log WHERE client_ip IS NOT NULL) <> v_before THEN
    RAISE EXCEPTION 'The dry run changed rows';
  END IF;

  v_json := public.mp_qr_log_apply_retention(v_admin, false);
  IF (v_json ->> 'deleted_rows')::bigint <> 0 THEN
    RAISE EXCEPTION 'Records were deleted while record retention is unlimited: %', v_json;
  END IF;
  -- Scans older than the 30 day default keep everything except the
  -- identifying request detail.
  IF EXISTS (
    SELECT 1 FROM public.qr_scan_log
    WHERE requested_at < v_now - interval '30 days'
      AND (client_ip IS NOT NULL OR forwarded_for IS NOT NULL OR cf_latitude IS NOT NULL
           OR cf_postal_code IS NOT NULL OR cf_ray IS NOT NULL OR user_agent IS NOT NULL
           OR referer IS NOT NULL OR accept_language IS NOT NULL OR query_json <> '{}'::jsonb)
  ) THEN
    RAISE EXCEPTION 'Retention left identifying request detail on an old scan';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.qr_scan_log
    WHERE requested_at < v_now - interval '30 days'
      AND cf_country IS NOT NULL AND item_name IS NOT NULL AND resolution_status IS NOT NULL
      AND browser_name IS NOT NULL
  ) THEN
    RAISE EXCEPTION 'Retention removed the usage evidence it is meant to keep';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.qr_scan_log
    WHERE requested_at >= v_now - interval '30 days' AND client_ip IS NOT NULL
  ) THEN
    RAISE EXCEPTION 'Retention redacted a scan inside the retention window';
  END IF;

  PERFORM public.mp_setting_set('qr_analytics.scan_log_retention_days', '45'::jsonb, v_admin, 'test 122');
  v_json := public.mp_qr_log_apply_retention(v_admin, false);
  IF (v_json ->> 'deleted_rows')::bigint < 2 THEN
    RAISE EXCEPTION 'Configured record retention deleted nothing: %', v_json;
  END IF;
  IF EXISTS (SELECT 1 FROM public.qr_scan_log WHERE requested_at < v_now - interval '45 days') THEN
    RAISE EXCEPTION 'A record older than the configured retention survived';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.qr_scan_log WHERE inventory_id = 'LOT-T122-0001') THEN
    RAISE EXCEPTION 'Retention deleted a recent record';
  END IF;
  PERFORM public.mp_setting_reset('qr_analytics.scan_log_retention_days', v_admin, 'test 122');

  IF (SELECT count(*) FROM public.qr_scan_log_retention_runs) <> 3 THEN
    RAISE EXCEPTION 'Every retention run, including the dry run, must be recorded';
  END IF;
  IF (SELECT count(*) FROM public.qr_scan_log_retention_runs WHERE dry_run) <> 1 THEN
    RAISE EXCEPTION 'The dry run was not recorded as one';
  END IF;
  BEGIN
    UPDATE public.qr_scan_log_retention_runs SET operator = 'someone else';
    RAISE EXCEPTION 'The retention record is not append-only';
  EXCEPTION WHEN raise_exception THEN
    IF sqlerrm NOT LIKE '%append-only%' THEN RAISE; END IF;
  END;

  RAISE NOTICE 'Issue #81 QR analytics regression passed';
END
$$;

ROLLBACK;
