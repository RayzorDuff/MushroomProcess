-- #145: local-only draft lifecycle, ERPNext Item Group choices and request feedback.
--
-- Additive and forward-only. Keeps the public mp_catalog_operator(jsonb) and
-- mp_catalog_worker(jsonb) signatures and their role grants; the 096 wrappers are
-- renamed to *_096 and are reachable only through the new wrappers (as 096 did
-- for 074). Everything not listed here keeps its 096 behavior.
--
-- Defect: 074's disable always set disable_pending and queued a disable_remote
-- request, even for a draft that never named a WooCommerce product. Only a stock
-- readback of zero Woo stock clears disable_pending, and a mapping without a Woo
-- product can never be read back, so the flag stayed set forever and the
-- legacy_24 rollback guard (correctly) refused to run.
--
-- Adds:
--   * mp_catalog_local_only_evidence(): proves a mapping never reached a remote
--     system (no remote product, no claimed or unresolved creation/link request,
--     never active, no stock or sync evidence, no orders or reservations, no
--     remote visibility, no claimed or confirmed shutdown).
--   * disable of a provably local-only mapping is local: no remote shutdown
--     obligation is created. Any other mapping keeps the 074 fail-closed path.
--   * reconcile_local_disable: an audited, previewable, revision-guarded
--     correction that clears a stale shutdown obligation of a provably local-only
--     mapping and cancels its never-claimable disable_remote request.
--   * abandon_draft also accepts a disabled, provably local-only mapping.
--   * The catalog request worker no longer claims disable_remote (or other
--     non-creation) requests unless it asks for that kind explicitly; such
--     requests are completed by the stock readback, never by the catalog worker.
--   * ERPNext Item Group snapshots recorded by the catalog worker (read-only ERP
--     query; no ERP credentials in Appsmith), an item_groups operator action with
--     stale state and a suggestion, and server validation that a new product's
--     Item Group is one of the latest recorded leaf groups.
--   * Readiness reports the local-only evidence, the stale-shutdown stage, the
--     latest shutdown request and request claim/attempt details.
BEGIN;

DO $$
BEGIN
  IF to_regprocedure('public.mp_catalog_operator_074(jsonb)') IS NULL
     OR to_regprocedure('public.mp_catalog_readiness(bigint)') IS NULL
     OR to_regclass('public.mp_catalog_draft_requests') IS NULL
     OR to_regclass('public.mp_catalog_visibility_requests') IS NULL THEN
    RAISE EXCEPTION '097 requires migrations 094 and 096';
  END IF;
  IF to_regprocedure('public.mp_catalog_operator_096(jsonb)') IS NOT NULL THEN
    RAISE EXCEPTION '097 is already applied';
  END IF;
END $$;

-- ERPNext leaf Item Groups as last read by the catalog worker. Append-only.
CREATE TABLE public.mp_catalog_erp_item_group_snapshots (
  snapshot_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  provider text NOT NULL CHECK (provider ~ '^[a-z0-9_]+$'),
  site_key text NOT NULL CHECK (btrim(site_key) <> ''),
  item_groups jsonb NOT NULL
    CHECK (jsonb_typeof(item_groups) = 'array' AND jsonb_array_length(item_groups) BETWEEN 1 AND 500),
  observed_at timestamptz NOT NULL DEFAULT now(),
  observed_by text NOT NULL CHECK (btrim(observed_by) <> '')
);
CREATE INDEX ix_mp_catalog_erp_item_group_snapshots_latest
  ON public.mp_catalog_erp_item_group_snapshots (provider, site_key, observed_at DESC, snapshot_id DESC);
COMMENT ON TABLE public.mp_catalog_erp_item_group_snapshots IS
  'Leaf ERPNext Item Groups read by the catalog worker (read-only ERP query); append-only.';
CREATE TRIGGER trg_mp_catalog_erp_item_group_snapshots_immutable
  BEFORE UPDATE OR DELETE ON public.mp_catalog_erp_item_group_snapshots
  FOR EACH ROW EXECUTE FUNCTION public.mp_catalog_revisions_immutable();

