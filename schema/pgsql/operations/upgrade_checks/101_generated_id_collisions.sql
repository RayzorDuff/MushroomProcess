-- Return exactly one state for the installed migration.
WITH generators AS (
    SELECT count(*) AS total,
           count(*) FILTER (WHERE prosrc LIKE '%mp_generated_business_id(%' AND prosecdef) AS corrected
    FROM pg_proc
    WHERE oid IN (
        to_regprocedure('public.set_autogen_ids_item_recipe_components()'),
        to_regprocedure('public.set_autogen_ids_lot_recipe_components()'),
        to_regprocedure('public.set_autogen_ids_sterilization_runs()'),
        to_regprocedure('public.set_autogen_ids_lots()'),
        to_regprocedure('public.set_autogen_ids_events()'),
        to_regprocedure('public.set_autogen_ids_print_queue()'),
        to_regprocedure('public.set_autogen_ids_personnel_review_subjects()'),
        to_regprocedure('public.set_autogen_ids_personnel_review_entries()'))
), helper AS (
    SELECT to_regprocedure('public.mp_generated_business_id(regclass,name,text,bigint)') IS NOT NULL AS present
)
SELECT CASE
    WHEN total = 8 AND corrected = 8 AND present THEN 'applied'
    WHEN total = 8 AND corrected = 0 AND NOT present THEN 'pending'
    ELSE 'unknown'
END
FROM generators, helper;
