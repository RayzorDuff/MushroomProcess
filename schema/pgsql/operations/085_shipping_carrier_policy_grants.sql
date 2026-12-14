-- Grant permanent shipping policy administration to the reviewed shipping scope admin role.
\if :{?carrier_scope_role}
GRANT EXECUTE ON FUNCTION public.mp_shipping_carrier_policy(jsonb) TO :"carrier_scope_role";
\else
DO $$ BEGIN RAISE EXCEPTION 'Pass -v carrier_scope_role=<role>'; END $$;
\endif
