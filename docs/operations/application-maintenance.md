# Maintain Appsmith and workflows

The committed export [MushroomProcess.json](../../appsmith/MushroomProcess.json) is the import/review artifact. Source helpers and scoped overlays generate selected sections; they do not authorize deploying every historical renderer over the current export.

## Appsmith updates

Export both published and editor state privately before modifying an installed application. Record existing application/workspace URL, permissions, datasource IDs and server targets. Validate a candidate against isolated synthetic data first. Use an existing-application update only where supported by the installed Appsmith version; stop if import creates a new identity. Never delete/recreate the established app merely to work around import behavior. QR links/bookmarks, permissions and datasource bindings need separate migration review if identity must change.

Retain the complete current cultivation, extraction, reporting and Fulfillment pages. Do not use an older raw export or allocation renderer as the new baseline. For a source change to current Woo Fulfillment, the existing scoped renderer can write a separate candidate:

```bash
umask 077
python3 scripts/render_woo_fulfillment_page.py   --source appsmith/MushroomProcess.json --output /tmp/MushroomProcess-candidate.json
make validate
```

The renderer writes a local artifact; these commands do not import/publish it. Review both page states, actions and private bindings before an authorized update. Changes to navigation use the manifest and existing sync tool; stable page names/slugs remain contracts. Do not regenerate navigation merely to make a documentation diff.

### Normalize an exported application for review

The generic formatter preserves input key order by default. For an Appsmith
round trip, align the export against the reviewed canonical artifact instead:

```bash
umask 077
node scripts/pretty-json.mjs --in "$PRIVATE_EXPORT" \
  --baseline appsmith/MushroomProcess.json --out "$PRIVATE_CANDIDATE"
git diff --no-index --stat appsmith/MushroomProcess.json "$PRIVATE_CANDIDATE"
node --test scripts/tests/pretty-json.test.mjs
```

Keep both private files outside Git. Baseline mode aligns top-level record sets
by unique existing identities (action and collection ID; logical page name
with ID fallback; datasource name), and aligns object property order to the baseline. Missing or duplicate
identities retain the source array order with a warning. Nested array order,
all new or changed values, additions and deletions remain intact. The report
aggregates schema paths without printing values or record identities. This is
a comparison artifact, not an import or publication authorization. Do not
silently discard generated metadata until its behavior is verified against
actual exports. Review differences locally, including embedded action
datasource definitions; preserve portable datasource placeholders and never
commit raw private exports. Re-run deterministic renderers and validation
before publishing substantive changes. If only export metadata changed, retain
the canonical artifact and record acceptance separately.

### Provision and bind datasources

The [logical datasource manifest](../../appsmith/datasources.json) declares
each plugin, endpoint contract, credential reference, service and query probe.
Maintain one record for each required logical name in each target workspace.
Use a separate Appsmith instance or workspace and independently fenced
backends for Test3 and disposable rehearsals. The canonical export carries
portable placeholder settings. Preserve the installed internal n8n route and
its configured credentials on the workspace record.

