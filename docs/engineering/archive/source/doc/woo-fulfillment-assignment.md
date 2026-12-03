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
are removed from this page; no legacy order request runs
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
Select the existing Header Auth credential on all six remaining webhooks. Select the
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

## Purchased items / intake review troubleshooting

The **Load Woo orders** action reads WooCommerce and the MP commerce ledger independently.
An intake-review warning means a missing or changed ledger snapshot, not a request to
reload the Appsmith page. The table should still display Woo purchased items, even
when assignment is blocked. The message now lists the reason(s) to reconcile
(payment/intake, product identity, SKU, quantity, totals, refund, currency or status).
Do not override review guards or create a second order to make the table populate.

Appsmith Table `selectedRow` may omit nested `lines`; the Woo UI resolves the
selected order ID against the complete stored response. The Woo GET now includes
complete line-item fields rather than a restricted nested `_fields` projection.
Unused legacy widgets are excluded from the generated Fulfillment layout to avoid
bindings evaluating on hidden controls. Row expressions also guard against
`currentRow` being unavailable while the editor evaluates a column.

**For this source-only correction** there is no SQL migration and no inventory change.
After pulling the correction, generate the page from the current repository export:

```bash
python3 scripts/render_woo_fulfillment_page.py --source appsmith/MushroomProcess.json --output /tmp/MushroomProcess-woo-fulfillment-fixed.json
```

Back up the installed Appsmith application, import that rendered output into the
existing app, and reimport the revised Woo Pack and Dispatch workflow into the
existing n8n workflow. Rebind existing credentials as documented above, then
publish and verify a review order (purchased items should remain visible) before
performing any inventory assignment. No need to rerun migration 064.

## Direct PostgreSQL from Appsmith (replacement for SQL-only webhooks)

Architecture rule: Appsmith queries the internal MushroomProcess PostgreSQL datasource directly; external systems (including WooCommerce and WordPress) are accessed through n8n. Mixed integration workflows may query PostgreSQL as part of their external work. The existing authenticated Woo list (live Woo metadata plus MP ledger reconciliation) and open-order routes remain unchanged. No new Woo credential is needed in Appsmith.

The new prepared actions qWooInventorySearch and qWooAssign call the existing 064 functions through mushroomprocess-postgres. SQL results are returned as an array containing a result JSON value. The UI unwraps that value, supports empty searches, suppresses stale responses and requires the selected confirmed order and purchased line. No stock eligibility or accounting logic changes. The obsolete Ecwid/legacy fulfillment page actions and JS object are removed from the current Woo page; other application pages and private datasource bindings are preserved. Hosted direct SQL acceptance succeeded on order 214, line 96, with 17 candidates and a successful assignment. The redundant search/assign webhook branches are now removed. Do not deactivate the entire workflow or remove shared credentials.

Before merging, regenerate and commit the full export on the PR branch:

```bash
python3 scripts/render_woo_fulfillment_page.py --source appsmith/MushroomProcess.json --output /tmp/MushroomProcess-direct-postgres.json
cp /tmp/MushroomProcess-direct-postgres.json appsmith/MushroomProcess.json
node appsmith/woo_fulfillment_smoke.js
node appsmith/fulfillment_provider_neutral_smoke.js
git diff --check
git add appsmith/MushroomProcess.json
git commit -m "Regenerate complete Appsmith export for direct Woo fulfillment SQL"
git push
```

After merge, import the committed appsmith/MushroomProcess.json into the existing Appsmith app, preserving datasource settings. Update the existing n8n workflow from the repository export (or remove the eight retired search/assign nodes in place), preserve credentials, and publish the existing workflow. Do not create duplicate webhook owners. In Appsmith, check the current DB identity and its EXECUTE rights on both 064 functions via a temporary read-only query:

```sql
SELECT current_user,
 has_function_privilege(current_user,'public.mp_commerce_assignment_search(jsonb)','EXECUTE') AS can_search,
 has_function_privilege(current_user,'public.mp_commerce_assign_inventory(jsonb)','EXECUTE') AS can_assign;
```

If the role differs from the bridge role, have the DBA review the 064 grants and underlying invoker rights before granting only required access to the verified Appsmith role. Never grant PUBLIC or give Appsmith a new superuser login. Do not rerun migration 064. Check actual order 214, line 96: the production read-only SQL diagnostic found 17 eligible matching products at the time of testing. Empty search should return those still eligible, and PROD should match their codes. Verify a specific ID and an impossible term, then check debugger and selection retention. Assign only the real unit intended for the order, after read-only acceptance. Do not repeat the completed assignment on order 214. Retain external HTTP routes and mixed integration workflows. The WordPress open-order button failure is tracked separately; this cleanup does not modify its implementation.
