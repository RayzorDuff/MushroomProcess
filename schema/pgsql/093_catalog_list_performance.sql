-- Avoid excessive PostgreSQL JIT compilation overhead in
-- the catalog operator's complex inventory queries.
-- Preserve existing function logic, security and grants.

BEGIN;

ALTER FUNCTION public.mp_catalog_operator(jsonb)
    SET jit = off;

COMMIT;
