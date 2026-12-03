# Install MushroomProcess

This is an administrator-led installation of the existing application. Use a new empty database for a fresh installation. For existing or recovered data, use [Upgrading](docs/UPGRADING.md) instead; do not recreate the schema or load CSVs over it.

## Prerequisites and service ownership

Use PostgreSQL 16, the version exercised by native CI, with a role authorized to create `pgcrypto` during installation. Appsmith must support the committed export's widget/schema versions. No independently validated minimum Appsmith or n8n version matrix is published; verify imports against the actual service versions in an isolated application before promotion. Use Node.js 22 and Python 3 for the repository validation/rendering tools. They are development tools, not replacement application servers.

[RootedOps installation](https://github.com/RayzorDuff/RootedOps/blob/main/INSTALL.md) supplies a supported Docker environment, PostgreSQL, Appsmith, n8n and optional NocoDB administration. Its infrastructure bootstrap does not initialize MushroomProcess schema or business data. Run the database command below on that host from the MushroomProcess checkout after RootedOps services are healthy.

Separately provisioned PostgreSQL/Appsmith/n8n services can use the same SQL and application artifacts. MushroomProcess does not supply their installer, TLS, accounts, network routing or backups. Configure Appsmith server-side reachability to PostgreSQL and n8n; browser loopback is not a server datasource address. External workflows are optional for cultivation-only use. Printing through the current daemon additionally requires NocoDB access to the PostgreSQL base and a configured local printer host.

Fetch reviewed source and record the selected commit. Keep the deployment checkout separate from development. Production promotion is owner-controlled; do not assume `main`, `production` and the installed application are identical.

## Initialize an empty database

The following is the existing RootedOps isolated-container procedure. It streams exact SQL filenames into a private container, rejects an existing Lots table and excludes organization-specific personnel seed data. It makes database changes; run only against the new evaluation database selected in the generated RootedOps configuration.

```bash
deployment="$HOME/RootedOps/.test-deployment"
core=(sudo docker compose --env-file "$deployment/.env" -f "$deployment/core.yml")
(
  set -euo pipefail
  cd schema/pgsql
  tar -cf - -- 0*.sql 124_operator_identity_backfill_and_review_integration.sql
) | "${core[@]}" exec -T mushroomprocess-bridge-postgres bash -c '
  set -euo pipefail
  export LC_ALL=C
  dir=$(mktemp -d)
  trap "rm -rf -- \"$dir\"" EXIT
  tar -xf - -C "$dir"
  psql_cmd=(psql -X -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB")
  existing=$("${psql_cmd[@]}" -Atc "SELECT to_regclass(\$\$public.lots\$\$) IS NOT NULL")
  [[ "$existing" == f ]] || { echo "MushroomProcess is already initialized" >&2; exit 1; }
  for file in "$dir"/0*.sql; do
    [[ "$file" == */022_personnel_reviews_seeds.sql ]] && continue
    "${psql_cmd[@]}" -f "$file"
  done
  "${psql_cmd[@]}" -f "$dir/124_operator_identity_backfill_and_review_integration.sql"
'
```

For a separately provisioned database, run the same ordered `0*.sql` files with `psql -X -v ON_ERROR_STOP=1 -f`, skipping `022_personnel_reviews_seeds.sql`, then run the exact `124_*` file. Configure private connection parameters in your normal PostgreSQL client environment. Use `-f`, not concatenated stdin: the extraction provenance migration uses `\ir` relative to its own file. Preserve full filenames and lexicographic order: the two `051_*` files are different migrations. Do not include `100_load.sql`; it is a historical data loader. If initialization fails, preserve the error and inspect it. Retry on a new empty database rather than guessing which destructive baseline statements are safe to repeat.

## Configure initial reference data

The schema intentionally contains no complete generic production catalog. Do not import `schema/pgsql/csv/` or `schema/export/` as installation defaults: they preserve historical operational records. `schema/pgsql/data/000_example_recipe_seed.sql` is an optional, explicitly synthetic Recipe/Ingredient example, not a full production setup. The commerce CI seed is restricted to the empty disposable `commerce_test` database and is not an onboarding script.

An administrator must configure these base records through reviewed SQL or an appropriately restricted NocoDB connection:

| Record | Required operational meaning |
| --- | --- |
| Items | Active name/category, intended unit sizes and `single_recipe`/`multi_recipe` component behavior. Workflow-specific validation applies beyond nullable table columns. |
| Recipes and Ingredients | Use **Recipes - Manage** for structured quantities, instructions and component plans after Items exist. Keep actual Lot component history read-only. |
| Strains | Active `species_strain` label and reviewed regulation flag; do not infer one from a product name. |
| Locations | Active names/types matching workflow options; define intended production/storage destinations and unique terminal locations such as Shipped, Consumed and Missing or Lost where used. |
| Operator identities | Match the actual signed-in Appsmith email/name. The shared database helper can establish a personnel subject from that identity; it does not grant Appsmith access. |

For a new synthetic test identity, a DBA may call `SELECT public.mp_ensure_personnel_subject('test.operator@example.invalid');` after confirming the database is the isolated target. It creates/updates an identity record; it is not an authentication or authorization test. Review personnel data access separately. No complete Item/Location setup wizard or general vendor-purchase receiving interface is shipped; this is a current manual setup responsibility, not a hidden migration step.

## Import Appsmith and bind datasources

Import [appsmith/MushroomProcess.json](appsmith/MushroomProcess.json) into a private new application for a fresh install. Map `mushroomprocess-postgres` to the new database, test it and inspect `current_database()` and `current_user` privately. Keep application and database accounts separate. Assign only reviewed function/table/sequence rights needed by invoker functions; new commerce helpers revoke PUBLIC execution. Do not use a superuser datasource as a permissions workaround.

The export also contains n8n REST datasource references, including separate cash and commerce integrations. Bind only those needed for this installation. Resolve server-side URLs and authentication in Appsmith's datasource editor; do not place tokens in widgets or browser storage. Review every automatic page-load query and every external destination before publishing. Cold-load the cultivation, recipe, reporting and inventory pages without mutations first.

For existing applications, import is an update only if the installed Appsmith version can preserve the established application identity. Stop if it creates a different app/URL. Back up both published and editor states and preserve datasource IDs, permissions and QR/bookmark destinations. See [application maintenance](docs/operations/application-maintenance.md).

## Configure workflows deliberately

Import only required PostgreSQL-backed workflows from `n8n/workflows/`. Preserve existing workflow IDs/routes on upgrades and never activate two owners of the same webhook or schedule. An exported `active` field is not deployment permission. Keep imports inactive until private PostgreSQL, Header Auth, WordPress and provider credentials are reviewed. Test with isolated data and matching origins first.

Cultivation actions usually call PostgreSQL directly. The current Woo list and order-link actions require the authenticated Woo Pack and Dispatch workflow; search/assignment call PostgreSQL directly. The checked-in Woo source pins a site key and production/Test3 origin guard. Arbitrary new store domains require a reviewed source adaptation and tests; changing a datasource URL alone does not make fulfillment portable. [Configuration](docs/CONFIGURATION.md) lists these boundaries.

Do not enable order admission, stock publication, Clover polling, cash posting or public webhooks merely to finish installation. RootedOps owns the authenticated Woo intake/accounting adapters. Configure and accept each integration separately.

## Add printing and verify setup

If printing is needed, configure the local daemon using [printing](docs/operations/printing.md). Inspect its NocoDB metadata access and printer routing before starting polling. A configuration check contacts NocoDB but does not claim queue jobs. Keep the printer disconnected during unrelated application tests.

Verify service health, private login, exact database identity, read-only page loads, intended operator/reference data, workflow authentication and absence of unintended schedules. Back up the application database plus Appsmith/n8n/NocoDB state and keys through the hosting administrator. [RootedOps backup and recovery](https://github.com/RayzorDuff/RootedOps/blob/main/docs/operations/backup-and-recovery.md) is the canonical host procedure; MushroomProcess-specific checks are in [Operations](docs/OPERATIONS.md).

This procedure was reconciled with source and existing CI, not executed as a new live installation. [Troubleshooting](docs/TROUBLESHOOTING.md) records setup limitations and diagnostics.
