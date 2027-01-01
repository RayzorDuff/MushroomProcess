-- 122_qr_scan_analytics.sql
-- Issue #81 phase B: aggregate QR usage reporting over the existing scan log,
-- with data minimization and a retention policy.
--
-- Additive. Migration 030 already records one row per QR request, successful
-- or failed, with its scan-time inventory snapshot; nothing about that
-- contract changes here. This file adds the read interface a report uses and
-- the controls that keep personal data out of it.
--
-- Design boundaries:
--   * Reporting reads a minimized projection. The raw visitor IP, the
--     forwarded-for chain, precise coordinates, the postal code, the
--     Cloudflare ray, the full user agent, the referrer, the accepted
--     language and the raw query are not part of it. Country, region, city,
--     timezone and the parsed browser, operating system and device are, and
--     they are what a usage report needs.
--   * A detail row carries a masked client network (IPv4 /24, IPv6 /48), not
--     an address. The unmasked value is released only to an operator with the
--     administrator boundary, and asking for it without that boundary is
--     refused rather than quietly downgraded.
--   * Small geography groups can be folded into one suppressed bucket, so a
--     single scan from a small place does not become a row in a report.
--   * Retention is an explicit operator action with a dry run and an
--     append-only record, never a background job that deletes evidence.
--   * Reports use the scan-time snapshot, so a later inventory move or
--     mapping change cannot rewrite history.

BEGIN;
SET LOCAL lock_timeout = '10s';
SELECT pg_advisory_xact_lock(520122);

DO $prerequisites$
BEGIN
  IF to_regclass('public.qr_scan_log') IS NULL
     OR to_regprocedure('public.mp_qr_log_scan(jsonb)') IS NULL
     OR to_regprocedure('public.mp_setting_register(text,text,text,text,text,jsonb,jsonb,numeric,numeric,jsonb,boolean,boolean,integer,text,text)') IS NULL
     OR to_regprocedure('public.mp_setting_has_permission(text,text)') IS NULL
     OR to_regprocedure('public.mp_setting_get_integer(text,integer)') IS NULL THEN
    RAISE EXCEPTION '122_qr_scan_analytics requires migrations 030 and 108';
  END IF;
  IF to_regclass('public.v_qr_scan_analytics') IS NOT NULL THEN
    RAISE EXCEPTION '122_qr_scan_analytics is already installed';
  END IF;
END
$prerequisites$;

