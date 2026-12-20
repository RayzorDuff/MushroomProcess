-- Isolated PostgreSQL regression test for 099_catalog_automatic_processing.sql (#145, RootedOps #297).
-- Synthetic lawful gourmet fixtures only. Requires 074..099 and the 074 catalog roles.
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

CREATE FUNCTION pg_temp.ready(p_ec bigint) RETURNS jsonb LANGUAGE sql AS $$
  SELECT public.mp_catalog_operator(jsonb_build_object('action', 'readiness', 'ecommerce_id', p_ec));
$$;

CREATE FUNCTION pg_temp.step(p_ready jsonb, p_key text) RETURNS text LANGUAGE sql AS $$
  SELECT s->>'state' FROM jsonb_array_elements(p_ready->'workflow') s WHERE s->>'key' = p_key;
$$;

CREATE FUNCTION pg_temp.draft(p_key text, p_item bigint, p_strain bigint, p_name text) RETURNS bigint
LANGUAGE sql AS $$
  SELECT (public.mp_catalog_operator(jsonb_build_object('action', 'create_draft', 'operator', 'c4-op',
    'request_key', p_key, 'item_id', p_item, 'strain_id', p_strain, 'status', '', 'name', p_name,
    'provider', 'woocommerce', 'site_key', 'danks.store'))->>'ecommerce_id')::bigint;
$$;

CREATE FUNCTION pg_temp.request_creation(p_ec bigint, p_title text, p_vis text) RETURNS jsonb
LANGUAGE sql AS $$
  SELECT public.mp_catalog_operator(jsonb_build_object('action', 'request_creation', 'operator', 'c4-op',
    'ecommerce_id', p_ec, 'expected_revision', pg_temp.rev(p_ec),
    'product', jsonb_strip_nulls(jsonb_build_object('public_title', p_title, 'price', '15.00',
      'category', 'Products', 'catalog_visibility', p_vis))));
$$;

-- Claim the creation request of one mapping (other test data may be queued).
CREATE FUNCTION pg_temp.claim_for(p_ec bigint, p_mode text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb; skipped jsonb := '[]'; r jsonb;
BEGIN
  LOOP
    c := public.mp_catalog_worker(jsonb_build_object('action', 'claim_request', 'mode', p_mode,
      'provider', 'woocommerce', 'site_key', 'danks.store', 'actor', 'c4-worker', 'reconcile_spacing_seconds', 0));
    EXIT WHEN c = '{}'::jsonb OR (c->>'ecommerce_id')::bigint = p_ec;
    skipped := skipped || jsonb_build_array(c);
  END LOOP;
  FOR r IN SELECT * FROM jsonb_array_elements(skipped) LOOP
    UPDATE public.mp_catalog_requests SET status = CASE WHEN p_mode = 'pending' THEN 'pending' ELSE 'uncertain' END,
      claim_token = NULL WHERE request_id = (r->>'request_id')::uuid;
  END LOOP;
  IF c = '{}'::jsonb THEN RAISE EXCEPTION 'No % request for mapping %', p_mode, p_ec; END IF;
  RETURN c;
END;
$$;

CREATE FUNCTION pg_temp.complete_creation(p_claim jsonb, p_woo text, p_vis text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE ec bigint := (p_claim->>'ecommerce_id')::bigint;
BEGIN
  PERFORM public.mp_catalog_worker(jsonb_build_object('action', 'complete_request', 'request_id', p_claim->>'request_id',
    'claim_token', p_claim->>'claim_token', 'actor', 'c4-worker',
    'result', jsonb_build_object('verified', true, 'erp_item_code', p_claim->'payload'->>'erp_item_code',
      'erp_content_name', p_claim->'payload'->>'erp_item_code', 'erp_channel_mapping_name', 'CCM-C4-' || p_woo,
      'erp_public_title', p_claim->'payload'->>'public_title', 'erp_publication_status', 'Draft',
      'sku', p_claim->'payload'->>'sku', 'external_product_id', p_woo, 'woo_title', p_claim->'payload'->>'public_title',
      'woo_status', 'draft', 'source_key', p_claim->'payload'->>'source_key', 'editorial_drift_status', 'pending_projection')));
  PERFORM public.mp_catalog_visibility_worker(jsonb_build_object('action', 'record_readback', 'provider', 'woocommerce',
    'site_key', 'danks.store', 'actor', 'c4-worker', 'source', 'product_creation', 'results', jsonb_build_array(
      jsonb_build_object('ecommerce_id', ec, 'woo_product_id', p_woo, 'catalog_visibility', p_vis,
        'product_type', 'simple', 'status', 'draft', 'purchasable', true))));
END;
$$;

CREATE FUNCTION pg_temp.claim_publication(p_ec bigint, p_mode text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb;
BEGIN
  c := public.mp_catalog_worker(jsonb_build_object('action', 'claim_publication', 'mode', p_mode,
    'provider', 'woocommerce', 'site_key', 'danks.store', 'actor', 'c4-worker', 'reconcile_spacing_seconds', 0));
  IF c = '{}'::jsonb OR (c->>'ecommerce_id')::bigint <> p_ec THEN
    RAISE EXCEPTION 'Expected a % publication claim for %, got %', p_mode, p_ec, c;
  END IF;
  RETURN c;
END;
$$;

CREATE FUNCTION pg_temp.beat(p_component text, p_phase text, p_outcome text, p_error text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT public.mp_catalog_worker(jsonb_strip_nulls(jsonb_build_object('action', 'record_automation_run',
    'component', p_component, 'phase', p_phase, 'outcome', p_outcome, 'error', p_error, 'interval_seconds', 60,
    'correlation_id', 'n8n-exec-4711', 'actor', 'n8n/catalog-requests', 'provider', 'woocommerce',
    'site_key', 'danks.store', 'summary', CASE WHEN p_phase = 'finished' THEN '{"processed": 0}'::jsonb END)));
$$;

CREATE FUNCTION pg_temp.claim_visibility(p_ec bigint, p_mode text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c jsonb;
BEGIN
  c := public.mp_catalog_worker(jsonb_build_object('action', 'claim_visibility', 'mode', p_mode,
    'provider', 'woocommerce', 'site_key', 'danks.store', 'actor', 'c4-worker', 'reconcile_spacing_seconds', 0));
  IF c = '{}'::jsonb OR (c->>'ecommerce_id')::bigint <> p_ec THEN
    RAISE EXCEPTION 'Expected a % visibility claim for %, got %', p_mode, p_ec, c;
  END IF;
  RETURN c;
END;
$$;

DO $$
DECLARE
  loc bigint;
  item_fb bigint;
  s_a bigint; s_b bigint; s_c bigint;
  ec_a bigint; ec_b bigint; ec_x bigint;
  res jsonb;
  ready jsonb;
  claim jsonb;
  md jsonb;
  st jsonb;
  snap bigint;
  n integer;
  active_before bigint;
  req_vis uuid;
BEGIN
  INSERT INTO public.locations(name, active, type) VALUES ('C4 Test Cooler', true, 'Storage') RETURNING nocopk INTO loc;
  INSERT INTO public.items(item_id, name, category, active, default_unit_size)
    VALUES ('GOURMET-FB-C4', 'Gourmet Fruiting Block 5 lb', 'fruiting_block', true, '5 lb') RETURNING nocopk INTO item_fb;
  INSERT INTO public.strains(strain_id, species_strain, active) VALUES ('STR-BO-C4', 'Blue Oyster (synthetic)', true) RETURNING nocopk INTO s_a;
  INSERT INTO public.strains(strain_id, species_strain, active) VALUES ('STR-PI-C4', 'Pioppino (synthetic)', true) RETURNING nocopk INTO s_b;
  INSERT INTO public.strains(strain_id, species_strain, active) VALUES ('STR-SH-C4', 'Shiitake (synthetic)', true) RETURNING nocopk INTO s_c;
  INSERT INTO public.products(product_id, item_id, strain_id, storage_location_id, use_by, net_weight_oz) VALUES
    ('C4-PROD-BO', item_fb, s_a, loc, CURRENT_DATE + 20, 80),
    ('C4-PROD-PI', item_fb, s_b, loc, CURRENT_DATE + 20, 80),
    ('C4-PROD-SH', item_fb, s_c, loc, CURRENT_DATE + 20, 80);
  SELECT count(*) INTO active_before FROM public.mp_catalog_mappings WHERE lifecycle_state = 'active';

  -- 1. Item Groups missing for a channel: operator text names the page action, never a server command.
  ec_x := (public.mp_catalog_operator(jsonb_build_object('action', 'create_draft', 'operator', 'c4-op',
    'request_key', 'draft-c4-shiitake', 'item_id', item_fb, 'strain_id', s_c, 'status', '', 'name', 'Fruiting Block — Shiitake',
    'provider', 'woocommerce', 'site_key', 'c4.example'))->>'ecommerce_id')::bigint;
  res := public.mp_catalog_operator(jsonb_build_object('action', 'item_groups', 'ecommerce_id', ec_x));
  IF (res->>'available')::boolean OR res->>'message' NOT LIKE 'ERPNext Item Groups have not been loaded yet. Choose Refresh Item Groups%'
     OR res->'refresh'->'automation'->>'state' <> 'not_running' THEN
    RAISE EXCEPTION 'Missing Item Groups message wrong: %', res;
  END IF;
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'request_creation', 'operator', 'c4-op',
    'ecommerce_id', ec_x, 'expected_revision', pg_temp.rev(ec_x),
    'product', jsonb_build_object('public_title', 'Shiitake', 'price', '15', 'category', 'Products')),
    'ERPNext Item Groups have not been loaded yet; choose Refresh Item Groups%');

  -- 2. Operator-requested refresh: idempotent, claimed once, failure recorded, then completed.
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'request_item_group_refresh', 'ecommerce_id', ec_x),
    'operator is required');
  res := public.mp_catalog_operator(jsonb_build_object('action', 'request_item_group_refresh', 'operator', 'c4-op', 'ecommerce_id', ec_x));
  IF (res->>'duplicate')::boolean OR res->>'status' <> 'pending' THEN RAISE EXCEPTION 'Refresh not queued: %', res; END IF;
  IF NOT (public.mp_catalog_operator(jsonb_build_object('action', 'request_item_group_refresh', 'operator', 'c4-op',
          'ecommerce_id', ec_x))->>'duplicate')::boolean THEN
    RAISE EXCEPTION 'Second refresh request must be a duplicate';
  END IF;
  md := public.mp_catalog_worker('{"action":"claim_metadata_refresh","site_key":"c4.example","actor":"n8n/catalog-metadata"}');
  IF NOT (md->>'due')::boolean OR md->>'trigger' <> 'operator' OR (md->>'request_id')::uuid <> (res->>'request_id')::uuid THEN
    RAISE EXCEPTION 'Operator refresh not claimed: %', md;
  END IF;
  IF (public.mp_catalog_worker('{"action":"claim_metadata_refresh","site_key":"c4.example"}')->>'due')::boolean THEN
    RAISE EXCEPTION 'A claimed refresh must not be claimed twice';
  END IF;
  PERFORM pg_temp.expect_worker_error(jsonb_build_object('action', 'fail_metadata_refresh', 'request_id', md->>'request_id',
    'claim_token', gen_random_uuid(), 'error', 'x'), 'Item Group refresh % is not claimed by this run');
  PERFORM public.mp_catalog_worker(jsonb_build_object('action', 'fail_metadata_refresh', 'request_id', md->>'request_id',
    'claim_token', md->>'claim_token', 'error', 'ERPNext returned HTTP 403'));
  st := public.mp_catalog_operator(jsonb_build_object('action', 'metadata_status', 'ecommerce_id', ec_x));
  IF st->'last_failure'->>'error' <> 'ERPNext returned HTTP 403' OR st->'request'->'progress'->>'state' <> 'failed' THEN
    RAISE EXCEPTION 'Refresh failure not surfaced: %', st;
  END IF;
  -- The failed refresh backs off the schedule, but an operator can request again at once.
  IF (public.mp_catalog_worker('{"action":"claim_metadata_refresh","site_key":"c4.example"}')->>'backoff')::boolean IS NOT TRUE THEN
    RAISE EXCEPTION 'Scheduled refresh must back off after a failure';
  END IF;
  PERFORM public.mp_catalog_operator(jsonb_build_object('action', 'request_item_group_refresh', 'operator', 'c4-op', 'ecommerce_id', ec_x));
  md := public.mp_catalog_worker('{"action":"claim_metadata_refresh","site_key":"c4.example"}');
  PERFORM pg_temp.expect_worker_error(jsonb_build_object('action', 'complete_metadata_refresh', 'request_id', md->>'request_id',
    'claim_token', md->>'claim_token', 'snapshot_id', 0), 'Record the Item Group snapshot for this refresh first');
  snap := (public.mp_catalog_worker('{"action":"record_item_groups","site_key":"c4.example","actor":"n8n/catalog-metadata","item_groups":[{"name":"Products"},{"name":"Fruiting Blocks"}]}')->>'snapshot_id')::bigint;
  res := public.mp_catalog_worker(jsonb_build_object('action', 'complete_metadata_refresh', 'request_id', md->>'request_id',
    'claim_token', md->>'claim_token', 'snapshot_id', snap));
  st := public.mp_catalog_operator(jsonb_build_object('action', 'metadata_status', 'ecommerce_id', ec_x));
  IF res->>'status' <> 'completed' OR (res->>'group_count')::int <> 2 OR NOT (st->>'available')::boolean
     OR st->'last_failure' <> 'null'::jsonb AND st->'last_failure' IS NOT NULL OR st->'request'->>'status' <> 'completed'
     OR st->>'message' IS NOT NULL THEN
    RAISE EXCEPTION 'Completed refresh not surfaced: % %', res, st;
  END IF;
  IF (public.mp_catalog_worker('{"action":"claim_metadata_refresh","site_key":"c4.example","max_age_hours":12}')->>'due')::boolean THEN
    RAISE EXCEPTION 'A fresh snapshot is not due';
  END IF;

  -- 3. Scheduled initial load, and recovery of an interrupted (read-only) refresh.
  md := public.mp_catalog_worker('{"action":"claim_metadata_refresh","site_key":"c4.sched","actor":"n8n/catalog-metadata"}');
  IF NOT (md->>'due')::boolean OR md->>'trigger' <> 'schedule' OR (md->>'attempt')::int <> 1
     OR (SELECT reason FROM public.mp_catalog_metadata_requests WHERE request_id = (md->>'request_id')::uuid) <> 'Initial Item Group load' THEN
    RAISE EXCEPTION 'Initial scheduled load not claimed: %', md;
  END IF;
  UPDATE public.mp_catalog_metadata_requests SET claimed_at = now() - interval '1 hour' WHERE request_id = (md->>'request_id')::uuid;
  claim := public.mp_catalog_worker('{"action":"claim_metadata_refresh","site_key":"c4.sched","stale_minutes":15}');
  IF (claim->>'request_id')::uuid <> (md->>'request_id')::uuid OR (claim->>'attempt')::int <> 2 THEN
    RAISE EXCEPTION 'Interrupted refresh not re-run: %', claim;
  END IF;

  -- 4. Automation status: not running, active, failing and stopped.
  ec_a := pg_temp.draft('draft-c4-blue', item_fb, s_a, 'Fruiting Block — Blue Oyster');
  PERFORM public.mp_catalog_worker('{"action":"record_item_groups","actor":"c4-worker","item_groups":[{"name":"Products"}]}'::jsonb);
  res := pg_temp.request_creation(ec_a, 'Blue Oyster Fruiting Block', NULL);
  ready := pg_temp.ready(ec_a);
  IF ready->'automation'->'requests'->>'state' <> 'not_running'
     OR ready->'requests'->'creation'->'progress'->>'state' <> 'integration_unavailable'
     OR NOT (ready->'requests'->'creation'->'progress'->>'outstanding')::boolean
     OR ready->'outstanding_requests' <> '["creation"]'::jsonb
     OR ready->'requests' ? 'link'
     OR ready->>'next_action' NOT LIKE 'Queued, but automatic processing is not running%'
     OR ready::text ILIKE '%catalog request worker%' OR ready::text ILIKE '%stock worker%' THEN
    RAISE EXCEPTION 'Queued request without automation reported wrongly: %', ready;
  END IF;
  PERFORM pg_temp.expect_worker_error('{"action":"record_automation_run","component":"catalog_requests","phase":"finished","outcome":"ok","site_key":"c4.none"}',
    'Record the start of the run first');
  PERFORM pg_temp.expect_worker_error('{"action":"record_automation_run","component":"shell","phase":"started"}',
    'component must be catalog_requests or catalog_metadata');
  PERFORM pg_temp.beat('catalog_requests', 'started', NULL, NULL);
  ready := pg_temp.ready(ec_a);
  IF ready->'automation'->'requests'->>'state' <> 'active'
     OR ready->'automation'->'requests'->>'last_correlation_id' <> 'n8n-exec-4711'
     OR ready->'requests'->'creation'->'progress'->>'state' NOT IN ('queued', 'submitted') THEN
    RAISE EXCEPTION 'Active automation not reported: %', ready->'automation';
  END IF;
  PERFORM pg_temp.beat('catalog_requests', 'finished', 'error', 'MushroomProcess connection refused');
  IF pg_temp.ready(ec_a)->'automation'->'requests'->>'state' <> 'failing'
     OR pg_temp.ready(ec_a)->'automation'->'requests'->>'label' NOT LIKE '%last run failed: MushroomProcess connection refused (n8n execution n8n-exec-4711)%' THEN
    RAISE EXCEPTION 'Failing automation not reported: %', pg_temp.ready(ec_a)->'automation';
  END IF;
  PERFORM pg_temp.beat('catalog_requests', 'started', NULL, NULL);
  PERFORM pg_temp.beat('catalog_requests', 'finished', 'ok', NULL);
  IF pg_temp.ready(ec_a)->'automation'->'requests'->>'state' <> 'active' THEN
    RAISE EXCEPTION 'A successful run must clear the failing state';
  END IF;
  UPDATE public.mp_catalog_automation_status SET last_started_at = now() - interval '1 hour'
  WHERE component = 'catalog_requests' AND site_key = 'danks.store';
  IF pg_temp.ready(ec_a)->'automation'->'requests'->>'state' <> 'not_running'
     OR pg_temp.ready(ec_a)->'automation'->'requests'->>'label' NOT LIKE '%has not run since%disabled in this environment or unavailable%' THEN
    RAISE EXCEPTION 'Stopped automation not reported: %', pg_temp.ready(ec_a)->'automation';
  END IF;
  PERFORM pg_temp.beat('catalog_requests', 'started', NULL, NULL);

  -- 5. Request progress through processing, interruption, uncertainty, review and completion.
  claim := pg_temp.claim_for(ec_a, 'pending');
  ready := pg_temp.ready(ec_a);
  IF ready->'requests'->'creation'->'progress'->>'state' <> 'processing' OR ready->>'next_action' <> 'Processing now.' THEN
    RAISE EXCEPTION 'Processing not reported: %', ready->'requests'->'creation';
  END IF;
  UPDATE public.mp_catalog_requests SET claimed_at = now() - interval '1 hour' WHERE request_id = (claim->>'request_id')::uuid;
  IF pg_temp.ready(ec_a)->'requests'->'creation'->'progress'->>'state' <> 'retry_scheduled' THEN
    RAISE EXCEPTION 'Interrupted processing not reported';
  END IF;
  PERFORM public.mp_catalog_worker('{"action":"recover_stale","stale_minutes":15,"actor":"c4-worker"}');
  ready := pg_temp.ready(ec_a);
  IF ready->'requests'->'creation'->>'status' <> 'uncertain'
     OR ready->'requests'->'creation'->'progress'->>'state' <> 'retry_scheduled'
     OR ready->>'next_action' NOT LIKE 'The outcome is uncertain; automatic reconciliation by readback is scheduled (attempt 1 of 5)%' THEN
    RAISE EXCEPTION 'Uncertain request progress wrong: %', ready->'requests'->'creation';
  END IF;
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'cancel_request', 'operator', 'c4-op',
    'request_id', ready->'requests'->'creation'->>'request_id', 'reason', 'Checked', 'confirm_remote_reviewed', true),
    'Automatic reconciliation is still in progress for this request (attempt 0 of 5); wait for it to finish or stop before cancelling');
  FOR n IN 1..5 LOOP
    claim := pg_temp.claim_for(ec_a, 'reconcile');
    PERFORM public.mp_catalog_worker(jsonb_build_object('action', 'mark_uncertain', 'request_id', claim->>'request_id',
      'claim_token', claim->>'claim_token', 'actor', 'c4-worker', 'error', 'Woo timeout'));
  END LOOP;
  ready := pg_temp.ready(ec_a);
  IF ready->'requests'->'creation'->'progress'->>'state' <> 'needs_review'
     OR (ready->'requests'->'creation'->'progress'->>'outstanding')::boolean
     OR NOT (ready->'requests'->'creation'->>'needs_review')::boolean
     OR ready->>'next_action' NOT LIKE 'Automatic reconciliation stopped after 5 attempts%' THEN
    RAISE EXCEPTION 'Stopped reconciliation not reported: %', ready->'requests'->'creation';
  END IF;

  -- 6. A second mapping completes creation; then visibility apply, interruption and bounded reconciliation.
  ec_b := pg_temp.draft('draft-c4-pioppino', item_fb, s_b, 'Fruiting Block — Pioppino');
  PERFORM pg_temp.request_creation(ec_b, 'Pioppino Fruiting Block', 'hidden');
  claim := pg_temp.claim_for(ec_b, 'pending');
  PERFORM pg_temp.complete_creation(claim, '7301', 'hidden');
  ready := pg_temp.ready(ec_b);
  IF ready->'requests'->'creation'->'progress'->>'state' <> 'completed'
     OR ready->'outstanding_requests' <> '[]'::jsonb THEN
    RAISE EXCEPTION 'Completed creation progress wrong: %', ready->'requests';
  END IF;
  PERFORM public.mp_catalog_visibility(jsonb_build_object('action', 'set', 'operator', 'c4-op', 'reason', 'Show in shop',
    'ecommerce_id', ec_b, 'expected_visibility_revision', 1, 'visibility', 'visible'));
  res := public.mp_catalog_visibility(jsonb_build_object('action', 'request_apply', 'ecommerce_id', ec_b,
    'operator', 'c4-op', 'reason', 'Apply visible', 'expected_visibility_revision', 2, 'confirmed_remote_change', true));
  req_vis := (res->>'request_id')::uuid;
  IF pg_temp.ready(ec_b)->'requests'->'visibility'->'progress'->>'state' NOT IN ('queued', 'submitted') THEN
    RAISE EXCEPTION 'Visibility request progress missing: %', pg_temp.ready(ec_b)->'requests';
  END IF;
  claim := pg_temp.claim_visibility(ec_b, 'pending');
  IF (claim->>'request_id')::uuid <> req_vis THEN RAISE EXCEPTION 'Wrong visibility claim'; END IF;
  -- Interrupted while applying: recovered to uncertain, never re-claimed as pending.
  UPDATE public.mp_catalog_visibility_requests SET claimed_at = now() - interval '1 hour' WHERE request_id = req_vis;
  res := public.mp_catalog_worker('{"action":"recover_visibility","stale_minutes":15,"actor":"c4-worker"}');
  IF (res->>'recovered')::int <> 1
     OR public.mp_catalog_worker('{"action":"claim_visibility","mode":"pending"}') <> '{}'::jsonb THEN
    RAISE EXCEPTION 'Interrupted visibility change not recovered: %', res;
  END IF;
  -- Five reconcile attempts, then it stops and needs review.
  FOR n IN 1..5 LOOP
    claim := pg_temp.claim_visibility(ec_b, 'reconcile');
    IF NOT (claim->>'reconcile_only')::boolean OR (claim->>'reconcile_attempts')::int <> n THEN
      RAISE EXCEPTION 'Reconcile claim wrong: %', claim;
    END IF;
    PERFORM public.mp_catalog_visibility_worker(jsonb_build_object('action', 'uncertain', 'request_id', claim->>'request_id',
      'claim_token', claim->>'claim_token', 'actor', 'c4-worker', 'error', 'Woo readback timed out'));
    -- By default a request just reconciled is not claimed again by the same run (one attempt per run).
    IF n = 1 AND (public.mp_catalog_worker('{"action":"claim_visibility","mode":"reconcile"}') <> '{}'::jsonb
                  OR public.mp_catalog_worker('{"action":"claim_request","mode":"reconcile","request_kind":"link_existing","site_key":"c4.none"}') <> '{}'::jsonb
                  OR public.mp_catalog_worker('{"action":"claim_publication","mode":"reconcile","site_key":"c4.none"}') <> '{}'::jsonb) THEN
      RAISE EXCEPTION 'A request was reconciled twice within one run';
    END IF;
  END LOOP;
  IF public.mp_catalog_worker('{"action":"claim_visibility","mode":"reconcile","reconcile_spacing_seconds":0}') <> '{}'::jsonb THEN
    RAISE EXCEPTION 'Visibility reconciliation must stop after five attempts';
  END IF;
  ready := pg_temp.ready(ec_b);
  IF ready->'requests'->'visibility'->'progress'->>'state' <> 'needs_review'
     OR (ready->'requests'->'visibility'->>'reconcile_attempts')::int <> 5 THEN
    RAISE EXCEPTION 'Stopped visibility reconciliation not surfaced: %', ready->'requests'->'visibility';
  END IF;
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'cancel_visibility_request', 'operator', 'c4-op',
    'ecommerce_id', ec_b, 'reason', 'Checked Woo admin'), 'Only a visibility change that has not been claimed can be cancelled%');
  PERFORM pg_temp.expect_operator_error(jsonb_build_object('action', 'cancel_visibility_request', 'operator', 'c4-op',
    'ecommerce_id', ec_b, 'reason', 'x', 'confirm_remote_reviewed', true), 'Give a reason for cancelling%');
  res := public.mp_catalog_operator(jsonb_build_object('action', 'cancel_visibility_request', 'operator', 'c4-op',
    'ecommerce_id', ec_b, 'reason', 'Checked Woo admin', 'confirm_remote_reviewed', true));
  IF res->>'status' <> 'cancelled'
     OR pg_temp.ready(ec_b)->'requests'->'visibility'->'progress'->>'state' <> 'cancelled'
     OR NOT EXISTS (SELECT 1 FROM public.mp_catalog_mapping_revisions WHERE ecommerce_id = ec_b
                    AND action = 'catalog_visibility_request_cancelled' AND actor = 'c4-op') THEN
    RAISE EXCEPTION 'Reviewed visibility cancel failed: %', res;
  END IF;
  -- A new change is accepted after the cancel; a lost response is reconciled to completion.
  res := public.mp_catalog_visibility(jsonb_build_object('action', 'request_apply', 'ecommerce_id', ec_b,
    'operator', 'c4-op', 'reason', 'Apply visible again', 'expected_visibility_revision', 2, 'confirmed_remote_change', true));
  IF (res->>'duplicate')::boolean THEN RAISE EXCEPTION 'A new visibility change after cancel was refused: %', res; END IF;
  claim := pg_temp.claim_visibility(ec_b, 'pending');
  PERFORM public.mp_catalog_visibility_worker(jsonb_build_object('action', 'uncertain', 'request_id', claim->>'request_id',
    'claim_token', claim->>'claim_token', 'actor', 'c4-worker', 'error', 'Woo response lost'));
  IF pg_temp.ready(ec_b)->'requests'->'visibility'->'progress'->>'state' <> 'retry_scheduled' THEN
    RAISE EXCEPTION 'Uncertain visibility not scheduled for reconciliation';
  END IF;
  claim := pg_temp.claim_visibility(ec_b, 'reconcile');
  res := public.mp_catalog_visibility_worker(jsonb_build_object('action', 'complete', 'request_id', claim->>'request_id',
    'claim_token', claim->>'claim_token', 'actor', 'c4-worker', 'readback', jsonb_build_object('ecommerce_id', ec_b,
      'woo_product_id', '7301', 'catalog_visibility', 'visible', 'product_type', 'simple', 'status', 'draft', 'purchasable', true)));
  -- (Requests created in this one test transaction share created_at, so check the row itself.)
  IF res->>'status' <> 'completed'
     OR (SELECT status FROM public.mp_catalog_visibility_requests WHERE request_id = (claim->>'request_id')::uuid) <> 'completed'
     OR public.mp_catalog_request_progress(jsonb_build_object('status', 'completed'), NULL)->>'state' <> 'completed' THEN
    RAISE EXCEPTION 'Reconciled visibility change not completed: %', res;
  END IF;
  -- A pending (unclaimed) change can be cancelled without remote review.
  PERFORM public.mp_catalog_visibility(jsonb_build_object('action', 'set', 'operator', 'c4-op', 'reason', 'Hide again',
    'ecommerce_id', ec_b, 'expected_visibility_revision', 2, 'visibility', 'hidden'));
  PERFORM public.mp_catalog_visibility(jsonb_build_object('action', 'request_apply', 'ecommerce_id', ec_b,
    'operator', 'c4-op', 'reason', 'Apply hidden', 'expected_visibility_revision', 3, 'confirmed_remote_change', true));
  IF public.mp_catalog_operator(jsonb_build_object('action', 'cancel_visibility_request', 'operator', 'c4-op',
       'ecommerce_id', ec_b, 'reason', 'Changed my mind'))->>'status' <> 'cancelled' THEN
    RAISE EXCEPTION 'Pending visibility change not cancellable';
  END IF;

  -- 7. Automation never changes the active cohort; restricted roles reach only the wrappers.
  IF (SELECT count(*) FROM public.mp_catalog_mappings WHERE lifecycle_state = 'active') <> active_before THEN
    RAISE EXCEPTION 'Active mapping cohort changed';
  END IF;
  IF has_table_privilege('mp_catalog_operator', 'public.mp_catalog_automation_status', 'SELECT')
     OR has_table_privilege('mp_catalog_worker', 'public.mp_catalog_automation_status', 'SELECT')
     OR has_table_privilege('mp_catalog_worker', 'public.mp_catalog_metadata_requests', 'SELECT')
     OR has_function_privilege('mp_catalog_operator', 'public.mp_catalog_operator_098(jsonb)', 'EXECUTE')
     OR has_function_privilege('mp_catalog_worker', 'public.mp_catalog_worker_098(jsonb)', 'EXECUTE')
     OR has_function_privilege('mp_catalog_operator', 'public.mp_catalog_readiness_099(bigint)', 'EXECUTE')
     OR has_function_privilege('mp_catalog_worker', 'public.mp_catalog_automation_state(text,text,text)', 'EXECUTE')
     OR NOT has_function_privilege('mp_catalog_operator', 'public.mp_catalog_operator(jsonb)', 'EXECUTE')
     OR NOT has_function_privilege('mp_catalog_worker', 'public.mp_catalog_worker(jsonb)', 'EXECUTE') THEN
    RAISE EXCEPTION '099 privileges wrong';
  END IF;
  RAISE NOTICE '099 catalog automatic processing regression passed';
END;
$$;

-- The operator role cannot record automation runs or claim work.
SET LOCAL ROLE mp_catalog_operator;
DO $$
BEGIN
  PERFORM public.mp_catalog_operator('{"action":"record_automation_run","component":"catalog_requests","phase":"started"}');
  RAISE EXCEPTION 'operator recorded an automation run';
EXCEPTION WHEN OTHERS THEN
  IF SQLERRM LIKE 'operator recorded%' THEN RAISE; END IF;
END $$;
RESET ROLE;
SET LOCAL ROLE mp_catalog_worker;
SELECT public.mp_catalog_worker('{"action":"claim_visibility","mode":"reconcile","provider":"woocommerce","site_key":"none.example"}'::jsonb) = '{}'::jsonb
       AS worker_role_claim_ok;
RESET ROLE;

ROLLBACK;
