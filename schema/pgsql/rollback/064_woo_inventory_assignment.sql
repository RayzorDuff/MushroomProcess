BEGIN;
SELECT pg_advisory_xact_lock(520052);
DO $$ BEGIN
 IF EXISTS(SELECT 1 FROM public.mp_commerce_inventory_assignments) THEN
 RAISE EXCEPTION 'Inventory assignments exist: retain their movement history and use a reviewed forward correction'; END IF;
END $$;
DROP FUNCTION public.mp_commerce_assign_inventory(jsonb),public.mp_commerce_assignment_search(jsonb),
 public.mp_commerce_assign_package_internal(text,text,text),public.mp_commerce_assign_products_internal(text,text,text);
DROP TABLE public.mp_commerce_inventory_assignments;
COMMIT;
