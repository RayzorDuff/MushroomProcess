-- Apply with psql -v api_role=THE_EXISTING_FULFILLMENT_DATABASE_ROLE
BEGIN;
GRANT SELECT,INSERT ON public.mp_commerce_inventory_assignments TO :"api_role";
GRANT EXECUTE ON FUNCTION public.mp_commerce_assign_inventory(jsonb),public.mp_commerce_assignment_search(jsonb),
 public.mp_commerce_assign_package_internal(text,text,text),public.mp_commerce_assign_products_internal(text,text,text) TO :"api_role";
COMMIT;
