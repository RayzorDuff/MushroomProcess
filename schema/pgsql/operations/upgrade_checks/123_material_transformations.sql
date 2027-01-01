-- Return exactly one state for the installed migration.
WITH installed AS (
    SELECT num_nonnulls(to_regclass('public.mp_material_classes'),
                        to_regclass('public.mp_transformation_types'),
                        to_regclass('public.mp_transformation_type_classes'),
                        to_regclass('public.mp_material_package_items'),
                        to_regclass('public.mp_material_transformations'),
                        to_regclass('public.mp_material_transformation_inputs'),
                        to_regclass('public.mp_material_transformation_additions'),
                        to_regclass('public.mp_material_transformation_outputs'),
                        to_regclass('public.v_material_transformations_active'),
                        to_regclass('public.v_material_lineage_edges'),
                        to_regclass('public.v_material_lots'),
                        to_regprocedure('public.mp_material_trace(text,bigint,text)'),
                        to_regprocedure('public.mp_material_origin_lots(text,bigint)'),
                        to_regprocedure('public.mp_material_transform(jsonb)'),
                        to_regprocedure('public.mp_material_reverse(jsonb)'),
                        to_regprocedure('public.mp_material_move_to_freeze_dryer(jsonb)'),
                        to_regprocedure('public.mp_material_lot_detail(text)')) AS parts,
           (SELECT count(*) FROM information_schema.columns WHERE table_schema = 'public'
              AND table_name = 'lots' AND column_name = 'remaining_weight_g') AS columns,
           (SELECT count(*) FROM pg_trigger WHERE tgenabled = 'O'
              AND tgname IN ('mp_material_append_only', 'mp_material_no_truncate', 'mp_material_guard_lot')) AS guards
)
SELECT CASE
    WHEN to_regprocedure('public.mp_products_start_extraction_batch(bigint,numeric,text,numeric,text,text,timestamp without time zone,text,numeric)') IS NULL
         OR to_regprocedure('public.mp_lifecycle_is_terminal_status(text)') IS NULL THEN 'unknown'
    WHEN parts = 0 AND columns = 0 AND guards = 0 THEN 'pending'
    WHEN parts = 17 AND columns = 1 AND guards = 9 THEN 'applied'
    ELSE 'unknown'
END
FROM installed;
