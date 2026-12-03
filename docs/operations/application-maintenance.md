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

## Workflow updates

Import only the necessary `n8n/workflows/` definition over its identified existing workflow, preserving route, credential, schedule and activation identity. Keep new imports inactive pending review. PostgreSQL-backed workflows are current; the Airtable copies are legacy reference. Source activation metadata alone is not permission to run either.

The current Woo workflow retains six authenticated routes: list, pick, tracking, dispatch, open-order and unpick under `mushroomprocess/fulfillment/woo/`. Search/assignment are direct prepared Appsmith SQL actions; do not recreate retired SQL-only webhooks. Bind Header Auth, WordPress Basic Auth and PostgreSQL credentials to the actual existing nodes. The visible page uses list/open-order externally, not every retained route.

Commercial inventory/catalog, cash and Clover workflows have separate prerequisites and owners. Do not replace their identities, enable duplicate publishers or activate historical pollers during another page update. RootedOps owns authenticated Woo admission/accounting; inspect the [canonical integration guide](https://github.com/RayzorDuff/RootedOps/blob/main/docs/operations/commerce.md) rather than duplicating its private configuration.

## Verify and recover

First verify read-only page loads, role visibility, datasource identity and environment-specific URL guards. Mutation/browser/provider acceptance uses a separately authorized isolated fixture. CI and a successful import are not equivalent to live permission or delivery tests.

On failure stop affected writes, retain both artifacts, inspect uncertain receipts and restore the private prior export through the same identity-preserving mechanism. Restore matching workflow/bindings where necessary; no database reset or stock replay. See [Upgrading](../UPGRADING.md) for migration and rollback boundaries.