-- Hours after which the recorded Item Groups are shown as stale.
CREATE FUNCTION public.mp_catalog_item_group_stale_hours() RETURNS integer
LANGUAGE sql IMMUTABLE AS $$ SELECT 24 $$;

CREATE FUNCTION public.mp_catalog_item_groups(p_provider text, p_site text, p_ec bigint)
RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp SET jit = off AS $$
DECLARE
  snap public.mp_catalog_erp_item_group_snapshots%ROWTYPE;
  names text[];
  it_id bigint;
  suggestion text;
  suggestion_source text;
  age numeric;
BEGIN
  SELECT * INTO snap FROM public.mp_catalog_erp_item_group_snapshots
  WHERE provider = lower(p_provider) AND site_key = p_site
  ORDER BY observed_at DESC, snapshot_id DESC LIMIT 1;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('available', false, 'groups', '[]'::jsonb, 'stale', true,
      'message', 'ERPNext Item Groups have not been loaded. Run the catalog request worker with --refresh-item-groups.');
  END IF;
  SELECT array_agg(g->>'name' ORDER BY g->>'name') INTO names FROM jsonb_array_elements(snap.item_groups) g;
  age := extract(epoch FROM (now() - snap.observed_at)) / 3600.0;

  -- Suggest the group used for this mapping before, else for the same inventory
  -- item, else the group used most often on this channel.
  IF p_ec IS NOT NULL THEN
    SELECT q.payload->>'category' INTO suggestion FROM public.mp_catalog_requests q
    WHERE q.ecommerce_id = p_ec AND q.request_kind = 'create_new_product' AND q.payload ? 'category'
    ORDER BY q.created_at DESC LIMIT 1;
    IF suggestion = ANY (names) THEN
      suggestion_source := 'this mapping';
    ELSE
      suggestion := NULL;
      SELECT item_id INTO it_id FROM public.ecommerce WHERE nocopk = p_ec;
      SELECT q.payload->>'category' INTO suggestion FROM public.mp_catalog_requests q
      JOIN public.ecommerce e ON e.nocopk = q.ecommerce_id
      WHERE e.item_id = it_id AND q.request_kind = 'create_new_product'
        AND q.payload->>'category' = ANY (names)
      ORDER BY (q.status = 'completed') DESC, q.created_at DESC LIMIT 1;
      IF suggestion IS NOT NULL THEN suggestion_source := 'products of the same inventory item'; END IF;
    END IF;
  END IF;
  IF suggestion IS NULL THEN
    SELECT q.payload->>'category' INTO suggestion FROM public.mp_catalog_requests q
    WHERE q.request_kind = 'create_new_product' AND q.provider = lower(p_provider) AND q.site_key = p_site
      AND q.payload->>'category' = ANY (names)
    GROUP BY 1 ORDER BY count(*) DESC, 1 LIMIT 1;
    IF suggestion IS NOT NULL THEN suggestion_source := 'most used on this channel'; END IF;
  END IF;

  RETURN jsonb_build_object(
    'available', true,
    'snapshot_id', snap.snapshot_id,
    'observed_at', snap.observed_at,
    'observed_by', snap.observed_by,
    'age_hours', round(age, 1),
    'stale', age > public.mp_catalog_item_group_stale_hours(),
    'stale_after_hours', public.mp_catalog_item_group_stale_hours(),
    'groups', snap.item_groups,
    'suggested', suggestion,
    'suggestion_source', suggestion_source);
END;
$$;

-- Evidence that a mapping never reached ERPNext or WooCommerce and has no
-- remote shutdown obligation. Every check must pass for local-only handling.
CREATE FUNCTION public.mp_catalog_local_only_evidence(p_ec bigint) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp SET jit = off AS $$
DECLARE
  e public.ecommerce%ROWTYPE;
  m public.mp_catalog_mappings%ROWTYPE;
  checks jsonb := '[]'::jsonb;
  ids text;
  pending_ids jsonb;
