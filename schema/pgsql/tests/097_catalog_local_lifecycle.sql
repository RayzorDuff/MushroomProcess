-- Isolated PostgreSQL regression test for 097_catalog_local_lifecycle.sql (#145).
-- Synthetic lawful gourmet fixtures only. Requires 074..097 and the 074 catalog roles.
\set ON_ERROR_STOP on
BEGIN;

CREATE FUNCTION pg_temp.expect_operator_error(p jsonb, pattern text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.mp_catalog_operator(p);
  RAISE EXCEPTION 'EXPECTED_ERROR_MISSING % for %', pattern, p;
EXCEPTION WHEN OTHERS THEN
  IF SQLERRM LIKE 'EXPECTED_ERROR_MISSING%' OR SQLERRM NOT LIKE pattern THEN
    RAISE EXCEPTION 'Expected error "%", got "%" for %', pattern, SQLERRM, p;
  END IF;
END;
$$;

CREATE FUNCTION pg_temp.expect_worker_error(p jsonb, pattern text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.mp_catalog_worker(p);
  RAISE EXCEPTION 'EXPECTED_ERROR_MISSING % for %', pattern, p;
EXCEPTION WHEN OTHERS THEN
  IF SQLERRM LIKE 'EXPECTED_ERROR_MISSING%' OR SQLERRM NOT LIKE pattern THEN
    RAISE EXCEPTION 'Expected error "%", got "%" for %', pattern, SQLERRM, p;
  END IF;
END;
$$;

CREATE FUNCTION pg_temp.rev(p_ec bigint) RETURNS bigint LANGUAGE sql AS $$
  SELECT revision FROM public.mp_catalog_mappings WHERE ecommerce_id = p_ec;
$$;

CREATE FUNCTION pg_temp.draft(p_key text, p_item bigint, p_strain bigint, p_name text) RETURNS bigint
LANGUAGE sql AS $$
  SELECT (public.mp_catalog_operator(jsonb_build_object('action', 'create_draft', 'operator', 'c2-op',
    'request_key', p_key, 'item_id', p_item, 'strain_id', p_strain, 'status', '', 'name', p_name,
    'provider', 'woocommerce', 'site_key', 'danks.store'))->>'ecommerce_id')::bigint;
$$;

CREATE FUNCTION pg_temp.in_cohort(p_ec bigint, p_list text) RETURNS boolean LANGUAGE sql AS $$
  SELECT EXISTS (
    SELECT 1 FROM jsonb_array_elements(public.mp_catalog_worker(
      '{"action":"active_cohort","provider":"woocommerce","site_key":"danks.store"}'::jsonb)->p_list) r
    WHERE (r->>'ecommerce_id')::bigint = p_ec);
$$;

DO $$
DECLARE
  loc bigint;
  item_go bigint;
  s_golden bigint; s_blue bigint; s_pio bigint; s_chest bigint; s_king bigint; s_pink bigint;
  ec_a bigint; ec_b bigint; ec_c bigint; ec_d bigint; ec_e bigint; ec_f bigint;
  res jsonb;
  ev jsonb;
  ready jsonb;
  claimed jsonb;
  req uuid;
  n bigint;
BEGIN
  INSERT INTO public.locations(name, active, type) VALUES ('C2 Test Cooler', true, 'Storage') RETURNING nocopk INTO loc;
  INSERT INTO public.items(item_id, name, category, active, default_unit_size)
    VALUES ('GOURMET-OYSTER-FB', 'Gourmet Fruiting Block 5 lb', 'fruiting_block', true, '5 lb') RETURNING nocopk INTO item_go;
  INSERT INTO public.strains(strain_id, species_strain, active) VALUES ('STR-GO-C2', 'Golden Oyster (synthetic)', true) RETURNING nocopk INTO s_golden;
  INSERT INTO public.strains(strain_id, species_strain, active) VALUES ('STR-BO-C2', 'Blue Oyster (synthetic)', true) RETURNING nocopk INTO s_blue;
  INSERT INTO public.strains(strain_id, species_strain, active) VALUES ('STR-PI-C2', 'Pioppino (synthetic)', true) RETURNING nocopk INTO s_pio;
  INSERT INTO public.strains(strain_id, species_strain, active) VALUES ('STR-CH-C2', 'Chestnut (synthetic)', true) RETURNING nocopk INTO s_chest;
  INSERT INTO public.strains(strain_id, species_strain, active) VALUES ('STR-KT-C2', 'King Trumpet (synthetic)', true) RETURNING nocopk INTO s_king;
  INSERT INTO public.strains(strain_id, species_strain, active) VALUES ('STR-PK-C2', 'Pink Oyster (synthetic)', true) RETURNING nocopk INTO s_pink;
  INSERT INTO public.products(product_id, item_id, strain_id, storage_location_id, use_by, net_weight_oz) VALUES
    ('C2-PROD-1', item_go, s_golden, loc, CURRENT_DATE + 20, 80);

  -- 1. Item Groups: unavailable until the worker records them; validated, de-duplicated, stale-aware.
  res := public.mp_catalog_operator('{"action":"item_groups"}'::jsonb);
  IF (res->>'available')::boolean OR res->>'message' NOT LIKE '%--refresh-item-groups%' THEN
    RAISE EXCEPTION 'Item groups must report unavailable before a refresh: %', res;
  END IF;
  PERFORM pg_temp.expect_worker_error('{"action":"record_item_groups","item_groups":[]}'::jsonb, 'A non-empty item_groups array%');
  PERFORM pg_temp.expect_worker_error('{"action":"record_item_groups","item_groups":[{"name":" Padded"}]}'::jsonb, 'Every Item Group needs%');
  PERFORM pg_temp.expect_worker_error('{"action":"record_item_groups","item_groups":["Products"]}'::jsonb, 'Every Item Group needs%');
  INSERT INTO public.mp_catalog_erp_item_group_snapshots (provider, site_key, item_groups, observed_at, observed_by)
  VALUES ('woocommerce', 'danks.store', '[{"name":"Products"}]', now() - interval '3 days', 'c2-old');
  res := public.mp_catalog_operator('{"action":"item_groups"}'::jsonb);
  IF NOT (res->>'available')::boolean OR NOT (res->>'stale')::boolean THEN
    RAISE EXCEPTION 'An old snapshot must be reported stale: %', res;
  END IF;
  res := public.mp_catalog_worker('{"action":"record_item_groups","actor":"c2-worker","item_groups":[
    {"name":"Products","parent":"All Item Groups"},{"name":"Raw Material","parent":"All Item Groups"},
    {"name":"Gourmet Mushrooms","parent":"Products"},{"name":"Products","parent":"All Item Groups"}]}'::jsonb);
  IF (res->>'group_count')::int <> 3 THEN RAISE EXCEPTION 'Item groups not de-duplicated: %', res; END IF;
  res := public.mp_catalog_operator('{"action":"item_groups"}'::jsonb);
  IF (res->>'stale')::boolean OR jsonb_array_length(res->'groups') <> 3 OR res->>'observed_by' <> 'c2-worker'
     OR res->'groups'->0->>'name' <> 'Gourmet Mushrooms' THEN
    RAISE EXCEPTION 'Latest item group snapshot wrong: %', res;
  END IF;
  BEGIN
    UPDATE public.mp_catalog_erp_item_group_snapshots SET observed_by = 'x';
    RAISE EXCEPTION 'Item group snapshots must be append-only';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE 'Catalog mapping revision history is immutable%' THEN RAISE; END IF;
  END;

  -- 2. A never-linked draft is disabled locally: no remote shutdown obligation.
  ec_a := pg_temp.draft('draft-c2-golden', item_go, s_golden, 'Fruiting Block — Golden Oyster');
  ev := public.mp_catalog_operator(jsonb_build_object('action', 'local_only_evidence', 'ecommerce_id', ec_a));
  IF NOT (ev->>'local_only')::boolean OR jsonb_array_length(ev->'checks') <> 8 THEN
    RAISE EXCEPTION 'Fresh draft must be provably local-only: %', ev;
  END IF;
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'disable', 'operator', 'c2-op', 'reason', 'Not selling',
    'ecommerce_id', ec_a, 'expected_revision', 7, 'confirmed_live_impact', true), 'Stale mapping revision%');
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'disable', 'operator', 'c2-op', 'reason', 'Not selling',
    'ecommerce_id', ec_a, 'expected_revision', 1), 'Explicit confirmation%');
  res := public.mp_catalog_operator(jsonb_build_object('action', 'disable', 'operator', 'c2-op', 'reason', 'Duplicate draft',
    'ecommerce_id', ec_a, 'expected_revision', 1, 'confirmed_live_impact', true));
  IF (res->>'disable_pending')::boolean OR NOT (res->>'local_only')::boolean
     OR (SELECT disable_pending FROM public.mp_catalog_mappings WHERE ecommerce_id = ec_a)
     OR EXISTS (SELECT 1 FROM public.mp_catalog_requests WHERE ecommerce_id = ec_a)
     OR (SELECT action FROM public.mp_catalog_mapping_revisions WHERE ecommerce_id = ec_a ORDER BY revision DESC LIMIT 1) <> 'disable_local'
     OR pg_temp.in_cohort(ec_a, 'disable_pending_mappings') THEN
    RAISE EXCEPTION 'Local-only disable created a remote obligation: %', res;
  END IF;
  ready := public.mp_catalog_operator(jsonb_build_object('action', 'readiness', 'ecommerce_id', ec_a));
  IF NOT (ready->>'can_abandon')::boolean OR (ready->>'can_reconcile_local_disable')::boolean THEN
    RAISE EXCEPTION 'Disabled local draft must be abandonable: %', ready;
  END IF;
  res := public.mp_catalog_operator(jsonb_build_object('action', 'abandon_draft', 'operator', 'c2-op',
    'reason', 'Duplicate Golden Oyster draft', 'confirm_abandon', true, 'ecommerce_id', ec_a, 'expected_revision', 2));
  IF NOT (res->>'abandoned')::boolean OR (SELECT abandoned_by FROM public.mp_catalog_mappings WHERE ecommerce_id = ec_a) <> 'c2-op' THEN
    RAISE EXCEPTION 'Disabled local draft not abandoned: %', res;
  END IF;

  -- 3. The production defect: a never-linked draft disabled by the 074 path.
  ec_b := pg_temp.draft('draft-c2-blue', item_go, s_blue, 'Fruiting Block — Blue Oyster');
  PERFORM public.mp_catalog_operator_074(jsonb_build_object('action', 'disable', 'operator', 'c2-op', 'reason', 'Stop',
    'ecommerce_id', ec_b, 'expected_revision', 1, 'confirmed_live_impact', true));
  SELECT request_id INTO req FROM public.mp_catalog_requests WHERE ecommerce_id = ec_b AND request_kind = 'disable_remote';
  IF req IS NULL OR NOT pg_temp.in_cohort(ec_b, 'disable_pending_mappings') THEN
    RAISE EXCEPTION 'Reproduction failed: 074 disable did not leave a pending shutdown';
  END IF;
  ready := public.mp_catalog_operator(jsonb_build_object('action', 'readiness', 'ecommerce_id', ec_b));
  IF ready->>'stage' <> 'disable_pending_local' OR NOT (ready->>'can_reconcile_local_disable')::boolean
     OR (ready->>'can_abandon')::boolean OR ready->'shutdown_request'->>'status' <> 'pending'
     OR ready->'blockers'->0->>'code' <> 'stale_shutdown' THEN
    RAISE EXCEPTION 'Stale shutdown not reported: %', ready;
  END IF;
  -- The catalog request worker never claims the shutdown request.
  IF public.mp_catalog_worker('{"action":"claim_request","provider":"woocommerce","site_key":"danks.store"}'::jsonb) <> '{}'::jsonb
     OR (SELECT status FROM public.mp_catalog_requests WHERE request_id = req) <> 'pending' THEN
    RAISE EXCEPTION 'Catalog request worker claimed a disable_remote request';
  END IF;
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'abandon_draft', 'operator', 'c2-op',
    'reason', 'Duplicate Blue Oyster draft', 'confirm_abandon', true, 'ecommerce_id', ec_b, 'expected_revision', 2),
    'Clear the stale shutdown%');
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'reconcile_local_disable', 'operator', 'c2-op',
    'reason', 'short', 'confirm_local_only', true, 'ecommerce_id', ec_b, 'expected_revision', 2), 'A reason of at least 10%');
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'reconcile_local_disable', 'operator', 'c2-op',
    'reason', 'Never linked to WooCommerce', 'ecommerce_id', ec_b, 'expected_revision', 2), 'Confirm that this mapping never reached%');
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'reconcile_local_disable', 'operator', 'c2-op',
    'reason', 'Never linked to WooCommerce', 'confirm_local_only', true, 'ecommerce_id', ec_b, 'expected_revision', 1),
    'Stale mapping revision%');
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'reconcile_local_disable',
    'reason', 'Never linked to WooCommerce', 'confirm_local_only', true, 'ecommerce_id', ec_b, 'expected_revision', 2),
    'Operator identity required%');
  res := public.mp_catalog_operator(jsonb_build_object('action', 'reconcile_local_disable', 'operator', 'c2-reviewer',
    'reason', 'Never linked to WooCommerce; stale shutdown', 'confirm_local_only', true, 'ecommerce_id', ec_b, 'expected_revision', 2));
  IF (res->>'disable_pending')::boolean OR (res->>'revision')::int <> 3 OR res->'cancelled_requests'->>0 <> req::text
     OR (SELECT status FROM public.mp_catalog_requests WHERE request_id = req) <> 'cancelled'
     OR (SELECT result->>'reconciled_by' FROM public.mp_catalog_requests WHERE request_id = req) <> 'c2-reviewer'
     OR (SELECT lifecycle_state FROM public.mp_catalog_mappings WHERE ecommerce_id = ec_b) <> 'disabled'
     OR pg_temp.in_cohort(ec_b, 'disable_pending_mappings') THEN
    RAISE EXCEPTION 'Stale shutdown not reconciled: %', res;
  END IF;
  SELECT count(*) INTO n FROM public.mp_catalog_mapping_revisions
  WHERE ecommerce_id = ec_b AND action = 'reconcile_local_disable' AND actor = 'c2-reviewer'
    AND receipt_id = req::text AND (after_state->'local_only_evidence'->>'local_only')::boolean
    AND (before_state->>'disable_pending')::boolean AND NOT (after_state->>'disable_pending')::boolean;
  IF n <> 1 THEN RAISE EXCEPTION 'Reconciliation audit missing'; END IF;
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'reconcile_local_disable', 'operator', 'c2-reviewer',
    'reason', 'Never linked to WooCommerce', 'confirm_local_only', true, 'ecommerce_id', ec_b, 'expected_revision', 3),
    'Mapping % has no pending remote shutdown%');
  res := public.mp_catalog_operator(jsonb_build_object('action', 'abandon_draft', 'operator', 'c2-op',
    'reason', 'Duplicate Blue Oyster draft', 'confirm_abandon', true, 'ecommerce_id', ec_b, 'expected_revision', 3));
  IF NOT (res->>'abandoned')::boolean THEN RAISE EXCEPTION 'Reconciled draft not abandonable: %', res; END IF;

  -- 4. A linked draft keeps the fail-closed remote shutdown and cannot be reconciled locally.
  ec_c := pg_temp.draft('draft-c2-pioppino', item_go, s_pio, 'Fruiting Block — Pioppino');
  PERFORM public.mp_catalog_operator(jsonb_build_object('action', 'request_link_verification', 'operator', 'c2-op',
    'ecommerce_id', ec_c, 'expected_revision', 1, 'external_sku', 'C2-PIO-EXIST', 'external_product_id', '7100',
    'erp_item_code', 'ERP-C2-PIO'));
  ev := public.mp_catalog_local_only_evidence(ec_c);
  IF (ev->>'local_only')::boolean OR NOT (ev->'failed' ? 'no_remote_product') OR NOT (ev->'failed' ? 'no_remote_request') THEN
    RAISE EXCEPTION 'Linked draft must not be local-only: %', ev;
  END IF;
  res := public.mp_catalog_operator(jsonb_build_object('action', 'disable', 'operator', 'c2-op', 'reason', 'Stop new sales',
    'ecommerce_id', ec_c, 'expected_revision', pg_temp.rev(ec_c), 'confirmed_live_impact', true));
  IF NOT (res->>'disable_pending')::boolean
     OR NOT EXISTS (SELECT 1 FROM public.mp_catalog_requests WHERE ecommerce_id = ec_c AND request_kind = 'disable_remote' AND status = 'pending')
     OR NOT pg_temp.in_cohort(ec_c, 'disable_pending_mappings') THEN
    RAISE EXCEPTION 'Linked mapping disable must stay fail-closed: %', res;
  END IF;
  IF public.mp_catalog_operator(jsonb_build_object('action', 'readiness', 'ecommerce_id', ec_c))->>'stage' <> 'disable_pending' THEN
    RAISE EXCEPTION 'Linked disable_pending must not be offered local reconciliation';
  END IF;
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'reconcile_local_disable', 'operator', 'c2-op',
    'reason', 'Trying to clear a real listing', 'confirm_local_only', true, 'ecommerce_id', ec_c, 'expected_revision', pg_temp.rev(ec_c)),
    'Mapping % may exist remotely%');

  -- 5. An uncertain creation outcome blocks local handling.
  ec_d := pg_temp.draft('draft-c2-chestnut', item_go, s_chest, 'Fruiting Block — Chestnut');
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'request_creation', 'operator', 'c2-op',
    'ecommerce_id', ec_d, 'expected_revision', 1, 'product', jsonb_build_object('public_title', 'Chestnut Fruiting Block',
    'price', '32.00', 'category', 'Mushroom Kits')), 'ERPNext Item Group Mushroom Kits is not one of the 3 leaf groups%');
  IF EXISTS (SELECT 1 FROM public.mp_catalog_requests WHERE ecommerce_id = ec_d) OR pg_temp.rev(ec_d) <> 1 THEN
    RAISE EXCEPTION 'A refused Item Group must roll back the creation request';
  END IF;
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'request_creation', 'operator', 'c2-op',
    'ecommerce_id', ec_d, 'expected_revision', 1, 'product', jsonb_build_object('public_title', 'Chestnut Fruiting Block',
    'price', '32.005', 'category', 'Gourmet Mushrooms')), 'A positive reviewed price%');
  res := public.mp_catalog_operator(jsonb_build_object('action', 'request_creation', 'operator', 'c2-op',
    'ecommerce_id', ec_d, 'expected_revision', 1, 'product', jsonb_build_object('public_title', 'Chestnut Fruiting Block',
    'price', '32.00', 'category', 'Gourmet Mushrooms', 'category_confirmed', true, 'weight_oz', '80')));
  req := (res->>'request_id')::uuid;
  IF res->>'item_group' <> 'Gourmet Mushrooms' OR (SELECT payload->>'category' FROM public.mp_catalog_requests WHERE request_id = req) <> 'Gourmet Mushrooms'
     OR (SELECT payload ? 'category_confirmed' FROM public.mp_catalog_requests WHERE request_id = req) THEN
    RAISE EXCEPTION 'Creation request with a recorded Item Group wrong: %', res;
  END IF;
  res := public.mp_catalog_operator(jsonb_build_object('action', 'request_creation', 'operator', 'c2-op',
    'ecommerce_id', ec_d, 'expected_revision', 2, 'product', jsonb_build_object('public_title', 'Chestnut Fruiting Block',
    'price', '32.00', 'category', 'Removed Group')));
  IF NOT (res->>'duplicate')::boolean OR (res->>'request_id')::uuid <> req THEN
    RAISE EXCEPTION 'Repeated submission must stay idempotent: %', res;
  END IF;
  claimed := public.mp_catalog_worker('{"action":"claim_request","provider":"woocommerce","site_key":"danks.store"}'::jsonb);
  IF (claimed->>'request_id')::uuid <> req OR claimed->>'status' <> 'claimed' THEN
    RAISE EXCEPTION 'Worker must still claim pending creation requests: %', claimed;
  END IF;
  PERFORM public.mp_catalog_worker(jsonb_build_object('action', 'mark_uncertain', 'request_id', req,
    'claim_token', claimed->>'claim_token', 'error', 'Woo response lost'));
  ready := public.mp_catalog_operator(jsonb_build_object('action', 'readiness', 'ecommerce_id', ec_d));
  IF ready->>'stage' <> 'request_uncertain' OR ready->'latest_request'->>'claimed_at' IS NULL
     OR ready->'latest_request'->>'requested_by' <> 'c2-op' THEN
    RAISE EXCEPTION 'Readiness must report claim details of the uncertain request: %', ready;
  END IF;
  ev := public.mp_catalog_local_only_evidence(ec_d);
  IF (ev->>'local_only')::boolean OR NOT (ev->'failed' ? 'no_remote_request') THEN
    RAISE EXCEPTION 'Uncertain creation must not be local-only: %', ev;
  END IF;
  res := public.mp_catalog_operator(jsonb_build_object('action', 'disable', 'operator', 'c2-op', 'reason', 'Pause listing',
    'ecommerce_id', ec_d, 'expected_revision', pg_temp.rev(ec_d), 'confirmed_live_impact', true));
  IF NOT (res->>'disable_pending')::boolean THEN RAISE EXCEPTION 'Uncertain creation disable must stay fail-closed'; END IF;

  -- 6. A creation request cancelled before any claim never reached a remote system.
  ec_e := pg_temp.draft('draft-c2-king', item_go, s_king, 'Fruiting Block — King Trumpet');
  res := public.mp_catalog_operator(jsonb_build_object('action', 'item_groups', 'ecommerce_id', ec_e));
  IF res->>'suggested' <> 'Gourmet Mushrooms' OR res->>'suggestion_source' <> 'products of the same inventory item' THEN
    RAISE EXCEPTION 'Item Group suggestion wrong: %', res;
  END IF;
  res := public.mp_catalog_operator(jsonb_build_object('action', 'request_creation', 'operator', 'c2-op',
    'ecommerce_id', ec_e, 'expected_revision', 1, 'product', jsonb_build_object('public_title', 'King Trumpet Fruiting Block',
    'price', '30', 'category', 'Gourmet Mushrooms')));
  PERFORM public.mp_catalog_operator(jsonb_build_object('action', 'cancel_request', 'operator', 'c2-op',
    'reason', 'Entered by mistake', 'request_id', res->>'request_id', 'expected_revision', pg_temp.rev(ec_e)));
  ev := public.mp_catalog_local_only_evidence(ec_e);
  IF NOT (ev->>'local_only')::boolean THEN RAISE EXCEPTION 'Unclaimed cancelled request is local-only: %', ev; END IF;

  -- 7. Orders keep a mapping out of local handling.
  ec_f := pg_temp.draft('draft-c2-pink', item_go, s_pink, 'Fruiting Block — Pink Oyster');
  PERFORM public.mp_commerce_ingest(jsonb_build_object(
    'schema_version', 1, 'provider', 'woocommerce', 'site_key', 'danks.store', 'external_order_id', 'C2-9001',
    'event_id', 'ev-c2-9001', 'revision', 1, 'status', 'cancelled', 'currency', 'USD', 'total', '0.00',
    'refunds', '[]'::jsonb, 'payment_processor', 'clover', 'processor_payment_id', 'cap-c2-9001',
    'lines', jsonb_build_array(jsonb_build_object('line_id', '1', 'ecommerce_id', ec_f, 'erp_item_code', 'ERP-C2-PINK', 'quantity', 1))));
  ev := public.mp_catalog_local_only_evidence(ec_f);
  IF (ev->>'local_only')::boolean OR NOT (ev->'failed' ? 'no_orders') THEN
    RAISE EXCEPTION 'Order history must block local handling: %', ev;
  END IF;

  -- 8. Restricted roles reach only the wrappers.
  IF has_function_privilege('mp_catalog_operator', 'public.mp_catalog_operator_096(jsonb)', 'EXECUTE')
     OR has_function_privilege('mp_catalog_worker', 'public.mp_catalog_worker_096(jsonb)', 'EXECUTE')
     OR has_function_privilege('mp_catalog_operator', 'public.mp_catalog_local_only_evidence(bigint)', 'EXECUTE')
     OR has_table_privilege('mp_catalog_operator', 'public.mp_catalog_erp_item_group_snapshots', 'SELECT')
     OR has_table_privilege('mp_catalog_worker', 'public.mp_catalog_erp_item_group_snapshots', 'INSERT')
     OR NOT has_function_privilege('mp_catalog_operator', 'public.mp_catalog_operator(jsonb)', 'EXECUTE')
     OR NOT has_function_privilege('mp_catalog_worker', 'public.mp_catalog_worker(jsonb)', 'EXECUTE') THEN
    RAISE EXCEPTION 'Catalog role privileges wrong after 097';
  END IF;

  RAISE NOTICE '097 catalog local lifecycle regression passed';
END $$;

SET LOCAL ROLE mp_catalog_operator;
SELECT CASE WHEN (public.mp_catalog_operator('{"action":"item_groups"}'::jsonb) ? 'available') THEN '097 operator role item groups ok' END;
RESET ROLE;
SET LOCAL ROLE mp_catalog_worker;
SELECT CASE WHEN (public.mp_catalog_worker('{"action":"record_item_groups","actor":"role-test","item_groups":[{"name":"Products"}]}'::jsonb) ? 'snapshot_id')
  THEN '097 worker role record ok' END;
RESET ROLE;

ROLLBACK;
