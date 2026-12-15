#!/usr/bin/env bash
# Idempotent operator helper to bring an existing MushroomProcess PostgreSQL database
# current with reviewed Release B migrations (088 through 091, skipping unused 087)
# and associated restricted grants, followed by role verification.
#
# Safe and repeatable on existing production databases: detects already-applied
# migrations via live PostgreSQL catalog inspection and only executes missing steps
# in reviewed dependency order. Never replays historical pre-088 migrations.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCHEMA_DIR="$ROOT/schema/pgsql"
CONTAINER="${MP_PG_CONTAINER:-mushroomprocess-bridge-postgres}"
DATABASE="${MP_PG_DATABASE:-mushroomprocess_bridge}"
PG_USER="${MP_PG_USER:-}"
DRY_RUN=0
SKIP_VERIFY=0
REVIEWED_DIRECT_LOGIN="on"

usage() {
  cat <<'EOF' >&2
Usage: bash scripts/deploy_latest_migrations.sh [options]

Options:
  --container NAME              PostgreSQL container name (default: mushroomprocess-bridge-postgres)
  --database NAME               Target database name (default: mushroomprocess_bridge)
  --user NAME                   PostgreSQL superuser/owner (default: container $POSTGRES_USER or postgres)
  --reviewed-direct-login MODE  Value for 066_shipping_verify_roles.sql (on|off, default: on)
  --skip-verify                 Skip 066/074 role verification scripts
  --dry-run                     Inspect applied state and print pending migrations without executing
EOF
  exit 2
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --container) CONTAINER="$2"; shift 2 ;;
    --database) DATABASE="$2"; shift 2 ;;
    --user) PG_USER="$2"; shift 2 ;;
    --reviewed-direct-login) REVIEWED_DIRECT_LOGIN="$2"; shift 2 ;;
    --skip-verify) SKIP_VERIFY=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage ;;
    *) echo "Unknown option: $1" >&2; usage ;;
  esac
done

DOCKER=(sudo docker)
if [[ "${MP_DOCKER_DIRECT:-0}" == "1" ]]; then
  DOCKER=(docker)
fi

psql_query() {
  local sql="$1"
  if [[ -n "$PG_USER" ]]; then
    "${DOCKER[@]}" exec "$CONTAINER" psql -v ON_ERROR_STOP=1 -U "$PG_USER" -d "$DATABASE" -Atc "$sql" </dev/null
  else
    "${DOCKER[@]}" exec "$CONTAINER" sh -c 'psql -v ON_ERROR_STOP=1 -U "${POSTGRES_USER:-postgres}" -d "$1" -Atc "$2"' _ "$DATABASE" "$sql" </dev/null
  fi
}

psql_file() {
  local file="$1"
  shift
  if [[ -n "$PG_USER" ]]; then
    "${DOCKER[@]}" exec -i "$CONTAINER" psql -v ON_ERROR_STOP=1 "$@" -U "$PG_USER" -d "$DATABASE" < "$file"
  else
    "${DOCKER[@]}" exec -i "$CONTAINER" sh -c 'u="${POSTGRES_USER:-postgres}"; db="$1"; shift; exec psql -v ON_ERROR_STOP=1 "$@" -U "$u" -d "$db"' _ "$DATABASE" "$@" < "$file"
  fi
}

echo "==> [1/4] Verifying PostgreSQL container and Release B baseline (086)"
if ! "${DOCKER[@]}" inspect --format '{{.State.Running}}' "$CONTAINER" | grep -qx true; then
  echo "PostgreSQL container is not running: $CONTAINER" >&2
  exit 1
fi
baseline_ok="$(psql_query "SELECT (to_regclass('public.mp_carrier_pickups') IS NOT NULL AND to_regprocedure('public.mp_shipping_carrier_policy(jsonb)') IS NOT NULL)::text;")"
if [[ "$baseline_ok" != "true" ]]; then
  echo "Database $DATABASE is missing required 086 baseline (mp_carrier_pickups / mp_shipping_carrier_policy). Apply baseline migrations before running this helper." >&2
  exit 1
fi
echo "  BASELINE_086_OK: container=$CONTAINER database=$DATABASE"

