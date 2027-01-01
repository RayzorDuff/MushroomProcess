-- Return exactly one state for the installed migration.
WITH installed AS (
    SELECT num_nonnulls(to_regclass('public.v_forecasting_lot_ancestry'),
                        to_regclass('public.v_forecasting_lot_identity'),
                        to_regclass('public.v_forecasting_lot_observations'),
                        to_regprocedure('public.mp_forecast_tier_weight(text)'),
                        to_regprocedure('public.mp_forecast_cohort_statistic(numeric[])'),
                        to_regprocedure('public.mp_forecast_duration(bigint,text,timestamp without time zone)'),
                        to_regprocedure('public.mp_predict_colonization(bigint,text,timestamp without time zone)'),
                        to_regprocedure('public.mp_predict_first_flush(bigint,timestamp without time zone)')) AS parts,
           -- Migration 108 registers these keys as prospective; 121 is the
           -- file that marks them implemented.
           (SELECT count(*) FROM public.application_settings
              WHERE implementation_status = 'implemented'
                AND setting_key IN ('forecasting.enabled',
                                    'forecasting.colonization_min_observations',
                                    'forecasting.first_flush_min_observations',
                                    'forecasting.minimum_confidence_to_display',
                                    'forecasting.history_window_days')) AS settings
)
SELECT CASE
    WHEN to_regclass('public.v_reporting_lot_timestamp_provenance') IS NULL
      OR to_regclass('public.application_settings') IS NULL THEN 'unknown'
    WHEN parts = 0 AND settings = 0 THEN 'pending'
    WHEN parts = 8 AND settings = 5 THEN 'applied'
    ELSE 'unknown'
END
FROM installed;
