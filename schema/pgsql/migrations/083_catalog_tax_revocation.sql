-- Requires 081 and 082. Supports durable readiness revocation on failed
-- participant observation or interrupted rollout while preserving immutable
-- commit history and strict role isolation.
BEGIN;

CREATE TABLE public.mp_catalog_tax_revocations (
  id bigserial PRIMARY KEY,
  provider text NOT NULL,
  site_key text NOT NULL,
  job text NOT NULL CHECK (job ~ '^[a-f0-9]{64}$'),
  digest text NOT NULL CHECK (digest ~ '^[a-f0-9]{64}$'),
  reason text NOT NULL CHECK (reason IN ('observation_failed', 'stale_policy', 'interrupted_rollout')),
  revoked_at timestamptz NOT NULL DEFAULT now()
);
REVOKE ALL ON public.mp_catalog_tax_revocations FROM PUBLIC;
REVOKE ALL ON SEQUENCE public.mp_catalog_tax_revocations_id_seq FROM PUBLIC;
CREATE TRIGGER mp_catalog_tax_revocation_history BEFORE UPDATE OR DELETE ON public.mp_catalog_tax_revocations
FOR EACH ROW EXECUTE FUNCTION public.mp_catalog_revisions_immutable();

CREATE OR REPLACE FUNCTION public.mp_catalog_tax_worker(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  current_digest text;
  candidate text := p->>'digest';
  reason text := p->>'reason';
  cohort jsonb;
  entry jsonb;
  record_packet jsonb;
  result jsonb;
  verified integer := 0;
  affected integer := 0;
BEGIN
  IF p->>'action' IN ('record','cohort') THEN
    RETURN public.mp_catalog_tax_projection(p);
  END IF;
  IF p->>'action' = 'revoke' THEN
    IF p->>'provider' IS DISTINCT FROM 'woocommerce'
       OR candidate IS NULL OR candidate !~ '^[a-f0-9]{64}$'
       OR (p->>'job') IS NULL OR (p->>'job') !~ '^[a-f0-9]{64}$'
       OR reason NOT IN ('observation_failed', 'stale_policy', 'interrupted_rollout') THEN
      RAISE EXCEPTION 'Valid revocation packet required';
    END IF;
    PERFORM pg_advisory_xact_lock(520074);
    SELECT tax_policy_digest INTO STRICT current_digest FROM public.mp_catalog_channel_config
      WHERE provider='woocommerce' AND site_key=p->>'site_key' FOR UPDATE;
    IF current_digest IS NULL THEN
      RAISE EXCEPTION 'Channel enrollment required';
    END IF;
    INSERT INTO public.mp_catalog_tax_revocations(provider, site_key, job, digest, reason)
      VALUES ('woocommerce', p->>'site_key', p->>'job', candidate, reason);
    UPDATE public.mp_catalog_tax_readbacks r
       SET issue = 'policy_pending', observed_at = now()
      FROM public.ecommerce e
     WHERE e.nocopk = r.ecommerce_id
       AND e.provider = 'woocommerce'
       AND e.site_key = p->>'site_key'
       AND r.policy_digest = candidate
       AND r.issue IS NULL;
    GET DIAGNOSTICS affected = ROW_COUNT;
    RETURN jsonb_build_object('revoked', candidate, 'affected', affected);
  END IF;
  IF p->>'action' IS DISTINCT FROM 'commit' OR p->>'provider' IS DISTINCT FROM 'woocommerce'
     OR candidate IS NULL OR candidate !~ '^[a-f0-9]{64}$'
     OR p->'observed' IS DISTINCT FROM jsonb_build_object(
        'checkout',candidate,'woo',candidate,'worker',candidate,'erp',candidate) THEN
    RAISE EXCEPTION 'Verified participant digests required';
  END IF;
  PERFORM pg_advisory_xact_lock(520074);
  SELECT tax_policy_digest INTO STRICT current_digest FROM public.mp_catalog_channel_config
    WHERE provider='woocommerce' AND site_key=p->>'site_key' FOR UPDATE;
  IF current_digest IS NULL THEN RAISE EXCEPTION 'Channel enrollment required'; END IF;
  IF EXISTS (SELECT FROM public.mp_catalog_tax_commits WHERE provider='woocommerce'
       AND site_key=p->>'site_key' AND job=p->>'job' AND digest=candidate AND current_digest=candidate)
     AND NOT EXISTS (SELECT FROM public.mp_catalog_tax_readbacks r
       JOIN public.ecommerce e ON e.nocopk = r.ecommerce_id
       WHERE e.provider='woocommerce' AND e.site_key=p->>'site_key'
         AND r.policy_digest=candidate AND r.issue IS NOT NULL) THEN
    RETURN jsonb_build_object('committed',candidate);
  END IF;
  cohort := public.mp_catalog_tax_projection(p || '{"action":"cohort"}');
  IF current_digest IS DISTINCT FROM p->>'previous' OR cohort IS DISTINCT FROM p->'rows'
     OR jsonb_array_length(cohort) NOT BETWEEN 1 AND 1000 THEN
    RAISE EXCEPTION 'Stale catalog or policy';
  END IF;
  UPDATE public.mp_catalog_channel_config SET tax_policy_digest=candidate
    WHERE provider='woocommerce' AND site_key=p->>'site_key';
  FOR entry IN SELECT * FROM jsonb_array_elements(cohort) LOOP
    record_packet := p->'results'->(entry->>'ecommerce_id');
    IF record_packet IS NULL AND entry->>'lifecycle_state' <> 'active' THEN CONTINUE; END IF;
    IF record_packet IS NULL OR record_packet->>'policy_digest' IS DISTINCT FROM candidate
       OR entry->>'lifecycle_state' NOT IN ('draft','review_required','active') THEN
      RAISE EXCEPTION 'Incomplete catalog readback';
    END IF;
    verified := verified + 1;
    result := public.mp_catalog_tax_projection(entry || jsonb_build_object('action','record','result',record_packet));
    IF result->>'issue' IS NOT NULL OR (result->>'effective_from')::date > (now() AT TIME ZONE 'UTC')::date THEN
      RAISE EXCEPTION 'Unverified catalog result';
    END IF;
  END LOOP;
  IF verified = 0 THEN
    RAISE EXCEPTION 'Empty catalog result';
  END IF;
  INSERT INTO public.mp_catalog_tax_commits(provider,site_key,job,previous_digest,digest)
    VALUES ('woocommerce',p->>'site_key',p->>'job',current_digest,candidate)
    ON CONFLICT (provider,site_key,job) DO NOTHING;
  RETURN jsonb_build_object('committed',candidate);
END $$;

REVOKE ALL ON FUNCTION public.mp_catalog_tax_worker(jsonb) FROM PUBLIC;
DO $$
BEGIN
  IF to_regrole('mp_catalog_worker') IS NOT NULL THEN
    GRANT EXECUTE ON FUNCTION public.mp_catalog_tax_worker(jsonb) TO mp_catalog_worker;
  END IF;
END $$;

COMMIT;