-- ---------------------------------------------------------------------------
-- 1. Policy (#91 registry)
-- ---------------------------------------------------------------------------
SELECT public.mp_setting_register(
  p_setting_key         => 'qr_analytics.raw_ip_retention_days',
  p_setting_group       => 'QR Analytics',
  p_display_name        => 'Keep raw QR request identifiers (days)',
  p_description         => 'How long a QR scan keeps its raw visitor IP, forwarded-for chain, coordinates, postal code, request ray, user agent, referrer, accepted language and raw query. Older rows lose them when retention is applied; the scan, its outcome and its aggregate geography stay. 0 redacts them on the next run.',
  p_value_type          => 'integer',
  p_default_value_json  => '30'::jsonb,
  p_allowed_values      => NULL,
  p_min_value           => 0,
  p_max_value           => 3650,
  p_validation_schema   => NULL,
  p_admin_editable      => true,
  p_restart_required    => false,
  p_sort_order          => 10,
  p_implementation_status => 'implemented',
  p_registered_by       => 'migration 122_qr_scan_analytics'
);

SELECT public.mp_setting_register(
  p_setting_key         => 'qr_analytics.scan_log_retention_days',
  p_setting_group       => 'QR Analytics',
  p_display_name        => 'Keep QR scan records (days)',
  p_description         => 'How long a redacted QR scan record itself is kept. 0 keeps the record indefinitely, which preserves long-term usage history.',
  p_value_type          => 'integer',
  p_default_value_json  => '0'::jsonb,
  p_allowed_values      => NULL,
  p_min_value           => 0,
  p_max_value           => 3650,
  p_validation_schema   => NULL,
  p_admin_editable      => true,
  p_restart_required    => false,
  p_sort_order          => 20,
  p_implementation_status => 'implemented',
  p_registered_by       => 'migration 122_qr_scan_analytics'
);

SELECT public.mp_setting_register(
  p_setting_key         => 'qr_analytics.min_geography_group_size',
  p_setting_group       => 'QR Analytics',
  p_display_name        => 'Smallest geography group shown',
  p_description         => 'Geography groups with fewer scans than this are reported together as one suppressed bucket instead of individually. 1 shows every group.',
  p_value_type          => 'integer',
  p_default_value_json  => '1'::jsonb,
  p_allowed_values      => NULL,
  p_min_value           => 1,
  p_max_value           => 1000,
  p_validation_schema   => NULL,
  p_admin_editable      => true,
  p_restart_required    => false,
  p_sort_order          => 30,
  p_implementation_status => 'implemented',
  p_registered_by       => 'migration 122_qr_scan_analytics'
);

SELECT public.mp_setting_register(
  p_setting_key         => 'qr_analytics.detail_rows_max',
  p_setting_group       => 'QR Analytics',
  p_display_name        => 'Largest QR detail list',
  p_description         => 'Most recent QR requests one troubleshooting list may return. The list is for diagnosis, not an export of the log.',
  p_value_type          => 'integer',
  p_default_value_json  => '100'::jsonb,
  p_allowed_values      => NULL,
  p_min_value           => 1,
  p_max_value           => 1000,
  p_validation_schema   => NULL,
  p_admin_editable      => true,
  p_restart_required    => false,
  p_sort_order          => 40,
  p_implementation_status => 'implemented',
  p_registered_by       => 'migration 122_qr_scan_analytics'
);

-- ---------------------------------------------------------------------------
-- 2. Minimized projection
-- ---------------------------------------------------------------------------
CREATE FUNCTION public.mp_qr_mask_client_ip(p_ip inet)
RETURNS text
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path = pg_catalog, pg_temp
AS $$
  SELECT CASE
    WHEN p_ip IS NULL THEN NULL
    WHEN family(p_ip) = 4 THEN text(network(set_masklen(p_ip, 24)))
    ELSE text(network(set_masklen(p_ip, 48)))
  END;
$$;

COMMENT ON FUNCTION public.mp_qr_mask_client_ip(inet) IS
  'Issue #81: the network a QR request came from (IPv4 /24, IPv6 /48), for reporting in place of the visitor address.';

CREATE VIEW public.v_qr_scan_analytics AS
SELECT
  q.nocopk,
  q.request_id,
  q.requested_at,
  q.inventory_id,
  q.entity_type,
  q.entity_nocopk,
  q.resolution_status,
  q.route_kind,
  q.response_code,
  q.success,
  q.source,
  q.provider,
  q.site_key,
  q.ecommerce_id,
  -- Scan-time snapshots: a later inventory move cannot rewrite a past report.
  q.company_key,
  q.company_name,
  q.item_nocopk,
  q.item_id,
  q.item_name,
  q.item_category,
  q.strain_nocopk,
  q.strain_id,
  q.strain_name,
  q.regulated,
  q.package_class,
  q.location_name,
  q.entity_status,
  q.cf_country,
  q.cf_continent,
  q.cf_region,
  q.cf_region_code,
  q.cf_city,
  q.cf_timezone,
  q.cf_metro_code,
  q.browser_name,
  q.browser_version,
  q.os_name,
  q.os_version,
  q.device_type,
  q.request_host,
  q.request_method,
  q.request_path,
  public.mp_qr_mask_client_ip(q.client_ip) AS client_network,
  (q.client_ip IS NOT NULL) AS client_ip_retained,
  (q.destination_url IS NOT NULL) AS had_destination
FROM public.qr_scan_log q;

COMMENT ON VIEW public.v_qr_scan_analytics IS
  'Issue #81: the minimized QR scan projection reporting reads. Carries the scan-time inventory snapshot, the resolver outcome, aggregate geography and the parsed client, never the visitor address, coordinates, postal code, request ray, user agent, referrer, accepted language or raw query.';

-- ---------------------------------------------------------------------------
-- 3. Shared filter contract
-- ---------------------------------------------------------------------------
-- Every report below applies exactly these filters, so a summary, a series, a
-- breakdown and a detail list of the same selection always describe the same
-- population. Blank text is unfiltered; ranges are inclusive lower and
-- exclusive upper.
CREATE FUNCTION public.mp_qr_analytics_rows(
  p_from timestamptz DEFAULT NULL,
  p_to timestamptz DEFAULT NULL,
  p_entity_type text DEFAULT NULL,
  p_company text DEFAULT NULL,
  p_item text DEFAULT NULL,
  p_strain text DEFAULT NULL,
  p_inventory_id text DEFAULT NULL,
  p_route_kind text DEFAULT NULL,
  p_resolution_status text DEFAULT NULL,
  p_success boolean DEFAULT NULL,
  p_country text DEFAULT NULL,
  p_region text DEFAULT NULL,
  p_city text DEFAULT NULL,
  p_browser text DEFAULT NULL,
  p_os text DEFAULT NULL,
  p_device_type text DEFAULT NULL
)
RETURNS SETOF public.v_qr_scan_analytics
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, public, pg_temp
AS $$
BEGIN
  IF p_from IS NOT NULL AND p_to IS NOT NULL AND p_to <= p_from THEN
    RAISE EXCEPTION 'QR analytics end time (%) must be after the start time (%)', p_to, p_from
      USING ERRCODE = '22023';
  END IF;

  RETURN QUERY
  SELECT a.*
  FROM public.v_qr_scan_analytics a
  WHERE (p_from IS NULL OR a.requested_at >= p_from)
    AND (p_to IS NULL OR a.requested_at < p_to)
    AND (NULLIF(btrim(COALESCE(p_entity_type, '')), '') IS NULL
         OR lower(a.entity_type) = lower(btrim(p_entity_type)))
    AND (NULLIF(btrim(COALESCE(p_company, '')), '') IS NULL
         OR lower(a.company_name) = lower(btrim(p_company))
         OR lower(a.company_key) = lower(btrim(p_company)))
    AND (NULLIF(btrim(COALESCE(p_item, '')), '') IS NULL
         OR lower(a.item_name) = lower(btrim(p_item))
         OR lower(a.item_id) = lower(btrim(p_item)))
    AND (NULLIF(btrim(COALESCE(p_strain, '')), '') IS NULL
         OR lower(a.strain_name) = lower(btrim(p_strain))
         OR lower(a.strain_id) = lower(btrim(p_strain)))
    AND (NULLIF(btrim(COALESCE(p_inventory_id, '')), '') IS NULL
         OR lower(a.inventory_id) = lower(btrim(p_inventory_id)))
    AND (NULLIF(btrim(COALESCE(p_route_kind, '')), '') IS NULL
         OR lower(a.route_kind) = lower(btrim(p_route_kind)))
    AND (NULLIF(btrim(COALESCE(p_resolution_status, '')), '') IS NULL
         OR lower(a.resolution_status) = lower(btrim(p_resolution_status)))
    AND (p_success IS NULL OR a.success = p_success)
    AND (NULLIF(btrim(COALESCE(p_country, '')), '') IS NULL
         OR lower(a.cf_country) = lower(btrim(p_country)))
    AND (NULLIF(btrim(COALESCE(p_region, '')), '') IS NULL
         OR lower(a.cf_region) = lower(btrim(p_region))
         OR lower(a.cf_region_code) = lower(btrim(p_region)))
    AND (NULLIF(btrim(COALESCE(p_city, '')), '') IS NULL
         OR lower(a.cf_city) = lower(btrim(p_city)))
    AND (NULLIF(btrim(COALESCE(p_browser, '')), '') IS NULL
         OR lower(a.browser_name) = lower(btrim(p_browser)))
    AND (NULLIF(btrim(COALESCE(p_os, '')), '') IS NULL
         OR lower(a.os_name) = lower(btrim(p_os)))
    AND (NULLIF(btrim(COALESCE(p_device_type, '')), '') IS NULL
         OR lower(a.device_type) = lower(btrim(p_device_type)));
END;
$$;

COMMENT ON FUNCTION public.mp_qr_analytics_rows IS
  'Issue #81: the one filter boundary every QR usage report shares. Blank text filters nothing; text matches are exact and case-insensitive; the time range is inclusive lower and exclusive upper.';

-- ---------------------------------------------------------------------------
-- 4. Reports
-- ---------------------------------------------------------------------------
CREATE FUNCTION public.mp_qr_analytics_summary(
  p_from timestamptz DEFAULT NULL,
  p_to timestamptz DEFAULT NULL,
  p_entity_type text DEFAULT NULL,
  p_company text DEFAULT NULL,
  p_item text DEFAULT NULL,
  p_strain text DEFAULT NULL,
  p_inventory_id text DEFAULT NULL,
  p_route_kind text DEFAULT NULL,
  p_resolution_status text DEFAULT NULL,
  p_success boolean DEFAULT NULL,
  p_country text DEFAULT NULL,
  p_region text DEFAULT NULL,
  p_city text DEFAULT NULL,
  p_browser text DEFAULT NULL,
  p_os text DEFAULT NULL,
  p_device_type text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE sql
STABLE
SET search_path = pg_catalog, public, pg_temp
AS $$
  WITH rows AS (
    SELECT * FROM public.mp_qr_analytics_rows(p_from, p_to, p_entity_type, p_company, p_item, p_strain,
      p_inventory_id, p_route_kind, p_resolution_status, p_success, p_country, p_region, p_city,
      p_browser, p_os, p_device_type)
  )
  SELECT jsonb_build_object(
    'total_scans', count(*),
    'unique_identifiers', count(DISTINCT inventory_id),
    'product_scans', count(*) FILTER (WHERE entity_type = 'product'),
    'lot_scans', count(*) FILTER (WHERE entity_type = 'lot'),
    'unidentified_scans', count(*) FILTER (WHERE entity_type IS NULL),
    'successful_scans', count(*) FILTER (WHERE success),
    'failed_scans', count(*) FILTER (WHERE NOT success),
    'unique_companies', count(DISTINCT company_name),
    'unique_items', count(DISTINCT item_nocopk),
    'unique_strains', count(DISTINCT strain_nocopk),
    'unique_countries', count(DISTINCT cf_country),
    'first_scan_at', min(requested_at),
    'last_scan_at', max(requested_at),
    'failure_breakdown', COALESCE((
      SELECT jsonb_object_agg(resolution_status, n)
      FROM (SELECT resolution_status, count(*) AS n FROM rows WHERE NOT success
            GROUP BY resolution_status) f), '{}'::jsonb),
    'route_breakdown', COALESCE((
      SELECT jsonb_object_agg(COALESCE(route_kind, 'none'), n)
      FROM (SELECT route_kind, count(*) AS n FROM rows GROUP BY route_kind) r), '{}'::jsonb),
    'rows_retaining_raw_identifiers', count(*) FILTER (WHERE client_ip_retained)
  )
  FROM rows;
$$;

COMMENT ON FUNCTION public.mp_qr_analytics_summary IS
  'Issue #81: totals, successful and failed resolution, failure and route breakdown and scan-time scope for one QR usage selection.';

CREATE FUNCTION public.mp_qr_analytics_series(
  p_bucket text DEFAULT 'day',
  p_from timestamptz DEFAULT NULL,
  p_to timestamptz DEFAULT NULL,
  p_entity_type text DEFAULT NULL,
  p_company text DEFAULT NULL,
  p_item text DEFAULT NULL,
  p_strain text DEFAULT NULL,
  p_inventory_id text DEFAULT NULL,
  p_route_kind text DEFAULT NULL,
  p_resolution_status text DEFAULT NULL,
  p_success boolean DEFAULT NULL,
  p_country text DEFAULT NULL,
  p_region text DEFAULT NULL,
  p_city text DEFAULT NULL,
  p_browser text DEFAULT NULL,
  p_os text DEFAULT NULL,
  p_device_type text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_bucket text := lower(btrim(COALESCE(NULLIF(btrim(p_bucket), ''), 'day')));
  v_result jsonb;
BEGIN
  IF v_bucket NOT IN ('hour', 'day', 'week', 'month') THEN
    RAISE EXCEPTION 'QR analytics bucket must be hour, day, week or month, not %', v_bucket
      USING ERRCODE = '22023';
  END IF;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'bucket_at', b.bucket_at,
           'scans', b.scans,
           'successful', b.successful,
           'failed', b.failed,
           'unique_identifiers', b.unique_identifiers) ORDER BY b.bucket_at), '[]'::jsonb)
    INTO v_result
  FROM (
    SELECT date_trunc(v_bucket, r.requested_at) AS bucket_at,
           count(*) AS scans,
           count(*) FILTER (WHERE r.success) AS successful,
           count(*) FILTER (WHERE NOT r.success) AS failed,
           count(DISTINCT r.inventory_id) AS unique_identifiers
    FROM public.mp_qr_analytics_rows(p_from, p_to, p_entity_type, p_company, p_item, p_strain,
      p_inventory_id, p_route_kind, p_resolution_status, p_success, p_country, p_region, p_city,
      p_browser, p_os, p_device_type) r
    GROUP BY 1
  ) b;

  RETURN jsonb_build_object('bucket', v_bucket, 'points', v_result);
