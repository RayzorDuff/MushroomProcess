# Orders and fulfillment

MushroomProcess owns physical inventory, lineage and operational availability. ERPNext owns reviewed commercial content and accounting documents; storefronts capture orders and customer-facing delivery information. RootedOps owns the shared authenticated intake/accounting adapters. Use its [commerce guide](https://github.com/RayzorDuff/RootedOps/blob/main/docs/operations/commerce.md) for that side of the integration.

## Assign inventory to a Woo order

1. On **Fulfillment**, choose **Load Woo orders** and select the intended order. Review customer, date and purchased items. The current list shows at most the newest 100 orders and warns when truncated.
2. Select a purchased item and review required, assigned and remaining quantities. An intake/payment/accounting review warning blocks assignment; it is not a request to recreate or manually mark the order paid.
3. Select the actual delivery method: shipping, pickup or local delivery. Use **Search matching stock**, select the correct eligible unit and **Assign selected product**, or **Scan QR and assign** for a Product/sellable whole Lot.
4. Review the assignment result and refreshed progress. Partial assignment leaves remaining units open. The order and purchased line are retained for repeated scans where still applicable.
5. On the rendered shipping application, use **Continue fulfillment** to move to the appropriate shipment stage. The published baseline retains **Open order in WordPress** until the rendered application is separately accepted and promoted.

Assignment revalidates the order, line, pool/specification and current unit availability. It moves that unit to MP's Shipped location and converts its reservation in the same transaction, recording unit/operator/time and a stable receipt. Retrying the same unit/order/line/method returns the existing assignment; changing identity fails. Do not assign an additional unit after an uncertain response before inspecting the receipt.

**Shipped in MP is the inventory boundary here, not proof of carrier handoff or delivery.** Assignment leaves `handoff_at` unset, enqueues no Woo/ERP delivery, posts no payment/accounting and buys no postage; the shipping extension queues delivery receipts at actual handover. The old dispatch API's label/tracking checks remain for existing callers; they are not a new action on this page. Do not bypass Woo completion-proof guards merely to make an order appear complete.

Cash receipt, Clover matching and detailed legacy shipment forms are absent from the current canonical Fulfillment page. Cash orders need their independently reviewed receipt/accounting flow before inventory assignment becomes eligible. Unlike-product substitutions, destructive unassignment and automatic returns are not supported by this interface.

## Maintain catalogs and availability

Maintain reviewed ERP Item/SKU and MP ecommerce mappings before enabling publication. A MushroomProcess Item alone cannot identify every sellable strain/packaging variant. The ecommerce administration navigation destination is disabled; use reviewed administration and native ERP forms, not a promised mapping wizard.

Shared inventory uses reviewed specification pools and a selected owner. Keep gross physical counts, ledger reservations, legacy holds and published provider stock distinct. The current Ecwid compatibility path uses initialized finite-stock readback and durable delta receipts. Do not reset its baseline after sales, resend uncertain deltas or enable an old absolute-stock writer beside it. Unknown provider outcome requires reconciliation against its existing receipt. Switching a pool owner is a guarded reviewed operation, not an operator stock adjustment.

Woo order snapshots and payment/accounting evidence arrive through trusted adapters. A Woo completed flag does not create inventory movement; a refund does not restock a Product. Partial refunds, changed commercial lines, ambiguous mapping and identity drift require review. Keep outstanding holds and assignments while diagnosing a failed worker.

## Legacy and financial boundaries

Legacy Ecwid allocation and explicit dispatch functions remain for established callers. Allocation does not itself move a unit; dispatch uses its stable movement reference and audited transaction. These semantics differ from current Woo assignment. Do not revive the old auto-ship-on-Assign API from archived instructions.

Cash receipts are explicit full-amount evidence, separate from packing, dispatch and Clover capture. A trusted accounting worker acknowledges committed ERP references; a bank deposit is later cash transfer/reconciliation, not another sale. Split tender, refunds, fees, settlement, carrier authorization and unattended complete end-to-end operation are not established merely by these contracts. Configure roles, credentials, workers and provider acceptance separately. Never test with completed real orders or historical stock movements.

Implementation and retry/locking invariants are in [commerce specifications](../engineering/specifications/commerce.md); upgrades follow [Upgrading](../UPGRADING.md).

## Shipment preparation and handover

The shipping extension requires separate staging acceptance before production adoption. Manual shipment recording does not require carrier credentials.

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

### Isolated installation and configuration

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

Shipping is off by default. Use a dedicated instance with `SHIPPING_ONLY=true`,
`SHIPPING_PRINT_ENABLED=true`, and `ENABLE_STERI_SHEETS=false`. Set SHIPPING_PRINTER_NAME to the installed
JD-268BT spooler name, SHIPPING_PRINT_API_URL to the private n8n webhook and inject
SHIPPING_PRINT_API_KEY. Keep product LABEL_HEIGHT_IN and all rendering settings
unchanged. Shipping uses an independent portrait 4 × 6 passthrough, SHA-256 checks,
one-page media validation and no scaling. Production queue consumers skip shipping
artifacts; the shipping callback claims them atomically. Do not run an old daemon
version against a queue containing shipping jobs.

### Retry and recovery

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

### Backup, restore and rollback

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

### Acceptance before promotion

Verify actual Appsmith import/browser navigation, installed Woo API compatibility, isolated restore, physical 4 × 6 barcode output and Zebra regression. Native PostgreSQL lifecycle/concurrency and synthetic renderer tests do not establish those gates. Carrier account, OAuth, payment arrangement, Labels/Payments privileges and TEM/production approval are separate. Automated pickup and tracking polling are not included.

## USPS carrier adapter (TEM staging)

Manual shipment recording remains independent of USPS. Reuse an approved developer application and private credentials without changing Woo checkout rates. Default Access supports quote development; label purchases and cancellations require additional API privileges and confirmed payment arrangements. Use the [RootedOps commerce guide](https://github.com/RayzorDuff/RootedOps/blob/main/docs/operations/commerce.md) for credential-presence inventory when available. Do not expose keys in Appsmith, logs or issue comments.

### Account readiness (operator-reported, 2026-12-10)

USPS approved Shipping Suite 0 on December 9 with a quota of 100 label API calls per day. USPS advised that OAuth and payment authorization tokens are valid for eight hours and should be reused, not regenerated for each API call. EPS is reported active with a verified primary credit card; actual TEM/production authorization and funding behavior remain unverified. Preserve the existing Woo application credentials and rates. Operator standalone TEM OAuth and payment authorization returned HTTP 200 on December 10. The private runtime cache now supports expiry-aware reuse across invocations and a local rolling 24-hour label-call budget; recurring/live carrier operation still requires acceptance. Production origins remain blocked.

### Worker configuration and approval

After installing reviewed migration 066, apply incremental migration 067 in isolated staging:

```sh
psql "$MP_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f schema/pgsql/067_usps_worker_recovery.sql
python3 -m pip install 'psycopg[binary]>=3.2,<4'
# Inject MP_SHIPPING_DATABASE_URL for the restricted worker role, and a private
# RootedOps .env using the EXISTING developer application.
python3 integrations/shipping/worker.py --env-file ~/RootedOps/.env --enabled-tem
```

Run one invocation after a request/approval, or wire it to the existing private
staging job runner. No recurring schedule, new HTTP listener or printing service is
created. Quote requests do not call Payments or Labels. Label purchase/cancellation
requires the additional privileges and a confirmed USPS payment arrangement.
Review sender, account type, rate indicator, processing category, mailing date and
USPS Ship/MID enrollment against the account's actual capabilities. The example
does not establish an EPS account or assume the submitted credit card funds it.

The worker commits a DB claim before purchase, uses the original purchase UUID and
approved payload, persists returned PDF/receipt/cost before printing, and never
automatically retries a purchase on any HTTP/transport/parse/DB error. Production
API origins are deliberately disabled. This remains true even with working keys.
User authorization and acceptance must precede any future production implementation.

USPS explicitly documents that its create-label endpoint is **not idempotent**:
resubmitting the UUID can produce another charged label. Use retrieval for an
uncertain original purchase, never a second purchase:

```sh
python3 integrations/shipping/worker.py --env-file ~/RootedOps/.env \
  --enabled-tem --reconcile-id ORIGINAL_BOX_UUID
```

USPS label-reprint retrieval has limits (mailing date and number of retrievals).
Normal local print retry reads persisted bytes and consumes no carrier retrieval.
If retrieval fails, keep the package uncertain and reconcile with USPS; do not
reset it to approved. A cancellation timeout stays refund_pending. Confirm its
result using USPS evidence and the restricted worker callback; do not repeat it
blindly. A refund request/dispute is separate from confirmation that funds returned.
Actual paid amount changes are recorded and block printing until operator review.

The callback's durable identity makes a replayed identical receipt a no-op.
Migration 067 separates refund dispute identifiers from the original purchase
reference and adds worker-only inspect/recovery. To roll back adapter use, stop the
worker and revoke its EXECUTE grant; retain migration 067 and all evidence. No
destructive down migration resets pending purchases or removes paid artifacts.

Standalone address, quote and explicitly approved TEM label diagnostics: see `integrations/shipping/README.md`. No database access is needed for these diagnostics.