BEGIN
  SELECT * INTO e FROM public.ecommerce WHERE nocopk = p_ec;
  IF NOT FOUND THEN RAISE EXCEPTION 'Mapping % not found', p_ec; END IF;
  SELECT * INTO m FROM public.mp_catalog_mappings WHERE ecommerce_id = p_ec;

  checks := checks || jsonb_build_object('code', 'managed_mapping', 'ok', m.ecommerce_id IS NOT NULL,
    'detail', CASE WHEN m.ecommerce_id IS NULL THEN 'Not managed by Inventory & Commerce Mapping.'
                   ELSE 'Managed mapping.' END);

  checks := checks || jsonb_build_object('code', 'no_remote_product',
    'ok', nullif(btrim(coalesce(e.external_product_id, '')), '') IS NULL
          AND nullif(btrim(coalesce(e.external_variation_id, '')), '') IS NULL
          AND nullif(btrim(coalesce(e.public_url, '')), '') IS NULL,
    'detail', CASE WHEN nullif(btrim(coalesce(e.external_product_id, '')), '') IS NOT NULL
                     OR nullif(btrim(coalesce(e.external_variation_id, '')), '') IS NOT NULL
                   THEN format('Names WooCommerce product %s / variation %s.',
                               coalesce(e.external_product_id, '-'), coalesce(e.external_variation_id, '-'))
                   WHEN nullif(btrim(coalesce(e.public_url, '')), '') IS NOT NULL THEN 'Has a public product URL.'
                   ELSE 'No WooCommerce product, variation or public URL.' END);

  SELECT string_agg(q.request_kind || ' ' || q.request_id::text || ' (' || q.status || ')', '; ' ORDER BY q.created_at)
    INTO ids
  FROM public.mp_catalog_requests q
  WHERE q.ecommerce_id = p_ec AND q.request_kind IN ('create_new_product', 'link_existing', 'verify_readback', 'editorial_check')
    AND (q.status IN ('pending', 'claimed', 'uncertain', 'completed') OR q.claimed_at IS NOT NULL);
  checks := checks || jsonb_build_object('code', 'no_remote_request', 'ok', ids IS NULL,
    'detail', coalesce('Remote work was requested or attempted: ' || ids || '.',
                       'No creation, link, readback or editorial request was ever claimed or left open.'));

  checks := checks || jsonb_build_object('code', 'never_active',
    'ok', NOT EXISTS (
      SELECT 1 FROM public.mp_catalog_mapping_revisions r
      WHERE r.ecommerce_id = p_ec
        AND (r.action IN ('activate', 'reenable', 'resume_sync', 'pause_sync', 'bootstrap_cohort', 'disable_confirmed')
             OR r.after_state->>'lifecycle_state' = 'active' OR r.before_state->>'lifecycle_state' = 'active'))
      AND coalesce(m.lifecycle_state, '') <> 'active',
    'detail', 'Activation, sync and cohort history of this mapping.');

  checks := checks || jsonb_build_object('code', 'no_sync_evidence',
    'ok', m.last_synced_at IS NULL AND m.last_verified_stock IS NULL AND m.last_readback_revision IS NULL
          AND nullif(btrim(coalesce(m.woo_status, '')), '') IS NULL AND m.last_sync_error IS NULL,
    'detail', CASE WHEN m.last_synced_at IS NOT NULL OR m.last_verified_stock IS NOT NULL
                     OR m.last_readback_revision IS NOT NULL OR nullif(btrim(coalesce(m.woo_status, '')), '') IS NOT NULL
                     OR m.last_sync_error IS NOT NULL
                   THEN 'Stock publication or readback evidence is recorded.'
                   ELSE 'No stock publication, readback or sync error is recorded.' END);

  checks := checks || jsonb_build_object('code', 'no_orders',
    'ok', NOT public.mp_catalog_has_order_history(p_ec) AND public.mp_catalog_open_order_count(p_ec) = 0,
    'detail', 'Orders, order lines and reservations referencing this mapping.');

  checks := checks || jsonb_build_object('code', 'no_remote_visibility',
    'ok', NOT EXISTS (SELECT 1 FROM public.mp_catalog_visibility v
                      WHERE v.ecommerce_id = p_ec
                        AND (v.remote_product_id IS NOT NULL OR v.remote_visibility IS NOT NULL))
          AND NOT EXISTS (SELECT 1 FROM public.mp_catalog_visibility_requests vr WHERE vr.ecommerce_id = p_ec),
    'detail', 'Storefront visibility readback and visibility requests.');

  checks := checks || jsonb_build_object('code', 'no_remote_shutdown',
    'ok', NOT EXISTS (SELECT 1 FROM public.mp_catalog_requests q
                      WHERE q.ecommerce_id = p_ec AND q.request_kind = 'disable_remote'
                        AND (q.status IN ('claimed', 'completed', 'uncertain') OR q.claimed_at IS NOT NULL)),
    'detail', 'No remote shutdown was claimed, attempted or confirmed.');

  SELECT coalesce(jsonb_agg(q.request_id ORDER BY q.created_at), '[]'::jsonb) INTO pending_ids
  FROM public.mp_catalog_requests q
  WHERE q.ecommerce_id = p_ec AND q.request_kind = 'disable_remote' AND q.status = 'pending' AND q.claimed_at IS NULL;

  RETURN jsonb_build_object(
    'ecommerce_id', p_ec,
    'local_only', NOT EXISTS (SELECT 1 FROM jsonb_array_elements(checks) c WHERE NOT (c->>'ok')::boolean),
    'checks', checks,
    'failed', (SELECT coalesce(jsonb_agg(c->>'code'), '[]'::jsonb) FROM jsonb_array_elements(checks) c
               WHERE NOT (c->>'ok')::boolean),
    'pending_shutdown_requests', pending_ids,
    'evaluated_at', now());
