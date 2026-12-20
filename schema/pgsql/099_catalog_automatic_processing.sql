-- #145 / RootedOps #297: automatic processing of authorized catalog requests.
--
-- Additive and forward-only. Keeps the public mp_catalog_operator(jsonb) and
-- mp_catalog_worker(jsonb) signatures and their role grants; the 098 wrappers are
-- renamed to *_098 and are reachable only through the new wrappers. Request
-- approval, revision and identity fences, publication, tax and activation
-- safeguards are unchanged: automation only executes requests an operator
-- already authorized.
--
-- RootedOps n8n workflows call narrow, authenticated catalog endpoints that run
-- the existing tested request executors. This migration gives them, and the
-- operator page, what they need:
--
--   * Automation status. Each automatic run records when it started and
--     finished, its outcome, a sanitized error and the n8n correlation ID.
--     Readiness reports whether automatic processing is active, failing or not
--     running, and every request summary carries a progress state (submitted,
--     queued, processing, completed, retry scheduled, needs review, failed,
--     cancelled, or integration unavailable). Operator messages no longer tell
--     the operator to run a worker on the server.
--   * ERPNext Item Group refresh requests. An operator can request a refresh
--     from the page; the metadata endpoint also refreshes on a schedule when the
--     latest snapshot is older than the requested age (12 hours by default,
--     inside the existing 24-hour freshness limit). Failures are recorded and
--     backed off; the previous snapshot stays in use.
--   * Visibility requests (094) gain recovery of interrupted claims, bounded
--     reconciliation by readback (five attempts) and a reviewed cancel once
--     reconciliation stops. Before, an interrupted or uncertain visibility
--     change blocked every later change for that product with no supported
--     recovery.
--
-- Remote shutdown (disable_remote) stays settled by stock publication readback;
-- tax readiness stays with the reviewed catalog tax reconciler.
BEGIN;

DO $$
BEGIN
  IF to_regprocedure('public.mp_catalog_readiness_098(bigint)') IS NULL
     OR to_regprocedure('public.mp_catalog_operator_097(jsonb)') IS NULL
     OR to_regclass('public.mp_catalog_publication_requests') IS NULL THEN
    RAISE EXCEPTION '099 requires migration 098';
  END IF;
  IF to_regclass('public.mp_catalog_automation_status') IS NOT NULL
     OR to_regprocedure('public.mp_catalog_operator_098(jsonb)') IS NOT NULL THEN
    RAISE EXCEPTION '099 catalog automatic processing is already installed';
  END IF;
END;
$$;

-- Latest automatic run of each integration path, per channel. Diagnostic state
-- only: requests keep their own durable status.
CREATE TABLE public.mp_catalog_automation_status (
  component text NOT NULL CHECK (component IN ('catalog_requests', 'catalog_metadata')),
  provider text NOT NULL CHECK (provider = 'woocommerce'),
  site_key text NOT NULL CHECK (btrim(site_key) <> ''),
  interval_seconds integer NOT NULL CHECK (interval_seconds BETWEEN 30 AND 86400),
  processor text NOT NULL CHECK (processor ~ '^[A-Za-z0-9._:/@-]{1,80}$'),
  last_started_at timestamptz NOT NULL,
  last_finished_at timestamptz,
  last_success_at timestamptz,
  last_outcome text CHECK (last_outcome IS NULL OR last_outcome IN ('ok', 'attention', 'error')),
  last_error text,
  last_error_at timestamptz,
  last_correlation_id text CHECK (last_correlation_id IS NULL OR last_correlation_id ~ '^[A-Za-z0-9._:/-]{1,120}$'),
  last_summary jsonb CHECK (last_summary IS NULL OR jsonb_typeof(last_summary) = 'object'),
  PRIMARY KEY (component, provider, site_key)
);
COMMENT ON TABLE public.mp_catalog_automation_status IS
  'Last automatic catalog integration run per component and channel (diagnostic; request tables remain authoritative).';

-- Operator and scheduled ERPNext Item Group refreshes (read-only on ERPNext).
CREATE TABLE public.mp_catalog_metadata_requests (
  request_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  request_kind text NOT NULL DEFAULT 'refresh_item_groups' CHECK (request_kind = 'refresh_item_groups'),
  provider text NOT NULL CHECK (provider = 'woocommerce'),
  site_key text NOT NULL CHECK (btrim(site_key) <> ''),
  trigger text NOT NULL CHECK (trigger IN ('operator', 'schedule')),
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'claimed', 'completed', 'failed')),
  requested_by text NOT NULL CHECK (btrim(requested_by) <> ''),
  reason text NOT NULL CHECK (btrim(reason) <> ''),
  attempt integer NOT NULL DEFAULT 0 CHECK (attempt >= 0),
  claim_token uuid,
  claimed_at timestamptz,
  completed_at timestamptz,
  previous_snapshot_id bigint,
  snapshot_id bigint REFERENCES public.mp_catalog_erp_item_group_snapshots(snapshot_id),
  group_count integer,
  error text,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE UNIQUE INDEX uq_mp_catalog_metadata_open
  ON public.mp_catalog_metadata_requests (provider, site_key, request_kind)
  WHERE status IN ('pending', 'claimed');
CREATE INDEX ix_mp_catalog_metadata_requests_latest
  ON public.mp_catalog_metadata_requests (provider, site_key, created_at DESC);

