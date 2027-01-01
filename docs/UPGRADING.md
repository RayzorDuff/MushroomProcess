# Upgrade or roll back

A source checkout is separate from database migration, application import, workflow publication and production promotion. A documentation-only update does not require any of those runtime actions.

## Plan from the installed state

1. Record the installed source revision, database identity, Appsmith application/workspace URL and published/editor exports, workflow IDs/activation, private bindings and current inventory publisher.
2. Compare the target release notes and exact migration filenames with installed definitions, constraints, ownership and effective privileges. Use [deployment_readonly.sql](../schema/pgsql/operations/deployment_readonly.sql) as a reviewed diagnostic input, keeping its output private.
3. Do not infer migration application from order/business receipts or object existence alone. There is no universal migration ledger that proves every file has been applied.
4. Back up and verify recovery prerequisites through the hosting administrator. Restrict only affected writers under the reviewed deployment plan.
5. Apply only genuinely missing reviewed migrations and grants in their dependency order. Unknown signatures or partial installation require protected-clone investigation or a forward correction.
6. Update existing Appsmith/n8n identities through the supported import mechanism, preserving private bindings. Run the [Appsmith datasource deployment gate](operations/application-maintenance.md#deployment-gate-evidence) before import and publication. Cold-load/read first; enable affected writers only after scoped acceptance.

The current base, the bootstrap history and `100_load.sql` are not upgrade commands. `021_personnel_reviews.sql` contains destructive rebuild statements; it must not be replayed over existing personnel data. Both `051_*` migrations retain their full names. The `064_woo_inventory_assignment.sql` migration clones guarded installed dispatch definitions and creates history tables; do not rerun it when assignment objects already exist. The routine helper runs only the transitions after the installed release.

Review grant files under `schema/pgsql/operations/` and `schema/pgsql/ops/` with the actual existing role names. Invoker rights require both function execution and appropriate underlying rights. Never grant to PUBLIC or invent a role from a historical example.

## Supported source releases

| Installed release | Path to 1.6.0 |
| --- | --- |
| 1.5.0 | Active batch `schema/pgsql/migrations/` only |
| 1.4.0 | The archived 1.5.0 batch (`migrations/archive/v1.5.0/`, 065 onward), then the active batch |
| 1.3.0 | The explicit empty 1.4.0 transition, then as for 1.4.0 |
| 1.2.0, 1.1.0 and earlier | Not supported. Released migration 031 refuses the schema produced by those releases' files, so no safe path can be proven. Reconcile on a protected restored copy and use a reviewed forward correction. |

A partially advanced installation (some of 065–117 already applied) is a normal 1.4.0 source: each migration's state query decides whether it still runs.

## Plan, apply and verify

From a reviewed clean checkout of the exact release commit:

```bash
args=(--container mushroomprocess-bridge-postgres --database mushroomprocess_bridge --from 1.4.0)

# 1. Plan (read-only): source-release evidence, transitions, file digests and pending state.
bash scripts/deploy_latest_migrations.sh "${args[@]}" --dry-run

# 2. Pause affected writers, take and verify a custom-format backup, then apply.
#    Use --skip-verify when the restricted roles are not provisioned yet (every 1.4.0 source).
bash scripts/deploy_latest_migrations.sh "${args[@]}" --skip-verify \
  --backup-evidence /secure/backups/mushroomprocess.dump --maintenance-reference "<approved window>"

# 3. Provision the restricted roles and their routine grants, in this order, as the owner:
#    066_shipping_provision, 073_pickup_provision, 074_catalog_provision, 089_shipping_tracking_grants
#    (all under schema/pgsql/operations/; run from a checkout with psql -v ON_ERROR_STOP=1 -f).
#    066 returns the shipping worker to NOLOGIN: restore its reviewed login afterwards.

# 4. Verify (read-only): every transition applied and restricted roles verified.
bash scripts/deploy_latest_migrations.sh "${args[@]}" --verify
```

The plan and `--verify` also print `CATALOG_REVIEW`: how many listings exist and how many are set to sell without a
lifecycle row. A schema upgrade never creates those rows or activates a listing; see
[Review existing listings](#review-existing-listings).

Some migrations grant a restricted role only when it already exists, so step 3 is required whenever the roles are created after the upgrade or a clean install. RootedOps deployments run these steps through its commerce release tool.

When the source release is not proven, the plan lists each missing table, view, column and function as a `MISSING:` line. Keep that output with the refusal: it is what a reviewed forward correction is built from. It contains object names only and the listing reads in a read-only transaction.

One difference of a long-lived installation is accepted. Seven compatibility views (`v_ecommerce`, `v_ecommerce_orders`, `v_lots`, `v_sterilization_runs` and the `vc_` views of ecommerce, orders and sterilizer runs) were created as `SELECT t.*`, so a column added to the table afterwards is absent from the view. The source check accepts such a column when the view exists and its table has it. No migration, Appsmith page or print daemon reads those columns. The upgrade does not rebuild the views; an integration that needs one of the columns from a view needs a separate reviewed change. Any other missing object still refuses.

The helper refuses the wrong database, an unproven source release, a downgrade, a second concurrent upgrade (database advisory lock), changed or unregistered files, and conflicting or unknown installed state. After an interruption, rerun the same command: each migration is transactional and state queries skip what is already installed. Never erase data or reinstall the base to retry; use the backup or a reviewed forward correction.

The ordered registry `schema/pgsql/migrations.json` is the only source of
upgrade identity, release transition and order. Each runnable entry needs a
same-name state query in `schema/pgsql/operations/upgrade_checks/`; migrations
above 086 also need a same-name SQL regression under `schema/pgsql/tests/`.

The helper evaluates every state query read-only before applying anything. An
entry reported applied while one of its declared requirements is pending or
unknown is conflicting installed state: the helper stops instead of applying the
requirement underneath it. Existing installations are adopted by these verified
state queries, never by the presence of files or a recorded number.

State queries execute in a read-only transaction and return exactly one of
`applied`, `pending` or `unknown`. A pending migration must enforce its own
prerequisites and transaction/locking contract. A missing check/test, dirty or
untracked input, unknown state or failed postcheck stops the upgrade. A later
migration that supersedes an earlier definition must update the earlier check
to recognize the reviewed successor, never simply mark it applied. This is
catalog-based verification, not a historical migration ledger; the registry
records reviewed source identity, not installed state. Dry-run stops
evaluating dependent states after the first missing prerequisite and lists
remaining checks as deferred.

The helper prints discovered regression tests but does not execute fixture
mutations on production. `--test-plan` lists their paths in registry order
without connecting to the database. The commerce clean rebuild applies
`python3 scripts/migration_manifest.py plan rebuild`, so clean rebuild, upgrade
and recovery share one sequence. Recovery restores whole database dumps and then
uses this same helper; it never replays files by number. Shipping CI applies the discovered upgrades on isolated PostgreSQL
and executes the discovered regressions after all upgrades, then verifies a
second upgrade is a no-op. The existing restricted-role verifiers still run at
deployment time.

### Heat treatment (095)

`095_heat_treatment.sql` is applied by the routine helper. It adds configured treatments, run provenance and reviewed lot correction. Its initial configuration fills only unset Item/recipe treatments and records each value in `mp_heat_treatment_default_changes`. Before relying on it, review the result:

```sql
SELECT entity, entity_code, treatment FROM public.mp_heat_treatment_default_changes ORDER BY entity, entity_code;
```

Corrections stay unavailable until the database owner adds reviewers:

```sql
INSERT INTO public.mp_lot_treatment_correction_reviewers(operator, granted_by, note)
VALUES ('reviewer@example.com', 'owner@example.com', 'Reviewed historical treatment corrections');
```

From 095, the legacy `mp_sterilizer_start_run` signature refuses a process type that differs from the configured treatment. Import the matching Appsmith export (Heat Treatment pages) right after the migration so operators can record override reasons. Rollback of the pages restores the old UI, which can then only create runs that match the configured treatment.

### Catalog product workflow (096)

`096_catalog_product_workflow.sql` is applied by the routine helper after 094 and 095. It
keeps the `mp_catalog_operator(jsonb)` and `mp_catalog_worker(jsonb)` signatures and their
role grants; the 074 implementations are renamed to `*_074` and are reached only through
the new functions. Existing actions keep their behavior, so the previous Appsmith export
keeps working until the new one is imported. It adds:

- specification counts that match the stock pool (a blank status is Products only;
  blank-status Lots are reported as unsupported). Stock quantities do not change;
- idempotent draft creation, duplicate-draft refusal and reviewed abandonment;
- creation and link-verification requests with generated identities, retry and cancel;
- worker recovery of interrupted or uncertain requests;
- a readiness report used by the page and an activation refusal while a request is open
  or requested identities are unverified.

After the helper reports `APPLIED_AND_VERIFIED` and the role verification passes, import
the matching Appsmith export and install the RootedOps catalog request worker. Review
existing drafts in **Inventory & Commerce Mapping** before abandoning any duplicates. The
migration is forward-only: rolling back the Appsmith export restores the old page, and
the new tables and columns remain.

### Catalog local-only lifecycle and Item Groups (097)

`097_catalog_local_lifecycle.sql` requires 096. It keeps the `mp_catalog_operator(jsonb)`
and `mp_catalog_worker(jsonb)` signatures and grants; the 096 functions are renamed to
`*_096` and reached only through the new ones. It adds:

- immediate local disable, with recorded evidence, for a mapping that never reached
  ERPNext or WooCommerce; other mappings keep the remote shutdown;
- a reviewed **Clear Stale Shutdown** action for mappings disabled before 097 that are
  provably local only, and abandonment of such disabled mappings;
- immutable snapshots of ERPNext leaf Item Groups written by the catalog request worker,
  and refusal of a creation request whose Item Group is not in the latest snapshot;
- a worker claim without a request kind that takes only creation and link requests.

Apply it with the routine helper, then:

1. Load the first Item Group list. When upgrading through 099, automatic processing
   loads it once enabled (see 099 below). Otherwise run the matching RootedOps catalog
   request worker once with `--refresh-item-groups`. Until then, creation requests are
   refused because no Item Group list exists.
2. Import the matching Appsmith export.
3. Review any mapping shown as *Stale shutdown: never reached WooCommerce* using
   [Disable a mapping that never reached WooCommerce](operations/commerce.md#disable-a-mapping-that-never-reached-woocommerce-097).

The migration changes no existing mapping or request. It is forward-only: snapshots and
functions remain if the previous Appsmith export is restored.

### Catalog readiness tracks and reviewed publication (098)

`098_catalog_publication_readiness.sql` requires 097. It keeps the
`mp_catalog_operator(jsonb)` and `mp_catalog_worker(jsonb)` signatures and grants; the
097 functions are renamed to `*_097` and reached only through the new ones. It adds:

- readiness reported as separate tracks (identity, content, price, tax, visibility,
  publication, activation, storefront availability), with blocking requirements and
  advisory items separated; activating with advisory items requires acknowledging each,
  and the acknowledgement is recorded. Blocking activation safeguards are unchanged;
- the intended visibility declared by a product creation request (hidden unless another
  is chosen), attributed to the requesting operator;
- Link Existing with identities that are already verified as a no-op;
- reviewed publication and read-only editorial-check requests in
  `mp_catalog_publication_requests`, executed by the RootedOps catalog request worker.

Apply it with the routine helper, then install the matching RootedOps catalog request
worker (it needs ERPNext read access to Item Price) and import the matching Appsmith
export. Existing mappings, requests, visibility declarations and the active cohort are
not changed; an existing draft with no declared visibility stays undeclared until an
operator saves one. Activation through older clients that do not send
`acknowledged_warnings` is refused while advisory items exist. The migration is
forward-only: the table and functions remain if the previous Appsmith export is restored.

### Catalog automatic processing (099)

`099_catalog_automatic_processing.sql` requires 098. It keeps the
`mp_catalog_operator(jsonb)` and `mp_catalog_worker(jsonb)` signatures and grants; the
098 functions are renamed to `*_098` and reached only through the new ones. It adds:

- `mp_catalog_automation_status`, the heartbeat that each automatic run records (start,
  outcome, sanitized error and n8n correlation ID), from which the page reports whether
  processing is active, failing or not running;
- per-request progress (submitted, queued, processing, retry scheduled, needs review,
  completed, failed, cancelled, or integration unavailable) and the list of outstanding
  requests in readiness;
- `mp_catalog_metadata_requests`: Item Group refreshes requested from the page or due on
  the 12-hour schedule, with failure reporting and a 30-minute back-off;
- stale-claim recovery and bounded reconciliation (five attempts) for visibility
  requests, and a reviewed cancellation of a queued or stopped visibility change;
- operator messages that no longer refer to server commands.

Apply it with the routine helper, then import the matching Appsmith export. Requests are
executed by RootedOps automatic processing (RootedOps `docs/operations/commerce.md`,
*Automatic catalog request processing*). Until an administrator enables it, the page
reports that automatic processing is not running and requests stay queued; the
command-line executors keep working against 099. Existing mappings, requests and the
active cohort are not changed. The migration is forward-only: the tables and functions
remain if the previous Appsmith export is restored.

### Generated IDs and manual shipment correction (101, 102)

`101_generated_id_collisions.sql` requires 099 (the number 100 belongs to the historical
loader). It replaces eight ID trigger functions and changes no existing row. It stops if an
installed generator differs from the reviewed one; review that function first. The previous
definitions are kept in `mp_generated_id_101_backup`.

`102_manual_shipment_correction.sql` requires 101. Apply it before importing the matching
Appsmith export, whose correction button calls `mp_shipping_correct_manual`. The migration
grants that function to the roles that can already execute `mp_shipping_action`. After a
restore without privileges, rerun the shipping grants. Boxes saved earlier with another
carrier are unchanged and can be corrected in the shipping pages.

### Order completion status (103)

`103_order_completion.sql` requires 102. It adds the evidence check for orders that need no
payment and an audited completion record. It changes no order and completes nothing.
**Delivery and Completion** shows the status to the roles that can already open the shipping
pages; without the migration the page works and reports the status as unavailable.

The RootedOps notifications login needs three functions. Apply the grants as the migration
owner before activating automatic completion in RootedOps:

```bash
psql -v ON_ERROR_STOP=1 -v notifications_role=<login> -f schema/pgsql/ops/commerce_completion_grants.sql
```

The migration also lets every role that can admit orders read `mp_catalog_mappings`. Admission
has read that table since migration 077 when an order that is not completely fulfilled changes,
but `ops/commerce_role_grants.sql` did not include it, so a worker with only the maintained
grants retried such a change and then dropped it. After the upgrade, check the order inbox for
changes that stopped with `target_error` and replay them.

After a restore without privileges, rerun this file, `ops/commerce_role_grants.sql` and the
shipping grants. To roll back, disable the RootedOps completion policy and restore the previous Appsmith export; the
tables and functions can stay.

### Stock publisher identity (104)

`104_stock_publisher.sql` requires 103. It adds `mp_stock_publisher(jsonb)`, the only function the
RootedOps stock publisher login may execute. The function reads the reviewed cohort and the stock of
mapped products, allocates a publication revision, and records the stock and visibility that
WooCommerce showed afterwards. It cannot admit orders, record payments, change fulfillment or
physical inventory, or use the other actions of the catalog workers. The login is restricted but not
read-only.

RootedOps creates the login `mp_stock_publisher`, stores its credential and checks it with
`scripts/provision_stock_publisher.py`, which runs
`schema/pgsql/operations/104_stock_publisher_provision.sql`. Provisioning removes every other grant
the login received and stops when it can still do more, including through `PUBLIC` or another role.
`scripts/deploy_latest_migrations.sh` repeats that check after each upgrade once the login exists.

After a restore without privileges, run the RootedOps tool again. To roll back, stop the publisher
and drop the login; the function can stay. `ops/commerce_stock_read_grants.sql` remains only for a
publisher that still uses the order worker's login.

### Publish and activate (105)

`105_publish_and_activate.sql` requires 099 and 104. It adds the single operator action behind
**Publish & Activate Product**, the ERPNext tax classification choices and readbacks, and a comparison
that accepts the HTML WooCommerce stores for the same content. It changes no mapping, price,
classification or order, and starts nothing by itself. The individual catalog operations keep working.

Install these together, with catalog processing and the stock publisher paused: this migration, the
RootedOps release with the matching workers and ERPNext commerce app, and the Appsmith export. The
workers use actions that exist only from 105, and the new page needs both. RootedOps
`docs/operations/commerce.md` has the deployment steps.

An operator who classifies products needs an enabled ERPNext user with the same email address and the
role Accounts Manager or System Manager. ERPNext records that person as the reviewer.

A publication whose reconciliation stopped before the upgrade is kept. Select the product and choose
**Check WooCommerce Again**. To roll back, restore the previous Appsmith export and RootedOps release.
Cancel publications that are still in progress first; the tables and functions can stay.

### Storefront categories and search texts (106)

`106_catalog_storefront_details.sql` requires 105. It stores a copy of WooCommerce's category list and lets a new
product carry categories, a search title and a search description. It changes no product, stock, price or order.

Install in this order, with catalog processing paused: the migration, the matching RootedOps release, then the Appsmith
export. An older worker refuses to publish content with search texts, and the new page on a database without 106
accepts search texts but does not keep them. The page also uses the node *Present Woo fulfillment orders* of the
workflow *Woo Pack and Dispatch* from the same revision; without it, Product Fulfillment works but does not show
customer emails.

To roll back, finish or cancel open publications first, then restore the previous Appsmith export; the table and
functions can stay. An older RootedOps release creates products without the chosen categories and does not publish
approvals that contain search texts.

### Multiple-lot harvest and application settings (107, 108)

`107_harvest_multiple_lots.sql` requires `009_harvest_actions`, `036_reporting_lifecycle`, `043_product_return_lineage`, and `106_catalog_storefront_details`. It adds atomic same-strain multiple-lot harvest batches (`mp_harvest_batches`, `mp_harvest_batch_lots`, `products.harvest_batch_id`, and `mp_lots_harvest_create_tray_products_batch`) while preserving the existing scalar harvest signature.

`108_application_settings.sql` requires `086_production_carrier_pickup`. It adds the canonical PostgreSQL settings registry (`public.application_settings`), append-only audit log (`public.application_setting_history`), and DB-owner-managed write authorization table (`public.mp_setting_administrators`), with all tables and `SECURITY DEFINER` routines revoked from `PUBLIC`. Apply both forward migrations with `scripts/deploy_latest_migrations.sh`.

If Appsmith's `mushroomprocess-postgres` datasource connects as a dedicated non-owner PostgreSQL role rather than the database owner, grant least-privilege API execution as the database owner:

```bash
psql -X -v ON_ERROR_STOP=1 -v app_role=<appsmith_pg_role> -f schema/pgsql/ops/settings_role_grants.sql
```

Settings writes remain fail-closed until the database owner grants `settings.write` to reviewed operator emails:

```sql
SELECT public.mp_setting_grant_admin('admin@example.com', 'operator-review', 'Initial settings administrator');
```

Both migrations are designed for forward-only deployment. Scoped rollback helpers (`schema/pgsql/rollback/107_harvest_multiple_lots.sql` and `schema/pgsql/rollback/108_application_settings.sql`) refuse to drop tables if recorded harvest batches or administrator setting changes exist; take a full `pg_dump` backup before upgrading and restore the previous Appsmith export first if rolling back the UI.

### Cash orders (109)

`109_cash_orders.sql` requires 106. It adds the release of approved unpaid orders, the posting progress of cash
receipts and the check that a cash order is paid before collection or delivery is confirmed. It changes no existing order or receipt.

Install the migration first, then the matching RootedOps release, then the Appsmith export. The roles that can already
run order intake or assign inventory receive the new functions from the migration. Cash orders stay in review until
RootedOps enables them; its `docs/operations/commerce.md` has the steps.

To roll back, turn cash orders off in RootedOps, finish the released orders, then restore the previous Appsmith export.
Keep the migration and its records.

### Lifecycle state reconciliation (110)

`110_lifecycle_state_reconciliation.sql` requires `008_lot_actions`, `025_inventory_reconciliation_lots`,
`036_reporting_lifecycle`, and `108_application_settings`. It adds the per-location expected-state policy table
(`public.mp_reconciliation_location_state_policies`), append-only policy and correction audit tables
(`public.mp_reconciliation_location_state_policy_history`, `public.mp_lot_lifecycle_state_corrections`), the shared
evaluation/correction RPCs (`mp_lot_evaluate_state_discrepancy`, `mp_lot_correct_lifecycle_state`), the
`reconciliation.location_state_check_enabled` setting in `public.application_settings`, and the forecasting
timestamp-provenance contract (`public.v_reporting_lot_timestamp_provenance`,
`mp_lot_milestone_is_reliable_for_forecast`).

Initial canonical mappings (`Dark Room → Colonizing`, `Fruiting Chamber → Fruiting`, `Fridge → Fridge`) are seeded
idempotently by `locations.nocopk` and never overwrite administrator overrides, disables, or deletions on repeated
execution. All sensitive tables and `SECURITY DEFINER` functions revoke `PUBLIC` access.

If Appsmith's `mushroomprocess-postgres` datasource connects as a dedicated non-owner PostgreSQL role, apply the
least-privilege grants as the database owner after running `scripts/deploy_latest_migrations.sh`:

```bash
psql -X -v ON_ERROR_STOP=1 -v app_role=<appsmith_pg_role> -f schema/pgsql/ops/lifecycle_state_reconciliation_role_grants.sql
```

Import the matching canonical `appsmith/MushroomProcess.json` export after the migration. The migration is forward-only:
to roll back the UI, restore the previous Appsmith export; the policy, provenance, and audit objects can remain safely.
A dedicated location-policy editor grid in **Administration → Settings** is tracked separately in issue `#210`.

### Cash deferral shipping methods (111)

`111_cash_deferral_shipping_methods.sql` requires `109_cash_orders`. It updates only the `shipping_method` `CHECK`
constraint on `public.mp_commerce_cash_deferrals` so valid hyphenated WooCommerce shipping method identifiers (such as
`szbd-shipping-method:5`) are accepted alongside underscore identifiers (`pickup_location:0`) and optional
instance-free identifiers, aligned with RootedOps `#320` / PR `#340`. It preserves existing cash deferral records,
permissions, triggers, accounting safeguards, and function behavior, and requires no Appsmith export change or role
grant replay. Apply it with `bash scripts/deploy_latest_migrations.sh --dry-run` followed by
`bash scripts/deploy_latest_migrations.sh`.

### Cash collection (114)

`114_cash_collection.sql` requires `111_cash_deferral_shipping_methods`. It adds the cash given, the change and optional
evidence of an earlier day to the cash receipts, an append-only record of every posting attempt
(`public.mp_commerce_cash_events`), and the functions behind the cash dialog. Receipts, amounts and dates that exist stay as they
are; a receipt that waits for ERPNext keeps waiting and is posted with its own ID. It needs neither 115 nor 116.

Roles that already take orders in, assign inventory or use the shipping actions receive the new functions from the migration.
If you create such a login later, run the file again; it can be repeated. Install the migration, then import the matching
Appsmith export and the **Woo Pack and Dispatch** workflow. The export needs the migration: without it the pages say that the
payment state could not be loaded.

To roll back, restore the previous Appsmith export and workflow. Keep the migration and its records.

### Second card processor (118)

`118_capture_processors.sql` requires 114. It adds an empty list of processor accounts, so Clover stays the only accepted
card processor. It rewrites no order, payment or receipt. Roles that admit orders receive the new query from the migration;
if you create such a login later, run `ops/commerce_role_grants.sql`.

One thing changes at once, also for Clover and cash: an admitted order whose WooCommerce payment method changes is refused
and waits for review. Before you install it, list orders that already hold both kinds of payment and reconcile them. The
query should return nothing:

```sql
SELECT m.external_order_id, m.processor
FROM public.mp_commerce_payment_matches m
JOIN public.mp_commerce_cash_receipts r USING (provider, site_key, external_order_id)
WHERE m.processor <> 'cash';
```

Enabling a processor is a separate, reviewed step after the matching RootedOps release and processor qualification. As the
migration owner, insert its `processor`, `provider_environment`, `merchant_id` and `review_reference`, with `enabled` true.
To stop new orders, set `enabled` to false. Keep the row, because earlier payments still refer to it.

To roll back, disable the account and restore the previous RootedOps release. Keep the migration.

### Mapping stabilization (117)

`117_mapping_stabilization.sql` requires 115 and 116. It adds `mp_catalog_mappings.editorial_verified_fields`,
replaces `mp_stock_publisher`, adds the `commerce.active_channels` setting and lets Publish & Activate add a family
variation in one step. It rewrites no mapping, identity or synchronization state.

Install it **before** you import the new Appsmith export: an older database ignores the chosen family and would
create a standalone product. Use it with the matching RootedOps release. Steps, from the RootedOps checkout:

1. Stop the stock publisher timer, update both checkouts, then run `commerce_release.py` `plan`, `apply` and
   `verify` as in the RootedOps *Install or upgrade* procedure, and start the timer again.
2. Restart a running catalog endpoint: `sudo systemctl try-restart 'rootedops-catalog-*.service'`.
3. Import the Appsmith export, check the datasource bindings and publish it.

To roll back, restore the previous export and RootedOps revision. Keep the migration; older code ignores what it adds.

### Production lineage graph (120)

`120_reporting_lineage_graph.sql` requires 037, 043 and 108. It is read-only and additive: it adds the
`v_reporting_lineage_nodes` and `v_reporting_lineage_edges` reporting views, the
`mp_reporting_lineage_graph(...)` traversal and three `reporting.lineage_graph_*` settings. No existing view,
function or row changes, and Lifecycle Trace, the adjacent lineage table and Cohort analytics are untouched.

It needs no Appsmith export and no workflow: the current Reporting page does not call it yet. Install it on its
own, then confirm the state query reports `applied`:

```bash
psql -X -At -f schema/pgsql/operations/upgrade_checks/120_reporting_lineage_graph.sql
```

The three settings are traversal ceilings an administrator can lower: maximum depth (4), maximum nodes in one
response (200) and children expanded per node (25). A caller may ask for less, never more. Changing them affects
later requests only; nothing is stored per graph.

To roll back, drop the two views, the two functions and the three settings rows; nothing else refers to them.

#### Check a variation that reported drift after activation

Before this release the stock publisher hashed the family page when it checked a variation, so every verified
variation became `drift_detected` within a minute, with no detail, and its publication stopped with *The storefront
changed after it was published*. With both parts installed the next stock run compares the variation itself and the
state clears by itself. Nothing has to be set by hand, and nothing is republished.

Run these read-only statements (replace 93 with the mapping ID), once before the upgrade and again after two stock runs:

```sql
BEGIN READ ONLY;
SELECT m.lifecycle_state, m.editorial_drift_status, m.editorial_drift_detail, m.woo_status,
       m.last_verified_stock, m.last_synced_at, m.last_sync_error,
       m.woo_editorial_hash = m.editorial_verified_woo_hash AS woo_matches_verified,
       m.erp_editorial_hash = m.editorial_verified_erp_hash AS erp_matches_verified,
       m.editorial_verified_fields IS NOT NULL AS fields_recorded,
       e.external_product_id, e.external_variation_id, e.external_sku, e.erp_item_code
FROM public.mp_catalog_mappings m JOIN public.ecommerce e ON e.nocopk = m.ecommerce_id
WHERE m.ecommerce_id = 93;
COMMIT;
```

Expected afterwards: `in_sync`, no detail, both matches true, `fields_recorded` true, a newer `last_synced_at`, and
unchanged identities. Before the upgrade `fields_recorded` does not exist; leave that line out. If the state is
still `drift_detected`, the page names the differing fields, or WooCommerce really holds other text: compare it
there, then use **Check Editorial Content** under Advanced Administration, which only reads. In WooCommerce, also
open the parent product and check its **Tax status**: a variation takes it from the parent, and a family page is
created as not taxable until a reviewed tax step or dynamic Colorado tax makes it taxable.

## Review existing listings

A catalog that was sold before **Inventory & Commerce Mapping** has listings without a lifecycle row. They look
installed but cannot be managed, and the reviewed stock and order services ignore them. Before and after an upgrade,
save this read-only report (it contains product identities, no customer data):

```bash
psql -X -qAt -v ON_ERROR_STOP=1 -f schema/pgsql/operations/catalog_review.sql > catalog-review.json
```

Compare `evidence_sha256`: it is equal when no listed fact changed. A difference after a schema upgrade needs an
explanation (an order or a stock movement in between changes holds and order counts). `next_step` names what a person
decides for each listing:

| `next_step` | Meaning |
| --- | --- |
| `review_enrollment` | Sells in WooCommerce without a lifecycle row, and its own identities are complete. Enroll it only with the evidence below. |
| `resolve_identity` | SKU, product ID, item or stock specification is missing or shared with another listing. Correct it first. |
| `confirm_channel` | Sync is on for another channel, such as the former Ecwid store. Confirm that the channel still sells, or turn sync off. |
| `confirm_disabled` | Has identities but sync is off. Confirm that this is intended. |
| `classify_unlisted` | Never listed. Decide whether it is planned, disabled or obsolete. Keep the row when orders refer to it. |
| `none` | Already managed, or abandoned. |

This report sees MushroomProcess only. Before enrolling a listing, also confirm in the other systems: the exact
WooCommerce product or variation ID, SKU and source key; one ERPNext Item with one channel link; and the tax and
geographic reviews. Enrollment uses the existing restricted `bootstrap_cohort` worker action, which refuses a
different SKU or product ID, keeps listings that are already enrolled and can be repeated. It activates the listing,
so it needs operator approval. Do not repeat it on an installation that reports no `review_enrollment` listings. The
RootedOps helper for it accepts only the original 24 products; another catalog needs a reviewed RootedOps change first.

`findings` also lists UPC problems: `upc_duplicate` (two different products share a code; `upc_conflicts` names them),
`upc_malformed` (wrong length or check digit), `upc_not_plain_text` (for example scientific notation), `upc_missing`
and `upc_not_in_pool`. One product on two channels may share its code. Nothing is corrected automatically: decide
which product keeps the code printed on existing labels.

### Inventory transitions (119)

`119_inventory_transitions.sql` requires 095, 110 and 116. It adds the guarded Product retirement and the casing source,
changes the treatment fallback for casing to **Pasteurize**, and sets that default on coir, peat and casing records that have
none. Configured defaults, runs, lots and products do not change; each new default is recorded in the treatment history.

Install it **before** you import the matching Appsmith export: the Lots and Products pages call the new functions. If
Appsmith uses its own login instead of the database owner, run `ops/lifecycle_state_reconciliation_role_grants.sql` for it again.

To roll back, restore the previous export and keep the migration. Do not roll back 116 afterwards, because 119 reads its tables.

### Lifecycle forecasting layer (121)

`121_lifecycle_forecasting.sql` requires 036, 108 and 110. It is read-only and additive: it adds the
`v_forecasting_lot_ancestry`, `v_forecasting_lot_identity` and `v_forecasting_lot_observations` views and the
`mp_forecast_*` and `mp_predict_*` functions. No lot column, workflow function or label changes, so no Appsmith
export, workflow or print-daemon change goes with it, and nothing calculates a forecast until a later change calls
these functions.

The five `forecasting.*` settings were registered as *prospective* by migration 108. This file re-registers them as
*implemented* with the same keys, types and bounds. A value an administrator has already chosen is preserved.

Install it on its own, then confirm the state query reports `applied`:

```bash
psql -X -At -f schema/pgsql/operations/upgrade_checks/121_lifecycle_forecasting.sql
```

To roll back, drop the three views and the five functions and set the five settings back to `prospective`; no other
object refers to them.

### Ingredient receipts (122)

`122_ingredient_receipts.sql` requires 033 and 108. It only adds tables, functions and exact unit definitions; recipes,
Ingredients and existing inventory do not change. Nothing uses it until an Ingredient is linked, so it can be installed
before RootedOps is ready.

Before the first refresh, an operator must separately approve:

1. The RootedOps release with `purchase_receipts.list_lines`, its setting `mp_purchase_receipt_read_enabled`, and an
   ERPNext user that can only read Purchase Receipt.
2. A database login for the workflow. The migration grants nothing; the login needs `EXECUTE` on
   `mp_ingredient_receipt_run_begin`, `mp_ingredient_receipts_project` and `mp_ingredient_receipt_run_fail` only.
3. The inactive **MushroomProcess - Ingredient Receipts - PGSQL** workflow with its three private credentials and
   `MP_PURCHASING_ERP_BASE_URL`.

To roll back, unpublish the workflow and keep the migration and its records.

### Shipping cartons (123)

`123_shipping_cartons.sql` requires 102. It adds a carton catalog with stock, packed product sizes and the carton recorded for
a box. It is additive: no existing table, function, box, quote or label changes, and the catalog starts empty.

Install it **before** you import the matching Appsmith export. Roles that may run `mp_shipping_action` receive the one new
function; `operations/066_shipping_provision.sql` and `066_shipping_grants.sql` grant it on new installations. With the old
export nothing changes; with the new export on an older database only the optional carton controls report an error.

To roll back, restore the previous export and keep the migration and its stock history.

### Material transformations (125)

`125_material_transformations.sql` requires 036, 042, 050, 051 and 110. It adds `lots.remaining_weight_g`, twelve Items
(`MAT-*` for materials, `PKG-*` for powder and capsule packages), and the transformation tables, views and functions. It does
not change an existing Lot, Product or function. An extraction batch that is already open can continue in the new steps.
The migration stops if one of the `MAT-*` codes already exists with another category.

No Appsmith import is needed. NocoDB must synchronize the `lots` table before it can show the new column. Keep the migration
when you roll back an application release: after the first recorded step its tables are inventory history.

### Packing slips (126)

`126_packing_slips.sql` requires 066 and 114. It adds four tables, their functions and one trigger on `mp_commerce_orders` that asks
for a slip when an order becomes ready. Nothing is asked for or printed until an owner runs the set-up, so installing it is
quiet, and orders that were ready before are never printed automatically.

1. Apply the migration, then run `operations/066_shipping_provision.sql` or `066_shipping_grants.sql` if the restricted roles do
   not exist yet. Existing shipping roles receive the new functions from the migration.
2. Import the matching Appsmith export. An older database only makes the new Packing slips section report an error.
3. Follow [Packing slips](operations/commerce.md#packing-slips) for the workflow, the print computer and the set-up call.

To stop automatic copies, run the set-up again with `"automatic": false`. To roll back, also restore the previous export and
deactivate the workflow. Keep the migration and its documents.

### Delivery photo store (127)

`127_delivery_photos.sql` requires 066 and 091. It adds one private table, its functions and one trigger that makes a stored photo final
when the delivery is recorded. No page uses it yet, so nothing changes for operators. Existing shipping roles receive
`mp_delivery_photo` from the migration. Photos are part of every database backup, which grows by their size.

### On-demand list refresh (no migration)

The export binds a new REST datasource, `mushroomprocess-catalog-lookup`. Before you publish it:

1. Import and publish **RootedOps - Catalog Lookup** with its own Header Auth credential, as described in the RootedOps
   commerce guide.
2. Import the Appsmith export and set the datasource to this environment's n8n origin and webhook prefix, with the same
   header. Do not reuse a credential of another workflow.
3. Open **Inventory & Commerce Mapping** and choose **Refresh Lists**. The message names each list.

Without step 1, set the datasource but leave the workflow unpublished: the page then uses the scheduled refresh.
To roll back, unpublish the workflow.

### QR usage analytics and retention (128)

`128_qr_scan_analytics.sql` requires 030 and 108. It is additive: it adds the minimized `v_qr_scan_analytics`
projection, the `mp_qr_analytics_*` report functions, the `mp_qr_log_apply_retention(...)` operator action with its
append-only `qr_scan_log_retention_runs` record, and four `qr_analytics.*` settings. The resolver, the
`qr_scan_log` table and `mp_qr_log_scan(...)` are unchanged, so no n8n workflow or Appsmith export changes with it.

Install it on its own, then confirm the state query reports `applied`:

```bash
psql -X -At -f schema/pgsql/operations/upgrade_checks/128_qr_scan_analytics.sql
```

**Decide the retention policy before running retention.** The defaults keep the raw visitor IP, forwarded-for
chain, coordinates, postal code, request ray, user agent, referrer, accepted language and raw query for 30 days
and keep the redacted scan record indefinitely. Nothing is removed until an operator runs retention, and the
default run is a dry run that only reports what it would do:

```bash
psql -X -At -c "SELECT jsonb_pretty(public.mp_qr_log_apply_retention('you@example.org'))"
```

Pass `false` as the second argument to apply it. The operator needs the `settings.write` administrator boundary,
and every run, dry or not, is recorded. To run it on a schedule, call it from the existing n8n scheduling rather
than adding a new timer.

To roll back, drop the view, the five functions, the table and the four settings rows. Retention that has already
been applied cannot be undone: restore from backup if the policy was wrong.

## Commerce migration order

After verifying the installed prerequisites through `073_usps_pickups.sql`, apply these exact files in order as the migration owner, with affected commerce writers paused:

1. `074_inventory_commerce_mapping.sql`
2. `075_dried_weight_eligibility.sql`
3. `076_shipping_operator_readiness.sql`
4. `077_preserve_disabled_order_holds.sql`

Migration 075 recognizes the exact reviewed correction already installed in production. Migration 076 requires carrier provenance from 072. Migration 077 requires the 074 mapping tables and the exact recorded 059 ingestion definition. It preserves existing holds for unchanged admitted orders after disablement. Verify shipping and catalog role grants and the inventory ledger before resuming writers or importing the canonical Appsmith application. Apply the catalog role provision and verification scripts separately from the migrations.

Restore the previous Appsmith export and pause the new writers for application rollback. Retain catalog state, reservations and receipts. The optional 076 rollback restores the previous shipping list RPC after restoring the prior UI. The 075 weight correction and the 077 disabled-line hold protection remain forward-only.

### Shipping operator correction (#127)

After confirming the shipping schema through migration 078, apply only the new confirmation retry migration as the migration owner:

```bash
psql -X -v ON_ERROR_STOP=1 -f schema/pgsql/migrations/archive/v1.5.0/079_shipping_print_confirmation_retry.sql
```

Back up the live Appsmith export, then import the reviewed canonical export into the existing application. Verify the restricted `mushroomprocess-shipping` and existing Print Queue datasource bindings before publishing. Retain the currently installed carrier and print worker configuration.

Open the saved box from Shipment Preparation, select its current Printed attempt, inspect the existing physical label and confirm output. In Carrier Pickup, record the manual pickup or drop-off date and confirmation. Record actual carrier handover separately after custody transfers. A pending postage acknowledgment is visible in the box summary and costs table.

## Verify and roll back deliberately

Use isolated synthetic fixtures for mutation tests. On the real installation inspect existing identities, read-only page loads, schema compatibility, workflow authentication and intended origins first. Do not repeat a completed physical assignment or sale as acceptance.

Rollback scripts under `schema/pgsql/rollback/` have individual guards and dependencies. Later function changes, active allocations, cash receipts or assignment history can make rollback unsafe or intentionally refused. Prefer reverting the affected consumer and a reviewed forward correction. Restoring a pre-sale database is not normal application rollback: account for every write since the snapshot. Retain reservations, IDs, labels and financial/dispatch history; never delete receipts to bypass a guard.

See [application maintenance](operations/application-maintenance.md) for import safeguards and [release records](../releases/README.md) for original historical notes and retained rollback metadata.

The immediate pre-1.3.0 v1.2.9 notes are preserved with the other eight incremental phases in the [1.2.x archive](../releases/archive/1.2.x/README.md). Its index retains original paths, source revision, checksums and rollback context. Archival changes navigation only; it does not remove rollback evidence or authorize replaying those historical instructions.

### Product families and culture syringes (115, 116)

`115_product_families.sql` requires 106. `116_lc_package_to_order.sql` requires 115. Both are additive: they create
no family, specification, Product or quantity, and change no existing mapping, price or order.

1. Back up, then pause catalog processing, order intake and the stock publisher.
2. Apply 115, then 116 (`scripts/deploy_latest_migrations.sh` discovers both).
   Changing product families or culture specifications needs the `settings.write` permission. A database owner
   grants it per operator with `SELECT public.mp_setting_grant_admin('<Appsmith user email>');` (revoke with
   `mp_setting_revoke_admin`). Until one operator holds it, nobody can change them. Packaging and fulfillment
   do not need it.
3. Re-run the role files with the installed role names: `schema/pgsql/operations/074_catalog_provision.sql`
   and `schema/pgsql/ops/commerce_role_grants.sql`.
4. Install the matching RootedOps release (worker, ERPNext commerce app and WordPress plugin).
5. Import the Appsmith export, check the datasources, and reload **Inventory & Commerce Mapping** and
   **Culture Preparation** read-only before resuming the paused writers.

Rollback: first set any published family parent to Private in WooCommerce, because the earlier RootedOps release
cannot publish stock to variations created by this one. Disable culture specifications, then restore the previous
Appsmith export and RootedOps release. The tables can stay. `schema/pgsql/rollback/116_lc_package_to_order.sql`
and `115_product_families.sql` (in that order) remove them only while no flask hold, preparation record or
storefront variation exists.