Appsmith CE v2.4.2 resolves JSON datasource definitions in the target workspace.
A fresh import reuses an exact name with the same plugin. A name collision with
another plugin can create a suffixed datasource. On an existing-application
update, a matching Git sync ID can take precedence and rename its datasource
when the target name is free. Appsmith clears imported datasource configuration
before updating matched records, so connection and credential storage survive.
Action references are rewritten to the resolved datasource IDs. Before import,
compare exact names, plugin package names, installation IDs and Git sync IDs
against the artifact. Stop on a conflicting Git sync ID, missing ID or duplicate.
Recheck after every import. These behaviors are documented against the
[v2.4.2 importer source and regression tests](https://github.com/appsmithorg/appsmith/blob/v2.4.2/app/server/appsmith-server/src/main/java/com/appsmith/server/datasources/importable/DatasourceImportableServiceCEImpl.java).

1. Record the exact Appsmith version and target instance, workspace and
   application identity. Take private exports of the live and editor versions
   and record the current public/private setting, roles, page IDs and URLs.
   Use a complete Appsmith backup when datasource credential recovery is needed.
2. In Appsmith's Datasources editor, locate each logical name and plugin. Select
   the existing record by ID. For initial environment provisioning only, create
   a missing required record under the exact name in the intended workspace.
   Record its assigned ID. Bind its endpoint and credentials once per
   environment. Enter PostgreSQL passwords in the PostgreSQL credential form,
   REST custom webhook credentials using **API key** authentication with the
   reviewed header name, and admission with **Bearer token** authentication.
   Preserve working settings. If migrating a legacy plain header, review and
   verify the replacement on the same record, then remove the plain header.
   Use Appsmith's protected credential fields and the approved secret source.
   Appsmith encrypts values in the authentication form only. Values in the plain
   header list stay readable in its database, backups and API. For each REST
   datasource, record `authenticationType` and `headerNames` (names only) in the
   observation. The gate refuses a missing type, and any plain header other than
   `Accept` and `Content-Type`. Rotate a credential that was stored as a plain
   header after moving it.
3. Check effective operator access to the app and action execution, with a
   rejected non-operator control. Before any test probes, enforce egress
   restrictions from Appsmith and every downstream test backend. Verify the
   destinations and underlying DNS/network routing against a production deny-set,
   including ERP, Woo, databases, n8n and admission. Never use production order
   242 in Test3. Production credentials and ERP document links are inappropriate
   for synthetic tests. Where the current app or backend has a fixed production
   hostname, fence it before any view load or test and record the limitation.
4. Review saved datasource settings via Appsmith and run the manifest's
   read-only probes from Appsmith through the intended server-side
   authentication. Check the inner execution flag and expected backend
   response. A successful health endpoint or outer HTTP 200 alone is
   insufficient. Review SQL procedures and n8n graphs before execution.
   Capture a fresh private pre-import observation and run the gate below.
5. Use **Import** in the existing application's editor. The v2.4.2 mechanism
   posts multipart `file` to
   `/api/v1/applications/import/{workspaceId}?applicationId={id}` for a
   non-Git-connected application. The workspace-level import creates a new
   application and is only for a disposable first import. Follow the Appsmith
   Git update path for a Git-connected app after a separately qualified review
   of environment bindings. **On v2.4.2 this import reaches users at once,
   before Deploy**, and replaces unpublished editor changes. Review the
   candidate in an isolated instance first, and import only in an approved
   window with the private prior export ready.
6. Verify the editor bindings, workspace inventory, application identity,
   permissions, URLs and existing live page behavior. Re-run read-only probes
   against the updated editor. Compare all action bindings, then run
   `pre-publish` with fresh evidence. Because the import is already live, a
   failed gate means restoring the prior export, not merely withholding Deploy.
   Publish the exact reviewed application
   through Appsmith only after the gate passes. Repeat the same read-only
   checks in View mode and run `post-publish` before recording completion.

### Deployment gate evidence

Use mode-0600 JSON files outside the repository. Keep datasource settings and
execution results in Appsmith and record only the fields below. The checker
compares observations against the independently reviewed target profile and
candidate SHA. It deliberately uses reviewed operator observations for app
permissions, systemd, egress and query results. Collect them from the running
target before each phase. Appsmith's Publish button remains subject to Appsmith
permissions and this deployment procedure.

| File | Fields |
| --- | --- |
| Profile | `environment` (`production`, `test3`, or `isolated`), `target` (keys `origin`, `workspaceId`, `applicationId`, `applicationUrls`, `pages` (IDs and URLs), `permissions`, `public: false`, `gitConnected: false`), `datasources` (logical name → `id`, `gitSyncId` (or null), and `endpoint`), `productionHosts` (production host/IP deny-set for non-production) |
| Observation | `phase` (the gate phase), `environment`, `target` (same shape, collected independently), `version`, `artifactSha256`, `operatorAccessVerified`, `productionEgressBlocked` and `syntheticDataVerified` (non-production), `datasources` (workspace inventory), `bindings` (actual action mappings) |
| Inventory row | `name`, `id`, `gitSyncId` (or null), `plugin` (package name), `endpoint`, `verifiedServices` (service names checked against the manifest), `probe` (`action`, `success`, `readOnly`, `authenticated`) |

Use URL form for REST endpoints and `host:port/database` for PostgreSQL.
Include all workspace datasource names to detect suffixed duplicates. Include
each existing optional record in the profile for identity preservation.
Canonical action IDs use `PageName_queryName`. Resolve action and page IDs
against the installed application through editor or server action metadata,
using the actual datasource ID, not the export's datasource name or embedded
ID. The checker compares the complete editor action map at `pre-publish` and
the live map at `post-publish`. You can pass a fresh private Appsmith server
export of the observed app as `--installed-export` to resolve its logical
action bindings against the observed workspace inventory. An installed server
export represents both editor and live definitions. The gate checks for unique
workspace identities before accepting the map. Use the same profile before
and after import.
Before import, the probes may run on the installed app or a disposable probe app
in the same workspace using the same datasource records.

```bash
sha256sum appsmith/MushroomProcess.json
python3 scripts/check_appsmith_deployment.py --phase pre-import \
  --profile "$target_profile" --observed "$before_import"
python3 scripts/check_appsmith_deployment.py --phase pre-publish \
  --profile "$target_profile" --observed "$before_publish"
python3 scripts/check_appsmith_deployment.py --phase post-publish \
  --profile "$target_profile" --observed "$after_publish"
```

On an isolated Appsmith v2.4.2 target, provision the records before the first
import. Import once as a new disposable application, then import the same
candidate twice via the existing-application path. Compare workspace datasource
IDs, endpoints, query bindings, action permissions, URLs and authenticated
probe results at every step. Compare the published definitions before and
after each import and verify that publication affects only the intended app.
Then restore a private prior export to the same app and recheck. The browser
job does this on a disposable instance for the committed export
(`e2e/appsmith/reimport.py`); it does not cover the installed application's own
identities, the REST datasources' credentials or instance recovery. A source check
or a synthetic evidence check alone cannot establish this acceptance.

## Workflow updates

Import only the necessary `n8n/workflows/` definition over its identified existing workflow, preserving route, credential, schedule and activation identity. Keep new imports inactive pending review. PostgreSQL-backed workflows are current; the Airtable copies are legacy reference. Source activation metadata alone is not permission to run either.

The current Woo workflow retains six authenticated routes: list, pick, tracking, dispatch, open-order and unpick under `mushroomprocess/fulfillment/woo/`. Search/assignment are direct prepared Appsmith SQL actions; do not recreate retired SQL-only webhooks. Bind Header Auth, WordPress Basic Auth and PostgreSQL credentials to the actual existing nodes. The visible page uses list/open-order externally, not every retained route.

n8n stores every request header of a webhook in the execution data. The Woo Pack and Dispatch, Cash Receipts and Shipping Print workflows therefore save no execution data. Keep **Save failed production executions**, **Save successful production executions** and **Save manual executions** off when importing them, delete executions saved before this setting, and rotate the header credential if those executions were readable by anyone who should not have it. Errors are returned to the calling page. n8n hides an unsaved execution at once but erases its row at its next cleanup, within about 15 minutes, and only while `EXECUTIONS_DATA_PRUNE` is `true`. A database backup taken in between still contains it.

Commercial inventory/catalog, cash and Clover workflows have separate prerequisites and owners. Do not replace their identities, enable duplicate publishers or activate historical pollers during another page update. RootedOps owns authenticated Woo admission/accounting; inspect the [canonical integration guide](https://github.com/RayzorDuff/RootedOps/blob/main/docs/operations/commerce.md) rather than duplicating its private configuration.

## Verify and recover

First verify read-only page loads, role visibility, datasource identity and environment-specific URL guards. Mutation/browser/provider acceptance uses a separately authorized isolated fixture. CI and a successful import are not equivalent to live permission or delivery tests.

On failure stop affected writes, retain both artifacts, inspect uncertain receipts and restore the private prior export through the same identity-preserving mechanism and deployment gate. Restore the prior endpoint and credentials on the same datasource ID where needed. Preserve reservations, accounting and receipts. For instance recovery, preserve MongoDB records, the Appsmith stacks volume, the exact compatible Appsmith image and the matching encryption password and salt in protected recovery storage. Validate in a disconnected restore with production egress fenced before connecting any backend. Check datasource IDs and credential decryption there, then repeat read-only probes on isolated backend fixtures. Follow the [RootedOps backup and recovery guide](https://github.com/RayzorDuff/RootedOps/blob/main/docs/operations/backup-and-recovery.md). See [Upgrading](../UPGRADING.md) for migration and rollback boundaries.
