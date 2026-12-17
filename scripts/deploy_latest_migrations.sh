#!/usr/bin/env bash
# Discover reviewed forward upgrades and their state checks; never replay a baseline.
set -euo pipefail
export LC_ALL=C

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCHEMA_DIR="$ROOT/schema/pgsql"
CONTAINER="${MP_PG_CONTAINER:-mushroomprocess-bridge-postgres}"
DATABASE="${MP_PG_DATABASE:-mushroomprocess_bridge}"
PG_USER="${MP_PG_USER:-}"
DRY_RUN=0
SKIP_VERIFY=0
TEST_PLAN=0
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
  --test-plan                   List matching isolated regression tests (no database access)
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
    --test-plan) TEST_PLAN=1; shift ;;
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
    "${DOCKER[@]}" exec "$CONTAINER" psql -X -v ON_ERROR_STOP=1 -U "$PG_USER" -d "$DATABASE" -Atc "$sql" </dev/null
  else
    "${DOCKER[@]}" exec "$CONTAINER" sh -c 'psql -X -v ON_ERROR_STOP=1 -U "${POSTGRES_USER:-postgres}" -d "$1" -Atc "$2"' _ "$DATABASE" "$sql" </dev/null
  fi
}

psql_file() {
  local file="$1"
  shift
  if [[ -n "$PG_USER" ]]; then
    "${DOCKER[@]}" exec -i "$CONTAINER" psql -X -v ON_ERROR_STOP=1 "$@" -U "$PG_USER" -d "$DATABASE" < "$file"
  else
    "${DOCKER[@]}" exec -i "$CONTAINER" sh -c 'u="${POSTGRES_USER:-postgres}"; db="$1"; shift; exec psql -X -v ON_ERROR_STOP=1 "$@" -U "$u" -d "$db"' _ "$DATABASE" "$@" < "$file"
  fi
}

# 086 is the established installed baseline, not a version ceiling. Historical
# data loads/backfills remain explicit operations, not forward upgrades.
# Every new numbered root migration must ship a same-name state check and test.
# Auxiliary operator SQL is opt-in by a same-name state check, not by numbering.
CHECK_DIR="$SCHEMA_DIR/operations/upgrade_checks"
shopt -s nullglob
MIGRATIONS=()
TESTS=()
declare -A SEEN=()
reviewed_file() {
  local path="$1"
  [[ -f "$path" && -s "$path" && ! -L "$path" ]] || {
    echo "Missing or invalid required file: $path" >&2; exit 1;
  }
  git -C "$ROOT" ls-files --error-unmatch -- "${path#"$ROOT/"}" >/dev/null 2>&1 || {
    echo "Untracked upgrade input: $path" >&2; exit 1;
  }
}
add_migration() {
  local path="$1" stem="${1##*/}" check test
  [[ "$stem" =~ ^[0-9]{3}_[a-zA-Z0-9_]+\.sql$ ]] || {
    echo "Invalid migration name: $stem" >&2; exit 1;
  }
  if [[ -n "${SEEN[$stem]:-}" ]]; then
    echo "Ambiguous migration name: $stem" >&2; exit 1
  fi
  SEEN[$stem]=1
  check="$CHECK_DIR/$stem"
  reviewed_file "$path"
  reviewed_file "$check"
  MIGRATIONS+=("$stem|${path#"$SCHEMA_DIR/"}")
  if [[ "$path" == "$SCHEMA_DIR/$stem" ]]; then
    test="$SCHEMA_DIR/tests/$stem"
    reviewed_file "$test"
    TESTS+=("${test#"$ROOT/"}")
  fi
}
# Refuse changed tracked inputs and unreviewed new files. Never run a glob of
# historical tables, seeds, rollback scripts or arbitrary operational grants.
git -C "$ROOT" diff --quiet HEAD -- schema/pgsql scripts/deploy_latest_migrations.sh || {
  echo "Tracked upgrade inputs differ from HEAD; use a reviewed clean checkout." >&2; exit 1;
}
for path in "$SCHEMA_DIR"/[0-9][0-9][0-9]_*.sql; do
  stem="${path##*/}"
  number="${stem:0:3}"
  (( 10#$number >= 88 )) || continue
  case "$stem" in
    100_load.sql|124_operator_identity_backfill_and_review_integration.sql) continue ;;
  esac
  add_migration "$path"
done
for check in "$CHECK_DIR"/*.sql; do
  stem="${check##*/}"
  if [[ -f "$SCHEMA_DIR/operations/$stem" ]]; then
    add_migration "$SCHEMA_DIR/operations/$stem"
  elif [[ -z "${SEEN[$stem]:-}" ]]; then
    echo "Orphan or historical upgrade state check: $stem" >&2; exit 1
  fi
