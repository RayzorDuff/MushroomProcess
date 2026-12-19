-- 095 heat-treatment defaults, provenance and reviewed correction.
-- Applied only when every object exists and the legacy start signature
-- delegates to the guarded function; pending only when none exist.
WITH installed AS (
    SELECT
        to_regprocedure('public.mp_sterilizer_start_run(bigint,bigint,numeric,numeric,text,timestamp without time zone,text,numeric,text,text,text)') AS legacy_start,
        to_regclass('public.mp_commerce_inventory_assignments') AS assignments,
        EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = 'public.items'::regclass
                AND attname = 'heat_treatment_default' AND NOT attisdropped) AS item_column,
        EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = 'public.recipes'::regclass
                AND attname = 'heat_treatment_default' AND NOT attisdropped) AS recipe_column,
        (SELECT count(*) FROM pg_attribute WHERE attrelid = 'public.sterilization_runs'::regclass
                AND NOT attisdropped AND attname IN ('treatment_default', 'treatment_default_source',
                'treatment_override_reason', 'treatment_confirmed_by', 'treatment_confirmed_at',
                'treatment_request_key')) AS run_columns,
        to_regclass('public.mp_heat_treatment_default_changes') AS changes,
        to_regclass('public.mp_lot_treatment_correction_reviewers') AS reviewers,
        to_regclass('public.mp_lot_treatment_corrections') AS corrections,
        to_regclass('public.mp_lot_treatment_correction_lots') AS correction_lots,
        to_regclass('public.mp_heat_treatment_lot_provenance') AS provenance,
        to_regprocedure('public.mp_heat_treatment_resolve(bigint,bigint,numeric,text)') AS resolve_fn,
        to_regprocedure('public.mp_heat_treatment_set_default(jsonb)') AS set_default_fn,
        to_regprocedure('public.mp_heat_treatment_start_run(jsonb)') AS start_fn,
        to_regprocedure('public.mp_heat_treatment_complete_run(jsonb)') AS complete_fn,
        to_regprocedure('public.mp_lot_treatment_correction(jsonb)') AS correction_fn,
        to_regprocedure('public.mp_lot_treatment_correction_plan(text[],text,text)') AS plan_fn,
        EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'mp_heat_treatment_guard_run'
                AND tgrelid = 'public.sterilization_runs'::regclass) AS guard_trigger
), delegated AS (
    SELECT i.*, COALESCE(position('mp_heat_treatment_start_run' IN p.prosrc) > 0, false) AS legacy_delegates
    FROM installed i LEFT JOIN pg_proc p ON p.oid = i.legacy_start
)
SELECT CASE
    WHEN legacy_start IS NULL OR assignments IS NULL THEN 'unknown'
    WHEN NOT item_column AND NOT recipe_column AND run_columns = 0 AND changes IS NULL
        AND reviewers IS NULL AND corrections IS NULL AND correction_lots IS NULL AND provenance IS NULL
        AND resolve_fn IS NULL AND set_default_fn IS NULL AND start_fn IS NULL AND complete_fn IS NULL
        AND correction_fn IS NULL AND plan_fn IS NULL AND NOT guard_trigger AND NOT legacy_delegates
        THEN 'pending'
    WHEN item_column AND recipe_column AND run_columns = 6 AND changes IS NOT NULL
        AND reviewers IS NOT NULL AND corrections IS NOT NULL AND correction_lots IS NOT NULL
        AND provenance IS NOT NULL AND resolve_fn IS NOT NULL AND set_default_fn IS NOT NULL
        AND start_fn IS NOT NULL AND complete_fn IS NOT NULL AND correction_fn IS NOT NULL
        AND plan_fn IS NOT NULL AND guard_trigger AND legacy_delegates
        THEN 'applied'
    ELSE 'unknown'
END
FROM delegated;
