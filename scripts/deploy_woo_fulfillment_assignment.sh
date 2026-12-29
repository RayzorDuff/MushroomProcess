#!/usr/bin/env bash
# Run on the Linode after pulling this commit. No workflow activation or order mutations.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
sudo -v
work="$HOME/commerce-migration/woo-fulfillment-$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -m 700 -p "$work"
mp_psql() {
  sudo docker exec -i mushroomprocess-bridge-postgres sh -ec \
    'exec psql -X -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" "$@"' mp-psql "$@"
}
test "$(mp_psql -qAt -c 'SELECT current_database()')" = mushroomprocess_bridge
mp_psql -qAt -c "SELECT ecommerce_id,available_quantity FROM public.mp_commerce_inventory() ORDER BY ecommerce_id" > "$work/stock-before.txt"
if test "$(mp_psql -qAt -c "SELECT to_regclass('public.mp_commerce_inventory_assignments') IS NULL")" = t; then
  sudo docker exec mushroomprocess-bridge-postgres sh -ec \
    'exec pg_dump -Fc -U "$POSTGRES_USER" -d "$POSTGRES_DB"' > "$work/database.dump"
  test -s "$work/database.dump"
  sudo docker exec -i mushroomprocess-bridge-postgres pg_restore --list < "$work/database.dump" > "$work/database-contents.txt"
  mp_psql < schema/pgsql/migrations/archive/v1.3.0/064_woo_inventory_assignment.sql
else
  echo '064 table already exists; recording installed definitions before continuing.'
fi
# Record installed function fingerprints for review. Existing receipts make
# blindly reapplying 064 inappropriate.
mp_psql -qAt -c "SELECT name,md5(pg_get_functiondef(name::regprocedure)) FROM unnest(ARRAY['public.mp_commerce_assign_inventory(jsonb)','public.mp_commerce_assignment_search(jsonb)','public.mp_commerce_assign_package_internal(text,text,text)','public.mp_commerce_assign_products_internal(text,text,text)']) name ORDER BY name" > "$work/functions.txt"
# This deployment uses the existing n8n role confirmed in the operator walkthrough.
mp_psql -v api_role=mushroomprocess_bridge < schema/pgsql/operations/064_woo_assignment_api_grants.sql
mp_psql -qAt -c "SELECT ecommerce_id,available_quantity FROM public.mp_commerce_inventory() ORDER BY ecommerce_id" > "$work/stock-after.txt"
if ! cmp -s "$work/stock-before.txt" "$work/stock-after.txt"; then
  echo 'Stock changed during setup. Inspect private before/after receipts before assigning inventory.'
  exit 1
fi
printf 'Migration installed; stock unchanged. No orders assigned. Private backup: %s\n' "$work"
printf 'Import appsmith/MushroomProcess.json and n8n/workflows/MushroomProcess - Woo Pack and Dispatch - PGSQL.json\n'
