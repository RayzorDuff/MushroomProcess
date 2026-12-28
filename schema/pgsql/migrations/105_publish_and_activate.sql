-- #145 / RootedOps #235: one operator authorization publishes and activates a product.
--
-- Additive and forward-only. Keeps the public mp_catalog_operator(jsonb) and
-- mp_catalog_worker(jsonb) signatures and their role grants; the 099 wrappers are
-- renamed to *_099 and are reachable only through the new wrappers.
--
-- An operator authorizes one mapping once: visibility, price, content approval and
-- compliance decisions. The existing automatic run then queues the existing
-- operations (creation or link verification, editorial check, publication,
-- activation) one after the other. Those operations, their ledgers, revision and
-- identity fences and readbacks are unchanged; this migration adds the
-- authorization, not a second request ledger. Progress is derived from those
-- ledgers, so continuing after a failure never repeats completed work.
--
-- The operator also chooses the ERPNext tax classification here. ERPNext supplies the
-- choices, checks that the operator may review, and keeps the review history; only its
-- readback is shown as the classification. No classification is ever assumed.
--
-- Limits: checkout tax enforcement and destination tax policies are unchanged. Draft ERPNext content is
-- published only when the operator approved exactly that content. An authorization
-- expires after seven days if the product is not active by then.
BEGIN;

DO $$
BEGIN
  IF to_regprocedure('public.mp_catalog_readiness_099(bigint)') IS NULL
     OR to_regprocedure('public.mp_catalog_operator_098(jsonb)') IS NULL
     OR to_regprocedure('public.mp_stock_publisher(jsonb)') IS NULL THEN
    RAISE EXCEPTION '105 requires migrations 099 and 104';
  END IF;
  IF to_regclass('public.mp_catalog_publish_authorizations') IS NOT NULL
     OR to_regprocedure('public.mp_catalog_operator_099(jsonb)') IS NOT NULL THEN
    RAISE EXCEPTION '105 publish and activate is already installed';
  END IF;
END;
$$;

CREATE TABLE public.mp_catalog_publish_authorizations (
  authorization_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  ecommerce_id bigint NOT NULL REFERENCES public.mp_catalog_mappings(ecommerce_id),
  provider text NOT NULL CHECK (provider = 'woocommerce'),
  site_key text NOT NULL CHECK (btrim(site_key) <> ''),
  request_key text UNIQUE CHECK (request_key IS NULL OR btrim(request_key) <> ''),
  input_digest text NOT NULL,
  authorized_by text NOT NULL CHECK (btrim(authorized_by) <> ''),
  note text,
  -- What the operator approved.
  visibility text NOT NULL CHECK (visibility IN ('visible', 'catalog', 'search', 'hidden')),
  approved_price numeric(12, 2) NOT NULL CHECK (approved_price > 0),
  approved_content jsonb CHECK (approved_content IS NULL OR approved_content ? 'editorial_hash' OR approved_content ? 'fields'),
  classification jsonb CHECK (classification IS NULL OR classification ? 'category'),
  acknowledged jsonb NOT NULL DEFAULT '[]' CHECK (jsonb_typeof(acknowledged) = 'array'),
  product jsonb CHECK (product IS NULL OR jsonb_typeof(product) = 'object'),
  target_product_id text,
  -- Derived progress, kept for display and audit.
  state text NOT NULL DEFAULT 'accepted'
    CHECK (state IN ('accepted', 'processing', 'waiting', 'needs_decision', 'failed', 'completed', 'cancelled', 'expired')),
  stage text NOT NULL DEFAULT 'products',
  message text,
  decisions jsonb NOT NULL DEFAULT '[]',
  outcome text CHECK (outcome IS NULL OR outcome IN ('available', 'active_no_stock')),
  authorized_at timestamptz NOT NULL DEFAULT now(),
  expires_at timestamptz NOT NULL DEFAULT now() + interval '7 days',
  updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  finished_at timestamptz,
  seq bigint GENERATED ALWAYS AS IDENTITY,
  CHECK ((outcome IS NOT NULL) = (state = 'completed'))
);
-- One authorization in progress per mapping.
CREATE UNIQUE INDEX uq_mp_catalog_publish_open ON public.mp_catalog_publish_authorizations (ecommerce_id)
  WHERE state IN ('accepted', 'processing', 'waiting');
CREATE INDEX ix_mp_catalog_publish_ec ON public.mp_catalog_publish_authorizations (ecommerce_id, seq DESC);

-- Which authorization queued a request, and what publication may rely on.
ALTER TABLE public.mp_catalog_requests
  ADD COLUMN authorization_id uuid REFERENCES public.mp_catalog_publish_authorizations(authorization_id);
ALTER TABLE public.mp_catalog_publication_requests
  ADD COLUMN authorization_id uuid REFERENCES public.mp_catalog_publish_authorizations(authorization_id),
  ADD COLUMN approved_content jsonb,
  ADD COLUMN approved_price text;

-- Tax classification. ERPNext owns the choices, the reviews and who may review. MushroomProcess keeps
-- the last answer it read, and the operator's request to record a choice.
CREATE TABLE public.mp_catalog_tax_options (
  provider text NOT NULL CHECK (provider = 'woocommerce'),
  site_key text NOT NULL CHECK (btrim(site_key) <> ''),
  options jsonb NOT NULL CHECK (jsonb_typeof(options) = 'array' AND jsonb_array_length(options) BETWEEN 1 AND 50),
  observed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (provider, site_key)
);
CREATE TABLE public.mp_catalog_classifications (
  ecommerce_id bigint PRIMARY KEY REFERENCES public.mp_catalog_mappings(ecommerce_id),
  erp_item_code text NOT NULL CHECK (btrim(erp_item_code) <> ''),
  current_review jsonb CHECK (current_review IS NULL OR current_review ? 'category'),
  scheduled_review jsonb CHECK (scheduled_review IS NULL OR scheduled_review ? 'category'),
  observed_at timestamptz,
  read_requested_at timestamptz,
  read_error text,
  read_failed_at timestamptz
);
CREATE TABLE public.mp_catalog_classification_requests (
  request_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  ecommerce_id bigint NOT NULL REFERENCES public.mp_catalog_mappings(ecommerce_id),
  provider text NOT NULL CHECK (provider = 'woocommerce'),
  site_key text NOT NULL CHECK (btrim(site_key) <> ''),
  erp_item_code text NOT NULL CHECK (btrim(erp_item_code) <> ''),
  category text NOT NULL CHECK (category ~ '^[a-z0-9_]{1,80}$'),
  label text NOT NULL,
  expected_review text NOT NULL DEFAULT '',
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'claimed', 'completed', 'uncertain', 'failed', 'cancelled')),
  reconcile_attempts integer NOT NULL DEFAULT 0 CHECK (reconcile_attempts >= 0),
  requested_by text NOT NULL CHECK (btrim(requested_by) <> ''),
  authorization_id uuid REFERENCES public.mp_catalog_publish_authorizations(authorization_id),
  claim_token uuid,
  claimed_at timestamptz,
  completed_at timestamptz,
  result jsonb,
  error text,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE UNIQUE INDEX uq_mp_catalog_classification_open ON public.mp_catalog_classification_requests (ecommerce_id)
  WHERE status IN ('pending', 'claimed', 'uncertain');
CREATE INDEX ix_mp_catalog_classification_ec ON public.mp_catalog_classification_requests (ecommerce_id, created_at DESC);

-- WordPress stores rich text with other markup than ERPNext, so the hashes of verified, equal content can
-- differ. Remember the verified pair: a stock readback that sees the same pair has not found drift.
ALTER TABLE public.mp_catalog_mappings
  ADD COLUMN editorial_verified_erp_hash text,
  ADD COLUMN editorial_verified_woo_hash text;
CREATE FUNCTION public.mp_catalog_editorial_equivalence() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF NEW.editorial_drift_status = 'in_sync' THEN
    NEW.editorial_verified_erp_hash := NEW.erp_editorial_hash;
    NEW.editorial_verified_woo_hash := NEW.woo_editorial_hash;
  ELSIF NEW.editorial_drift_detail IS NOT NULL AND NEW.editorial_drift_detail IS DISTINCT FROM OLD.editorial_drift_detail THEN
    -- A comparison of the content itself found a difference; the earlier pair no longer counts as equal.
    NEW.editorial_verified_erp_hash := NULL;
    NEW.editorial_verified_woo_hash := NULL;
  ELSIF NEW.editorial_drift_status = 'drift_detected'
        AND NEW.erp_editorial_hash = OLD.editorial_verified_erp_hash
        AND NEW.woo_editorial_hash = OLD.editorial_verified_woo_hash THEN
    NEW.editorial_drift_status := 'in_sync';
    NEW.editorial_drift_detail := NULL;
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER mp_catalog_editorial_equivalence
  BEFORE UPDATE OF editorial_drift_status, erp_editorial_hash, woo_editorial_hash ON public.mp_catalog_mappings
  FOR EACH ROW EXECUTE FUNCTION public.mp_catalog_editorial_equivalence();

-- What the page shows. Classification (reviewed in ERPNext) and checkout enforcement are separate facts.
CREATE FUNCTION public.mp_catalog_classification_state(p_ec bigint) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp SET jit = off AS $$
DECLARE
  e public.ecommerce%ROWTYPE;
  c public.mp_catalog_classifications%ROWTYPE;
  q public.mp_catalog_classification_requests%ROWTYPE;
  o public.mp_catalog_tax_options%ROWTYPE;
  tax jsonb := public.mp_catalog_tax_status(p_ec);
  code text;
  st text;
  open_request boolean;
  enforced boolean := coalesce((tax->>'enforced')::boolean, false);