done
(( ${#MIGRATIONS[@]} > 0 )) || { echo "No reviewed upgrades found" >&2; exit 1; }
# Numeric prefix, root before auxiliary grants for the same number, then filename.
mapfile -t MIGRATIONS < <(
  for entry in "${MIGRATIONS[@]}"; do
    stem="${entry%%|*}"
    rel="${entry#*|}"
    rank=0; [[ "$rel" != operations/* ]] || rank=1
    printf '%s|%s|%s\n' "${stem:0:3}" "$rank" "$entry"
  done | sort | cut -d '|' -f3-
)
if (( TEST_PLAN )); then
  printf '%s\n' "${TESTS[@]}" | sort
  exit 0
fi

# One deployment invocation per canonical repository checkout. Each migration
# must additionally retain its database-side prerequisite/locking contract.
lock_dir="$(git -C "$ROOT" rev-parse --absolute-git-dir)"
exec 9>"$lock_dir/mp-upgrade.lock"
flock -n 9 || { echo "Another migration deployment is running" >&2; exit 1; }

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


echo "==> [2/4] Reviewing discovered migrations and isolated regression tests"
for entry in "${MIGRATIONS[@]}"; do
  rel="${entry#*|}"
  path="$SCHEMA_DIR/$rel"
  digest="$(sha256sum "$path" | awk '{print $1}')"
  echo "  FILE_OK: $rel (sha256:${digest:0:12})"
done
for test in "${TESTS[@]}"; do
  echo "  ISOLATED_TEST: $test (not executed on deployment target)"
done

state() {
  local path="$1"
  # Probe in a read-only transaction and require exactly one recognized result.
  local result
  result="$(psql_file <(printf 'BEGIN READ ONLY;\n'; cat "$path"; printf '\nROLLBACK;\n') -qAt)" || return 1
  # psql -c can emit transaction command tags; ignore only exact known tags.
  result="$(printf '%s\n' "$result" | sed '/^BEGIN$/d; /^ROLLBACK$/d')"
  case "$result" in applied|pending|unknown) printf '%s\n' "$result" ;;
    *) echo "Invalid migration state output: $path" >&2; return 1 ;;
  esac
}

echo "==> [3/4] Checking and applying reviewed forward migrations"
applied_count=0
skipped_count=0
pending_count=0
for entry in "${MIGRATIONS[@]}"; do
  stem="${entry%%|*}"
  rel="${entry#*|}"
  path="$SCHEMA_DIR/$rel"
  check="$CHECK_DIR/$stem"
  if (( DRY_RUN && pending_count )); then
    echo "  DEFERRED_CHECK (earlier pending prerequisite): $rel"
    continue
  fi
  already="$(state "$check")"
  case "$already" in
    applied)
      echo "  ALREADY_APPLIED: $rel"
      skipped_count=$((skipped_count + 1))
      continue ;;
    unknown)
      echo "UNKNOWN MIGRATION STATE: $rel; investigate installed schema" >&2
      exit 1 ;;
    pending) ;;
  esac
  if (( DRY_RUN )); then
    echo "  PENDING (dry-run): $rel"
    pending_count=$((pending_count + 1))
    continue
  fi
  echo "  APPLYING: $rel"
  psql_file "$path"
  post="$(state "$check")"
  if [[ "$post" != "applied" ]]; then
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

if (( DRY_RUN )); then
  echo "DEPLOY_LATEST_MIGRATIONS_PLAN_OK: pending_first=$pending_count (no database writes)"
  exit 0
fi

echo "DEPLOY_LATEST_MIGRATIONS_OK: database=$DATABASE applied=$applied_count already_applied=$skipped_count rev=$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"
