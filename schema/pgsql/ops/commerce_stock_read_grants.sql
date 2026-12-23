-- Only for a stock publisher that still uses the order worker's login. Migration 104 gives it a restricted login of its own.
-- Apply as the migration owner after commerce_role_grants.sql, with the same reviewed worker role.
-- The RootedOps stock publisher reads the inventory snapshot directly as that role:
-- mp_commerce_inventory() -> mp_ecommerce_catalog_inventory(), mp_inventory_specs() and
-- mp_inventory_legacy_hold() are invoker functions over these tables. Read-only; idempotent.
\set ON_ERROR_STOP on
\if :{?worker_role}
\else
 SELECT 1/0 AS supply_worker_role;
\endif
BEGIN;
SELECT format('GRANT SELECT ON public.items, public.recipes, public.mp_inventory_item_rules,
  public._m2m_products_lots_origin_lots, public.ecommerce_orders TO %I', :'worker_role') \gexec
COMMIT;
