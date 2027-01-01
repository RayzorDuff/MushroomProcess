#!/usr/bin/env bash
# Native Appsmith browser acceptance on a disposable GitHub-hosted runner.
#
# Environment: PGHOST PGPORT PGUSER PGPASSWORD of a disposable PostgreSQL 16 that the Appsmith container can
# reach on the runner; E2E_DATABASES (names to create, one independent repetition each); E2E_OUT (artifacts).
# Optional: E2E_JOURNEYS (names), E2E_EXTRA (additional journeys file), E2E_BEFORE (command run per database),
# E2E_RESTORE=1 (dump the first database, restore it, import and rebind again, and check what it shows),
# E2E_REIMPORT=1 (import the export again over the existing application and compare; defaults to E2E_RESTORE).
#
# To run another application (the defaults are this repository's):
#   E2E_APP_ROOT       checkout of the application under test
#   E2E_EXPORT         its Appsmith export, relative to E2E_APP_ROOT
#   E2E_DB_BUILD       command that builds the empty database named by PGDATABASE; replaces the steps below
#   E2E_AFTER          command run after the journeys (E2E_ORIGIN, E2E_STATE, E2E_OUT); first database only
#   E2E_EXTRA_FILES    files copied next to the extra journeys file (/private in the browser container)
#   E2E_DATASOURCES, E2E_RESTRICTED_DATASOURCES, E2E_USERS, E2E_INVITED   see provision.py
set -euo pipefail
[[ "${GITHUB_ACTIONS:-}" == true ]] || { echo 'Disposable CI only' >&2; exit 1; }

harness="$(cd "$(dirname "$0")/../.." && pwd)"
root="${E2E_APP_ROOT:-$harness}"
export_path="$root/${E2E_EXPORT:-appsmith/MushroomProcess.json}"
# Appsmith CE version of the RootedOps deployment (docker/docker-compose.yml), pinned by index digest.
appsmith_image='appsmith/appsmith-ce:v2.4.2@sha256:ec74dfc5136c72f75581012226d56963dded0e5492e1153b7c35b3441072c49f'
browser_image='mcr.microsoft.com/playwright/python:v1.55.0-noble'
origin='http://127.0.0.1:8200'
out="${E2E_OUT:?}"
mkdir -p "$out"
private="$(mktemp -d)"
name="appsmith-e2e-$$"
cleanup() {
  status=$?
  # Server log tail for diagnosis; synthetic credentials only, and values of password fields are removed.
  docker logs --tail 400 "$name" 2>&1 | sed -E 's/(password|token)([=": ]+)[^ ",}]+/\1\2[redacted]/Ig' > "$out/appsmith.log" || true
  docker rm -f -v "$name" >/dev/null 2>&1 || true
  rm -rf "$private"
  exit "$status"
}
trap cleanup EXIT

E2E_CATALOG_PASSWORD="$(openssl rand -hex 18)"
export E2E_CATALOG_PASSWORD
docker run -d --name "$name" -p 127.0.0.1:8200:80 --add-host host.docker.internal:host-gateway \
  -e APPSMITH_DISABLE_TELEMETRY=true -e APPSMITH_MAIL_ENABLED=false -e APPSMITH_BASE_URL=http://127.0.0.1:8200 \
  -e APPSMITH_ENCRYPTION_PASSWORD="$(openssl rand -hex 16)" -e APPSMITH_ENCRYPTION_SALT="$(openssl rand -hex 16)" \
  "$appsmith_image" >/dev/null

docker pull -q "$browser_image" >/dev/null
{
  echo "harness_revision=$(git -C "$harness" rev-parse HEAD)"
  echo "application_revision=$(git -C "$root" rev-parse HEAD)"
  echo "export_sha256=$(sha256sum "$export_path" | cut -d' ' -f1)"
  echo "appsmith_image=$appsmith_image"
  echo "appsmith_image_id=$(docker inspect -f '{{.Image}}' "$name")"
  echo "browser_image=$browser_image"
  echo "browser_image_digest=$(docker image inspect -f '{{join .RepoDigests ","}}' "$browser_image")"
  echo "postgres_version=$(psql -X -At -d postgres -c 'SHOW server_version')"
} | tee "$out/identity.txt"

