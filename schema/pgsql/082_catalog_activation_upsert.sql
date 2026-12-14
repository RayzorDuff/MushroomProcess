-- The operator uses INSERT ON CONFLICT UPDATE. Only a real insert lacks
-- a pre-existing mapping. An AFTER INSERT exception rolls it back atomically.
BEGIN;
DROP TRIGGER mp_catalog_tax_activation_guard ON public.mp_catalog_mappings;
CREATE TRIGGER mp_catalog_tax_activation_guard
BEFORE UPDATE OF lifecycle_state ON public.mp_catalog_mappings
FOR EACH ROW EXECUTE FUNCTION public.mp_catalog_tax_activation_guard();
CREATE TRIGGER mp_catalog_tax_active_insert_guard
AFTER INSERT ON public.mp_catalog_mappings
FOR EACH ROW EXECUTE FUNCTION public.mp_catalog_tax_activation_guard();
COMMIT;
