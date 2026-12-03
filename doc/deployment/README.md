# MushroomProcess coordinated production preparation

Source is merged main a914b993861b073e5f39e88c9dc6d92ea31af90e (#131). Canonical Appsmith artifact: `appsmith/MushroomProcess.json`, SHA256 `53036e3bbe61ddbb3c93f00d30427ef75ec87630f108996933d324815c36493d`. This documentation changes no application source, SQL or workflow. Production was not accessed. For current changes, follow [RootedOps upgrading](https://github.com/RayzorDuff/RootedOps/blob/main/docs/UPGRADING.md) and [backup operations](https://github.com/RayzorDuff/RootedOps/blob/main/docs/operations/backup-and-recovery.md). The [original reviewed discovery procedure](https://github.com/RayzorDuff/RootedOps/blob/v1.6.0/doc/deployment/README.md) is historical evidence; it does not reopen completed release gates. The manifest is a candidate inventory, not an apply-all script.

## Database reconciliation

The November 22 `doc/woo-launch-batch.md` baseline names main 70b44b9 and installed 058/060/062. Subsequent `doc/woo-fulfillment-assignment.md` records actual inventory assignment, so 064 may already be installed. Neither history is a complete current production ledger. Run `doc/deployment/readonly.sql` and compare actual schema/functions/ACLs and any discovered migration tracker. The `mp_commerce_*` order/event/reservation/assignment receipts are a **business ledger**, not proof of SQL migration application. Do not infer unapplied changes from absent migration tracking.

`manifest.json` pins exact candidate filenames and dependency order 051_erp_commerce_catalog → 052_commerce_order_ledger → 053_preserve_product_spawn_timezone → 054_commerce_operational_bridge → 055_commerce_atomic_shipment → 056_commerce_pack_dispatch → 057_commerce_lot_dispatch → 058_ecwid_shared_inventory → 059_commerce_shared_pool_fulfillment → 060_fulfillment_allocation → 061_commerce_cash_receipts → 062_product_id_collision → 063_fulfillment_search_performance → 064_woo_inventory_assignment. Select only genuinely missing reviewed changes with their prerequisites verified. 061 is the existing separate cash capability, not authorization to enable cash or Clover features. If an earlier baseline is missing, stop for a protected-clone reconciliation; do not run the full schema or CSV loader. The separate `051_extraction_batch_provenance.sql` is an independently named historical migration: retain it and its history; do not renumber or treat the two 051 files as interchangeable.

064 is non-idempotent and clones the installed dispatch definitions only after guarded shape checks. If its assignment table/functions already exist, do not rerun it. Partial presence or unexpected dispatch bodies is a stop condition; preserve assignment/fulfillment history and produce a reviewed forward correction. Do not blindly run the old `deploy_woo_fulfillment_assignment.sh` just because a repository checkout changed. Source-only workflow cleanup and #131's origin correction do not require a new 064 execution.

Expected objects include `mp_commerce_orders`, reservations/events/payment matches/ERP links, shipments and shipped units, fulfillment allocations/dispatches, and `mp_commerce_inventory_assignments`; exact object names per candidate appear in the manifest. Verify assignment/search function signatures `mp_commerce_assign_inventory(jsonb)` and `mp_commerce_assignment_search(jsonb)`, ownership, FK/unique constraints, and effective invoker privileges. Compare complete definitions on a protected clone when fingerprints differ; object existence alone is insufficient.

Review grant files separately, only for the discovered existing roles (not PUBLIC):

| File | Variables / prerequisite |
|---|---|
| schema/pgsql/ops/commerce_role_grants.sql | worker_role, fulfillment_role; after 054–057 |
| schema/pgsql/operations/058_ecwid_publisher_grants.sql | publisher_role; only if that existing publisher is required |
| schema/pgsql/operations/060_fulfillment_api_grants.sql | api_role; existing fulfillment role |
| schema/pgsql/operations/061_cash_api_grants.sql | api_role, worker_role; cash capability only if already approved |
| schema/pgsql/operations/064_woo_assignment_api_grants.sql | api_role; discovered production Appsmith SQL role, historically mushroomprocess_bridge |

The common transaction invocation supports `psql -v api_role=REVIEWED_ROLE` (and other listed role variables). Stop until the actual role is verified from its existing datasource. Do not create credentials or grant to a guessed role.

## n8n identities and update scope

Export before modification and compare with `manifest.json`. The Woo Pack and Dispatch workflow source ID is `jWEBkgUXZbvp5GGf`; preserve the actual existing production ID. Its six authenticated webhook routes are list, pick, tracking, dispatch, open-order and unpick under `mushroomprocess/fulfillment/woo/`. Both **Read Woo fulfillment orders** and **Resolve Woo generated order URL** retain the existing production WordPress Basic Auth credential. All six webhooks retain existing Header Auth; PostgreSQL nodes retain the reviewed production MP credential. Preserve webhook paths, activation, schedules and IDs. Source active=true is not authorization to publish.

Current Appsmith `qWooInventorySearch`/`qWooAssign` call PostgreSQL directly; obsolete n8n search/assign webhook branches are removed from this candidate. Do not recreate them or remove credentials still used by remaining nodes. Verify installed direct-SQL role and 064 first. The older Fulfillment API workflow source ID `vZc252KhBVBv8mY9` is source-inactive and has separate legacy callers; Cash Receipts has no recorded source ID. Compare their changed files since 70b44b9, but update only an identified necessary production consumer. Do not activate inactive source workflows by importing them. No broad workflow replacement or legacy consumer shutdown.

Commercial Catalog Snapshot / Commercial Inventory Sync and Ecwid publishing are upstream inventory dependencies: privately inventory their current IDs, active state and route/database targets before enabling consumers, but do not republish them merely because they exist. SignatureGate's available-products consumer must see the correct MP database, eligibility rules and assigned-location scope before SG activation. Unmerged USPS/Clover development, postage/pickup and payment poller activation are excluded. A Clover workflow file already in main is not authorization to activate it.

## Canonical Appsmith JSON promotion

1. Export the established production application **and** any unpublished editor state privately. Record workspace/application IDs, URL, existing datasource IDs/targets and current published artifact. Verify candidate hash with `sha256sum appsmith/MushroomProcess.json` at the pinned source revision.
2. If the installed Appsmith version supports an existing-application import/update, use that explicitly, selecting this existing production application. First validate in a private candidate app bound only to isolated synthetic fixtures; never bind a test app to production for mutation tests. Preserve unrelated cultivation/extraction pages and printer/application links.
3. Map the candidate's PostgreSQL and n8n/WordPress datasource references to the existing verified production bindings. Do not import test credentials, replace shared credentials, or infer a database from a datasource name. Confirm current_database/current_user with read-only diagnostics. Preserve the default production Woo admin origin `https://dankmushrooms.net/wp-admin/` and legacy ledger site key `danks.store`; #131's Test3 origin guard does not authorize changing production origin.
4. **Stop if import creates a new application identity or cannot safely update the existing one.** Do not delete/replace the old app. A separate explicit migration approval must cover new application ID/URL, bookmarks, QR/application links, permissions, datasource bindings, published routing and rollback to the retained original. Ordinary import is not proof of identity preservation.
5. Review the complete diff, query startup settings and external routes. Preview read-only pages; require compatible schema and workflows. At the activation gate the operator publishes through the supported existing-application mechanism. Record resulting published identity/revision privately.
6. On failure stop new writes, restore the private previous JSON through the same supported identity-preserving update path, rebind original datasources, preview and publish. Keep both artifacts and reconcile any in-flight receipts; no inventory reset or replay.

## Acceptance and rollback

Accept hash/source identity, stable application URL/datasources, cold read-only page loads, eligible role visibility, correct order-link origin and existence of expected direct-SQL contracts. Inspect existing receipts and business-ledger invariants privately without replaying order 214 or assigning another unit. Historical order-214 acceptance is not authorization for a new inventory movement. Full browser→n8n→PostgreSQL mutation acceptance remains separate and requires an isolated fixture or explicit production operation approval.

Rollback files under `schema/pgsql/rollback/058`–`064` are not generic safe undo: 064 refuses to remove assignment history once receipts exist; review every guard and downstream dependency. Prefer consumer rollback and a forward correction. A database restore needs a separately approved outage and reconciliation of later writes. Never execute synthetic schema tests against production.