END;
$$;

COMMENT ON FUNCTION public.mp_qr_analytics_series IS
  'Issue #81: QR scans over time for one selection, bucketed by hour, day, week or month.';

CREATE FUNCTION public.mp_qr_analytics_breakdown(
  p_dimension text,
  p_from timestamptz DEFAULT NULL,
  p_to timestamptz DEFAULT NULL,
  p_limit integer DEFAULT 20,
  p_entity_type text DEFAULT NULL,
  p_company text DEFAULT NULL,
  p_item text DEFAULT NULL,
  p_strain text DEFAULT NULL,
  p_inventory_id text DEFAULT NULL,
  p_route_kind text DEFAULT NULL,
  p_resolution_status text DEFAULT NULL,
  p_success boolean DEFAULT NULL,
  p_country text DEFAULT NULL,
  p_region text DEFAULT NULL,
  p_city text DEFAULT NULL,
  p_browser text DEFAULT NULL,
  p_os text DEFAULT NULL,
  p_device_type text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_dimension text := lower(btrim(COALESCE(p_dimension, '')));
  v_limit integer := least(greatest(COALESCE(p_limit, 20), 1), 500);
  v_min_group integer := public.mp_setting_get_integer('qr_analytics.min_geography_group_size', 1);
  v_is_geography boolean;
  v_suppressed bigint := 0;
  v_suppressed_groups bigint := 0;
  v_rows jsonb;
BEGIN
  IF v_dimension NOT IN ('entity_type', 'company', 'item', 'strain', 'inventory_id', 'route_kind',
                         'resolution_status', 'provider', 'country', 'region', 'city', 'timezone',
                         'browser', 'os', 'device_type') THEN
    RAISE EXCEPTION 'Unsupported QR analytics dimension %', COALESCE(NULLIF(v_dimension, ''), '(blank)')
      USING ERRCODE = '22023';
  END IF;

  v_is_geography := v_dimension IN ('country', 'region', 'city', 'timezone');
  IF NOT v_is_geography OR v_min_group < 1 THEN
    v_min_group := 1;
  END IF;

  WITH grouped AS (
    SELECT
      COALESCE(NULLIF(btrim(CASE v_dimension
        WHEN 'entity_type' THEN r.entity_type
        WHEN 'company' THEN COALESCE(r.company_name, r.company_key)
        WHEN 'item' THEN COALESCE(r.item_name, r.item_id)
        WHEN 'strain' THEN COALESCE(r.strain_name, r.strain_id)
        WHEN 'inventory_id' THEN r.inventory_id
        WHEN 'route_kind' THEN r.route_kind
        WHEN 'resolution_status' THEN r.resolution_status
        WHEN 'provider' THEN r.provider
        WHEN 'country' THEN r.cf_country
        WHEN 'region' THEN COALESCE(r.cf_region, r.cf_region_code)
        WHEN 'city' THEN r.cf_city
        WHEN 'timezone' THEN r.cf_timezone
        WHEN 'browser' THEN r.browser_name
        WHEN 'os' THEN r.os_name
        ELSE r.device_type
      END), ''), 'Unknown') AS label,
      count(*) AS scans,
      count(*) FILTER (WHERE r.success) AS successful,
      count(*) FILTER (WHERE NOT r.success) AS failed,
      count(DISTINCT r.inventory_id) AS unique_identifiers
    FROM public.mp_qr_analytics_rows(p_from, p_to, p_entity_type, p_company, p_item, p_strain,
      p_inventory_id, p_route_kind, p_resolution_status, p_success, p_country, p_region, p_city,
      p_browser, p_os, p_device_type) r
    GROUP BY 1
  ),
  -- A place with very few scans is close to one visitor, so small geography
  -- groups are reported together rather than individually.
  kept AS (SELECT * FROM grouped WHERE scans >= v_min_group ORDER BY scans DESC, label LIMIT v_limit),
  hidden AS (SELECT count(*) AS groups, COALESCE(sum(scans), 0) AS scans FROM grouped WHERE scans < v_min_group)
  SELECT
    COALESCE((SELECT jsonb_agg(jsonb_build_object(
      'label', k.label, 'scans', k.scans, 'successful', k.successful,
      'failed', k.failed, 'unique_identifiers', k.unique_identifiers)
      ORDER BY k.scans DESC, k.label) FROM kept k), '[]'::jsonb),
    (SELECT scans FROM hidden),
    (SELECT groups FROM hidden)
  INTO v_rows, v_suppressed, v_suppressed_groups;

  RETURN jsonb_build_object(
    'dimension', v_dimension,
    'limit', v_limit,
    'minimum_group_size', v_min_group,
    'suppressed_scans', v_suppressed,
    'suppressed_groups', v_suppressed_groups,
    'rows', v_rows);
END;
$$;

COMMENT ON FUNCTION public.mp_qr_analytics_breakdown IS
  'Issue #81: QR scans grouped by one dimension for the selected population. Geography groups below the configured minimum are reported together as suppressed instead of individually.';

CREATE FUNCTION public.mp_qr_analytics_recent(
  p_operator text DEFAULT NULL,
  p_limit integer DEFAULT NULL,
  p_include_raw_ip boolean DEFAULT false,
  p_from timestamptz DEFAULT NULL,
  p_to timestamptz DEFAULT NULL,
  p_entity_type text DEFAULT NULL,
  p_company text DEFAULT NULL,
  p_item text DEFAULT NULL,
  p_strain text DEFAULT NULL,
  p_inventory_id text DEFAULT NULL,
  p_route_kind text DEFAULT NULL,
  p_resolution_status text DEFAULT NULL,
  p_success boolean DEFAULT NULL,
  p_country text DEFAULT NULL,
  p_region text DEFAULT NULL,
  p_city text DEFAULT NULL,
  p_browser text DEFAULT NULL,
  p_os text DEFAULT NULL,
  p_device_type text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_max integer := public.mp_setting_get_integer('qr_analytics.detail_rows_max', 100);
  v_limit integer := least(greatest(COALESCE(p_limit, v_max), 1), v_max);
  v_raw boolean := COALESCE(p_include_raw_ip, false);
  v_rows jsonb;
BEGIN
  -- Releasing the visitor address is an administrator action. Asking for it
  -- without that boundary is refused, never quietly downgraded, so a caller
  -- cannot believe it received addresses it did not.
  IF v_raw AND NOT public.mp_setting_has_permission(p_operator, 'settings.write') THEN
    RAISE EXCEPTION 'Operator % is not authorized to read raw QR visitor addresses',
      COALESCE(NULLIF(btrim(COALESCE(p_operator, '')), ''), '(none)')
      USING ERRCODE = '42501';
  END IF;

  SELECT COALESCE(jsonb_agg(x.row ORDER BY x.requested_at DESC, x.nocopk DESC), '[]'::jsonb)
    INTO v_rows
  FROM (
    SELECT r.nocopk, r.requested_at,
      jsonb_build_object(
        'requested_at', r.requested_at,
        'inventory_id', r.inventory_id,
        'entity_type', r.entity_type,
        'resolution_status', r.resolution_status,
        'route_kind', r.route_kind,
        'response_code', r.response_code,
        'success', r.success,
        'company', r.company_name,
        'item', r.item_name,
        'strain', r.strain_name,
        'location', r.location_name,
        'entity_status', r.entity_status,
        'country', r.cf_country,
        'region', COALESCE(r.cf_region, r.cf_region_code),
        'city', r.cf_city,
        'browser', r.browser_name,
        'os', r.os_name,
        'device_type', r.device_type,
        'client_network', r.client_network,
        'client_ip', CASE WHEN v_raw THEN (SELECT host(q.client_ip) FROM public.qr_scan_log q
                                           WHERE q.nocopk = r.nocopk) END
      ) AS row
    FROM public.mp_qr_analytics_rows(p_from, p_to, p_entity_type, p_company, p_item, p_strain,
      p_inventory_id, p_route_kind, p_resolution_status, p_success, p_country, p_region, p_city,
      p_browser, p_os, p_device_type) r
    ORDER BY r.requested_at DESC, r.nocopk DESC
    LIMIT v_limit
  ) x;

  RETURN jsonb_build_object(
    'limit', v_limit,
    'includes_raw_ip', v_raw,
    'rows', v_rows,
    'row_count', jsonb_array_length(v_rows));
END;
$$;

COMMENT ON FUNCTION public.mp_qr_analytics_recent IS
  'Issue #81: the most recent QR requests of one selection for troubleshooting, bounded by the configured maximum. A row carries the masked client network; the visitor address is released only to an operator with the administrator boundary, and refused otherwise.';

-- ---------------------------------------------------------------------------
-- 5. Retention
-- ---------------------------------------------------------------------------
CREATE TABLE public.qr_scan_log_retention_runs (
  run_id bigserial PRIMARY KEY,
  run_at timestamptz NOT NULL DEFAULT now(),
  operator text NOT NULL CHECK (btrim(operator) <> ''),
  as_of timestamptz NOT NULL,
  dry_run boolean NOT NULL,
  raw_ip_retention_days integer NOT NULL,
  scan_log_retention_days integer NOT NULL,
  redacted_rows bigint NOT NULL DEFAULT 0,
  deleted_rows bigint NOT NULL DEFAULT 0,
  db_role text NOT NULL DEFAULT session_user
);

COMMENT ON TABLE public.qr_scan_log_retention_runs IS
  'Issue #81: append-only record of every QR retention run, including dry runs, with the policy values that were in force.';

CREATE FUNCTION public.mp_qr_retention_runs_append_only()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, public, pg_temp
AS $$
BEGIN
  RAISE EXCEPTION '% is append-only', TG_TABLE_NAME;
END;
$$;

CREATE TRIGGER trg_qr_scan_log_retention_runs_append_only
BEFORE UPDATE OR DELETE ON public.qr_scan_log_retention_runs
FOR EACH ROW EXECUTE FUNCTION public.mp_qr_retention_runs_append_only();

-- Applying retention is an explicit operator action: it defaults to a dry run,
-- it reports what it would do, and it records every run. It never runs itself.
CREATE FUNCTION public.mp_qr_log_apply_retention(
  p_operator text,
  p_dry_run boolean DEFAULT true,
  p_as_of timestamptz DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SET search_path = pg_catalog, public, pg_temp
AS $$
DECLARE
  v_operator text := NULLIF(btrim(COALESCE(p_operator, '')), '');
  v_dry boolean := COALESCE(p_dry_run, true);
  v_as_of timestamptz := COALESCE(p_as_of, now());
  v_raw_days integer := public.mp_setting_get_integer('qr_analytics.raw_ip_retention_days', 30);
  v_keep_days integer := public.mp_setting_get_integer('qr_analytics.scan_log_retention_days', 0);
  v_redact_before timestamptz := v_as_of - make_interval(days => v_raw_days);
  v_delete_before timestamptz;
  v_redacted bigint := 0;
  v_deleted bigint := 0;
BEGIN
  IF v_operator IS NULL THEN
    RAISE EXCEPTION 'A QR retention run requires an operator' USING ERRCODE = '22023';
  END IF;
  IF NOT public.mp_setting_has_permission(v_operator, 'settings.write') THEN
    RAISE EXCEPTION 'Operator % is not authorized to apply QR retention', v_operator
      USING ERRCODE = '42501';
  END IF;
  IF v_as_of > now() + interval '1 minute' THEN
    RAISE EXCEPTION 'A QR retention run cannot be dated in the future' USING ERRCODE = '22023';
  END IF;

  v_delete_before := CASE WHEN v_keep_days > 0 THEN v_as_of - make_interval(days => v_keep_days) END;

  SELECT count(*) INTO v_redacted
  FROM public.qr_scan_log
  WHERE requested_at < v_redact_before
    AND (client_ip IS NOT NULL OR forwarded_for IS NOT NULL OR cf_latitude IS NOT NULL
         OR cf_longitude IS NOT NULL OR cf_postal_code IS NOT NULL OR cf_ray IS NOT NULL
         OR user_agent IS NOT NULL OR referer IS NOT NULL OR accept_language IS NOT NULL
         OR query_json <> '{}'::jsonb);

  IF v_delete_before IS NOT NULL THEN
    SELECT count(*) INTO v_deleted FROM public.qr_scan_log WHERE requested_at < v_delete_before;
  END IF;

  IF NOT v_dry THEN
    -- The scan, its outcome, its inventory snapshot and its aggregate
    -- geography stay; only the identifying request detail is removed.
    UPDATE public.qr_scan_log
    SET client_ip = NULL,
        forwarded_for = NULL,
        cf_latitude = NULL,
        cf_longitude = NULL,
        cf_postal_code = NULL,
        cf_ray = NULL,
        user_agent = NULL,
        referer = NULL,
        accept_language = NULL,
        query_json = '{}'::jsonb,
        metadata = metadata || jsonb_build_object('retention_redacted_at', v_as_of)
    WHERE requested_at < v_redact_before
      AND (client_ip IS NOT NULL OR forwarded_for IS NOT NULL OR cf_latitude IS NOT NULL
           OR cf_longitude IS NOT NULL OR cf_postal_code IS NOT NULL OR cf_ray IS NOT NULL
           OR user_agent IS NOT NULL OR referer IS NOT NULL OR accept_language IS NOT NULL
           OR query_json <> '{}'::jsonb);

    IF v_delete_before IS NOT NULL THEN
      DELETE FROM public.qr_scan_log WHERE requested_at < v_delete_before;
    END IF;
  END IF;

  INSERT INTO public.qr_scan_log_retention_runs(
    operator, as_of, dry_run, raw_ip_retention_days, scan_log_retention_days, redacted_rows, deleted_rows)
  VALUES (v_operator, v_as_of, v_dry, v_raw_days, v_keep_days, v_redacted, v_deleted);

  RETURN jsonb_build_object(
    'operator', v_operator,
    'as_of', v_as_of,
    'dry_run', v_dry,
    'raw_ip_retention_days', v_raw_days,
    'scan_log_retention_days', v_keep_days,
    'redact_before', v_redact_before,
    'delete_before', v_delete_before,
    'redacted_rows', v_redacted,
    'deleted_rows', v_deleted);
END;
$$;

COMMENT ON FUNCTION public.mp_qr_log_apply_retention(text, boolean, timestamptz) IS
  'Issue #81: operator-triggered QR retention. Defaults to a dry run, requires the administrator boundary, removes only the identifying request detail of older scans (and whole records when a record retention is configured), and records every run including dry runs.';

COMMIT;
