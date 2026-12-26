#!/usr/bin/env bash
# Isolated native Appsmith rehearsal of the combined MushroomProcess export (#209 + #329). Synthetic data only.
set -euo pipefail
K="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
docker info >/dev/null 2>&1 && D=(docker) || D=(sudo -n docker)
SUBNET="${SUBNET:-10.219.0}"
remove() {
  "${D[@]}" rm -f -v ro320-pg ro320-stub ro320-appsmith >/dev/null 2>&1 || true
  "${D[@]}" volume rm ro320-stacks >/dev/null 2>&1 || true
  "${D[@]}" network rm ro320-net >/dev/null 2>&1 || true
  echo "remaining ro320 objects: $( { "${D[@]}" ps -aq -f name=^ro320-; "${D[@]}" volume ls -q -f name=^ro320-; "${D[@]}" network ls -q -f name=^ro320-; } | wc -l)"
}
[[ "${1:-}" == --remove ]] && { remove; exit; }
MP="$(cd "$1" && pwd)"; mkdir -p "$2"; OUT="$(cd "$2" && pwd)"
if [[ -n "$("${D[@]}" ps -aq -f name=^ro320-)$("${D[@]}" volume ls -q -f name=^ro320-)$("${D[@]}" network ls -q -f name=^ro320-)" ]]; then
  echo 'ro320-* already exists; look at it, then run: run.sh --remove' >&2; exit 1
fi
exec > >(tee "$OUT/rehearsal.log") 2>&1
"${D[@]}" ps -a --format '{{.Names}} {{.ID}} {{.State}}' | sort > "$OUT/other-containers-before"
[[ "${KEEP:-0}" == 1 ]] || trap remove EXIT
PW="$(python3 -c 'import secrets;print(secrets.token_urlsafe(24))')"; export RO320_PASSWORD="$PW" RO320_BASE="http://$SUBNET.30" RO320_PG="$SUBNET.10" RO320_STUB="http://$SUBNET.20:8080" RO320_OUT="$OUT" RO320_EXPORT="$MP/appsmith/MushroomProcess.json"
"${D[@]}" network create --internal --subnet "$SUBNET.0/24" ro320-net >/dev/null
"${D[@]}" run -d --name ro320-pg --network ro320-net --ip "$SUBNET.10" -e POSTGRES_USER=commerce_test -e POSTGRES_DB=commerce_test -e POSTGRES_PASSWORD="$PW" -v "$MP/schema:/schema:ro" postgres:16 >/dev/null
"${D[@]}" run -d --name ro320-stub --network ro320-net --ip "$SUBNET.20" -v "$K/stub.py:/stub.py:ro" python:3.12-alpine python -u /stub.py >/dev/null
"${D[@]}" run -d --name ro320-appsmith --network ro320-net --ip "$SUBNET.30" -e APPSMITH_DISABLE_TELEMETRY=true -v ro320-stacks:/appsmith-stacks appsmith/appsmith-ce:v2.4.2 >/dev/null
sql() { "${D[@]}" exec -i ro320-pg psql -X -q -v ON_ERROR_STOP=1 -U commerce_test -d commerce_test "$@"; }
for _ in $(seq 60); do "${D[@]}" exec ro320-pg pg_isready -h 127.0.0.1 -U commerce_test >/dev/null 2>&1 && break; sleep 1; done
# Schema through 106, then a non-owner Appsmith login, then forward upgrade 107-110 with the real deployment helper.
while read -r f; do case "$f" in *10[789]_*|*110_*) continue;; esac; sql -f "/$f" < /dev/null >/dev/null; done < <(cd "$MP" && python3 scripts/migration_manifest.py plan rebuild) 2> "$OUT/schema.err"
sql <<SQL
CREATE ROLE ro320_app LOGIN NOINHERIT PASSWORD '$PW'; GRANT USAGE ON SCHEMA public TO ro320_app;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO ro320_app; GRANT USAGE ON ALL SEQUENCES IN SCHEMA public TO ro320_app;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA public TO ro320_app;
SQL
[[ "${D[0]}" == docker ]] && export MP_DOCKER_DIRECT=1
deploy() { bash "$MP/scripts/deploy_latest_migrations.sh" --container ro320-pg --database commerce_test --user commerce_test --skip-verify "$@"; }
deploy --dry-run > "$OUT/migrations-before" 2>&1; deploy > "$OUT/migrations-apply" 2>&1; deploy --dry-run > "$OUT/migrations-after" 2>&1
grep -h PLAN_OK "$OUT"/migrations-{before,after}
# Grant least-privilege 107/108/109/110 APIs to the non-owner Appsmith role.
sql <<'SQL'
GRANT SELECT, INSERT ON TABLE public.mp_harvest_batches, public.mp_harvest_batch_lots TO ro320_app;
GRANT USAGE ON SEQUENCE public.mp_harvest_batches_batch_id_seq TO ro320_app;
GRANT EXECUTE ON FUNCTION
  public.mp_lot_next_harvest_flush_no(bigint),
  public.mp_lots_harvest_allocate_weights(numeric, integer),
  public.mp_lots_harvest_preview(bigint[], numeric, integer, integer),
  public.mp_lots_harvest_create_tray_products_batch(jsonb)
TO ro320_app;
SQL
sql -v app_role=ro320_app < "$MP/schema/pgsql/ops/settings_role_grants.sql"
sql -v app_role=ro320_app < "$MP/schema/pgsql/ops/lifecycle_state_reconciliation_role_grants.sql"
sql < "$K/seed.sql"
for _ in $(seq 100); do curl -sf -m 5 "$RO320_BASE/api/v1/health" >/dev/null && break; sleep 3; done
python3 "$K/kit.py"
node "$K/ui.cjs"
sql -At > "$OUT/database-after" <<'SQL'
SELECT 'receipts ' || count(*) || ' ' || coalesce(string_agg(external_order_id || ':' || amount || ':' || operator, ',' ORDER BY external_order_id), '') FROM public.mp_commerce_cash_receipts;
SQL
cat "$OUT/database-after"
grep -qx 'receipts 2 320001:20.00:ro320-admin@example.com,320002:20.00:ro320-admin@example.com' "$OUT/database-after"
sql < "$K/after.sql"
"${D[@]}" ps -a --format '{{.Names}} {{.ID}} {{.State}}' | grep -v '^ro320-' | sort | diff "$OUT/other-containers-before" - && echo 'other containers unchanged'
echo REHEARSAL_OK
