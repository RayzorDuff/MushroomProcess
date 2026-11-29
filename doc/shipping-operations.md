# Shipping stages — issue #127

## Scope and release gates

Printer routing is independently reviewed in #128. Migration 066 and the shipping
renderer are independently based on main, with no dependency on migration 065.
They add operational boxes around the existing 064 assignment ledger. No second
stock authority exists: preparation, postage, printing, handover and delivery do
not call inventory movement functions. Existing reservation and lineage records
remain authoritative. The legacy `fulfilled` flag means inventory assignment is
complete; it is not carrier delivery. Commerce dispatch receipts start at actual
handover only, for each assignment in the physical box.

Four interfaces use the actual existing Appsmith application:

| Interface | Operation |
| --- | --- |
| Product Fulfillment (existing Fulfillment page) | Existing assignment/search, outstanding quantities; Continue fulfillment routes by package state |
| Shipment Preparation | Create boxes, select assigned units, enter lb/oz and external dimensions, review address/service/customer shipping charge, request quote, approve actual charge, record manual purchase, print/reprint |
| Carrier Pickup | Prepared package queue, manual pickup confirmation/drop-off notes, actual handover |
| Delivery and Completion | Local delivery/collection handover, delivery confirmation, exceptions, per-movement sync errors and audit history |

Use Show facility queue for all orders to leave an order-scoped view. Return to
Product Fulfillment to select another order before creating a box. Refresh after
worker activity. Select a box before acting. Manual purchases work without USPS
credentials: choose MANUAL service for an unsupported service, save measurements,
then enter carrier, service, tracking, actual postage and receipt. Existing website
labels can be printed using the website until artifact ingestion is added; manual
recording does not purchase or import an external label automatically.

Automatic grouped pickup scheduling, available-date selection/reschedule/cancel,
carrier tracking polling and automatic delivery updates are subsequent increments.
Manual pickup notes never imply handover. Local delivery/collection needs no USPS
access. Replacement requires confirmed cancellation/refund, release of unused box
membership with a reason, then a new box/purchase identity and fresh approval.

## Inspection baseline

Inspected MushroomProcess `80aeb1d` and RootedOps `f05e039` at main: migrations
052/054–064, the full 9.6 MB Appsmith export and its Woo renderer, native n8n Woo
list/pick/dispatch workflows, daemon printer backends/retry behavior, RootedOps
`mp_publication.py`, shipment reconciliation, ERP fulfillment receipts and
`rootedops-fulfillment.php`. Existing Woo compatibility bridge supports per-movement
quantities/tracking and partial completion. The installed Woo version/native
fulfillment API has not been inspected: no production access was used. Keep the
existing bridge until isolated installed-version acceptance chooses otherwise.

The authorized server-side Woo order list supplies shipping address, checkout
service title and customer shipping charge. No extra WordPress operator sign-in.
The legacy `danks.store` values remaining in queries are existing ledger site keys,
not new hostnames. No domain is created and no DNS is changed.

## Isolated installation only

The following are commands to review/run on a disposable staging deployment after
its normal baseline through 064. Do not run the baseline on an installed database.
Back up its DB, Appsmith export, n8n workflow and daemon env first. Keep carriers,
printing and dispatch workers disabled until the independent gates below pass.

```sh
psql "$MP_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f schema/pgsql/066_shipment_preparation.sql
psql "$MP_DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -v operator_role=STAGING_APPSMITH_ROLE -v worker_role=STAGING_SHIPPING_WORKER_ROLE \
  -v daemon_role=STAGING_PRINT_ROLE -f schema/pgsql/operations/066_shipping_grants.sql
python3 scripts/render_shipping_appsmith.py --output /tmp/mushroomprocess-shipping-staging.json
```

The renderer preserves every unrelated page, action and datasource and only changes
the Fulfillment next-stage action/hints plus new pages/actions. Import that result
as a **new private staging application**, retaining the original production app.
Bind its database datasource to synthetic staging, never production. Existing
Appsmith authorization applies; Authentik rollout is not a prerequisite. Role
grants separate operator actions, carrier results and daemon claims. Do not grant
operator EXECUTE on worker/print callbacks or direct shipping-table mutations.

Import the inactive Shipping Print n8n workflow. Bind its private Postgres
credential to the restricted daemon role and set header credential
`X-MP-Shipping-Print` to a new random 32+ character secret. Do not reuse the
Appsmith operator credential. Disable successful, manual and failed execution
payload retention: responses contain addresses and label bytes. Restrict network
access to the print host. Activate only in staging after credential verification.
Reimport the updated existing Woo Pack and Dispatch workflow in staging so its
authorized order response includes address, service and customer shipping charge.