END;
$$;

ALTER FUNCTION public.mp_catalog_operator(jsonb) RENAME TO mp_catalog_operator_096;
ALTER FUNCTION public.mp_catalog_worker(jsonb) RENAME TO mp_catalog_worker_096;
REVOKE ALL ON FUNCTION public.mp_catalog_operator_096(jsonb), public.mp_catalog_worker_096(jsonb) FROM PUBLIC;
DO $$
DECLARE r text;
BEGIN
  FOREACH r IN ARRAY ARRAY['mp_catalog_operator', 'mp_catalog_worker', 'mp_shipping_operator', 'mp_shipping_worker'] LOOP
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = r) THEN
      EXECUTE format('REVOKE ALL ON FUNCTION public.mp_catalog_operator_096(jsonb), public.mp_catalog_worker_096(jsonb) FROM %I', r);
    END IF;
  END LOOP;
END $$;

CREATE FUNCTION public.mp_catalog_readiness_097(p_ec bigint) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp SET jit = off AS $$
DECLARE
  r jsonb := public.mp_catalog_readiness(p_ec);
  ev jsonb := public.mp_catalog_local_only_evidence(p_ec);
  m public.mp_catalog_mappings%ROWTYPE;
  e public.ecommerce%ROWTYPE;
  lr public.mp_catalog_requests%ROWTYPE;
  sd public.mp_catalog_requests%ROWTYPE;
  local_only boolean := coalesce((ev->>'local_only')::boolean, false);