BEGIN
  SELECT * INTO e FROM public.ecommerce WHERE nocopk = p_ec;
  -- A creation request reserves the Item code before ERPNext has the Item.
  code := CASE WHEN coalesce(e.external_product_id, '') ~ '^[1-9][0-9]*$' THEN nullif(btrim(coalesce(e.erp_item_code, '')), '') END;
  SELECT * INTO c FROM public.mp_catalog_classifications WHERE ecommerce_id = p_ec AND erp_item_code = code;
  SELECT * INTO q FROM public.mp_catalog_classification_requests WHERE ecommerce_id = p_ec ORDER BY created_at DESC LIMIT 1;
  SELECT * INTO o FROM public.mp_catalog_tax_options
  WHERE provider = lower(coalesce(e.provider, '')) AND site_key = coalesce(nullif(btrim(e.site_key), ''), 'danks.store');
  open_request := coalesce(q.status IN ('pending', 'claimed', 'uncertain'), false);
  st := CASE
    WHEN code IS NULL THEN 'no_item'
    WHEN c.read_failed_at IS NOT NULL AND (c.observed_at IS NULL OR c.read_failed_at > c.observed_at) THEN 'unavailable'
    WHEN c.observed_at IS NULL THEN 'not_loaded'
    WHEN c.current_review IS NOT NULL THEN 'classified'
    WHEN c.scheduled_review IS NOT NULL THEN 'scheduled'
    ELSE 'unclassified' END;
  RETURN jsonb_build_object(
    'state', st, 'erp_item_code', code, 'current', c.current_review, 'scheduled', c.scheduled_review,
    'observed_at', c.observed_at, 'reading', c.read_requested_at IS NOT NULL, 'read_error', c.read_error,
    'label', CASE st
      WHEN 'no_item' THEN 'There is no ERPNext Item yet. The classification is recorded when it is created.'
      WHEN 'unavailable' THEN 'ERPNext could not be read: ' || coalesce(c.read_error, 'no detail') || '. It is retried automatically.'
        || CASE WHEN c.current_review IS NOT NULL THEN ' Last read: ' || (c.current_review->>'label') || '.' ELSE '' END
      WHEN 'not_loaded' THEN CASE WHEN c.read_requested_at IS NOT NULL THEN 'Reading the classification from ERPNext.'
        ELSE 'The classification has not been read from ERPNext yet.' END
      WHEN 'classified' THEN (c.current_review->>'label') || ', effective ' || (c.current_review->>'effective_from')
        || ', reviewed by ' || coalesce(c.current_review->>'reviewer', 'unknown')
      WHEN 'scheduled' THEN 'Not classified yet.' ELSE 'Not classified in ERPNext. Choose a classification.' END
      || CASE WHEN c.scheduled_review IS NOT NULL THEN ' Changes to ' || (c.scheduled_review->>'label') || ' on '
        || (c.scheduled_review->>'effective_from') || '.' ELSE '' END,
    'options', coalesce(o.options, '[]'::jsonb), 'options_observed_at', o.observed_at,
    'options_message', CASE WHEN o.options IS NULL THEN 'The classifications have not been loaded from ERPNext yet. Choose Refresh Lists.' END,
    'request', CASE WHEN q.request_id IS NULL THEN NULL ELSE jsonb_build_object(
      'request_id', q.request_id, 'category', q.category, 'label', q.label, 'status', q.status, 'error', q.error,
      'requested_by', q.requested_by, 'created_at', q.created_at, 'completed_at', q.completed_at,
      'open', open_request, 'needs_review', q.status = 'uncertain' AND q.reconcile_attempts >= 5) END,
    'enforcement', jsonb_build_object('active', enforced, 'verified', enforced AND tax->>'issue' IS NULL,
      'label', CASE
        WHEN NOT enforced THEN 'Checkout tax enforcement is not active for this store. The classification is not a tax exemption.'
        WHEN tax->>'issue' IS NULL THEN 'Checkout enforces this classification.'
        ELSE 'Checkout tax enforcement is active, but has not verified this product yet (' || replace(tax->>'issue', '_', ' ') || ').' END));
END;
$$;

-- Queue one classification for ERPNext, or return the open request for the same choice.
CREATE FUNCTION public.mp_catalog_classify(p_ec bigint, p_category text, p_expected text, p_who text, p_auth uuid) RETURNS jsonb
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp SET jit = off AS $$
DECLARE
  e public.ecommerce%ROWTYPE;
  q public.mp_catalog_classification_requests%ROWTYPE;
  cls jsonb := public.mp_catalog_classification_state(p_ec);
  opt jsonb;
BEGIN
  SELECT * INTO e FROM public.ecommerce WHERE nocopk = p_ec;
  IF cls->>'erp_item_code' IS NULL THEN RAISE EXCEPTION 'Create or link the ERPNext Item first'; END IF;
  SELECT x INTO opt FROM jsonb_array_elements(cls->'options') x WHERE x->>'value' = p_category;
  IF opt IS NULL THEN RAISE EXCEPTION 'Choose a classification that ERPNext offers. Refresh the list if it is empty.'; END IF;
  SELECT * INTO q FROM public.mp_catalog_classification_requests
  WHERE ecommerce_id = p_ec AND status IN ('pending', 'claimed', 'uncertain') FOR UPDATE;
  IF FOUND THEN
    IF q.category <> p_category THEN
      RAISE EXCEPTION 'The classification % is still being saved. Wait for it to finish.', q.label;
    END IF;
    UPDATE public.mp_catalog_classification_requests
    SET authorization_id = coalesce(p_auth, authorization_id),
        reconcile_attempts = CASE WHEN status = 'uncertain' THEN 0 ELSE reconcile_attempts END
    WHERE request_id = q.request_id;
    RETURN jsonb_build_object('ok', true, 'duplicate', true, 'request_id', q.request_id, 'status', q.status);
  END IF;
  IF cls->>'state' = 'classified' AND cls->'scheduled' = 'null'::jsonb AND cls->'current'->>'category' = p_category THEN
    RETURN jsonb_build_object('ok', true, 'unchanged', true);
  END IF;
  INSERT INTO public.mp_catalog_classification_requests
    (ecommerce_id, provider, site_key, erp_item_code, category, label, expected_review, requested_by, authorization_id)
  VALUES (p_ec, 'woocommerce', coalesce(nullif(btrim(e.site_key), ''), 'danks.store'), cls->>'erp_item_code',
          p_category, opt->>'label', coalesce(p_expected, ''), p_who, p_auth)
  RETURNING * INTO q;
  RETURN jsonb_build_object('ok', true, 'duplicate', false, 'request_id', q.request_id, 'status', q.status);
END;
$$;

CREATE FUNCTION public.mp_catalog_request_classification_read(p_ec bigint) RETURNS void
LANGUAGE sql SET search_path = pg_catalog, pg_temp AS $$
  INSERT INTO public.mp_catalog_classifications AS c (ecommerce_id, erp_item_code, read_requested_at)
  SELECT p_ec, btrim(e.erp_item_code), clock_timestamp() FROM public.ecommerce e
  WHERE e.nocopk = p_ec AND nullif(btrim(coalesce(e.erp_item_code, '')), '') IS NOT NULL
  ON CONFLICT (ecommerce_id) DO UPDATE SET
    read_requested_at = coalesce(CASE WHEN c.erp_item_code = excluded.erp_item_code THEN c.read_requested_at END, excluded.read_requested_at),
    current_review = CASE WHEN c.erp_item_code = excluded.erp_item_code THEN c.current_review END,
    scheduled_review = CASE WHEN c.erp_item_code = excluded.erp_item_code THEN c.scheduled_review END,
    observed_at = CASE WHEN c.erp_item_code = excluded.erp_item_code THEN c.observed_at END,
    read_error = CASE WHEN c.erp_item_code = excluded.erp_item_code THEN c.read_error END,
    read_failed_at = CASE WHEN c.erp_item_code = excluded.erp_item_code THEN c.read_failed_at END,
    erp_item_code = excluded.erp_item_code;
$$;