```sh
npm ci --prefix print-daemon --ignore-scripts
node print-daemon/print-daemon.js --env-file /PRIVATE/staging-print.env --check-config
```

Shipping is off by default. Set SHIPPING_PRINT_ENABLED only on the existing daemon
instance selected to service shipping. Set SHIPPING_PRINTER_NAME to the installed
JD-268BT spooler name, SHIPPING_PRINT_API_URL to the private n8n webhook and inject
SHIPPING_PRINT_API_KEY. Keep product LABEL_HEIGHT_IN and all rendering settings
unchanged. Shipping uses an independent portrait 4 × 6 passthrough, SHA-256 checks,
one-page media validation and no scaling. Production queue consumers skip shipping
artifacts; the shipping callback claims them atomically. Do not run an old daemon
version against a queue containing shipping jobs.

## Retry and recovery

Postage approval is a durable separate transition. A server worker commits a
purchase claim before HTTP. `purchasing` and `uncertain` are never selected for
another purchase. Reconcile through carrier retrieval using the original UUID;
never reset the state to approved. A successfully retrieved label is saved in the
database before printing. An amount mismatch blocks printing until explicit review.

Failed printing retains the same purchased bytes and charge. Reprint requires a
reason and creates a new print attempt only. Lost acknowledgements leave Printing;
inspect the idle printer/physical output, record Recover interrupted print, then
deliberately reprint if necessary. Driver submission is distinct from operator
confirmation of the label and barcode. Actual handover requires confirmed output.
Do not use generic Print Queue requeue actions for shipping; use Shipment
Preparation, which preserves the attempt history. A timed-out cancellation remains
refund_pending, never purchased/retryable; reconcile its carrier outcome separately.

Actual postage/refunds are separate immutable `mp_shipping_cost_events` references,
not customer shipping revenue. No refund cost event is created merely because a
refund was requested. Confirmed refunds require carrier evidence. ERP posting and
account mapping are a separate RootedOps integration gate; inspect acknowledgement
and error fields before treating them as accounted.

## Verification and blockers

Supplemental isolated PGlite PostgreSQL tests exercise a clean schema build, two
boxes, partial order handover, prevention of shared unit membership, stale/changed
amount rejection, one purchase claim, uncertain recovery, failed printing/reprint,
manual purchase, local delivery/collection, cancellation/refund replay, no extra
stock decrement and absence of PUBLIC callback permissions. Native PostgreSQL 16
CI runs the lifecycle and simultaneous approval/claim tests. Six tests render the
actual Appsmith export, execute its next-stage collection and compare all unrelated
source pages/actions/datasources. Existing production smoke suites remain required.

No Docker/Appsmith/native PostgreSQL executable is available in this development
environment. The actual application was rendered and contract-tested, but has not
been imported or clicked in a running Appsmith instance. This remains an acceptance
blocker, not a claim of completed browser testing. Physical JD-268BT compatibility,
readable barcode and Zebra regression acceptance require authorization.
The operator reports the existing approved DANK MUSHROOMS developer application
(Default Access), Ready to Ship location and available JADENS 4 × 6 stock. Reuse
existing private credentials without changing Woo rates. Labels/Payments/Pickup
access, payment-account confirmation and TEM/production acceptance remain pending;
see integrations/shipping/README.md for the full November 29 onboarding update.
No real purchase, pickup, printer or production service was touched.

## Backup, restore and rollback

All authoritative label bytes, box/unit membership, costs, print-attempt links and
audit data live in the MP PostgreSQL database. RootedOps' existing complete
mushroomprocess-bridge-postgres dump includes them. Protect dumps as private data;
test restoration in an isolated database, compare counts and SHA-256 of labels,
and keep carrier/print/commerce workers disabled after restore until reconciled.
Restore separate service-role grants because existing dumps omit privileges.
Private worker config and daemon env must be backed up through the private secrets
process; never commit or include them in Appsmith exports. Local PDF spool copies
are reproducible from DB artifacts and should have restricted access/retention.

To roll back runtime behavior, stop carrier and shipping print processing, disable
the private webhook, restore the prior Appsmith/n8n exports and daemon version
**only after quarantining shipping queue entries**. Keep the 066 tables and records
for paid labels, refunds and audits; revoking callback grants disables use without
deleting evidence. The rollback SQL permits schema removal only when no boxes
exist. Never restore an old whole database over live inventory to undo this feature.
