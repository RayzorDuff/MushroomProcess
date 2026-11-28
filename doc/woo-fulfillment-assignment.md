# Woo fulfillment: physical inventory assignment

The Fulfillment page uses Woo orders, customer names, order dates and purchased
item names. MP supplies payment eligibility, inventory matching and assignment
history. The order and purchased line remain selected during repeated scans.

1. Load Woo orders and choose an order.
2. Choose a purchased item. Review ordered, assigned and remaining quantities.
3. Choose shipping, pickup or local delivery. Scan a Product/whole Lot QR to assign
   immediately, or search its number/name, select an eligible result, and click
   **Assign selected product**.
4. Open the order in WordPress for labels, tracking and customer-facing completion.

Assignment moves the physical unit to MP's Shipped location and converts its
reservation in the same transaction. This preserves available stock: the reserved
unit is not deducted twice. The receipt records order/line/unit/operator/time.
Retries return the existing receipt; mismatching order/line/method identities fail.
Only confirmed, active, unrefunded MP orders can assign inventory. Live Woo
line identities, quantities and totals are checked against the ledger for display;
unprocessed or changed orders show review status instead of enabling assignment.
The list currently reads the newest 100 Woo orders and warns at that limit.

The matching search uses the shared inventory specification (including item,
strain, size/stage rules), excludes unavailable and already-picked units, and
revalidates eligibility when assigning. An unlike-product substitution is not
supported by this release: it needs a separately audited inventory/accounting
mapping. Returns/unassignment likewise require a reviewed forward correction;
there is no destructive undo button.

## Delivery and accounting boundaries

`mp_commerce_inventory_assignments.handoff_at` stays NULL. Optional carrier,
tracking and label-reference fields leave room for future label integration.
Assignment creates no Woo/ERP shipment delivery queue entries and sends no
customer mail, buys no labels, and posts no payment or accounting documents.
The existing dispatch API keeps its label/tracking checks for older callers.
Clover matching, cash receipt, legacy Ecwid controls and the detailed label form
are retained in source but hidden from this page; no legacy order request runs
at page load. Cash orders still require the existing receipt/ERP review before
inventory assignment is enabled.

## Linode installation

Back up/export the current Appsmith app and n8n workflow first. Pull this commit
in `~/mushroomprocess`, then run:

```bash
bash scripts/deploy_woo_fulfillment_assignment.sh
```

This applies only migration 064, grants its new objects to the existing
`mushroomprocess_bridge` role, and compares stock before/after. Do not run the
synthetic SQL tests on production. The rollback refuses to delete assignment
history once any receipt exists.

Import `appsmith/MushroomProcess.json` into the existing application and reimport
`n8n/workflows/MushroomProcess - Woo Pack and Dispatch - PGSQL.json` into the
existing workflow. Preserve private PostgreSQL and Appsmith datasource bindings.
Select the existing Header Auth credential on all eight webhooks. Select the
existing WordPress Basic Auth credential on **Read Woo fulfillment orders** and
**Resolve Woo generated order URL**, then publish the workflow and deploy the app.
Do not publish a second workflow owning the same routes.

Use the already-paid order 214 and its actual physical unit for hosted acceptance.
Verify the matching search, one assignment receipt, Shipped location, reduced
reservation and unchanged net availability; check repeated assignment is harmless.
No new purchase, charge, historical-order replay or inventory reset is needed.
Manual Woo completion is a separate operation: existing MP completion-proof guards
may require the later handoff integration; do not bypass those guards to test UI.

## Validation

The rebuilt schema and commerce SQL regressions 054–064 were exercised in an
embedded PostgreSQL engine (PGlite). Its built-in UUID generator was used instead
of loading pgcrypto; no production data was loaded. GitHub CI retains the native
PostgreSQL 16 rebuild, regression and existing concurrency checks. UI tests cover
Woo metadata, changed/unmapped order review, scanning/manual selection, partial
and complete assignment, selection retention, stale search responses, unique
column names and preservation of unrelated pages/datasources. Hosted camera and
private credential acceptance remains an operator import step.
