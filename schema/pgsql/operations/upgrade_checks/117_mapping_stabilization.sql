-- Return exactly one state for the installed migration.
WITH installed AS (
    SELECT num_nonnulls(to_regprocedure('public.mp_catalog_operator_106(jsonb)'),
                        to_regprocedure('public.mp_catalog_publish_plan_105(bigint,uuid,jsonb)'),
                        to_regprocedure('public.mp_catalog_editorial_fields(bigint,jsonb)'),
                        to_regprocedure('public.mp_catalog_publish_family(jsonb)')) AS parts,
           (SELECT count(*) FROM information_schema.columns WHERE table_schema = 'public'
              AND table_name = 'mp_catalog_mappings' AND column_name = 'editorial_verified_fields') AS columns,
           (SELECT count(*) FROM pg_trigger WHERE tgenabled = 'O' AND tgname = 'mp_catalog_editorial_rebaseline') AS guards
)
SELECT CASE
    WHEN to_regprocedure('public.mp_catalog_operator(jsonb)') IS NULL THEN 'unknown'
    WHEN parts = 0 AND columns = 0 AND guards = 0 THEN 'pending'
    WHEN parts = 4 AND columns = 1 AND guards = 1 THEN 'applied'
    ELSE 'unknown'
END
FROM installed;