# Ordered reviewed Release B migrations (087 is intentionally unused)
MIGRATIONS=(
  "088_shipping_policy_readonly_and_roles.sql|SELECT (strpos(pg_get_functiondef('public.mp_shipping_carrier_policy(jsonb)'::regprocedure), 'IF act = ''status'' THEN') > 0 AND strpos(pg_get_functiondef('public.mp_shipping_carrier_policy(jsonb)'::regprocedure), 'IF act = ''status'' THEN') < strpos(pg_get_functiondef('public.mp_shipping_carrier_policy(jsonb)'::regprocedure), 'INSERT INTO public.mp_shipping_carrier_config'))::text;"
  "089_usps_tracking_and_custody.sql|SELECT (to_regprocedure('public.mp_shipping_tracking_worker(jsonb)') IS NOT NULL AND EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='mp_shipping_boxes' AND column_name='handover_source') AND EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='mp_shipping_boxes' AND column_name='delivered_source') AND EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='public' AND table_name='mp_shipping_boxes' AND column_name='tracking_status'))::text;"
  "operations/089_shipping_tracking_grants.sql|SELECT ((NOT has_function_privilege('public', 'public.mp_shipping_tracking_worker(jsonb)', 'EXECUTE')) AND (NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='mp_shipping_worker') OR has_function_privilege('mp_shipping_worker', 'public.mp_shipping_tracking_worker(jsonb)', 'EXECUTE')))::text;"
  "090_bulk_manual_custody_confirmation.sql|SELECT (to_regprocedure('public.mp_shipping_bulk_handover(jsonb)') IS NOT NULL)::text;"
  "091_method_specific_fulfillment_milestones.sql|SELECT (to_regprocedure('public.mp_shipping_box_milestone(public.mp_shipping_boxes)') IS NOT NULL)::text;"
)

echo "==> [2/4] Verifying migration file integrity"
for entry in "${MIGRATIONS[@]}"; do
  rel="${entry%%|*}"
  path="$SCHEMA_DIR/$rel"
  if [[ ! -f "$path" || ! -s "$path" || -L "$path" ]]; then
    echo "Missing or invalid migration file: $path" >&2
    exit 1
  fi
  digest="$(sha256sum "$path" | awk '{print $1}')"
  echo "  FILE_OK: $rel (sha256:${digest:0:12})"
done

echo "==> [3/4] Checking and applying pending migrations in reviewed order"
applied_count=0
skipped_count=0
for entry in "${MIGRATIONS[@]}"; do
  rel="${entry%%|*}"
  probe="${entry#*|}"
  path="$SCHEMA_DIR/$rel"
  already="$(psql_query "$probe")"
  if [[ "$already" == "true" ]]; then
    echo "  ALREADY_APPLIED: $rel"
    skipped_count=$((skipped_count + 1))
    continue
  fi
  if (( DRY_RUN )); then
    echo "  PENDING (dry-run): $rel"
    continue
  fi
  echo "  APPLYING: $rel"
  psql_file "$path"
  post="$(psql_query "$probe")"
  if [[ "$post" != "true" ]]; then
    echo "MIGRATION VERIFICATION FAILED after applying $rel" >&2
    exit 1
  fi
  echo "  APPLIED_AND_VERIFIED: $rel"
  applied_count=$((applied_count + 1))
done

if (( DRY_RUN )); then
  echo "==> [4/4] Role verification skipped (dry-run)"
elif (( SKIP_VERIFY )); then
  echo "==> [4/4] Role verification skipped (--skip-verify)"
else
  echo "==> [4/4] Running restricted shipping and catalog role verification"
  # Verification SQL lives in operations and uses relative psql includes.
  # Expand the reviewed include on the host: stdin is sent to container psql,
  # whose filesystem does not contain the checkout.
  verify_dir="$(mktemp -d)"
  trap 'rm -rf -- "$verify_dir"' EXIT
  for stem in 066_shipping_verify_roles 074_catalog_verify_roles; do
    wrapper="$SCHEMA_DIR/operations/$stem.sql"
    include="$SCHEMA_DIR/operations/$stem.inc"
    [[ -s "$wrapper" && -s "$include" ]] || { echo "Missing role verifier: $stem" >&2; exit 1; }
    awk -v inc="$include" -v name="$stem.inc" '
      $0 == "\\ir " name {
        while ((getline line < inc) > 0) print line
        close(inc)
        count++
        next
      }
      {print}
      END {if (count != 1) exit 1}
    ' "$wrapper" > "$verify_dir/$stem.sql"
  done
  case "$REVIEWED_DIRECT_LOGIN" in
    on|reviewed_direct_login) profile=reviewed_direct_login ;;
    off|nologin) profile=nologin ;;
    *) echo "Invalid worker login profile" >&2; exit 2 ;;
  esac
  psql_file "$verify_dir/066_shipping_verify_roles.sql" -v "worker_login_profile=$profile"
  psql_file "$verify_dir/074_catalog_verify_roles.sql"
  echo "  ROLE_VERIFICATION_OK"
fi

echo "DEPLOY_LATEST_MIGRATIONS_OK: database=$DATABASE applied=$applied_count already_applied=$skipped_count rev=$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"
