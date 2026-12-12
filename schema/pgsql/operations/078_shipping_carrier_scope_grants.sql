-- Migration owner. Supply an explicitly reviewed role with -v carrier_scope_role=ROLE.
-- Give this identity no worker, postage approval, print or direct table permissions.
\set ON_ERROR_STOP on
BEGIN;
GRANT USAGE ON SCHEMA public TO :"carrier_scope_role";
GRANT EXECUTE ON FUNCTION public.mp_shipping_carrier_scope(jsonb) TO :"carrier_scope_role";
COMMIT;