-- Worker side: options, readbacks and recorded choices. It cannot choose a classification.
CREATE FUNCTION public.mp_catalog_classification_worker(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp SET jit = off AS $$
DECLARE
  act text := p->>'action';
  prov text := lower(coalesce(nullif(btrim(p->>'provider'), ''), 'woocommerce'));
  site text := coalesce(nullif(btrim(p->>'site_key'), ''), 'danks.store');
  q public.mp_catalog_classification_requests%ROWTYPE;
  cur jsonb := CASE WHEN jsonb_typeof(p->'result'->'current') = 'object' THEN p->'result'->'current' END;
  sched jsonb := CASE WHEN jsonb_typeof(p->'result'->'scheduled') = 'object' THEN p->'result'->'scheduled' END;
  item text := p->'result'->>'item';
  err text := nullif(left(btrim(coalesce(p->>'error', '')), 500), '');
  new_status text := p->>'status';
  tok uuid;
  n integer;
BEGIN
  IF act = 'record_tax_options' THEN
    IF jsonb_typeof(p->'options') IS DISTINCT FROM 'array' OR EXISTS (SELECT FROM jsonb_array_elements(p->'options') x
         WHERE coalesce(x->>'value', '') !~ '^[a-z0-9_]{1,80}$' OR nullif(btrim(coalesce(x->>'label', '')), '') IS NULL) THEN
      RAISE EXCEPTION 'Classification options with a value and a label are required';
    END IF;
    INSERT INTO public.mp_catalog_tax_options AS o (provider, site_key, options)
    VALUES (prov, site, (SELECT jsonb_agg(jsonb_build_object('value', x->>'value', 'label', btrim(x->>'label')) ORDER BY i)
                         FROM jsonb_array_elements(p->'options') WITH ORDINALITY t(x, i)))
    ON CONFLICT (provider, site_key) DO UPDATE SET options = excluded.options, observed_at = clock_timestamp();
    RETURN jsonb_build_object('ok', true);

  ELSIF act = 'classification_reads' THEN
    RETURN jsonb_build_object('reads', coalesce((SELECT jsonb_agg(jsonb_build_object('ecommerce_id', x.ecommerce_id, 'erp_item_code', x.erp_item_code))
      FROM (SELECT c.ecommerce_id, c.erp_item_code FROM public.mp_catalog_classifications c JOIN public.ecommerce e ON e.nocopk = c.ecommerce_id
            WHERE c.read_requested_at IS NOT NULL AND lower(e.provider) = prov AND coalesce(nullif(btrim(e.site_key), ''), 'danks.store') = site
              AND (c.read_failed_at IS NULL OR c.read_failed_at < clock_timestamp() - interval '45 seconds')
            ORDER BY c.read_requested_at LIMIT 10) x), '[]'::jsonb));

  ELSIF act = 'record_classification' THEN
    IF err IS NOT NULL THEN  -- keep the request open: it is retried
      UPDATE public.mp_catalog_classifications SET read_error = err, read_failed_at = clock_timestamp()
      WHERE ecommerce_id = (p->>'ecommerce_id')::bigint AND erp_item_code = p->>'erp_item_code';
      RETURN jsonb_build_object('ok', true);
    END IF;

  ELSIF act = 'claim_classification' THEN
    UPDATE public.mp_catalog_classification_requests
    SET status = 'uncertain', claim_token = NULL, error = 'Processing stopped before the outcome was recorded'
    WHERE status = 'claimed' AND provider = prov AND site_key = site
      AND claimed_at < now() - make_interval(mins => greatest(coalesce((p->>'stale_minutes')::integer, 15), 5));
    SELECT * INTO q FROM public.mp_catalog_classification_requests
    WHERE provider = prov AND site_key = site AND (status = 'pending' OR (status = 'uncertain' AND reconcile_attempts < 5
          AND claimed_at <= clock_timestamp() - interval '45 seconds'))
    ORDER BY created_at LIMIT 1 FOR UPDATE SKIP LOCKED;
    IF NOT FOUND THEN RETURN '{}'::jsonb; END IF;
    tok := gen_random_uuid();
    UPDATE public.mp_catalog_classification_requests
    SET status = 'claimed', claim_token = tok, claimed_at = clock_timestamp(),
        reconcile_attempts = reconcile_attempts + CASE WHEN q.status = 'uncertain' THEN 1 ELSE 0 END
    WHERE request_id = q.request_id;
    RETURN to_jsonb(q) || jsonb_build_object('status', 'claimed', 'claim_token', tok);

  ELSIF act = 'settle_classification' THEN
    SELECT * INTO q FROM public.mp_catalog_classification_requests WHERE request_id = (p->>'request_id')::uuid FOR UPDATE;
    IF NOT FOUND OR q.status <> 'claimed' OR q.claim_token IS DISTINCT FROM (p->>'claim_token')::uuid THEN
      RAISE EXCEPTION 'Classification request % is not claimed by this worker', p->>'request_id';
    END IF;
    IF new_status NOT IN ('completed', 'failed', 'uncertain') THEN RAISE EXCEPTION 'Unsupported classification outcome'; END IF;
    IF new_status = 'completed' AND (item IS DISTINCT FROM q.erp_item_code
         OR q.category NOT IN (coalesce(cur->>'category', ''), coalesce(sched->>'category', ''))) THEN
      RAISE EXCEPTION 'The ERPNext readback does not show the chosen classification';
    END IF;
    UPDATE public.mp_catalog_classification_requests
    SET status = new_status, claim_token = NULL, result = p->'result',
        error = CASE WHEN new_status <> 'completed' THEN coalesce(err, 'No detail') END,
        completed_at = CASE WHEN new_status <> 'uncertain' THEN clock_timestamp() END
    WHERE request_id = q.request_id;
    IF new_status = 'completed' THEN
      INSERT INTO public.mp_catalog_mapping_revisions (ecommerce_id, revision, action, actor, reason, after_state, receipt_id)
      SELECT q.ecommerce_id, m.revision, 'tax_classification_saved', q.requested_by, 'ERPNext tax classification: ' || q.label,
             jsonb_build_object('current', cur, 'scheduled', sched, 'outcome', p->>'outcome'), q.request_id::text
      FROM public.mp_catalog_mappings m WHERE m.ecommerce_id = q.ecommerce_id;
    END IF;
  ELSE
    RAISE EXCEPTION 'Unsupported classification action';
  END IF;

  -- An authoritative readback belongs to the ERPNext Item, so it applies to every mapping of that Item.
  IF item IS NOT NULL THEN
    IF (cur IS NOT NULL AND nullif(cur->>'review_id', '') IS NULL) OR (sched IS NOT NULL AND nullif(sched->>'review_id', '') IS NULL) THEN
      RAISE EXCEPTION 'Incomplete classification readback';
    END IF;
    INSERT INTO public.mp_catalog_classifications (ecommerce_id, erp_item_code, current_review, scheduled_review, observed_at)
    SELECT m.ecommerce_id, item, cur, sched, clock_timestamp()
    FROM public.mp_catalog_mappings m JOIN public.ecommerce e ON e.nocopk = m.ecommerce_id
    WHERE btrim(coalesce(e.erp_item_code, '')) = item AND lower(e.provider) = prov
      AND coalesce(nullif(btrim(e.site_key), ''), 'danks.store') = site
    ON CONFLICT (ecommerce_id) DO UPDATE SET erp_item_code = excluded.erp_item_code, current_review = excluded.current_review,
      scheduled_review = excluded.scheduled_review, observed_at = excluded.observed_at,
      read_requested_at = NULL, read_error = NULL, read_failed_at = NULL;
    GET DIAGNOSTICS n = ROW_COUNT;
  END IF;
  RETURN jsonb_build_object('ok', true, 'mappings', coalesce(n, 0), 'status', new_status);
END;
$$;

ALTER FUNCTION public.mp_catalog_operator(jsonb) RENAME TO mp_catalog_operator_099;
ALTER FUNCTION public.mp_catalog_worker(jsonb) RENAME TO mp_catalog_worker_099;
REVOKE ALL ON FUNCTION public.mp_catalog_operator_099(jsonb), public.mp_catalog_worker_099(jsonb) FROM PUBLIC;
DO $$
DECLARE r text;
BEGIN
  FOREACH r IN ARRAY ARRAY['mp_catalog_operator', 'mp_catalog_worker', 'mp_shipping_operator', 'mp_shipping_worker'] LOOP
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = r) THEN
      EXECUTE format('REVOKE ALL ON FUNCTION public.mp_catalog_operator_099(jsonb), public.mp_catalog_worker_099(jsonb) FROM %I', r);
    END IF;
  END LOOP;
END $$;

