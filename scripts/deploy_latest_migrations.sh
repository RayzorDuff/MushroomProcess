#!/usr/bin/env bash
# Plan, apply and verify the release-bounded upgrade path. Never replay history or
# run the current base over existing data.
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
FROM_RELEASE=""
VERIFY_ONLY=0
BACKUP_EVIDENCE=""
MAINTENANCE_REFERENCE=""

usage() {
  cat <<'EOF' >&2
Usage: bash scripts/deploy_latest_migrations.sh [options]

Options:
  --container NAME              PostgreSQL container name (default: mushroomprocess-bridge-postgres)
  --database NAME               Target database name (default: mushroomprocess_bridge)
  --user NAME                   PostgreSQL superuser/owner (default: container $POSTGRES_USER or postgres)
  --reviewed-direct-login MODE  Value for 066_shipping_verify_roles.sql (on|off, default: on)
  --from VERSION                Installed published release (default: the previous release)
  --dry-run                     Plan: read-only source evidence, hops, digests and pending state
  --verify                      Read-only: require every transition applied and roles verified
  --backup-evidence FILE        Required to apply: the verified database backup for this run
  --maintenance-reference TEXT  Required to apply: the approved maintenance window or run record
  --skip-verify                 Skip 066/074 role verification scripts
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
    --from) FROM_RELEASE="$2"; shift 2 ;;
    --verify) VERIFY_ONLY=1; shift ;;
    --backup-evidence) BACKUP_EVIDENCE="$2"; shift 2 ;;
    --maintenance-reference) MAINTENANCE_REFERENCE="$2"; shift 2 ;;
    -h|--help) usage ;;
    *) echo "Unknown option: $1" >&2; usage ;;
  esac
done
if (( DRY_RUN && VERIFY_ONLY )); then echo "Choose --dry-run or --verify" >&2; usage; fi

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

# The ordered registry schema/pgsql/migrations.json is the only source of
# upgrade identity and order (#186). The validator refuses unregistered numbered
# files, orphan checks, missing companions, unknown requirements, ambiguous order
# and changed released files. Loaders, backfills and rebuild-only baselines are
# never deployed. Never infer order or identity from the largest filename.
CHECK_DIR="$SCHEMA_DIR/operations/upgrade_checks"
REGISTRY="$SCHEMA_DIR/migrations.json"
VALIDATOR="$ROOT/scripts/migration_manifest.py"
MIGRATIONS=()
TESTS=()
declare -A SEEN=() REQUIRES=()
reviewed_file() {
  local path="$1"
  [[ -f "$path" && -s "$path" && ! -L "$path" ]] || {
    echo "Missing or invalid required file: $path" >&2; exit 1;
  }
  git -C "$ROOT" ls-files --error-unmatch -- "${path#"$ROOT/"}" >/dev/null 2>&1 || {
    echo "Untracked upgrade input: $path" >&2; exit 1;
  }
}
# Refuse changed tracked inputs and unreviewed new files. Never run a glob of
# historical tables, seeds, rollback scripts or arbitrary operational grants.
git -C "$ROOT" diff --quiet HEAD -- schema/pgsql scripts/deploy_latest_migrations.sh scripts/migration_manifest.py || {
  echo "Tracked upgrade inputs differ from HEAD; use a reviewed clean checkout." >&2; exit 1;
}
reviewed_file "$REGISTRY"
reviewed_file "$VALIDATOR"
python3 "$VALIDATOR" --root "$ROOT" check >/dev/null || {
  echo "Migration registry validation failed; see errors above." >&2; exit 1;
}
manifest_value() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$REGISTRY" "$1"; }
TARGET_RELEASE="$(manifest_value target_release)"
FROM_RELEASE="${FROM_RELEASE:-$(manifest_value published_release)}"
# Unsupported, unknown, newer and equal source releases are refused here.
plan="$(python3 "$VALIDATOR" --root "$ROOT" plan deploy --from "$FROM_RELEASE")" || exit 1
hops="$(python3 "$VALIDATOR" --root "$ROOT" plan hops --from "$FROM_RELEASE")" || exit 1
source_checks="$(python3 "$VALIDATOR" --root "$ROOT" plan source-check --from "$FROM_RELEASE")" || exit 1
while IFS='|' read -r stem rel kind requires; do
  [[ -n "$stem" ]] || continue
  if [[ -n "${SEEN[$stem]:-}" ]]; then
    echo "Ambiguous migration name: $stem" >&2; exit 1
  fi
  SEEN[$stem]=1
  REQUIRES[$stem]="$requires"
  reviewed_file "$SCHEMA_DIR/$rel"
  reviewed_file "$CHECK_DIR/$stem.sql"
  # Isolated regressions run after the upgrade; files up to 086 predate that contract.
  if [[ "$kind" == migration && "${stem:0:3}" > 086 ]]; then
    reviewed_file "$SCHEMA_DIR/tests/$stem.sql"
    TESTS+=("schema/pgsql/tests/$stem.sql")
  fi
  MIGRATIONS+=("$stem|$rel")
