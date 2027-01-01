-- Return exactly one state for the installed migration.
WITH installed AS (
    SELECT num_nonnulls(to_regprocedure('public.mp_product_retire_issue(bigint)'),
                        to_regprocedure('public.mp_products_retire(jsonb)'),
                        to_regprocedure('public.mp_casing_source_issue(bigint)'),
                        to_regprocedure('public.mp_lots_modify_with_casing(bigint[],text[],text,text,timestamp without time zone,text,bigint)')) AS parts,
           (SELECT count(*) FROM pg_proc p WHERE
              (p.oid = to_regprocedure('public.mp_lots_modify(bigint[],text[],text,text,timestamp without time zone,text)')
                 AND position('mp_lots_modify_with_casing' IN p.prosrc) > 0)
              OR (p.oid = to_regprocedure('public.mp_heat_treatment_resolve(bigint,bigint,numeric,text)')
                 AND position('v_item.category = ''casing''' IN p.prosrc) > 0)
              OR (p.oid = to_regprocedure('public.mp_reconciliation_location_state_admin_action(jsonb)')
                 AND position('v_expected_version = 0' IN p.prosrc) > 0)) AS replaced
)
SELECT CASE
    WHEN to_regprocedure('public.mp_heat_treatment_resolve(bigint,bigint,numeric,text)') IS NULL
         OR to_regprocedure('public.mp_reconciliation_location_state_admin_action(jsonb)') IS NULL
         OR to_regclass('public.mp_lc_preparations') IS NULL THEN 'unknown'
    WHEN parts = 0 AND replaced = 0 THEN 'pending'
    WHEN parts = 4 AND replaced = 3 THEN 'applied'
    ELSE 'unknown'
END
FROM installed;