# Import the export afresh, rebind it to one database and run the named journeys (none named: all).
accept() {
  local database="$1"; shift
  python3 "$harness/e2e/appsmith/provision.py" --origin "$origin" --database "$database" \
    --db-port "${PGPORT:-5432}" --export "$export_path" --state "$private/state.json"
  mkdir -p "$out/$database"
  local extra=() only=()
  if [[ -n "${E2E_EXTRA:-}" ]]; then cp "$E2E_EXTRA" "$private/extra.py"; extra=(--extra /private/extra.py); fi
  local file; for file in ${E2E_EXTRA_FILES:-}; do cp "$file" "$private/"; done
  if (( $# )); then only=(--only "$@"); fi
  docker run --rm --network host --user "$(id -u):$(id -g)" -e HOME=/tmp \
    -e PGHOST -e PGPORT -e PGUSER -e PGPASSWORD \
    -v "$harness:/app:ro" -v "$private:/private:ro" -v "$out/$database:/out" "$browser_image" bash -c \
    'set -e; pip install -q --target /tmp/deps playwright==1.55.0 "psycopg[binary]==3.3.6"
     PYTHONPATH=/tmp/deps exec python /app/e2e/appsmith/journeys.py --origin "$0" --state /private/state.json --out /out "$@"' \
    "$origin" "${extra[@]}" "${only[@]}" || failed=1
}

failed=0
first=''
journeys=()
if [[ -n "${E2E_JOURNEYS:-}" ]]; then read -r -a journeys <<< "$E2E_JOURNEYS"; fi
for database in ${E2E_DATABASES:?}; do
  first="${first:-$database}"
  psql -X -q -v ON_ERROR_STOP=1 -d postgres -c "CREATE DATABASE \"$database\""
  if [[ -n "${E2E_DB_BUILD:-}" ]]; then
    PGDATABASE="$database" bash -c "$E2E_DB_BUILD"
  else
    while IFS= read -r rel; do
      PGDATABASE="$database" psql -X -q -v ON_ERROR_STOP=1 -f "$root/$rel" >/dev/null
    done < <(python3 "$root/scripts/migration_manifest.py" plan rebuild)
    # Roles are cluster-wide. Provisioning refuses an operator role with members, so the login an earlier
    # repetition granted is removed first; roles.sql grants it again.
    psql -X -q -v ON_ERROR_STOP=1 -d postgres -c 'DROP ROLE IF EXISTS mp_e2e_catalog'
    PGDATABASE="$database" psql -X -q -v ON_ERROR_STOP=1 -f "$root/schema/pgsql/operations/074_catalog_provision.sql" >/dev/null
    PGDATABASE="$database" psql -X -q -v ON_ERROR_STOP=1 -v password="$E2E_CATALOG_PASSWORD" -f "$root/e2e/appsmith/roles.sql" >/dev/null
    PGDATABASE="$database" psql -X -q -v ON_ERROR_STOP=1 -f "$root/e2e/appsmith/fixtures.sql" >/dev/null
  fi
  if [[ -n "${E2E_BEFORE:-}" ]]; then PGDATABASE="$database" bash -c "$E2E_BEFORE"; fi
  accept "$database" "${journeys[@]}"
  # A further step against the imported, published application (first database only).
  if [[ -n "${E2E_AFTER:-}" && "$database" == "$first" ]]; then
    E2E_ORIGIN="$origin" E2E_STATE="$private/state.json" E2E_OUT="$out" bash -c "$E2E_AFTER" || failed=1
  fi
done

if [[ "${E2E_REIMPORT:-${E2E_RESTORE:-}}" == 1 ]]; then
  python3 "$harness/e2e/appsmith/reimport.py" --origin "$origin" --state "$private/state.json" \
    --export "$export_path" --out "$out" || failed=1
fi

if [[ "${E2E_RESTORE:-}" == 1 ]]; then
  # The client tools must match the server, so they run from the server image.
  tools=(docker run --rm -i --network host -e PGHOST -e PGPORT -e PGUSER -e PGPASSWORD postgres:16)
  "${tools[@]}" pg_dump -Fc -d "$first" > "$private/first.dump"
  psql -X -q -v ON_ERROR_STOP=1 -d postgres -c 'CREATE DATABASE e2e_restored'
  "${tools[@]}" pg_restore --exit-on-error -d e2e_restored < "$private/first.dump"
  accept e2e_restored restored
fi
exit "$failed"