-- What is still missing for one mapping, and the next existing operation to queue.
-- Without an authorization (p_auth NULL) it reports what the operator must decide.
CREATE FUNCTION public.mp_catalog_publish_plan(p_ec bigint, p_auth uuid, p_ready jsonb DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp SET jit = off AS $$
DECLARE
  r jsonb := coalesce(p_ready, public.mp_catalog_readiness_099(p_ec));
  a public.mp_catalog_publish_authorizations%ROWTYPE;
  e public.ecommerce%ROWTYPE;
  m public.mp_catalog_mappings%ROWTYPE;
  own_c public.mp_catalog_requests%ROWTYPE;
  own_check public.mp_catalog_publication_requests%ROWTYPE;
  own_pub public.mp_catalog_publication_requests%ROWTYPE;
  fresh public.mp_catalog_publication_requests%ROWTYPE;
  own_cls public.mp_catalog_classification_requests%ROWTYPE;
  cls jsonb := public.mp_catalog_classification_state(p_ec);
  obs jsonb;
  q jsonb;
  has_remote boolean;
  verified boolean;
  active boolean;
  published boolean;
  tax_wait jsonb;
  advisory jsonb;
  hard text;
  left_over text;
  decisions jsonb := '[]'::jsonb;
  c_state text;
  st text := 'processing';
  stg text;
  nxt text;
  msg text;
  outc text;
BEGIN
  SELECT * INTO e FROM public.ecommerce WHERE nocopk = p_ec;
  SELECT * INTO m FROM public.mp_catalog_mappings WHERE ecommerce_id = p_ec;
  IF p_auth IS NOT NULL THEN
    SELECT * INTO STRICT a FROM public.mp_catalog_publish_authorizations WHERE authorization_id = p_auth;
    SELECT * INTO own_c FROM public.mp_catalog_requests WHERE authorization_id = p_auth
      ORDER BY created_at DESC, attempt DESC LIMIT 1;
    SELECT * INTO own_check FROM public.mp_catalog_publication_requests
      WHERE authorization_id = p_auth AND request_kind = 'editorial_check' ORDER BY created_at DESC, attempt DESC LIMIT 1;
    SELECT * INTO own_pub FROM public.mp_catalog_publication_requests
      WHERE authorization_id = p_auth AND request_kind = 'publish_product' ORDER BY created_at DESC, attempt DESC LIMIT 1;
    SELECT * INTO fresh FROM public.mp_catalog_publication_requests
      WHERE authorization_id = p_auth AND status = 'completed' ORDER BY completed_at DESC LIMIT 1;
    obs := fresh.result;
    SELECT * INTO own_cls FROM public.mp_catalog_classification_requests
      WHERE authorization_id = p_auth ORDER BY created_at DESC LIMIT 1;
  ELSE
    obs := public.mp_catalog_editorial_observation(p_ec);
  END IF;
  has_remote := coalesce(e.external_product_id, '') ~ '^[1-9][0-9]*$';
  verified := coalesce((r->'identity'->>'verified')::boolean, false);
  active := m.lifecycle_state = 'active';
  c_state := coalesce(obs->>'erp_publication_status', nullif(m.erp_publication_status, ''));
  published := coalesce((r->'storefront'->>'published')::boolean, false) AND c_state = 'Published'
    AND m.editorial_drift_status = 'in_sync' AND r->'visibility'->>'visibility_status' = 'in_sync';

  -- Commercial decisions. Advisory items that this workflow resolves itself are not decisions.
  SELECT coalesce(jsonb_agg(x), '[]'::jsonb) INTO advisory
  FROM jsonb_array_elements(coalesce(r->'activation'->'advisory', '[]'::jsonb)) x
  WHERE x->>'code' NOT IN ('visibility_undeclared', 'woo_not_published', 'erp_content_draft',
                            'tax_unverified', 'tax_not_enforced');  -- the classification below decides these
  SELECT coalesce(jsonb_agg(x || jsonb_build_object('kind', 'external')), '[]'::jsonb) INTO tax_wait
  FROM jsonb_array_elements(coalesce(r->'blockers', '[]'::jsonb)) x WHERE x->>'code' LIKE 'tax\_%';
  SELECT string_agg(x->>'message', ' ') INTO hard
  FROM jsonb_array_elements(coalesce(r->'blockers', '[]'::jsonb)) x
  WHERE x->>'code' IN ('inventory_item', 'specification_review', 'pool_owned', 'duplicate_identity', 'stale_shutdown');

  SELECT decisions || coalesce(jsonb_agg(x || jsonb_build_object('kind', 'acknowledge')), '[]'::jsonb) INTO decisions
  FROM jsonb_array_elements(advisory) x
  WHERE a.authorization_id IS NULL OR NOT a.acknowledged ? (x->>'code');
  IF has_remote AND obs IS NOT NULL THEN
    IF c_state = 'Draft' AND (a.approved_content IS NULL
        OR (a.approved_content ? 'editorial_hash' AND a.approved_content->>'editorial_hash' IS DISTINCT FROM obs->>'erp_editorial_hash')) THEN
      decisions := decisions || jsonb_build_object('code', 'content_approval', 'kind', 'approve', 'message',
        CASE WHEN a.approved_content IS NULL
          THEN 'The ERPNext content "' || coalesce(obs->>'erp_public_title', '') || '" is a draft. Review it and approve it.'
          ELSE 'The ERPNext content changed after it was approved. Review it and approve it again.' END);
    ELSIF c_state = 'Retired' THEN
      decisions := decisions || jsonb_build_object('code', 'content_retired', 'kind', 'correct', 'message',
        'The ERPNext content is Retired. Set it to Draft or Published in ERPNext.');
    END IF;
    IF obs->>'erp_price' IS NULL THEN
      decisions := decisions || jsonb_build_object('code', 'price_missing', 'kind', 'correct', 'message',
        'ERPNext has no single selling price for this item. Correct the Item Price in ERPNext.');
    ELSIF NOT coalesce((obs->>'price_matches')::boolean, false) THEN
      decisions := decisions || jsonb_build_object('code', 'price_mismatch', 'kind', 'correct', 'message',
        'ERPNext price ' || (obs->>'erp_price') || ' differs from WooCommerce price ' || coalesce(obs->>'woo_price', '(none)') || '. Correct the wrong one.');
    ELSIF a.authorization_id IS NOT NULL AND (obs->>'erp_price')::numeric <> a.approved_price THEN
      decisions := decisions || jsonb_build_object('code', 'price_approval', 'kind', 'approve', 'message',
        'The price in ERPNext and WooCommerce is ' || (obs->>'erp_price') || ', not the approved ' || a.approved_price::text || '. Approve this price or correct it in both.');
    END IF;
  END IF;

  IF p_auth IS NULL AND NOT active AND cls->>'state' <> 'classified' THEN
    decisions := decisions || jsonb_build_object('code', 'classification_' || (cls->>'state'),
      'kind', CASE WHEN cls->>'state' IN ('unclassified', 'no_item') THEN 'classify' ELSE 'external' END,
      'message', CASE cls->>'state' WHEN 'no_item' THEN 'Choose the tax classification.' ELSE cls->>'label' END);
  END IF;
  IF p_auth IS NULL THEN
    RETURN jsonb_build_object('decisions', decisions || tax_wait, 'hard', hard, 'observation', obs,
                              'content_status', c_state, 'published', published);
  END IF;

  -- First unfinished step.
  IF m.abandoned_at IS NOT NULL OR m.lifecycle_state = 'disabled' THEN
    st := 'failed'; stg := 'products';
    msg := 'The mapping was ' || CASE WHEN m.abandoned_at IS NOT NULL THEN 'abandoned' ELSE 'disabled' END || '; publication stopped.';
  ELSIF a.target_product_id IS NOT NULL AND a.target_product_id IS DISTINCT FROM btrim(coalesce(e.external_product_id, '')) THEN
    st := 'failed'; stg := 'products'; msg := 'The linked WooCommerce product changed after the authorization. Review it and authorize again.';
  ELSIF hard IS NOT NULL THEN
    st := 'failed'; stg := 'products'; msg := hard;
  END IF;

  IF stg IS NULL THEN
    SELECT x.value INTO q FROM jsonb_each(coalesce(r->'requests', '{}'::jsonb)) x
    WHERE x.key IN ('creation', 'link', 'publication', 'visibility') AND x.value->>'status' IN ('pending', 'claimed', 'uncertain')
    ORDER BY array_position(ARRAY['creation', 'link', 'publication', 'visibility'], x.key) LIMIT 1;
    IF q IS NOT NULL THEN
      stg := CASE q->>'request_kind' WHEN 'editorial_check' THEN 'content' WHEN 'publish_product' THEN 'publication'
                                     WHEN 'apply_visibility' THEN 'publication' ELSE 'products' END;
      IF coalesce((q->>'needs_review')::boolean, false) THEN
        st := 'failed';
        msg := (q->>'label') || ': automatic reconciliation stopped (' || coalesce(q->>'error', 'no detail')
          || '). Publish & Activate again to check it once more; what WooCommerce already has is not written again.';
      ELSE
        msg := (q->>'label') || ': ' || coalesce(q->'progress'->>'label', q->>'status');
      END IF;
    END IF;
  END IF;

  IF stg IS NULL AND r->'visibility'->>'intended_visibility' IS DISTINCT FROM a.visibility THEN
    stg := 'products'; nxt := 'declare_visibility';
  END IF;
  IF stg IS NULL AND (NOT has_remote OR NOT verified) THEN
    stg := 'products';
    IF own_c.status IN ('failed', 'cancelled') THEN
      st := 'failed'; msg := public.mp_catalog_request_label(own_c.request_kind) || ' failed: ' || coalesce(own_c.error, 'no detail');
    ELSIF has_remote THEN
      nxt := 'verify_identity';
    ELSIF a.product IS NULL THEN
      st := 'needs_decision';
      decisions := jsonb_build_array(jsonb_build_object('code', 'product_information', 'kind', 'approve',
        'message', 'Enter the title, price and ERPNext Item Group of the new product.'));
    ELSE
      nxt := 'create_products';
    END IF;
  END IF;
  IF stg IS NULL AND obs IS NULL THEN
    stg := 'content';
    IF own_check.status IN ('failed', 'cancelled') THEN
      st := 'failed'; msg := 'Content and price check failed: ' || coalesce(own_check.error, 'no detail');
    ELSE
      nxt := 'check_content';
    END IF;
  END IF;
  IF stg IS NULL AND jsonb_array_length(decisions) > 0 THEN
    st := 'needs_decision';
    stg := CASE WHEN decisions->0->>'kind' = 'acknowledge' THEN 'compliance' ELSE 'content' END;
  END IF;
  -- Tax classification: read it from ERPNext, record the operator's choice, and read it back.
  IF stg IS NULL AND (NOT active OR a.classification IS NOT NULL) THEN
    IF coalesce((cls->'request'->>'open')::boolean, false) THEN
      stg := 'compliance';
      IF (cls->'request'->>'needs_review')::boolean THEN
        st := 'failed'; msg := 'The classification could not be confirmed: ' || coalesce(cls->'request'->>'error', 'no detail');
      ELSE
        msg := 'Saving the classification ' || (cls->'request'->>'label') || ' in ERPNext.';
      END IF;
    ELSIF own_cls.status IN ('failed', 'cancelled') THEN
      stg := 'compliance'; st := 'failed'; msg := 'The classification was not saved: ' || coalesce(own_cls.error, 'cancelled');
    ELSIF coalesce((cls->>'observed_at')::timestamptz < a.authorized_at, true) THEN
      stg := 'compliance';
      IF NOT coalesce((cls->>'reading')::boolean, false) THEN nxt := 'read_classification';
      ELSIF cls->>'state' = 'unavailable' THEN st := 'waiting'; msg := cls->>'label';
      ELSE msg := 'Reading the classification from ERPNext.'; END IF;
    ELSIF a.classification IS NOT NULL AND a.classification->>'category' NOT IN
          (coalesce(cls->'current'->>'category', ''), coalesce(cls->'scheduled'->>'category', '')) THEN
      stg := 'compliance';
      IF own_cls.status = 'completed' THEN
        st := 'failed'; msg := 'The classification changed in ERPNext after it was saved. Review it, then authorize again.';
      ELSE
        nxt := 'classify';
      END IF;
    ELSIF NOT active AND cls->>'state' = 'unclassified' THEN
      stg := 'compliance'; st := 'needs_decision';
      decisions := jsonb_build_array(jsonb_build_object('code', 'classification_unclassified', 'kind', 'classify',
        'message', 'The product is not classified in ERPNext. Choose the tax classification.'));
    ELSIF NOT active AND cls->>'state' = 'scheduled' THEN
      stg := 'compliance'; st := 'waiting'; msg := (cls->>'label') || ' Publication continues then.';
    END IF;
  END IF;
  IF stg IS NULL AND NOT active AND jsonb_array_length(tax_wait) > 0 THEN
    st := 'waiting'; stg := 'compliance'; decisions := tax_wait;
    SELECT string_agg(x->>'message', ' ') || ' Publication continues automatically afterwards.' INTO msg
    FROM jsonb_array_elements(tax_wait) x;
  END IF;
  IF stg IS NULL AND NOT published THEN
    stg := 'publication';
    IF own_pub.status IN ('failed', 'cancelled') THEN
      st := 'failed'; msg := 'Storefront publication failed: ' || coalesce(own_pub.error, 'no detail');
    ELSIF own_pub.status = 'completed' THEN
      st := 'failed'; msg := 'The storefront changed after it was published. Review the product in WooCommerce, then authorize again.';
    ELSE
      nxt := 'publish';
    END IF;
  END IF;
  IF stg IS NULL AND NOT active THEN
    stg := 'activation';
    SELECT string_agg(x->>'message', ' ') INTO left_over FROM jsonb_array_elements(r->'activation'->'blocking') x;
    IF left_over IS NOT NULL THEN st := 'failed'; msg := left_over; ELSE nxt := 'activate'; END IF;
  END IF;
  IF stg IS NULL THEN
    stg := 'storefront';
    IF r->'storefront'->>'state' = 'done' THEN
      st := 'completed'; outc := 'available'; msg := r->'storefront'->>'detail';
    ELSIF m.sync_paused THEN
      st := 'waiting'; msg := 'Stock synchronization is paused. Resume it under Advanced Administration.';
    ELSIF m.last_sync_error IS NOT NULL THEN
      st := 'waiting'; msg := 'Stock publication reported: ' || m.last_sync_error || ' It is retried automatically.';
    ELSIF m.last_synced_at >= a.authorized_at AND coalesce(m.last_verified_stock, 0) = 0 THEN
      st := 'completed'; outc := 'active_no_stock';
      msg := 'Published and active, but there is no sellable stock. It becomes available when stock is added.';
    ELSIF coalesce(m.last_verified_stock, 0) > 0 THEN
      st := 'waiting'; msg := r->'storefront'->>'detail';
    ELSE
      st := 'waiting'; msg := 'Published and active. Waiting for stock to be published and read back.';
    END IF;
  END IF;
  IF st IN ('processing', 'waiting') AND NOT active AND a.expires_at <= now() THEN
    st := 'expired'; nxt := NULL; msg := 'The authorization expired before the product was active. Review it and authorize again.';
  END IF;
  IF st = 'needs_decision' THEN
    SELECT string_agg(x->>'message', ' ') INTO msg FROM jsonb_array_elements(decisions) x;
  ELSIF st <> 'waiting' THEN
    decisions := '[]'::jsonb;
  END IF;
  RETURN jsonb_build_object('state', st, 'stage', stg, 'next', nxt, 'message', msg, 'decisions', decisions, 'outcome', outc);
END;
$$;

-- Queue the next existing operation(s) for one authorization, in the operator's name.
-- p_raise: an error stops the caller (operator submission) instead of being recorded.
CREATE FUNCTION public.mp_catalog_publish_advance(p_auth uuid, p_raise boolean) RETURNS jsonb
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp SET jit = off AS $$
DECLARE
  a public.mp_catalog_publish_authorizations%ROWTYPE;
  e public.ecommerce%ROWTYPE;
  m public.mp_catalog_mappings%ROWTYPE;
  plan jsonb;
  res jsonb;
  base jsonb;
  why text;
  err text;
  vrev bigint;
BEGIN
  SELECT * INTO a FROM public.mp_catalog_publish_authorizations WHERE authorization_id = p_auth FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Unknown publication authorization'; END IF;
  IF a.state NOT IN ('accepted', 'processing', 'waiting') THEN
    RETURN jsonb_build_object('authorization_id', p_auth, 'ecommerce_id', a.ecommerce_id, 'state', a.state, 'stage', a.stage);
  END IF;
  why := 'Publish & Activate ' || p_auth::text || coalesce(': ' || a.note, '');
  FOR i IN 1..8 LOOP
    plan := public.mp_catalog_publish_plan(a.ecommerce_id, p_auth);
    EXIT WHEN plan->>'next' IS NULL;
    SELECT * INTO e FROM public.ecommerce WHERE nocopk = a.ecommerce_id;
    SELECT * INTO m FROM public.mp_catalog_mappings WHERE ecommerce_id = a.ecommerce_id;
    base := jsonb_build_object('operator', a.authorized_by, 'reason', why, 'ecommerce_id', a.ecommerce_id,
                               'expected_revision', m.revision);
    BEGIN
      CASE plan->>'next'
        WHEN 'declare_visibility' THEN
          SELECT coalesce(max(visibility_revision), 0) INTO vrev FROM public.mp_catalog_visibility WHERE ecommerce_id = a.ecommerce_id;
          PERFORM public.mp_catalog_visibility(base || jsonb_build_object('action', 'set', 'visibility', a.visibility,
                                                                         'expected_visibility_revision', vrev));
        WHEN 'create_products' THEN
          res := public.mp_catalog_operator_099(base || jsonb_build_object('action', 'request_creation',
            'product', a.product || jsonb_build_object('price', a.approved_price::text, 'catalog_visibility', a.visibility)));
          UPDATE public.mp_catalog_requests
          SET authorization_id = p_auth,
              payload = payload || jsonb_strip_nulls(jsonb_build_object(
                'full_description', nullif(btrim(coalesce(a.product->>'full_description', '')), '')))
          WHERE request_id = (res->>'request_id')::uuid;
        WHEN 'verify_identity' THEN
          res := public.mp_catalog_operator_099(base || jsonb_build_object('action', 'request_link_verification',
            'external_product_id', e.external_product_id, 'external_variation_id', e.external_variation_id,
            'external_sku', e.external_sku, 'erp_item_code', e.erp_item_code, 'source_key', m.source_key,
            'confirm_source_key_write', true));
          UPDATE public.mp_catalog_requests SET authorization_id = p_auth WHERE request_id = (res->>'request_id')::uuid;
        WHEN 'check_content' THEN
          res := public.mp_catalog_operator_099(base || jsonb_build_object('action', 'request_editorial_check'));
          UPDATE public.mp_catalog_publication_requests SET authorization_id = p_auth
          WHERE request_id = (res->>'request_id')::uuid;
        WHEN 'read_classification' THEN
          PERFORM public.mp_catalog_request_classification_read(a.ecommerce_id);
        WHEN 'classify' THEN
          PERFORM public.mp_catalog_classify(a.ecommerce_id, a.classification->>'category',
                                             a.classification->>'expected_review', a.authorized_by, p_auth);
        WHEN 'publish' THEN
          res := public.mp_catalog_operator_099(base || jsonb_build_object('action', 'request_publication', 'confirm_publication', true));
          UPDATE public.mp_catalog_publication_requests
          SET authorization_id = p_auth, approved_content = a.approved_content, approved_price = a.approved_price::text
          WHERE request_id = (res->>'request_id')::uuid;
        WHEN 'activate' THEN
          PERFORM public.mp_catalog_operator_099(base || jsonb_build_object('action', 'activate',
            'confirmed_live_impact', true,
            -- The plan reaches activation only with a classification read back from ERPNext.
            'acknowledged_warnings', a.acknowledged || '["tax_unverified", "tax_not_enforced"]'::jsonb));
      END CASE;
      UPDATE public.mp_catalog_publish_authorizations
      SET target_product_id = coalesce(target_product_id, nullif(btrim(coalesce(e.external_product_id, '')), ''))
      WHERE authorization_id = p_auth;
    EXCEPTION
      WHEN deadlock_detected OR serialization_failure OR lock_not_available OR query_canceled THEN RAISE;
      WHEN OTHERS THEN
        IF p_raise THEN RAISE; END IF;
        GET STACKED DIAGNOSTICS err = MESSAGE_TEXT;
        plan := jsonb_build_object('state', 'failed', 'stage', plan->>'stage', 'message', left(err, 500), 'decisions', '[]'::jsonb);
        EXIT;
    END;
  END LOOP;
  UPDATE public.mp_catalog_publish_authorizations
  SET state = plan->>'state', stage = plan->>'stage', message = left(plan->>'message', 1000),
      decisions = plan->'decisions', outcome = plan->>'outcome', updated_at = clock_timestamp(),
      finished_at = CASE WHEN plan->>'state' IN ('accepted', 'processing', 'waiting') THEN NULL ELSE clock_timestamp() END
  WHERE authorization_id = p_auth
    AND (state, stage, coalesce(message, ''), decisions) IS DISTINCT FROM
        (plan->>'state', plan->>'stage', coalesce(left(plan->>'message', 1000), ''), plan->'decisions');
  IF FOUND AND plan->>'state' NOT IN ('processing', 'waiting') THEN
    INSERT INTO public.mp_catalog_mapping_revisions
      (ecommerce_id, revision, action, actor, reason, before_state, after_state, receipt_id)
    SELECT a.ecommerce_id, mm.revision, 'publish_and_activate_' || (plan->>'state'), a.authorized_by, why,
           jsonb_build_object('state', a.state, 'stage', a.stage), plan - 'next', p_auth::text
    FROM public.mp_catalog_mappings mm WHERE mm.ecommerce_id = a.ecommerce_id;
  END IF;
  RETURN jsonb_build_object('authorization_id', p_auth, 'ecommerce_id', a.ecommerce_id) || (plan - 'next');
END;
$$;

-- The simplified operator view: inputs, decisions, six business steps and the last authorization.
CREATE FUNCTION public.mp_catalog_publish_view(p_ec bigint, p_ready jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp SET jit = off AS $$
DECLARE
  a public.mp_catalog_publish_authorizations%ROWTYPE;
  e public.ecommerce%ROWTYPE;
  m public.mp_catalog_mappings%ROWTYPE;
  cq public.mp_catalog_requests%ROWTYPE;
  plan jsonb;
  has_remote boolean;
  keys text[] := ARRAY['products', 'content', 'compliance', 'publication', 'activation', 'storefront'];
  open_auth boolean;
  available boolean := p_ready->'storefront'->>'state' = 'done';
  issue text;
  steps jsonb;
  missing jsonb;
BEGIN
  SELECT * INTO e FROM public.ecommerce WHERE nocopk = p_ec;
  SELECT * INTO m FROM public.mp_catalog_mappings WHERE ecommerce_id = p_ec;
  IF m.ecommerce_id IS NULL THEN RETURN NULL; END IF;
  SELECT * INTO a FROM public.mp_catalog_publish_authorizations WHERE ecommerce_id = p_ec ORDER BY seq DESC LIMIT 1;
  SELECT * INTO cq FROM public.mp_catalog_requests
  WHERE ecommerce_id = p_ec AND request_kind = 'create_new_product' ORDER BY created_at DESC, attempt DESC LIMIT 1;
  plan := public.mp_catalog_publish_plan(p_ec, NULL, p_ready);
  has_remote := coalesce(e.external_product_id, '') ~ '^[1-9][0-9]*$';
  open_auth := coalesce(a.state IN ('accepted', 'processing', 'waiting'), false);
  issue := CASE
    WHEN lower(coalesce(e.provider, '')) <> 'woocommerce' THEN 'Only WooCommerce products can be published here.'
    WHEN m.abandoned_at IS NOT NULL THEN 'This draft was abandoned.'
    WHEN m.lifecycle_state = 'disabled' THEN 'This mapping was disabled. Review it and re-enable it under Advanced Administration first.'
    WHEN nullif(btrim(coalesce(e.external_variation_id, '')), '') IS NOT NULL
      THEN 'This is a product variation. Publish its parent product in WooCommerce, then activate it under Advanced Administration.'
    WHEN open_auth THEN 'Publication is already in progress.'
    WHEN plan->>'hard' IS NOT NULL THEN plan->>'hard' END;

  SELECT jsonb_agg(jsonb_build_object('key', k.key, 'label', k.label, 'state', CASE
      WHEN k.done THEN 'done'
      WHEN a.stage = k.key AND a.state IN ('accepted', 'processing') THEN 'in_progress'
      WHEN a.stage = k.key AND a.state = 'waiting' THEN 'waiting'
      WHEN a.stage = k.key AND a.state IN ('needs_decision', 'failed', 'expired') THEN 'attention'
      ELSE 'pending' END) ORDER BY k.n) INTO steps
  FROM (VALUES
    (1, keys[1], 'Products created or verified in ERPNext and WooCommerce',
      has_remote AND coalesce((p_ready->'identity'->>'verified')::boolean, false)),
    (2, keys[2], 'Content and price approved', has_remote AND plan->>'content_status' = 'Published'
      AND coalesce((plan->'observation'->>'price_matches')::boolean, false)),
    (3, keys[3], 'Tax and compliance decided', m.lifecycle_state = 'active' OR (has_remote AND NOT EXISTS (
      SELECT 1 FROM jsonb_array_elements(plan->'decisions') d
      WHERE d->>'kind' IN ('external', 'classify') OR (d->>'kind' = 'acknowledge' AND NOT (coalesce(open_auth AND a.acknowledged ? (d->>'code'), false)))))),
    (4, keys[4], 'Published in WooCommerce and read back', coalesce((plan->>'published')::boolean, false)),
    (5, keys[5], 'Activated for stock and orders', m.lifecycle_state = 'active'),
    (6, keys[6], 'Available to customers', available)
  ) k(n, key, label, done);

  SELECT coalesce(jsonb_agg(d->>'message'), '[]'::jsonb) INTO missing FROM jsonb_array_elements(plan->'decisions') d;
  RETURN jsonb_build_object(
    'mode', CASE WHEN has_remote THEN 'existing_product' ELSE 'new_product' END,
    'can_submit', issue IS NULL,
    'issue', issue,
    'steps', steps,
    'decisions', plan->'decisions',
    'technical', jsonb_build_object('ready', m.lifecycle_state = 'active' OR coalesce((p_ready->>'ready_to_activate')::boolean, false),
      'missing', CASE WHEN m.lifecycle_state = 'active' THEN '[]'::jsonb ELSE
        coalesce((SELECT jsonb_agg(b->>'message') FROM jsonb_array_elements(p_ready->'blockers') b WHERE b->>'code' NOT LIKE 'tax\_%'), '[]'::jsonb) END),
    'commercial', jsonb_build_object('ready', jsonb_array_length(plan->'decisions') = 0 AND coalesce((plan->>'published')::boolean, false),
      'missing', missing || CASE WHEN coalesce((plan->>'published')::boolean, false) THEN '[]'::jsonb
                                 ELSE '["The storefront product is not published with the approved content and visibility."]'::jsonb END),
    'defaults', jsonb_build_object(
      'title', coalesce(m.erp_public_title, a.product->>'public_title', cq.payload->>'public_title'),
      'price', coalesce(plan->'observation'->>'erp_price', a.approved_price::text, cq.payload->>'price'),
      'visibility', coalesce(p_ready->'visibility'->>'intended_visibility', a.visibility),
      'item_group', coalesce(a.product->>'category', cq.payload->>'category'),
      'short_description', a.product->>'short_description', 'full_description', a.product->>'full_description',
      'content_status', plan->>'content_status',
      'content_hash', coalesce(plan->'observation'->>'erp_editorial_hash', m.erp_editorial_hash),
      'changed_fields', plan->'observation'->'changed_fields'),
    'availability', jsonb_build_object('available', available, 'detail', p_ready->'storefront'->>'detail',
      'verified_at', m.last_synced_at, 'stock', m.last_verified_stock),
    -- What was verified, and what the latest check saw even when it did not match.
    'remote_state', jsonb_build_object(
      'verified', CASE WHEN m.woo_status IS NULL THEN NULL ELSE jsonb_build_object('woo_status', m.woo_status,
        'editorial', m.editorial_drift_status, 'visibility', p_ready->'visibility'->>'remote_visibility',
        'observed_at', (SELECT max(x.completed_at) FROM public.mp_catalog_publication_requests x WHERE x.ecommerce_id = p_ec AND x.status = 'completed')) END,
      'observed', (SELECT jsonb_build_object('woo_status', x.result->>'woo_status', 'editorial', x.result->>'editorial_drift_status',
          'visibility', x.result->>'catalog_visibility', 'detail', x.result->>'editorial_drift_detail',
          'normalized_fields', x.result->'normalized_fields', 'request_status', x.status, 'error', x.error,
          'request_id', x.request_id, 'observed_at', coalesce(x.completed_at, x.claimed_at), 'matches', x.status = 'completed')
        FROM public.mp_catalog_publication_requests x WHERE x.ecommerce_id = p_ec AND x.result ? 'woo_status'
        ORDER BY coalesce(x.completed_at, x.claimed_at) DESC LIMIT 1)),
    'authorization', CASE WHEN a.authorization_id IS NULL THEN NULL ELSE jsonb_build_object(
      'authorization_id', a.authorization_id, 'state', a.state, 'stage', a.stage, 'message', a.message,
      'decisions', a.decisions, 'outcome', a.outcome, 'authorized_by', a.authorized_by, 'authorized_at', a.authorized_at,
      'expires_at', a.expires_at, 'updated_at', a.updated_at, 'finished_at', a.finished_at,
      'visibility', a.visibility, 'price', a.approved_price::text, 'classification', a.classification, 'open', open_auth) END);
END;
$$;

-- The detailed readiness names the ERPNext classification once it is known. Codes and safeguards stay.
CREATE FUNCTION public.mp_catalog_tax_wording(p_ready jsonb, p_cls jsonb) RETURNS jsonb
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
  SELECT CASE WHEN p_cls->>'state' <> 'classified' THEN p_ready ELSE p_ready || jsonb_build_object(
    'warnings', (SELECT coalesce(jsonb_agg(CASE WHEN x->>'code' IN ('tax_unverified', 'tax_not_enforced')
        THEN x || jsonb_build_object('message', t.txt) ELSE x END ORDER BY i), '[]') FROM jsonb_array_elements(p_ready->'warnings') WITH ORDINALITY w(x, i)),
    'activation', (p_ready->'activation') || jsonb_build_object('advisory', (SELECT coalesce(jsonb_agg(CASE WHEN x->>'code' IN ('tax_unverified', 'tax_not_enforced')
        THEN x || jsonb_build_object('message', t.txt) ELSE x END ORDER BY i), '[]') FROM jsonb_array_elements(p_ready->'activation'->'advisory') WITH ORDINALITY w(x, i))),
    'workflow', (SELECT coalesce(jsonb_agg(CASE WHEN x->>'key' = 'tax' AND x->>'state' <> 'blocking'
        THEN x || jsonb_build_object('state', 'done', 'detail', t.txt) ELSE x END ORDER BY i), '[]') FROM jsonb_array_elements(p_ready->'workflow') WITH ORDINALITY w(x, i)))
  END
  FROM (SELECT 'ERPNext classification: ' || (p_cls->>'label') || '. ' || (p_cls->'enforcement'->>'label') AS txt) t;
$$;

CREATE FUNCTION public.mp_catalog_operator(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET jit = off AS $$
DECLARE
  act text := coalesce(nullif(btrim(p->>'action'), ''), 'list');
  who text := nullif(btrim(coalesce(p->>'operator', '')), '');
  note_txt text := nullif(left(btrim(coalesce(p->>'note', '')), 500), '');
  key_txt text := nullif(btrim(coalesce(p->>'request_key', '')), '');
  vis text := nullif(btrim(coalesce(p->>'visibility', '')), '');
  price_txt text := btrim(coalesce(p->>'price', ''));
  ec_id bigint := CASE WHEN coalesce(p->>'ecommerce_id', '') ~ '^[1-9][0-9]*$' THEN (p->>'ecommerce_id')::bigint END;
  spec jsonb := p->'specification';
  prod jsonb := p->'product';
  ack jsonb := coalesce(p->'acknowledged', '[]'::jsonb);
  a public.mp_catalog_publish_authorizations%ROWTYPE;
  e public.ecommerce%ROWTYPE;
  m public.mp_catalog_mappings%ROWTYPE;
  res jsonb;
  ready jsonb;
  view jsonb;
  content jsonb;
  hash text;
  digest text;
  drafts bigint[];
  reused boolean := false;
  cls jsonb;
  pick jsonb := CASE WHEN jsonb_typeof(p->'classification') = 'object' AND nullif(btrim(coalesce(p->'classification'->>'category', '')), '') IS NOT NULL
                     THEN jsonb_build_object('category', p->'classification'->>'category',
                                             'expected_review', coalesce(p->'classification'->>'expected_review', '')) END;
  has_remote boolean;
  checked uuid;
  resumed uuid;
BEGIN
  IF act = 'readiness' THEN
    res := public.mp_catalog_operator_099(p);
    view := public.mp_catalog_publish_view(ec_id, res);
    cls := public.mp_catalog_classification_state(ec_id);
    res := public.mp_catalog_tax_wording(res, cls);
    RETURN res || jsonb_build_object('publish', view, 'classification', cls,
      'outstanding_requests', coalesce(res->'outstanding_requests', '[]'::jsonb)
        || CASE WHEN coalesce((view->'authorization'->>'open')::boolean, false) THEN '["publish_and_activate"]'::jsonb ELSE '[]'::jsonb END
        || CASE WHEN coalesce((cls->'request'->>'open')::boolean AND NOT (cls->'request'->>'needs_review')::boolean, false)
                     OR (cls->>'reading')::boolean THEN '["classification"]'::jsonb ELSE '[]'::jsonb END);
  END IF;
  IF act = 'list' THEN
    RETURN public.mp_catalog_operator_099(p) || jsonb_build_object('publish', coalesce((
      SELECT jsonb_object_agg(x.ecommerce_id::text, jsonb_build_object('state', x.state, 'stage', x.stage, 'outcome', x.outcome))
      FROM (SELECT DISTINCT ON (ecommerce_id) * FROM public.mp_catalog_publish_authorizations ORDER BY ecommerce_id, seq DESC) x),
      '{}'::jsonb));
  END IF;
  IF act = 'tax_options' THEN
    RETURN coalesce((SELECT jsonb_build_object('available', true, 'options', o.options, 'observed_at', o.observed_at)
      FROM public.mp_catalog_tax_options o WHERE o.provider = lower(coalesce(nullif(btrim(p->>'provider'), ''), 'woocommerce'))
        AND o.site_key = coalesce(nullif(btrim(p->>'site_key'), ''), 'danks.store')),
      jsonb_build_object('available', false, 'options', '[]'::jsonb,
        'message', 'The classifications have not been loaded from ERPNext yet. Choose Refresh Lists.'));
  END IF;
  IF act NOT IN ('publish_and_activate', 'cancel_publish_and_activate', 'save_classification', 'refresh_classification',
                 'recheck_publication') THEN
    RETURN public.mp_catalog_operator_099(p);
  END IF;

  IF who IS NULL THEN RAISE EXCEPTION 'Operator identity required'; END IF;
  PERFORM pg_advisory_xact_lock(520075);
  PERFORM pg_advisory_xact_lock(520074);
  PERFORM pg_advisory_xact_lock(520052);

  IF act = 'cancel_publish_and_activate' THEN
    SELECT * INTO a FROM public.mp_catalog_publish_authorizations
    WHERE ecommerce_id = ec_id AND state IN ('accepted', 'processing', 'waiting') FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'No publication is in progress for this mapping'; END IF;
    -- Work that has not started is withdrawn; work already sent to ERPNext or WooCommerce finishes and is read back.
    UPDATE public.mp_catalog_requests SET status = 'cancelled', completed_at = clock_timestamp(), error = 'Cancelled by ' || who
    WHERE authorization_id = a.authorization_id AND status = 'pending';
    UPDATE public.mp_catalog_publication_requests SET status = 'cancelled', completed_at = clock_timestamp(), error = 'Cancelled by ' || who
    WHERE authorization_id = a.authorization_id AND status = 'pending';
    UPDATE public.mp_catalog_publish_authorizations
    SET state = 'cancelled', message = 'Cancelled by ' || who || coalesce(': ' || note_txt, ''), decisions = '[]',
        updated_at = clock_timestamp(), finished_at = clock_timestamp()
    WHERE authorization_id = a.authorization_id;
    INSERT INTO public.mp_catalog_mapping_revisions
      (ecommerce_id, revision, action, actor, reason, before_state, after_state, receipt_id)
    SELECT ec_id, mm.revision, 'publish_and_activate_cancelled', who, coalesce(note_txt, 'Cancelled'),
           jsonb_build_object('state', a.state, 'stage', a.stage), jsonb_build_object('state', 'cancelled'), a.authorization_id::text
    FROM public.mp_catalog_mappings mm WHERE mm.ecommerce_id = ec_id;
    RETURN jsonb_build_object('ok', true, 'ecommerce_id', ec_id, 'authorization_id', a.authorization_id, 'state', 'cancelled');
  END IF;

  IF act IN ('save_classification', 'refresh_classification', 'recheck_publication') THEN
    SELECT * INTO m FROM public.mp_catalog_mappings WHERE ecommerce_id = ec_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Select a mapping'; END IF;
    IF act = 'refresh_classification' THEN
      PERFORM public.mp_catalog_request_classification_read(ec_id);
      RETURN jsonb_build_object('ok', true, 'ecommerce_id', ec_id);
    ELSIF act = 'save_classification' THEN
      IF pick IS NULL THEN RAISE EXCEPTION 'Choose a tax classification'; END IF;
      RETURN public.mp_catalog_classify(ec_id, pick->>'category', pick->>'expected_review', who, NULL)
             || jsonb_build_object('ecommerce_id', ec_id);
    END IF;
    -- recheck_publication: read back a publication whose automatic reconciliation stopped.
    UPDATE public.mp_catalog_publication_requests SET reconcile_attempts = 0
    WHERE ecommerce_id = ec_id AND status = 'uncertain' AND reconcile_attempts >= 5 RETURNING request_id INTO checked;
    IF NOT FOUND THEN RAISE EXCEPTION 'No stopped publication or editorial check for this mapping'; END IF;
    -- The operator's own latest authorization, stopped on this readback, continues.
    UPDATE public.mp_catalog_publish_authorizations x
    SET state = 'processing', message = 'WooCommerce is checked again.', updated_at = clock_timestamp(), finished_at = NULL
    WHERE x.ecommerce_id = ec_id AND x.state = 'failed' AND x.stage IN ('content', 'publication') AND x.authorized_by = who AND x.expires_at > now()
      AND NOT EXISTS (SELECT FROM public.mp_catalog_publish_authorizations l WHERE l.ecommerce_id = ec_id AND l.seq > x.seq)
    RETURNING x.authorization_id INTO resumed;
    IF NOT FOUND THEN resumed := NULL; END IF;
    INSERT INTO public.mp_catalog_mapping_revisions (ecommerce_id, revision, action, actor, reason, receipt_id)
    VALUES (ec_id, m.revision, 'recheck_publication', who, coalesce(note_txt, 'Check WooCommerce again'), checked::text);
    RETURN jsonb_build_object('ok', true, 'ecommerce_id', ec_id, 'request_id', checked, 'status', 'uncertain', 'resumed', resumed IS NOT NULL);
  END IF;

  -- publish_and_activate: validate the business inputs.
  IF vis IS NULL OR vis NOT IN ('visible', 'catalog', 'search', 'hidden') THEN
    RAISE EXCEPTION 'Choose visible, catalog, search or hidden storefront visibility';
  END IF;
  IF price_txt !~ '^[0-9]{1,9}(\.[0-9]{1,2})?$' OR price_txt::numeric <= 0 THEN
    RAISE EXCEPTION 'A positive price with at most two decimals is required';
  END IF;
  IF jsonb_typeof(ack) <> 'array' THEN RAISE EXCEPTION 'acknowledged must be a list'; END IF;
  IF jsonb_typeof(prod) IS DISTINCT FROM 'object' THEN prod := NULL; END IF;
  digest := md5(jsonb_build_object('ecommerce_id', ec_id, 'specification', spec, 'visibility', vis,
    'price', price_txt::numeric(12, 2), 'approve_content', coalesce((p->>'approve_content')::boolean, false),
    'content_hash', p->>'content_hash', 'acknowledged', (SELECT coalesce(jsonb_agg(x ORDER BY x), '[]') FROM jsonb_array_elements_text(ack) x),
    'product', prod, 'classification', pick)::text);
  IF key_txt IS NOT NULL THEN
    SELECT * INTO a FROM public.mp_catalog_publish_authorizations WHERE request_key = key_txt;
    IF FOUND THEN
      IF a.input_digest <> digest THEN
        RAISE EXCEPTION 'This submission was already used with different inputs; reload the page and try again';
      END IF;
      RETURN jsonb_build_object('ok', true, 'duplicate', true, 'ecommerce_id', a.ecommerce_id,
        'authorization_id', a.authorization_id, 'state', a.state, 'stage', a.stage, 'message', a.message);
    END IF;
  END IF;

  -- A new inventory specification: use its one existing draft, or create the draft.
  IF ec_id IS NULL THEN
    IF jsonb_typeof(spec) IS DISTINCT FROM 'object' OR coalesce(spec->>'item_id', '') !~ '^[1-9][0-9]*$' THEN
      RAISE EXCEPTION 'Choose the inventory to sell';
    END IF;
    IF lower(coalesce(nullif(btrim(spec->>'provider'), ''), 'woocommerce')) <> 'woocommerce' THEN
      RAISE EXCEPTION 'Only WooCommerce products can be published here';
    END IF;
    SELECT array_agg(x.nocopk ORDER BY x.nocopk) INTO drafts
    FROM public.ecommerce x JOIN public.mp_catalog_mappings mm ON mm.ecommerce_id = x.nocopk
    WHERE x.item_id = (spec->>'item_id')::bigint
      AND x.strain_id IS NOT DISTINCT FROM nullif(btrim(coalesce(spec->>'strain_id', '')), '')::bigint
      AND mm.recipe_id IS NOT DISTINCT FROM nullif(btrim(coalesce(spec->>'recipe_id', '')), '')::bigint
      AND regexp_replace(lower(coalesce(x.status, '')), '[^a-z0-9]', '', 'g') = regexp_replace(lower(coalesce(spec->>'status', '')), '[^a-z0-9]', '', 'g')
      AND mm.size_kind IS NOT DISTINCT FROM nullif(btrim(coalesce(spec->>'size_kind', '')), '')
      AND mm.size_value IS NOT DISTINCT FROM nullif(btrim(coalesce(spec->>'size_value', '')), '')::numeric
      AND lower(coalesce(x.provider, '')) = 'woocommerce'
      AND coalesce(x.site_key, '') = coalesce(nullif(btrim(spec->>'site_key'), ''), 'danks.store')
      AND mm.abandoned_at IS NULL AND mm.lifecycle_state IN ('draft', 'review_required');
    IF cardinality(drafts) > 1 THEN
      RAISE EXCEPTION 'Drafts % already exist for this inventory. Select the one to publish.', array_to_string(drafts, ', ');
    ELSIF cardinality(drafts) = 1 THEN
      ec_id := drafts[1]; reused := true;
    ELSE
      res := public.mp_catalog_operator_099(jsonb_build_object('action', 'create_draft', 'operator', who,
        'reason', 'Publish & Activate' || coalesce(': ' || note_txt, ''), 'name', prod->>'public_title')
        || jsonb_strip_nulls(jsonb_build_object('item_id', spec->'item_id', 'strain_id', spec->'strain_id', 'recipe_id', spec->'recipe_id',
             'status', spec->'status', 'size_kind', spec->'size_kind', 'size_value', spec->'size_value',
             'provider', 'woocommerce', 'site_key', spec->'site_key')));
      ec_id := (res->>'ecommerce_id')::bigint;
    END IF;
  END IF;

  SELECT * INTO e FROM public.ecommerce WHERE nocopk = ec_id FOR UPDATE;
  SELECT * INTO m FROM public.mp_catalog_mappings WHERE ecommerce_id = ec_id FOR UPDATE;
  IF m.ecommerce_id IS NULL THEN RAISE EXCEPTION 'Mapping % is not managed by Inventory & Commerce Mapping', ec_id; END IF;
  SELECT * INTO a FROM public.mp_catalog_publish_authorizations
  WHERE ecommerce_id = ec_id AND state IN ('accepted', 'processing', 'waiting');
  IF FOUND THEN
    IF a.input_digest = digest THEN
      RETURN jsonb_build_object('ok', true, 'duplicate', true, 'ecommerce_id', ec_id,
        'authorization_id', a.authorization_id, 'state', a.state, 'stage', a.stage, 'message', a.message);
    END IF;
    RAISE EXCEPTION 'Publication of mapping % is already in progress with other inputs; cancel it first', ec_id;
  END IF;
  IF p->>'ecommerce_id' IS NOT NULL AND (p->>'expected_revision') IS DISTINCT FROM m.revision::text THEN
    RAISE EXCEPTION 'Stale mapping revision: expected %, current %. Refresh and review the mapping.', p->>'expected_revision', m.revision;
  END IF;
  ready := public.mp_catalog_readiness_099(ec_id);
  view := public.mp_catalog_publish_view(ec_id, ready);
  IF NOT (view->>'can_submit')::boolean THEN RAISE EXCEPTION '%', view->>'issue'; END IF;

  has_remote := coalesce(e.external_product_id, '') ~ '^[1-9][0-9]*$';
  IF NOT has_remote AND (prod IS NULL OR nullif(btrim(coalesce(prod->>'public_title', '')), '') IS NULL
                         OR nullif(btrim(coalesce(prod->>'category', '')), '') IS NULL) THEN
    RAISE EXCEPTION 'Enter the title and the ERPNext Item Group of the new product';
  END IF;
  IF coalesce((p->>'approve_content')::boolean, false) THEN
    hash := view->'defaults'->>'content_hash';
    IF has_remote AND hash IS NOT NULL THEN
      IF p->>'content_hash' IS DISTINCT FROM hash THEN
        RAISE EXCEPTION 'The ERPNext content changed since this page loaded it. Refresh, review it and approve it again.';
      END IF;
      content := jsonb_build_object('editorial_hash', hash);
    ELSIF NOT has_remote THEN
      content := jsonb_build_object('fields', jsonb_build_object(
        'title', btrim(prod->>'public_title'), 'short_description', btrim(coalesce(prod->>'short_description', '')),
        'full_description', btrim(coalesce(prod->>'full_description', ''))));
    END IF;
  ELSIF NOT has_remote THEN
    RAISE EXCEPTION 'Approve the title and descriptions of the new product';
  END IF;

  IF pick IS NOT NULL THEN
    SELECT pick || jsonb_build_object('label', x->>'label') INTO cls FROM jsonb_array_elements(
      public.mp_catalog_classification_state(ec_id)->'options') x WHERE x->>'value' = pick->>'category';
    IF cls IS NULL THEN RAISE EXCEPTION 'Choose a classification that ERPNext offers. Refresh the list if it is empty.'; END IF;
    pick := cls;
  END IF;
  -- A stopped readback gets new attempts: the product may already be published.
  UPDATE public.mp_catalog_publication_requests SET reconcile_attempts = 0
  WHERE ecommerce_id = ec_id AND status = 'uncertain' AND reconcile_attempts >= 5;

  INSERT INTO public.mp_catalog_publish_authorizations
    (ecommerce_id, provider, site_key, request_key, input_digest, authorized_by, note, visibility, approved_price,
     approved_content, classification, acknowledged, product, target_product_id)
  VALUES (ec_id, 'woocommerce', coalesce(nullif(btrim(e.site_key), ''), 'danks.store'), key_txt, digest, who, note_txt, vis,
          price_txt::numeric, content, pick, ack, CASE WHEN has_remote THEN NULL ELSE prod END,
          CASE WHEN has_remote THEN btrim(e.external_product_id) END)
  RETURNING * INTO a;
  INSERT INTO public.mp_catalog_mapping_revisions
    (ecommerce_id, revision, action, actor, reason, before_state, after_state, receipt_id)
  VALUES (ec_id, m.revision, 'publish_and_activate_authorized', who, coalesce(note_txt, 'Publish & Activate'),
          jsonb_build_object('lifecycle_state', m.lifecycle_state),
          jsonb_build_object('visibility', vis, 'price', a.approved_price::text, 'content', content, 'classification', pick, 'acknowledged', ack,
            'acknowledged_items', (SELECT coalesce(jsonb_agg(d), '[]') FROM jsonb_array_elements(view->'decisions') d WHERE ack ? (d->>'code'))),
          a.authorization_id::text);
  res := public.mp_catalog_publish_advance(a.authorization_id, true);
  RETURN jsonb_build_object('ok', true, 'duplicate', false, 'reused_draft', reused) || res;
END;
$$;

CREATE FUNCTION public.mp_catalog_worker(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp SET jit = off AS $$
DECLARE
  act text := nullif(btrim(coalesce(p->>'action', '')), '');
  res jsonb;
BEGIN
  -- The worker can only continue what an operator authorized; it supplies no input of its own.
  IF act = 'open_publish_authorizations' THEN
    RETURN jsonb_build_object('authorizations', coalesce((
      SELECT jsonb_agg(x.authorization_id ORDER BY x.seq) FROM (
        SELECT authorization_id, seq FROM public.mp_catalog_publish_authorizations
        WHERE state IN ('accepted', 'processing', 'waiting')
          AND provider = lower(coalesce(nullif(btrim(p->>'provider'), ''), 'woocommerce'))
          AND site_key = coalesce(nullif(btrim(p->>'site_key'), ''), 'danks.store')
        ORDER BY seq LIMIT 50) x), '[]'::jsonb));
  ELSIF act = 'advance_publish_authorization' THEN
    PERFORM pg_advisory_xact_lock(520075);
    PERFORM pg_advisory_xact_lock(520074);
    PERFORM pg_advisory_xact_lock(520052);
    RETURN public.mp_catalog_publish_advance((p->>'authorization_id')::uuid, false);
  END IF;
  IF act = 'claim_metadata_refresh' THEN
    -- The classifications refresh with the Item Groups, and as soon as they are missing or 12 hours old.
    res := public.mp_catalog_worker_099(p);
    RETURN res || jsonb_build_object('tax_options_due', coalesce((res->>'due')::boolean, false) OR NOT EXISTS (
      SELECT FROM public.mp_catalog_tax_options o WHERE o.provider = lower(coalesce(nullif(btrim(p->>'provider'), ''), 'woocommerce'))
        AND o.site_key = coalesce(nullif(btrim(p->>'site_key'), ''), 'danks.store') AND o.observed_at > now() - interval '12 hours'));
  END IF;
  IF act IN ('record_tax_options', 'classification_reads', 'record_classification', 'claim_classification', 'settle_classification') THEN
    RETURN public.mp_catalog_classification_worker(p);
  END IF;
  RETURN public.mp_catalog_worker_099(p);
END;
$$;

REVOKE ALL ON public.mp_catalog_publish_authorizations, public.mp_catalog_tax_options, public.mp_catalog_classifications,
  public.mp_catalog_classification_requests FROM PUBLIC;
REVOKE ALL ON FUNCTION public.mp_catalog_editorial_equivalence(),
  public.mp_catalog_classification_state(bigint),
  public.mp_catalog_classify(bigint, text, text, text, uuid),
  public.mp_catalog_request_classification_read(bigint),
  public.mp_catalog_classification_worker(jsonb),
  public.mp_catalog_tax_wording(jsonb, jsonb),
  public.mp_catalog_publish_plan(bigint, uuid, jsonb),
  public.mp_catalog_publish_advance(uuid, boolean),
  public.mp_catalog_publish_view(bigint, jsonb),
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