BEGIN
  SELECT * INTO m FROM public.mp_catalog_mappings WHERE ecommerce_id = p_ec;
  SELECT * INTO e FROM public.ecommerce WHERE nocopk = p_ec;
  IF r->'latest_request'->>'request_id' IS NOT NULL THEN
    SELECT * INTO lr FROM public.mp_catalog_requests WHERE request_id = (r->'latest_request'->>'request_id')::uuid;
    r := jsonb_set(r, '{latest_request}', (r->'latest_request') || jsonb_build_object(
      'claimed_at', lr.claimed_at, 'reconcile_attempts', lr.reconcile_attempts, 'requested_by', lr.requested_by));
  END IF;
  SELECT * INTO sd FROM public.mp_catalog_requests
  WHERE ecommerce_id = p_ec AND request_kind = 'disable_remote'
  ORDER BY created_at DESC LIMIT 1;
  r := r || jsonb_build_object(
    'local_only', ev,
    'shutdown_request', CASE WHEN sd.request_id IS NULL THEN NULL ELSE jsonb_build_object(
      'request_id', sd.request_id, 'status', sd.status, 'created_at', sd.created_at,
      'claimed_at', sd.claimed_at, 'completed_at', sd.completed_at, 'error', sd.error) END,
    'can_reconcile_local_disable', m.lifecycle_state = 'disabled' AND m.disable_pending AND local_only
      AND m.abandoned_at IS NULL);
  IF m.lifecycle_state = 'disabled' AND m.disable_pending AND local_only AND m.abandoned_at IS NULL THEN
    r := r || jsonb_build_object(
      'stage', 'disable_pending_local',
      'next_action', 'This mapping never reached WooCommerce, so no remote shutdown can ever be confirmed. '
        || 'Review the evidence, then Clear Stale Shutdown with a reason.',
      'blockers', jsonb_build_array(jsonb_build_object('code', 'stale_shutdown', 'message',
        'A remote shutdown is pending for a mapping that never had a WooCommerce product; it blocks legacy_24 stock publication.')));
  END IF;
  IF m.lifecycle_state = 'disabled' AND NOT m.disable_pending AND local_only AND m.abandoned_at IS NULL THEN
    r := r || jsonb_build_object('can_abandon', true);
  END IF;
  RETURN r;
END;
$$;