done <<< "$plan"
# An empty batch (a release without schema changes, or just after rotation) is a
# verified no-op: source evidence and role verification still run.
if (( TEST_PLAN )); then
  (( ${#TESTS[@]} == 0 )) || printf '%s\n' "${TESTS[@]}"
  exit 0
fi

# One deployment invocation per canonical repository checkout. Each migration
# must additionally retain its database-side prerequisite/locking contract.
lock_dir="$(git -C "$ROOT" rev-parse --absolute-git-dir)"
exec 9>"$lock_dir/mp-upgrade.lock"
flock -n 9 || { echo "Another migration deployment is running" >&2; exit 1; }

echo "==> [1/4] Verifying PostgreSQL container, database identity and installed release"
if ! "${DOCKER[@]}" inspect --format '{{.State.Running}}' "$CONTAINER" | grep -qx true; then
  echo "PostgreSQL container is not running: $CONTAINER" >&2
  exit 1
fi
connected="$(psql_query "SELECT current_database();")"
if [[ "$connected" != "$DATABASE" ]]; then
  echo "Wrong database: connected to '$connected', expected '$DATABASE'" >&2
  exit 1
fi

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

# Concurrency: hold one database advisory lock for the whole apply run.
if (( ! DRY_RUN && ! VERIFY_ONLY )); then
  lock_sql="SELECT pg_try_advisory_lock(hashtext('mushroomprocess-schema-upgrade'));"
  if [[ -n "$PG_USER" ]]; then
    coproc LOCK_SESSION { "${DOCKER[@]}" exec -i "$CONTAINER" psql -X -qAt -v ON_ERROR_STOP=1 -U "$PG_USER" -d "$DATABASE"; }
  else
    coproc LOCK_SESSION { "${DOCKER[@]}" exec -i "$CONTAINER" sh -c 'exec psql -X -qAt -v ON_ERROR_STOP=1 -U "${POSTGRES_USER:-postgres}" -d "$1"' _ "$DATABASE"; }
  fi
  printf '%s\n' "$lock_sql" >&"${LOCK_SESSION[1]}"
  locked=""
  read -r -t 60 locked <&"${LOCK_SESSION[0]}" || true
  if [[ "$locked" != t ]]; then
    echo "Another schema upgrade holds the database lock" >&2
    exit 1
  fi
fi

# A version claim is not evidence: the installed release must be observable.
while IFS= read -r rel; do
  [[ -n "$rel" ]] || continue
  reviewed_file "$SCHEMA_DIR/$rel"
  observed="$(state "$SCHEMA_DIR/$rel")"
  if [[ "$observed" != applied ]]; then
    echo "SOURCE RELEASE NOT PROVEN: release $FROM_RELEASE check $rel reports $observed for database $DATABASE." >&2
    gaps="$(python3 "$VALIDATOR" --root "$ROOT" explain "$rel")" || gaps=""
    if [[ -n "$gaps" ]]; then
      echo "Objects of release $FROM_RELEASE missing from $DATABASE (read-only; names only):" >&2
      psql_file <(printf 'BEGIN READ ONLY;\n%s\nROLLBACK;\n' "$gaps") -qAt | sed '/^BEGIN$/d; /^ROLLBACK$/d; s/^/  MISSING: /' >&2 ||
        echo "  The missing objects could not be listed." >&2
    fi
    echo "Do not install the base over data. Reconcile on a protected restored copy (docs/UPGRADING.md)." >&2
    exit 1
  fi
done <<< "$source_checks"
echo "  SOURCE_RELEASE_OK: release=$FROM_RELEASE target=$TARGET_RELEASE container=$CONTAINER database=$DATABASE"
while IFS='|' read -r hop_from hop_to hop_count; do
  echo "  TRANSITION: $hop_from -> $hop_to ($hop_count entries)"
done <<< "$hops"
echo "  AFFECTED_WRITERS: MushroomProcess Appsmith, n8n workflows, print daemon, shipping workers, RootedOps commerce services"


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

# Read-only pre-pass: an applied upgrade whose declared requirement is still
# pending means the installed state was produced out of order. Refuse it rather
# than applying the requirement underneath. A check that cannot be evaluated yet
# is left to the ordered pass below, which stops on unknown state.
declare -A PRESTATE=()
for entry in "${MIGRATIONS[@]}"; do
  stem="${entry%%|*}"
  PRESTATE[$stem]="$(state "$CHECK_DIR/$stem.sql" 2>/dev/null || echo unevaluated)"
done
for entry in "${MIGRATIONS[@]}"; do
  stem="${entry%%|*}"
  [[ "${PRESTATE[$stem]}" == applied ]] || continue
  IFS=',' read -r -a needs <<< "${REQUIRES[$stem]}"
  for need in "${needs[@]}"; do
    if [[ "${PRESTATE[$need]:-}" == pending || "${PRESTATE[$need]:-}" == unknown ]]; then
      echo "CONFLICTING MIGRATION STATE: $stem is applied but its requirement $need is ${PRESTATE[$need]}; investigate installed schema" >&2
      exit 1
    fi
  done
done

echo "==> [3/4] Checking and applying reviewed forward migrations"
applied_count=0
skipped_count=0
pending_count=0
authorized=0
authorize_apply() {
  (( authorized )) && return 0
  [[ -n "$BACKUP_EVIDENCE" && -f "$BACKUP_EVIDENCE" && -s "$BACKUP_EVIDENCE" && ! -L "$BACKUP_EVIDENCE" ]] || {
    echo "Applying requires --backup-evidence naming this run's verified, non-empty backup" >&2; exit 1; }
  [[ -n "$MAINTENANCE_REFERENCE" ]] || {
    echo "Applying requires --maintenance-reference for the approved window" >&2; exit 1; }
  echo "  BACKUP_EVIDENCE: sha256:$(sha256sum "$BACKUP_EVIDENCE" | awk '{print $1}')"
  echo "  MAINTENANCE_REFERENCE: $MAINTENANCE_REFERENCE"
  authorized=1
}
for entry in "${MIGRATIONS[@]}"; do
  stem="${entry%%|*}"
  rel="${entry#*|}"
  path="$SCHEMA_DIR/$rel"
  check="$CHECK_DIR/$stem.sql"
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
  if (( VERIFY_ONLY )); then
    echo "VERIFY FAILED: $rel is pending" >&2
    exit 1
  fi
  authorize_apply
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
  for stem in 066_shipping_verify_roles 074_catalog_verify_roles 104_stock_publisher_verify; do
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
  # The stock publisher login is optional: RootedOps provisions it.
  if [[ "$(psql_query "SELECT EXISTS (SELECT FROM pg_roles WHERE rolname = 'mp_stock_publisher')")" == t ]]; then
    psql_file "$verify_dir/104_stock_publisher_verify.sql"
  fi
  echo "  ROLE_VERIFICATION_OK"
fi

# Listings that sell without a lifecycle row predate migration 074. A schema upgrade
# never activates them, so name them here instead of leaving the upgrade looking complete (#179).
if (( DRY_RUN || VERIFY_ONLY )); then
  review="$SCHEMA_DIR/operations/catalog_review.sql"
  if [[ -f "$review" ]]; then
    reviewed_file "$review"
    if counts="$(psql_file "$review" -qAt 2>/dev/null | sed '/^BEGIN$/d; /^SET$/d; /^ROLLBACK$/d' |
        python3 -c 'import json,sys; s=json.load(sys.stdin)["summary"]; print("listings=%d selling_without_lifecycle_row=%d" % (s["listings"], s["selling_without_lifecycle_row"]))' 2>/dev/null)"; then
      echo "  CATALOG_REVIEW: $counts (details: schema/pgsql/operations/catalog_review.sql)"
    else
      echo "  CATALOG_REVIEW: not available on this database (needs migration 074); run it after the upgrade"
    fi
  fi
fi

if (( DRY_RUN )); then
  echo "DEPLOY_LATEST_MIGRATIONS_PLAN_OK: pending_first=$pending_count (no database writes)"
  exit 0
fi

if (( VERIFY_ONLY )); then
  echo "DEPLOY_LATEST_MIGRATIONS_VERIFY_OK: database=$DATABASE release=$TARGET_RELEASE verified=$skipped_count (no database writes)"
  exit 0
fi

echo "DEPLOY_LATEST_MIGRATIONS_OK: database=$DATABASE applied=$applied_count already_applied=$skipped_count rev=$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"
