-- Return exactly one state for the installed migration.
WITH installed AS (
    SELECT num_nonnulls(to_regclass('public.v_qr_scan_analytics'),
                        to_regclass('public.qr_scan_log_retention_runs'),
                        to_regprocedure('public.mp_qr_mask_client_ip(inet)'),
                        to_regprocedure('public.mp_qr_analytics_summary(timestamptz,timestamptz,text,text,text,text,text,text,text,boolean,text,text,text,text,text,text)'),
                        to_regprocedure('public.mp_qr_analytics_series(text,timestamptz,timestamptz,text,text,text,text,text,text,text,boolean,text,text,text,text,text,text)'),
                        to_regprocedure('public.mp_qr_analytics_breakdown(text,timestamptz,timestamptz,integer,text,text,text,text,text,text,text,boolean,text,text,text,text,text,text)'),
                        to_regprocedure('public.mp_qr_log_apply_retention(text,boolean,timestamptz)')) AS parts,
           (SELECT count(*) FROM public.application_settings
              WHERE setting_key IN ('qr_analytics.raw_ip_retention_days',
                                    'qr_analytics.scan_log_retention_days',
                                    'qr_analytics.min_geography_group_size',
                                    'qr_analytics.detail_rows_max')) AS settings
)
SELECT CASE
    WHEN to_regclass('public.qr_scan_log') IS NULL
      OR to_regclass('public.application_settings') IS NULL THEN 'unknown'
    WHEN parts = 0 AND settings = 0 THEN 'pending'
    WHEN parts = 7 AND settings = 4 THEN 'applied'
    ELSE 'unknown'
END
FROM installed;