CREATE FUNCTION public.mp_catalog_operator(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET jit = off AS $$
DECLARE
  act text := coalesce(nullif(btrim(p->>'action'), ''), 'list');
  who text := nullif(btrim(coalesce(p->>'operator', '')), '');
  reason_txt text := nullif(btrim(coalesce(p->>'reason', '')), '');
  ec_id bigint;
  exp_rev bigint;
  new_rev bigint;
  e_row public.ecommerce%ROWTYPE;
  m_row public.mp_catalog_mappings%ROWTYPE;
  ev jsonb;
  groups jsonb;
  category text;
  before_snap jsonb;
  cancelled jsonb;
  res jsonb;
BEGIN
  IF act = 'readiness' THEN
    RETURN public.mp_catalog_readiness_097((p->>'ecommerce_id')::bigint);
  END IF;
  IF act = 'item_groups' THEN
    ec_id := CASE WHEN coalesce(p->>'ecommerce_id', '') ~ '^[0-9]+$' THEN (p->>'ecommerce_id')::bigint END;
    SELECT * INTO e_row FROM public.ecommerce WHERE nocopk = ec_id;
    RETURN public.mp_catalog_item_groups(
      coalesce(nullif(btrim(e_row.provider), ''), nullif(btrim(p->>'provider'), ''), 'woocommerce'),
      coalesce(nullif(btrim(e_row.site_key), ''), nullif(btrim(p->>'site_key'), ''), 'danks.store'), ec_id);
  END IF;
  IF act = 'local_only_evidence' THEN
    RETURN public.mp_catalog_local_only_evidence((p->>'ecommerce_id')::bigint);
  END IF;
  IF act NOT IN ('disable', 'reconcile_local_disable', 'abandon_draft', 'request_creation') THEN
    RETURN public.mp_catalog_operator_096(p);
  END IF;

  IF who IS NULL THEN RAISE EXCEPTION 'Operator identity required'; END IF;
  PERFORM pg_advisory_xact_lock(520075);
  PERFORM pg_advisory_xact_lock(520074);
  PERFORM pg_advisory_xact_lock(520052);
  ec_id := CASE WHEN coalesce(p->>'ecommerce_id', '') ~ '^[0-9]+$' THEN (p->>'ecommerce_id')::bigint END;
  SELECT * INTO e_row FROM public.ecommerce WHERE nocopk = ec_id FOR UPDATE;
  SELECT * INTO m_row FROM public.mp_catalog_mappings WHERE ecommerce_id = ec_id FOR UPDATE;

  IF act = 'request_creation' THEN
    -- 096 validates the product first (its messages and its idempotent answer for
    -- an open request are unchanged). A new request is then accepted only when
    -- its Item Group is one of the latest recorded ERPNext leaf groups; raising
    -- here rolls back the request 096 just inserted.
    res := public.mp_catalog_operator_096(CASE WHEN jsonb_typeof(p->'product') = 'object'
      THEN jsonb_set(p, '{product}', (p->'product') - 'category_confirmed') ELSE p END);
    IF coalesce((res->>'duplicate')::boolean, false) THEN
      RETURN res;
    END IF;
    category := btrim(p->'product'->>'category');
    groups := public.mp_catalog_item_groups(e_row.provider, e_row.site_key, ec_id);
    IF NOT coalesce((groups->>'available')::boolean, false) THEN
      RAISE EXCEPTION 'ERPNext Item Groups have not been loaded; run the catalog request worker with --refresh-item-groups, then choose a group';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(groups->'groups') g WHERE g->>'name' = category) THEN
      RAISE EXCEPTION 'ERPNext Item Group % is not one of the % leaf groups recorded at %; refresh the Item Groups and choose again',
        category, jsonb_array_length(groups->'groups'), groups->>'observed_at';
    END IF;
    RETURN res || jsonb_build_object('item_group', category, 'item_group_snapshot', groups->'snapshot_id');
  END IF;

  IF m_row.ecommerce_id IS NULL OR m_row.abandoned_at IS NOT NULL THEN
    -- Unmanaged or abandoned rows keep 096/074 behaviour and messages.
    RETURN public.mp_catalog_operator_096(p);
  END IF;
  ev := public.mp_catalog_local_only_evidence(ec_id);

  IF act = 'abandon_draft' AND NOT (m_row.lifecycle_state = 'disabled' AND (ev->>'local_only')::boolean) THEN
    RETURN public.mp_catalog_operator_096(p);
  END IF;
  IF act = 'disable' AND NOT (ev->>'local_only')::boolean THEN
    -- Anything that might exist remotely keeps the fail-closed remote shutdown.
    RETURN public.mp_catalog_operator_096(p);
  END IF;

  exp_rev := (p->>'expected_revision')::bigint;
  IF exp_rev IS NULL THEN RAISE EXCEPTION 'expected_revision required for concurrency control'; END IF;
  IF m_row.revision <> exp_rev THEN
    RAISE EXCEPTION 'Stale mapping revision: expected %, current %. Refresh and review the mapping.', exp_rev, m_row.revision;
  END IF;
  before_snap := public.mp_catalog_mapping_snapshot(ec_id);
  new_rev := m_row.revision + 1;

  IF act = 'disable' THEN
    IF coalesce((p->>'confirmed_live_impact')::boolean, false) IS NOT TRUE THEN
      RAISE EXCEPTION 'Explicit confirmation of live sellability disablement is required';
    END IF;
    IF reason_txt IS NULL THEN RAISE EXCEPTION 'Operator reason required to disable mapping'; END IF;
    IF m_row.lifecycle_state = 'disabled' THEN
      RAISE EXCEPTION 'Mapping % is already disabled', ec_id;
    END IF;
    UPDATE public.ecommerce SET sync_enabled = false, nc_updated_at = now() WHERE nocopk = ec_id;
    UPDATE public.mp_catalog_mappings
    SET lifecycle_state = 'disabled', sync_paused = false, disable_pending = false, revision = new_rev,
        review_note = reason_txt, reviewed_by = who, reviewed_at = now(), updated_by = who, updated_at = now()
    WHERE ecommerce_id = ec_id;
    INSERT INTO public.mp_catalog_mapping_revisions
      (ecommerce_id, revision, action, actor, reason, before_state, after_state)
    VALUES (ec_id, new_rev, 'disable_local', who, reason_txt, before_snap,
            public.mp_catalog_mapping_snapshot(ec_id) || jsonb_build_object('local_only_evidence', ev));
    RETURN jsonb_build_object('ok', true, 'ecommerce_id', ec_id, 'revision', new_rev, 'lifecycle_state', 'disabled',
                              'disable_pending', false, 'local_only', true, 'open_order_count', 0);
  END IF;

  IF act = 'reconcile_local_disable' THEN
    IF NOT (m_row.lifecycle_state = 'disabled' AND m_row.disable_pending) THEN
      RAISE EXCEPTION 'Mapping % has no pending remote shutdown to reconcile', ec_id;
    END IF;
    IF NOT (ev->>'local_only')::boolean THEN
      RAISE EXCEPTION 'Mapping % may exist remotely (failed checks: %); the stock worker must confirm its shutdown',
        ec_id, ev->'failed';
    END IF;
    IF reason_txt IS NULL OR length(reason_txt) < 10 THEN
      RAISE EXCEPTION 'A reason of at least 10 characters is required to clear a stale shutdown';
    END IF;
    IF coalesce((p->>'confirm_local_only')::boolean, false) IS NOT TRUE THEN
      RAISE EXCEPTION 'Confirm that this mapping never reached ERPNext or WooCommerce';
    END IF;
    WITH c AS (
      UPDATE public.mp_catalog_requests
      SET status = 'cancelled', completed_at = now(),
          error = 'Cancelled by reconcile_local_disable: the mapping never named a WooCommerce product, so there was nothing to shut down',
          result = jsonb_build_object('reconciled_by', who, 'reason', reason_txt, 'mapping_revision', new_rev,
                                      'local_only_evidence', ev)
      WHERE ecommerce_id = ec_id AND request_kind = 'disable_remote' AND status = 'pending' AND claimed_at IS NULL
      RETURNING request_id
    )
    SELECT coalesce(jsonb_agg(request_id), '[]'::jsonb) INTO cancelled FROM c;
    UPDATE public.mp_catalog_mappings
    SET disable_pending = false, revision = new_rev, review_note = reason_txt,
        reviewed_by = who, reviewed_at = now(), updated_by = who, updated_at = now()
    WHERE ecommerce_id = ec_id;
    INSERT INTO public.mp_catalog_mapping_revisions
      (ecommerce_id, revision, action, actor, reason, before_state, after_state, receipt_id)
    VALUES (ec_id, new_rev, 'reconcile_local_disable', who, reason_txt, before_snap,
            public.mp_catalog_mapping_snapshot(ec_id)
              || jsonb_build_object('local_only_evidence', ev, 'cancelled_requests', cancelled),
            nullif(cancelled->>0, ''));
    RETURN jsonb_build_object('ok', true, 'ecommerce_id', ec_id, 'revision', new_rev, 'disable_pending', false,
                              'cancelled_requests', cancelled, 'local_only_evidence', ev);
  END IF;

  -- abandon_draft of a disabled, provably local-only mapping.
  IF m_row.disable_pending THEN
    RAISE EXCEPTION 'Clear the stale shutdown of mapping % before abandoning it', ec_id;
  END IF;
  IF reason_txt IS NULL OR length(reason_txt) < 10 THEN
    RAISE EXCEPTION 'A reason of at least 10 characters is required to abandon a draft';
  END IF;
  IF coalesce((p->>'confirm_abandon')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'Confirm that this draft should be abandoned';
  END IF;
  UPDATE public.ecommerce SET sync_enabled = false, is_primary_public_listing = false, nc_updated_at = now()
  WHERE nocopk = ec_id;
  UPDATE public.mp_catalog_mappings
  SET abandoned_at = now(), abandoned_by = who, abandon_reason = reason_txt,
      revision = new_rev, review_note = reason_txt, updated_by = who, updated_at = now()
  WHERE ecommerce_id = ec_id;
  INSERT INTO public.mp_catalog_mapping_revisions
    (ecommerce_id, revision, action, actor, reason, before_state, after_state)
  VALUES (ec_id, new_rev, 'abandon_draft', who, reason_txt, before_snap,
          public.mp_catalog_mapping_snapshot(ec_id) || jsonb_build_object('local_only_evidence', ev));
  RETURN jsonb_build_object('ok', true, 'ecommerce_id', ec_id, 'revision', new_rev, 'abandoned', true);
END;
$$;

CREATE FUNCTION public.mp_catalog_worker(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET jit = off AS $$
DECLARE
  act text := nullif(btrim(coalesce(p->>'action', '')), '');
  prov text := lower(coalesce(nullif(btrim(p->>'provider'), ''), 'woocommerce'));
  site text := coalesce(nullif(btrim(p->>'site_key'), ''), 'danks.store');
  who text := coalesce(nullif(btrim(p->>'actor'), ''), 'catalog-worker');
  q_row public.mp_catalog_requests%ROWTYPE;
  tok uuid;
  groups jsonb;
  snap_id bigint;
BEGIN
  IF act = 'record_item_groups' THEN
    IF jsonb_typeof(p->'item_groups') IS DISTINCT FROM 'array' OR jsonb_array_length(p->'item_groups') = 0 THEN
      RAISE EXCEPTION 'A non-empty item_groups array is required';
    END IF;
    IF EXISTS (SELECT 1 FROM jsonb_array_elements(p->'item_groups') g
               WHERE jsonb_typeof(g) <> 'object'
                  OR coalesce(g->>'name', '') !~ '^[^[:cntrl:]]{1,140}$'
                  OR g->>'name' <> btrim(g->>'name')) THEN
      RAISE EXCEPTION 'Every Item Group needs a name of 1 to 140 printable characters';
    END IF;
    SELECT jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
             'name', g->>'name', 'parent', nullif(btrim(coalesce(g->>'parent', '')), '')))
           ORDER BY g->>'name')
      INTO groups
    FROM (SELECT DISTINCT ON (g->>'name') g FROM jsonb_array_elements(p->'item_groups') g ORDER BY g->>'name') x;
    INSERT INTO public.mp_catalog_erp_item_group_snapshots (provider, site_key, item_groups, observed_by)
    VALUES (prov, site, groups, who)
    RETURNING snapshot_id INTO snap_id;
    RETURN jsonb_build_object('ok', true, 'snapshot_id', snap_id, 'group_count', jsonb_array_length(groups));
  END IF;

  -- The catalog request worker claims only creation and link requests unless it
  -- names another kind. disable_remote is completed by the stock readback.
  IF act = 'claim_request' AND coalesce(p->>'mode', 'pending') = 'pending' AND p->>'request_kind' IS NULL THEN
    SELECT * INTO q_row FROM public.mp_catalog_requests
    WHERE status = 'pending' AND provider = prov AND site_key = site
      AND request_kind IN ('create_new_product', 'link_existing')
    ORDER BY created_at ASC
    LIMIT 1
    FOR UPDATE SKIP LOCKED;
    IF NOT FOUND THEN RETURN '{}'::jsonb; END IF;
    tok := gen_random_uuid();
    UPDATE public.mp_catalog_requests
    SET status = 'claimed', claim_token = tok, claimed_at = now()
    WHERE request_id = q_row.request_id;
    RETURN to_jsonb(q_row) || jsonb_build_object('status', 'claimed', 'claim_token', tok);
  END IF;

  RETURN public.mp_catalog_worker_096(p);
END;
$$;

REVOKE ALL ON public.mp_catalog_erp_item_group_snapshots FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mp_catalog_item_group_stale_hours(),
  public.mp_catalog_item_groups(text, text, bigint),
  public.mp_catalog_local_only_evidence(bigint),
  public.mp_catalog_readiness_097(bigint),
  public.mp_catalog_operator(jsonb),
  public.mp_catalog_worker(jsonb) FROM PUBLIC;
DO $$
BEGIN
  IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'mp_catalog_operator') THEN
    GRANT EXECUTE ON FUNCTION public.mp_catalog_operator(jsonb) TO mp_catalog_operator;
  END IF;
  IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'mp_catalog_worker') THEN
    GRANT EXECUTE ON FUNCTION public.mp_catalog_worker(jsonb) TO mp_catalog_worker;
  END IF;
END $$;

COMMIT;