-- Visibility requests: bounded reconciliation and reviewed cancellation.
ALTER TABLE public.mp_catalog_visibility_requests
  ADD COLUMN reconcile_attempts integer NOT NULL DEFAULT 0 CHECK (reconcile_attempts >= 0);
ALTER TABLE public.mp_catalog_visibility_requests
  DROP CONSTRAINT mp_catalog_visibility_requests_status_check;
ALTER TABLE public.mp_catalog_visibility_requests
  ADD CONSTRAINT mp_catalog_visibility_requests_status_check
  CHECK (status IN ('pending', 'claimed', 'completed', 'uncertain', 'failed', 'superseded', 'cancelled'));

-- Is automatic processing running for this component and channel?
CREATE FUNCTION public.mp_catalog_automation_state(p_component text, p_provider text, p_site text)
RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp SET jit = off AS $$
DECLARE
  s public.mp_catalog_automation_status%ROWTYPE;
  late interval;
  st text;
  what text := CASE p_component WHEN 'catalog_metadata' THEN 'Automatic Item Group refresh'
                                ELSE 'Automatic request processing' END;
BEGIN
  SELECT * INTO s FROM public.mp_catalog_automation_status
  WHERE component = p_component AND provider = lower(coalesce(p_provider, 'woocommerce'))
    AND site_key = coalesce(p_site, 'danks.store');
  IF NOT FOUND THEN
    RETURN jsonb_build_object('component', p_component, 'state', 'not_running', 'active', false,
      'label', what || ' has not run for this channel. Requests stay queued until it is enabled; ask the administrator to check the catalog integration.');
  END IF;
  -- Three missed runs, and at least two minutes, before reporting it stopped.
  late := greatest(make_interval(secs => s.interval_seconds * 3), make_interval(secs => s.interval_seconds + 120));
  st := CASE
    WHEN s.last_started_at < now() - late THEN 'not_running'
    WHEN s.last_outcome = 'error' AND (s.last_success_at IS NULL OR s.last_success_at < s.last_error_at) THEN 'failing'
    ELSE 'active' END;
  RETURN jsonb_build_object(
    'component', p_component, 'state', st, 'active', st = 'active',
    'interval_seconds', s.interval_seconds, 'processor', s.processor,
    'last_started_at', s.last_started_at, 'last_finished_at', s.last_finished_at,
    'last_success_at', s.last_success_at, 'last_outcome', s.last_outcome,
    'last_error', s.last_error, 'last_error_at', s.last_error_at,
    'last_correlation_id', s.last_correlation_id, 'last_summary', s.last_summary,
    'label', CASE st
      WHEN 'active' THEN what || ' is active (runs about every ' ||
        CASE WHEN s.interval_seconds < 120 THEN s.interval_seconds || ' seconds'
             ELSE round(s.interval_seconds / 60.0) || ' minutes' END || ').'
      WHEN 'failing' THEN what || ' is running but its last run failed: ' || coalesce(s.last_error, 'no detail') ||
        ' (n8n execution ' || coalesce(s.last_correlation_id, 'unknown') || '). Requests stay queued; ask the administrator.'
      ELSE what || ' has not run since ' || to_char(s.last_started_at AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI "UTC"') ||
        ' (disabled in this environment or unavailable). Requests stay queued; ask the administrator to check the catalog integration.'
    END);
END;
$$;

-- Operator-facing progress of one request summary.
CREATE FUNCTION public.mp_catalog_request_progress(p_req jsonb, p_auto jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp SET jit = off AS $$
DECLARE
  st text := p_req->>'status';
  rec integer := coalesce((p_req->>'reconcile_attempts')::integer, 0);
  running boolean := coalesce((p_auto->>'active')::boolean, false);
  seen timestamptz := (p_auto->>'last_started_at')::timestamptz;
  created timestamptz := (p_req->>'created_at')::timestamptz;
  claimed timestamptz := (p_req->>'claimed_at')::timestamptz;
  att integer := coalesce((p_req->>'attempt')::integer, 1);
  state text;
  label text;
BEGIN
  IF p_req IS NULL OR jsonb_typeof(p_req) <> 'object' THEN
    RETURN NULL;
  END IF;
  IF st = 'pending' AND NOT running THEN
    state := 'integration_unavailable';
    label := 'Queued, but automatic processing is not running. It is processed when processing resumes.';
  ELSIF st = 'pending' AND (seen IS NULL OR seen < created) THEN
    state := 'submitted';
    label := CASE WHEN att > 1 THEN 'Retry submitted (attempt ' || att || ')' ELSE 'Submitted' END ||
             '; automatic processing picks it up on its next run.';
  ELSIF st = 'pending' THEN
    state := 'queued';
    label := CASE WHEN att > 1 THEN 'Retry queued (attempt ' || att || ')' ELSE 'Queued' END ||
             ' behind other requests; processed on a following run.';
  ELSIF st = 'claimed' AND claimed IS NOT NULL AND claimed < now() - interval '15 minutes' THEN
    state := 'retry_scheduled';
    label := 'Processing was interrupted; it is reconciled by readback automatically. Do not resubmit.';
  ELSIF st = 'claimed' THEN
    state := 'processing';
    label := 'Processing now.';
  ELSIF st = 'uncertain' AND rec >= 5 THEN
    state := 'needs_review';
    label := 'Reconciliation stopped after 5 attempts. Check the product in WooCommerce and ERPNext, then cancel the request with confirmation.';
  ELSIF st = 'uncertain' AND NOT running THEN
    state := 'integration_unavailable';
    label := 'The outcome is uncertain and automatic processing is not running; reconciliation resumes when it runs. Do not resubmit.';
  ELSIF st = 'uncertain' THEN
    state := 'retry_scheduled';
    label := 'The outcome is uncertain; automatic reconciliation by readback is scheduled (attempt ' || (rec + 1) || ' of 5). Do not resubmit.';
  ELSIF st = 'completed' THEN
    state := 'completed';
    label := 'Completed and verified by readback.';
  ELSIF st = 'failed' THEN
    state := 'failed';
    label := 'Failed: ' || coalesce(p_req->>'error', 'no detail') || '. Correct the cause, then request again.';
  ELSIF st IN ('cancelled', 'superseded') THEN
    state := 'cancelled';
    label := CASE st WHEN 'superseded' THEN 'Superseded by a newer request.' ELSE 'Cancelled.' END;
  ELSE
    state := coalesce(st, 'unknown');
    label := replace(coalesce(st, 'unknown'), '_', ' ');
  END IF;
  RETURN jsonb_build_object('state', state, 'label', label,
    'outstanding', st IN ('pending', 'claimed', 'uncertain') AND state <> 'needs_review');
END;
$$;

-- Request summary with reconcile attempts and progress.
CREATE FUNCTION public.mp_catalog_request_view(p_summary jsonb, p_reconcile integer, p_auto jsonb) RETURNS jsonb
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
  SELECT CASE WHEN p_summary IS NULL OR jsonb_typeof(p_summary) <> 'object' THEN NULL ELSE
    p_summary || jsonb_build_object(
      'reconcile_attempts', coalesce(p_reconcile, 0),
      'needs_review', p_summary->>'status' = 'uncertain' AND coalesce(p_reconcile, 0) >= 5)
    || jsonb_build_object('progress', public.mp_catalog_request_progress(
         p_summary || jsonb_build_object('reconcile_attempts', coalesce(p_reconcile, 0)), p_auto)) END;
$$;

-- Item Group snapshot plus refresh status, without the group list.
CREATE FUNCTION public.mp_catalog_metadata_state(p_provider text, p_site text) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp SET jit = off AS $$
DECLARE
  prov text := lower(coalesce(nullif(btrim(p_provider), ''), 'woocommerce'));
  site text := coalesce(nullif(btrim(p_site), ''), 'danks.store');
  g jsonb := public.mp_catalog_item_groups(prov, site, NULL);
  q public.mp_catalog_metadata_requests%ROWTYPE;
  f public.mp_catalog_metadata_requests%ROWTYPE;
  auto jsonb := public.mp_catalog_automation_state('catalog_metadata', prov, site);
BEGIN
  SELECT * INTO q FROM public.mp_catalog_metadata_requests
  WHERE provider = prov AND site_key = site ORDER BY created_at DESC LIMIT 1;
  SELECT * INTO f FROM public.mp_catalog_metadata_requests
  WHERE provider = prov AND site_key = site AND status = 'failed' ORDER BY completed_at DESC LIMIT 1;
  RETURN jsonb_build_object(
    'available', coalesce((g->>'available')::boolean, false),
    'observed_at', g->'observed_at', 'age_hours', g->'age_hours', 'stale', coalesce((g->>'stale')::boolean, true),
    'stale_after_hours', g->'stale_after_hours',
    'group_count', CASE WHEN jsonb_typeof(g->'groups') = 'array' THEN jsonb_array_length(g->'groups') ELSE 0 END,
    'automation', auto,
    'request', CASE WHEN q.request_id IS NULL THEN NULL ELSE jsonb_build_object(
      'request_id', q.request_id, 'trigger', q.trigger, 'status', q.status, 'requested_by', q.requested_by,
      'created_at', q.created_at, 'completed_at', q.completed_at, 'error', q.error, 'group_count', q.group_count,
      'progress', public.mp_catalog_request_progress(to_jsonb(q) - 'claim_token', auto)) END,
    'last_failure', CASE WHEN f.request_id IS NULL OR (q.status = 'completed' AND q.completed_at > f.completed_at) THEN NULL
      ELSE jsonb_build_object('failed_at', f.completed_at, 'error', f.error, 'trigger', f.trigger) END,
    'message', CASE
      WHEN NOT coalesce((g->>'available')::boolean, false) THEN
        'ERPNext Item Groups have not been loaded yet. Choose Refresh Item Groups; they also refresh automatically every 12 hours.'
      WHEN coalesce((g->>'stale')::boolean, false) THEN
        'ERPNext Item Groups are older than ' || coalesce(g->>'stale_after_hours', '24') || ' hours. Choose Refresh Item Groups.'
      ELSE NULL END);
END;
$$;

ALTER FUNCTION public.mp_catalog_operator(jsonb) RENAME TO mp_catalog_operator_098;
ALTER FUNCTION public.mp_catalog_worker(jsonb) RENAME TO mp_catalog_worker_098;
REVOKE ALL ON FUNCTION public.mp_catalog_operator_098(jsonb), public.mp_catalog_worker_098(jsonb) FROM PUBLIC;
DO $$
DECLARE r text;
BEGIN
  FOREACH r IN ARRAY ARRAY['mp_catalog_operator', 'mp_catalog_worker', 'mp_shipping_operator', 'mp_shipping_worker'] LOOP
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = r) THEN
      EXECUTE format('REVOKE ALL ON FUNCTION public.mp_catalog_operator_098(jsonb), public.mp_catalog_worker_098(jsonb) FROM %I', r);
    END IF;
  END LOOP;
END $$;

-- Readiness with automation status and request progress.
-- Earlier readiness told the operator to wait for a worker run; requests now run automatically.
CREATE FUNCTION public.mp_catalog_reword_blockers(p_list jsonb) RETURNS jsonb
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
  SELECT CASE WHEN jsonb_typeof(p_list) <> 'array' THEN p_list ELSE coalesce((
    SELECT jsonb_agg(CASE WHEN b.value->>'message' LIKE '%; wait for the catalog request worker.'
      THEN jsonb_set(b.value, '{message}', to_jsonb(replace(b.value->>'message', '; wait for the catalog request worker.',
                                                            '; it is processed automatically.')))
      ELSE b.value END ORDER BY b.ordinality)
    FROM jsonb_array_elements(p_list) WITH ORDINALITY b(value, ordinality)), '[]'::jsonb) END;
$$;

CREATE FUNCTION public.mp_catalog_readiness_099(p_ec bigint) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp SET jit = off AS $$
DECLARE
  r jsonb := public.mp_catalog_readiness_098(p_ec);
  e public.ecommerce%ROWTYPE;
  cq public.mp_catalog_requests%ROWTYPE;
  lq public.mp_catalog_requests%ROWTYPE;
  pq public.mp_catalog_publication_requests%ROWTYPE;
  vq public.mp_catalog_visibility_requests%ROWTYPE;
  prov text;
  site text;
  auto jsonb;
  reqs jsonb;
  vis_req jsonb;
  stage text := r->>'stage';
  latest jsonb;
BEGIN
  SELECT * INTO e FROM public.ecommerce WHERE nocopk = p_ec;
  prov := lower(coalesce(nullif(btrim(e.provider), ''), 'woocommerce'));
  site := coalesce(nullif(btrim(e.site_key), ''), 'danks.store');
  auto := public.mp_catalog_automation_state('catalog_requests', prov, site);
  SELECT * INTO cq FROM public.mp_catalog_requests
  WHERE ecommerce_id = p_ec AND request_kind = 'create_new_product' ORDER BY created_at DESC, attempt DESC LIMIT 1;
  SELECT * INTO lq FROM public.mp_catalog_requests
  WHERE ecommerce_id = p_ec AND request_kind = 'link_existing' ORDER BY created_at DESC, attempt DESC LIMIT 1;
  SELECT * INTO pq FROM public.mp_catalog_publication_requests
  WHERE ecommerce_id = p_ec ORDER BY (status IN ('pending', 'claimed', 'uncertain')) DESC, created_at DESC LIMIT 1;
  SELECT * INTO vq FROM public.mp_catalog_visibility_requests
  WHERE ecommerce_id = p_ec ORDER BY (status IN ('pending', 'claimed', 'uncertain')) DESC, created_at DESC LIMIT 1;

  vis_req := CASE WHEN vq.request_id IS NULL THEN NULL ELSE
    public.mp_catalog_request_summary('apply_visibility', vq.request_id, vq.status, 1, vq.error,
      vq.created_at, vq.claimed_at, vq.completed_at, vq.requested_by)
    || jsonb_build_object('label', 'Visibility change', 'visibility', vq.visibility) END;
  reqs := jsonb_strip_nulls(jsonb_build_object(
    'creation', public.mp_catalog_request_view(r->'requests'->'creation', cq.reconcile_attempts, auto),
    'link', public.mp_catalog_request_view(r->'requests'->'link', lq.reconcile_attempts, auto),
    'publication', public.mp_catalog_request_view(
      CASE WHEN jsonb_typeof(r->'requests'->'publication') = 'object'
           THEN (r->'requests'->'publication') - 'reconcile_attempts' - 'needs_review' END, pq.reconcile_attempts, auto),
    'visibility', public.mp_catalog_request_view(vis_req, vq.reconcile_attempts, auto)));

  -- The request whose state the next-action text describes.
  latest := CASE WHEN stage IN ('request_queued', 'request_processing', 'request_uncertain', 'request_needs_review') THEN
    (SELECT x.value FROM jsonb_each(reqs) x
     WHERE x.key IN ('creation', 'link') AND x.value->>'status' IN ('pending', 'claimed', 'uncertain')
     ORDER BY (x.value->>'created_at')::timestamptz DESC LIMIT 1) END;

  RETURN r || jsonb_build_object(
    'blockers', public.mp_catalog_reword_blockers(r->'blockers'),
    'activation', CASE WHEN jsonb_typeof(r->'activation') = 'object' THEN
      jsonb_set(r->'activation', '{blocking}', public.mp_catalog_reword_blockers(r->'activation'->'blocking')) END,
    'automation', jsonb_build_object('requests', auto,
                                     'metadata', public.mp_catalog_automation_state('catalog_metadata', prov, site)),
    'requests', reqs,
    'outstanding_requests', coalesce((SELECT jsonb_agg(x.key ORDER BY x.key) FROM jsonb_each(reqs) x
                                      WHERE coalesce((x.value->'progress'->>'outstanding')::boolean, false)), '[]'::jsonb),
    'next_action', CASE
      WHEN latest IS NOT NULL AND stage <> 'request_needs_review' THEN latest->'progress'->>'label'
      WHEN stage = 'disable_pending' THEN
        'Wait for stock publication to confirm zero WooCommerce stock; it runs automatically.'
      ELSE r->>'next_action' END);
END;
$$;

CREATE FUNCTION public.mp_catalog_operator(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET jit = off AS $$
DECLARE
  act text := coalesce(nullif(btrim(p->>'action'), ''), 'list');
  who text := nullif(btrim(coalesce(p->>'operator', '')), '');
  reason_txt text := nullif(btrim(coalesce(p->>'reason', '')), '');
  ec_id bigint := CASE WHEN coalesce(p->>'ecommerce_id', '') ~ '^[0-9]+$' THEN (p->>'ecommerce_id')::bigint END;
  e_row public.ecommerce%ROWTYPE;
  m_row public.mp_catalog_mappings%ROWTYPE;
  v_row public.mp_catalog_visibility_requests%ROWTYPE;
  md public.mp_catalog_metadata_requests%ROWTYPE;
  prov text;
  site text;
  res jsonb;
  msg text;
BEGIN
  IF act = 'readiness' THEN
    RETURN public.mp_catalog_readiness_099(ec_id);
  END IF;

  IF act IN ('item_groups', 'metadata_status', 'request_item_group_refresh') THEN
    SELECT * INTO e_row FROM public.ecommerce WHERE nocopk = ec_id;
    prov := lower(coalesce(nullif(btrim(e_row.provider), ''), nullif(btrim(p->>'provider'), ''), 'woocommerce'));
    site := coalesce(nullif(btrim(e_row.site_key), ''), nullif(btrim(p->>'site_key'), ''), 'danks.store');
    IF act = 'item_groups' THEN
      res := public.mp_catalog_operator_098(p);
      RETURN res || jsonb_build_object('refresh', public.mp_catalog_metadata_state(prov, site))
             || CASE WHEN coalesce((res->>'available')::boolean, false) THEN '{}'::jsonb ELSE
                  jsonb_build_object('message', public.mp_catalog_metadata_state(prov, site)->>'message') END;
    END IF;
    IF act = 'metadata_status' THEN
      RETURN public.mp_catalog_metadata_state(prov, site);
    END IF;
    -- request_item_group_refresh: read-only on ERPNext, so no confirmation.
    IF who IS NULL THEN RAISE EXCEPTION 'operator is required'; END IF;
    SELECT * INTO md FROM public.mp_catalog_metadata_requests
    WHERE provider = prov AND site_key = site AND status IN ('pending', 'claimed') FOR UPDATE;
    IF FOUND THEN
      RETURN jsonb_build_object('ok', true, 'duplicate', true, 'request_id', md.request_id, 'status', md.status);
    END IF;
    INSERT INTO public.mp_catalog_metadata_requests (provider, site_key, trigger, requested_by, reason)
    VALUES (prov, site, 'operator', who, coalesce(reason_txt, 'Requested from Inventory & Commerce Mapping'))
    RETURNING * INTO md;
    RETURN jsonb_build_object('ok', true, 'duplicate', false, 'request_id', md.request_id, 'status', md.status);
  END IF;

  IF act = 'cancel_visibility_request' THEN
    IF who IS NULL THEN RAISE EXCEPTION 'operator is required'; END IF;
    IF reason_txt IS NULL OR length(reason_txt) < 5 THEN
      RAISE EXCEPTION 'Give a reason for cancelling the visibility change';
    END IF;
    SELECT * INTO m_row FROM public.mp_catalog_mappings WHERE ecommerce_id = ec_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Unknown catalog mapping %', ec_id; END IF;
    SELECT * INTO v_row FROM public.mp_catalog_visibility_requests
    WHERE ecommerce_id = ec_id AND status IN ('pending', 'claimed', 'uncertain') FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'No open visibility change for this mapping'; END IF;
    IF NOT (v_row.status = 'pending'
            OR (v_row.status = 'uncertain' AND v_row.reconcile_attempts >= 5
                AND coalesce((p->>'confirm_remote_reviewed')::boolean, false))) THEN
      RAISE EXCEPTION 'Only a visibility change that has not been claimed can be cancelled, or one whose reconciliation stopped after the WooCommerce product was checked and confirmed';
    END IF;
    UPDATE public.mp_catalog_visibility_requests
    SET status = 'cancelled', claim_token = NULL, completed_at = clock_timestamp(),
        error = left('Cancelled by ' || who || ': ' || reason_txt, 500)
    WHERE request_id = v_row.request_id;
    INSERT INTO public.mp_catalog_mapping_revisions
      (ecommerce_id, revision, action, actor, reason, before_state, after_state, receipt_id)
    VALUES (ec_id, m_row.revision, 'catalog_visibility_request_cancelled', who, reason_txt,
            jsonb_build_object('status', v_row.status, 'reconcile_attempts', v_row.reconcile_attempts),
            jsonb_build_object('status', 'cancelled', 'visibility', v_row.visibility), v_row.request_id::text);
    RETURN jsonb_build_object('ok', true, 'request_id', v_row.request_id, 'status', 'cancelled');
  END IF;

  -- Replace earlier messages that told the operator to run a worker on the server.
  BEGIN
    RETURN public.mp_catalog_operator_098(p);
  EXCEPTION WHEN raise_exception THEN
    GET STACKED DIAGNOSTICS msg = MESSAGE_TEXT;
    IF msg LIKE 'ERPNext Item Groups have not been loaded%' THEN
      RAISE EXCEPTION 'ERPNext Item Groups have not been loaded yet; choose Refresh Item Groups, wait for the list, then choose a group';
    ELSIF msg LIKE 'The catalog request worker is still reconciling this request%' THEN
      RAISE EXCEPTION '%', replace(regexp_replace(msg, '; run it again before cancelling$', ''),
        'The catalog request worker is still reconciling', 'Automatic reconciliation is still in progress for')
        || '; wait for it to finish or stop before cancelling';
    ELSIF msg ~ '; wait for the catalog request worker$' THEN
      RAISE EXCEPTION '%', regexp_replace(msg, '; wait for the catalog request worker$', '; it is processed automatically');
    ELSIF msg ~ '; the stock worker must confirm its shutdown$' THEN
      RAISE EXCEPTION '%', regexp_replace(msg, '; the stock worker must confirm its shutdown$',
        '; stock publication must confirm its shutdown, which happens automatically');
    ELSIF msg LIKE 'Only a publication or editorial check that the worker has not claimed%' THEN
      RAISE EXCEPTION '%', replace(msg, 'that the worker has not claimed', 'that is still queued');
    END IF;
    RAISE;
  END;
END;
$$;

CREATE FUNCTION public.mp_catalog_worker(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET jit = off AS $$
DECLARE
  act text := nullif(btrim(coalesce(p->>'action', '')), '');
  prov text := lower(coalesce(nullif(btrim(p->>'provider'), ''), 'woocommerce'));
  site text := coalesce(nullif(btrim(p->>'site_key'), ''), 'danks.store');
  who text := coalesce(nullif(btrim(p->>'actor'), ''), 'catalog-worker');
  comp text := nullif(btrim(coalesce(p->>'component', '')), '');
  corr text := nullif(btrim(coalesce(p->>'correlation_id', '')), '');
  outcome text := nullif(btrim(coalesce(p->>'outcome', '')), '');
  err text := nullif(left(btrim(coalesce(p->>'error', '')), 500), '');
  stale integer := greatest(coalesce((p->>'stale_minutes')::integer, 15), 5);
  -- A reconcile claim waits this long after the request's previous claim, so a run that
  -- loops over its batch reconciles each request at most once (five attempts span five runs).
  spacing interval := make_interval(secs => least(greatest(
    CASE WHEN coalesce(p->>'reconcile_spacing_seconds', '') ~ '^[0-9]{1,5}$'
         THEN (p->>'reconcile_spacing_seconds')::integer ELSE 45 END, 0), 3600));
  v public.mp_catalog_visibility_requests%ROWTYPE;
  cr public.mp_catalog_requests%ROWTYPE;
  pq public.mp_catalog_publication_requests%ROWTYPE;
  e public.ecommerce%ROWTYPE;
  m public.mp_catalog_mappings%ROWTYPE;
  md public.mp_catalog_metadata_requests%ROWTYPE;
  snap public.mp_catalog_erp_item_group_snapshots%ROWTYPE;
  tok uuid;
  n integer;
  max_age numeric;
BEGIN
  IF act NOT IN ('record_automation_run', 'recover_visibility', 'claim_visibility',
                 'claim_metadata_refresh', 'complete_metadata_refresh', 'fail_metadata_refresh')
     AND NOT (act IN ('claim_request', 'claim_publication') AND coalesce(p->>'mode', 'pending') = 'reconcile') THEN
    RETURN public.mp_catalog_worker_098(p);
  END IF;

  -- Reconcile claims keep the 096 and 098 selection and result, adding the spacing above.
  IF act = 'claim_request' THEN
    SELECT * INTO cr FROM public.mp_catalog_requests
    WHERE status = 'uncertain' AND reconcile_only AND provider = prov AND site_key = site
      AND request_kind IN ('create_new_product', 'link_existing')
      AND (p->>'request_kind' IS NULL OR request_kind = p->>'request_kind')
      AND reconcile_attempts < 5
      AND (claimed_at IS NULL OR claimed_at <= clock_timestamp() - spacing)
    ORDER BY created_at
    LIMIT 1
    FOR UPDATE SKIP LOCKED;
    IF NOT FOUND THEN RETURN '{}'::jsonb; END IF;
    tok := gen_random_uuid();
    UPDATE public.mp_catalog_requests
    SET status = 'claimed', claim_token = tok, claimed_at = clock_timestamp(),
        reconcile_attempts = reconcile_attempts + 1
    WHERE request_id = cr.request_id
    RETURNING * INTO cr;
    RETURN to_jsonb(cr);
  END IF;

  IF act = 'claim_publication' THEN
    SELECT * INTO pq FROM public.mp_catalog_publication_requests
    WHERE status = 'uncertain' AND provider = prov AND site_key = site AND reconcile_attempts < 5
      AND (claimed_at IS NULL OR claimed_at <= clock_timestamp() - spacing)
    ORDER BY created_at LIMIT 1 FOR UPDATE SKIP LOCKED;
    IF NOT FOUND THEN RETURN '{}'::jsonb; END IF;
    tok := gen_random_uuid();
    UPDATE public.mp_catalog_publication_requests
    SET status = 'claimed', claim_token = tok, claimed_at = clock_timestamp(),
        reconcile_attempts = reconcile_attempts + 1
    WHERE request_id = pq.request_id;
    RETURN to_jsonb(pq) || jsonb_build_object('status', 'claimed', 'claim_token', tok, 'reconcile_only', true);
  END IF;

  IF act = 'record_automation_run' THEN
    IF comp IS NULL OR comp NOT IN ('catalog_requests', 'catalog_metadata') THEN
      RAISE EXCEPTION 'component must be catalog_requests or catalog_metadata';
    END IF;
    IF coalesce(p->>'phase', '') NOT IN ('started', 'finished') THEN
      RAISE EXCEPTION 'phase must be started or finished';
    END IF;
    IF corr IS NOT NULL AND corr !~ '^[A-Za-z0-9._:/-]{1,120}$' THEN
      corr := NULL;
    END IF;
    IF p->>'phase' = 'started' THEN
      INSERT INTO public.mp_catalog_automation_status AS s
        (component, provider, site_key, interval_seconds, processor, last_started_at, last_correlation_id)
      VALUES (comp, prov, site, least(greatest(coalesce((p->>'interval_seconds')::integer, 60), 30), 86400),
              left(who, 80), clock_timestamp(), corr)
      ON CONFLICT (component, provider, site_key) DO UPDATE
      SET interval_seconds = excluded.interval_seconds, processor = excluded.processor,
          last_started_at = excluded.last_started_at, last_correlation_id = excluded.last_correlation_id;
      RETURN jsonb_build_object('ok', true);
    END IF;
    IF outcome IS NULL OR outcome NOT IN ('ok', 'attention', 'error') THEN
      RAISE EXCEPTION 'outcome must be ok, attention or error';
    END IF;
    UPDATE public.mp_catalog_automation_status
    SET last_finished_at = clock_timestamp(), last_outcome = outcome,
        last_success_at = CASE WHEN outcome IN ('ok', 'attention') THEN clock_timestamp() ELSE last_success_at END,
        last_error = CASE WHEN outcome = 'error' THEN coalesce(err, 'No detail') ELSE last_error END,
        last_error_at = CASE WHEN outcome = 'error' THEN clock_timestamp() ELSE last_error_at END,
        last_summary = CASE WHEN jsonb_typeof(p->'summary') = 'object' THEN p->'summary' ELSE NULL END
    WHERE component = comp AND provider = prov AND site_key = site;
    IF NOT FOUND THEN RAISE EXCEPTION 'Record the start of the run first'; END IF;
    RETURN jsonb_build_object('ok', true);
  END IF;

  IF act = 'recover_visibility' THEN
    UPDATE public.mp_catalog_visibility_requests
    SET status = 'uncertain', claim_token = NULL,
        error = 'Processing stopped while applying the visibility change; reconcile by readback'
    WHERE status = 'claimed' AND provider = prov AND site_key = site
      AND claimed_at < now() - make_interval(mins => stale);
    GET DIAGNOSTICS n = ROW_COUNT;
    RETURN jsonb_build_object('ok', true, 'recovered', n);
  END IF;

  IF act = 'claim_visibility' THEN
    IF coalesce(p->>'mode', 'pending') <> 'reconcile' THEN
      RETURN public.mp_catalog_visibility_worker(jsonb_build_object('action', 'claim', 'provider', prov,
                                                                    'site_key', site, 'actor', who));
    END IF;
    SELECT * INTO v FROM public.mp_catalog_visibility_requests
    WHERE status = 'uncertain' AND provider = prov AND site_key = site AND reconcile_attempts < 5
      AND (claimed_at IS NULL OR claimed_at <= clock_timestamp() - spacing)
    ORDER BY created_at LIMIT 1 FOR UPDATE SKIP LOCKED;
    IF NOT FOUND THEN RETURN '{}'::jsonb; END IF;
    SELECT * INTO e FROM public.ecommerce WHERE nocopk = v.ecommerce_id;
    SELECT * INTO m FROM public.mp_catalog_mappings WHERE ecommerce_id = v.ecommerce_id;
    IF btrim(coalesce(e.external_product_id, '')) IS DISTINCT FROM v.target_product_id
       OR nullif(btrim(coalesce(e.external_variation_id, '')), '') IS DISTINCT FROM v.variation_id
       OR nullif(btrim(coalesce(e.external_sku, '')), '') IS DISTINCT FROM v.sku
       OR m.source_key IS DISTINCT FROM v.source_key THEN
      UPDATE public.mp_catalog_visibility_requests
      SET status = 'failed', completed_at = clock_timestamp(), claim_token = NULL,
          error = 'Mapping identity changed after the request; check WooCommerce, then request the change again'
      WHERE request_id = v.request_id;
      RETURN jsonb_build_object('request_id', v.request_id, 'status', 'failed');
    END IF;
    tok := gen_random_uuid();
    UPDATE public.mp_catalog_visibility_requests
    SET status = 'claimed', claim_token = tok, claimed_at = clock_timestamp(),
        reconcile_attempts = reconcile_attempts + 1
    WHERE request_id = v.request_id;
    RETURN jsonb_build_object(
      'request_id', v.request_id, 'claim_token', tok, 'status', 'claimed', 'reconcile_only', true,
      'reconcile_attempts', v.reconcile_attempts + 1,
      'ecommerce_id', v.ecommerce_id, 'provider', v.provider, 'site_key', v.site_key,
      'target_product_id', v.target_product_id, 'variation_id', v.variation_id,
      'sku', v.sku, 'source_key', v.source_key, 'visibility', v.visibility,
      'visibility_revision', v.visibility_revision);
  END IF;

  IF act = 'claim_metadata_refresh' THEN
    -- A read-only refresh interrupted mid-run is simply run again.
    UPDATE public.mp_catalog_metadata_requests
    SET status = 'pending', claim_token = NULL
    WHERE status = 'claimed' AND provider = prov AND site_key = site
      AND claimed_at < now() - make_interval(mins => stale);
    SELECT * INTO md FROM public.mp_catalog_metadata_requests
    WHERE status = 'pending' AND provider = prov AND site_key = site
    ORDER BY created_at LIMIT 1 FOR UPDATE SKIP LOCKED;
    IF NOT FOUND THEN
      IF EXISTS (SELECT 1 FROM public.mp_catalog_metadata_requests
                 WHERE provider = prov AND site_key = site AND status = 'claimed') THEN
        RETURN jsonb_build_object('due', false, 'in_progress', true);
      END IF;
      max_age := least(greatest(coalesce((p->>'max_age_hours')::numeric, 12), 1),
                       public.mp_catalog_item_group_stale_hours());
      SELECT * INTO snap FROM public.mp_catalog_erp_item_group_snapshots
      WHERE provider = prov AND site_key = site ORDER BY observed_at DESC, snapshot_id DESC LIMIT 1;
      IF snap.snapshot_id IS NOT NULL AND snap.observed_at > now() - make_interval(secs => (max_age * 3600)::integer) THEN
        RETURN jsonb_build_object('due', false, 'observed_at', snap.observed_at);
      END IF;
      -- Back off 30 minutes after a failed scheduled attempt.
      IF EXISTS (SELECT 1 FROM public.mp_catalog_metadata_requests
                 WHERE provider = prov AND site_key = site AND status = 'failed'
                   AND completed_at > now() - interval '30 minutes') THEN
        RETURN jsonb_build_object('due', false, 'backoff', true, 'observed_at', snap.observed_at);
      END IF;
      INSERT INTO public.mp_catalog_metadata_requests (provider, site_key, trigger, requested_by, reason)
      VALUES (prov, site, 'schedule', left(who, 80),
              CASE WHEN snap.snapshot_id IS NULL THEN 'Initial Item Group load'
                   ELSE 'Scheduled refresh of a snapshot older than ' || max_age || ' hours' END)
      RETURNING * INTO md;
    END IF;
    tok := gen_random_uuid();
    UPDATE public.mp_catalog_metadata_requests
    SET status = 'claimed', claim_token = tok, claimed_at = clock_timestamp(), attempt = attempt + 1,
        previous_snapshot_id = (SELECT max(s.snapshot_id) FROM public.mp_catalog_erp_item_group_snapshots s
                                WHERE s.provider = prov AND s.site_key = site)
    WHERE request_id = md.request_id;
    RETURN jsonb_build_object('due', true, 'request_id', md.request_id, 'claim_token', tok,
                              'trigger', md.trigger, 'attempt', md.attempt + 1);
  END IF;

  -- complete_metadata_refresh / fail_metadata_refresh
  SELECT * INTO md FROM public.mp_catalog_metadata_requests
  WHERE request_id = (p->>'request_id')::uuid FOR UPDATE;
  IF NOT FOUND OR md.status <> 'claimed' OR md.claim_token IS DISTINCT FROM (p->>'claim_token')::uuid THEN
    RAISE EXCEPTION 'Item Group refresh % is not claimed by this run', p->>'request_id';
  END IF;
  IF act = 'fail_metadata_refresh' THEN
    UPDATE public.mp_catalog_metadata_requests
    SET status = 'failed', claim_token = NULL, completed_at = clock_timestamp(), error = coalesce(err, 'No detail')
    WHERE request_id = md.request_id;
    RETURN jsonb_build_object('ok', true, 'request_id', md.request_id, 'status', 'failed');
  END IF;
  SELECT * INTO snap FROM public.mp_catalog_erp_item_group_snapshots
  WHERE snapshot_id = (p->>'snapshot_id')::bigint AND provider = md.provider AND site_key = md.site_key;
  IF NOT FOUND OR snap.snapshot_id <= coalesce(md.previous_snapshot_id, 0) THEN
    RAISE EXCEPTION 'Record the Item Group snapshot for this refresh first';
  END IF;
  UPDATE public.mp_catalog_metadata_requests
  SET status = 'completed', claim_token = NULL, completed_at = clock_timestamp(), error = NULL,
      snapshot_id = snap.snapshot_id, group_count = jsonb_array_length(snap.item_groups)
  WHERE request_id = md.request_id;
  RETURN jsonb_build_object('ok', true, 'request_id', md.request_id, 'status', 'completed',
                            'snapshot_id', snap.snapshot_id, 'group_count', jsonb_array_length(snap.item_groups));
END;
$$;

REVOKE ALL ON public.mp_catalog_automation_status, public.mp_catalog_metadata_requests FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mp_catalog_automation_state(text, text, text),
  public.mp_catalog_request_progress(jsonb, jsonb),
  public.mp_catalog_request_view(jsonb, integer, jsonb),
  public.mp_catalog_metadata_state(text, text),
  public.mp_catalog_reword_blockers(jsonb),
  public.mp_catalog_readiness_099(bigint),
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
