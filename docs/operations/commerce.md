# Orders and fulfillment

MushroomProcess owns physical inventory, lineage and operational availability. ERPNext owns reviewed commercial content and accounting documents; storefronts capture orders and customer-facing delivery information. RootedOps owns the shared authenticated intake/accounting adapters. Use its [commerce guide](https://github.com/RayzorDuff/RootedOps/blob/main/docs/operations/commerce.md) for that side of the integration.

## Assign inventory to a Woo order

1. On **Product Fulfillment**, select the order. The line below the table says what is needed next. **Refresh orders** loads the list again; it shows at most the newest 100 orders and warns when truncated.
2. Select a purchased item, unless only one is open: then it is selected as soon as the order is confirmed. A review warning blocks assignment; it is not a request to recreate or manually mark the order paid.
3. Select the actual delivery method: shipping, pickup or local delivery. Scan the QR code of a Product or whole Lot, or search, select the unit and choose **Assign selected unit**.
4. Read the result of the last scan below the scanner. *NOT ASSIGNED* names the reason: an unknown code, a unit that does not match the item, a unit assigned elsewhere, or a check that failed. Nothing was changed in these cases. *NOT VERIFIED* means the unit may have been assigned: choose **Refresh orders** and check the assigned units. Partial assignment leaves the remaining units open.
5. Choose **Next: pack this order**. It opens the page where this order continues.

Opening or refreshing an order records nothing. Preparation starts with the first assigned unit; the customer then receives the *Preparing order* email. The page lists the emails that WooCommerce recorded for the order and says so when none followed the assignment. That is expected while customer emails are switched off and for orders older than their start.

**Show order details** adds the admission details, amounts and references. The ERPNext buttons appear when the document exists, and **Retry admission** when a retry is possible.

If a known unit is missing from search results, search by its exact Product or
Lot ID. The diagnostic shows the saved package size or weight, location, and
the reason the unit is excluded when the inventory rules can determine it.
Use the diagnostic to review inventory or the purchased listing before assigning.

Assignment revalidates the order, line, pool/specification and current unit availability. It moves that unit to MP's Shipped location and converts its reservation in the same transaction, recording unit/operator/time and a stable receipt. Retrying the same unit/order/line/method returns the existing assignment; changing identity fails. Do not assign an additional unit after an uncertain response before inspecting the receipt.

**Shipped in MP is the inventory boundary here, not proof of carrier handoff or delivery.** Assignment leaves `handoff_at` unset, enqueues no Woo/ERP delivery, posts no payment/accounting and buys no postage; the shipping extension queues delivery receipts at actual handover. The old dispatch API's label/tracking checks remain for existing callers; they are not a new action on this page. Do not bypass Woo completion-proof guards merely to make an order appear complete.

Clover matching and detailed legacy shipment forms are absent from the current canonical Fulfillment page.

#### Cash orders

Product Fulfillment and Delivery and Completion show two separate things for an order that is paid in cash: whether the customer has paid, and whether accounting has it.

- **CASH DUE, record the cash to release it.** The stock is held. Nothing can be assigned until the cash is recorded.
- **CASH DUE, prepared unpaid.** RootedOps approved this pickup or local delivery method for payment at handover. Assign and pack the order as usual. A local delivery may leave unpaid. Neither collection nor delivery can be confirmed before the cash is recorded.
- **CASH COLLECTED.** Do not collect it again, whatever the accounting line says. The delivery or collection can be confirmed at once.

**Collect the cash.** For customer pickup, record it before you hand over the order. For local delivery, choose **Start local delivery** first and record it at the door, before you confirm the delivery. No access to the database, ERPNext or WooCommerce is needed.

1. Enter the cash the customer gave you. The page shows the total, the amount due and the change.
2. Give the change and tick **I gave $… change**. Money above the total cannot be kept, also not as a tip, because no accounting rule exists for it.
3. Tick **I have the cash in hand** and choose **Record cash** once. The receipt keeps your name and the time.

A partial amount, a second receipt and an order that is cancelled or refunded are refused. If the answer is uncertain, refresh before you try again. An unpaid order can never be shipped by carrier.

**Accounting.** Posting to ERPNext and WooCommerce follows in the background and is repeated automatically. *An administrator must repair it* means that ERPNext refused the posting, for example `erp:permission:sales_invoice:submit`. The payment stays recorded. After the repair in RootedOps, choose **Try accounting again**, or wait: the same receipt is tried again within an hour. The attempts and the person who started one stay in `mp_commerce_cash_events`.

**Something that already happened.** If the cash was received or the order was handed over on an earlier day, tick **This happened on an earlier day**, enter the day and, for cash, how you know it. The page then says *received on* that day and *recorded* now. ERPNext posts on the day of recording; an earlier posting date is a decision for accounting. Customers get no email for a handover that was recorded days later. For an order that WooCommerce already completed, cash can only be entered this way.

If the customer does not come, or refuses the order before anything left the building, cancel it in WooCommerce. MushroomProcess then releases the stock, and no payment exists. If a local delivery comes back refused, the units are not returned to stock automatically: an administrator reviews the units, the WooCommerce order and the draft in ERPNext. Return cash by hand and ask accounting to correct the documents.
 Unlike-product substitutions, destructive unassignment and automatic returns are not supported by this interface.

### Guided admission status and operational decisions

When an order is selected on **Product Fulfillment**, MushroomProcess queries the restricted RootedOps operator admission API (`mushroomprocess-commerce-admission`) and displays one of five clear operational states instead of generic technical errors:

- **Processing**: Automatic admission is actively running or queued in the background.
- **Decision required**: The order matches a recognized business exception with an active reviewed policy (such as a personal gift from the owner, an approved promotional distribution, or a discretionary shipping policy exception). Product Fulfillment displays the exact business question, redacted order amounts and coupons, applicable policy identity and version, required evidence, and proposed accounting consequences.
- **Ready for fulfillment**: ERPNext documents and MushroomProcess inventory reservations are confirmed; fulfillment staff can immediately assign physical products.
- **Automatic retry pending**: A temporary infrastructure or verification error occurred; existing holds and ERP documents are preserved and retried automatically or via **Retry admission**.
- **Administrator review required**: Unsupported tax treatment, contradictory payment evidence, refunds, invalid catalog mappings, or insufficient inventory require administrator resolution. Guided approval buttons are never displayed for these cases.

Authorized operators (enforced server-side by RootedOps delegated roles) select the operational decision, enter a brief supporting reason (and optional reference), and confirm submission. MushroomProcess persists no secrets in browser code and requires explicit confirmation before posting the decision. After acceptance, the existing RootedOps background admission cycle automatically completes ERPNext invoicing (without fabricating a Payment Entry for `$0.00` orders) and confirms the MushroomProcess inventory reservation so any cultivator can proceed with physical assignment without server access.

### Verified zero-balance Woo checkouts

A zero-balance order can enter Product Fulfillment after the RootedOps worker
verifies a submitted zero-balance Sales Invoice, the reviewed accounting
treatment, and the current Woo order revision. The regular assignment search
uses the same confirmed reservation state as a paid order. Partial assignment,
box preparation and physical handover continue through their existing actions.

For isolated installation, apply `schema/pgsql/migrations/archive/v1.5.0/071_woo_zero_balance.sql` after
the existing commerce and inventory assignment migrations. As the schema owner,
run the following against the same isolated MP database. Supply the existing
reviewed RootedOps commerce worker role as `WORKER_ROLE`.

```bash
psql -X -v ON_ERROR_STOP=1 -f schema/pgsql/migrations/archive/v1.5.0/071_woo_zero_balance.sql
psql -X -v ON_ERROR_STOP=1 -v worker_role="$WORKER_ROLE" -f schema/pgsql/operations/071_zero_balance_grants.sql
```

Grant the function only to the commerce worker. The ERP invoice and the
zero-balance receipt are separate from cash/Clover evidence. Use the linked
[RootedOps order acceptance procedure](https://github.com/RayzorDuff/RootedOps/blob/main/docs/operations/commerce.md#accept-new-woocommerce-orders-with-a-discount)
for admission, tax approval and ERP review. The migration is forward-only.
Pause zero-balance processing for investigation and preserve receipt evidence.

## Maintain catalogs and availability

Maintain reviewed ERP Item/SKU and MP ecommerce mappings before enabling publication. A MushroomProcess Item alone cannot identify every sellable strain/packaging variant. Use **Inventory & Commerce Mapping** to map an inventory specification and then either [create new ERPNext and WooCommerce draft products](#publish-and-activate-a-product) or link products that already exist. ERPNext remains the authority for content, price and tax review; MushroomProcess remains the authority for physical inventory.

Shared inventory uses reviewed specification pools and a selected owner. Keep gross physical counts, ledger reservations, legacy holds and published provider stock distinct. The current Ecwid compatibility path uses initialized finite-stock readback and durable delta receipts. Do not reset its baseline after sales, resend uncertain deltas or enable an old absolute-stock writer beside it. Unknown provider outcome requires reconciliation against its existing receipt. Switching a pool owner is a guarded reviewed operation, not an operator stock adjustment.

Lot status decides which treatment pool a heat-treated Lot belongs to: a mapping for **Sterilized** stock counts Sterilized (or Sealed) Lots and a mapping for **Pasteurized** stock counts Pasteurized Lots. A reviewed [treatment correction](cultivation.md#correct-historical-treatment-status) moves a Lot between those pools when inventory is next read. Before correcting Lots, check in **Inventory & Commerce Mapping** which mapping covers the corrected status. If none does, the Lots appear in the unmapped review list rather than in any listing. A correction refuses reserved, assigned and dispatched Lots, and never creates products, activates mappings, publishes listings or changes ERPNext. Stock reaches WooCommerce only through the existing reviewed publication.

The RootedOps stock publisher reads the inventory snapshot directly as the reviewed commerce worker role. After `ops/commerce_role_grants.sql`, grant that role the read-only snapshot tables as the schema owner:

```bash
psql -X -v ON_ERROR_STOP=1 -v worker_role="$WORKER_ROLE" -f schema/pgsql/ops/commerce_stock_read_grants.sql
```

The grant is read-only and adds no write path; the publisher still changes WooCommerce only through its reviewed publication.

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
| Shipment Preparation | Create boxes, select assigned units, enter lb/oz and external dimensions, review address/service/customer shipping charge, request quote, approve actual charge, record manual purchase, queue initial labels |
| Carrier Pickup | Prepared package queue, manual pickup confirmation/drop-off notes, actual handover |
| Delivery and Completion | Local delivery/collection handover, delivery confirmation, exceptions, per-movement sync errors and audit history |

The native shipping pages use the four dedicated stage buttons to navigate back to Product Fulfillment or between shipping stages; the global navigation manifest still governs the existing application pages. The release checker validates all four stage destinations explicitly. Native Appsmith exports containing all shipping stages are preserved by the renderers rather than rebuilt.

Use Show facility queue for all orders to leave an order-scoped view. Return to
Product Fulfillment to select another order before creating a box. Refresh after
worker activity. Select a box before acting. Manual purchases work without USPS
credentials: choose MANUAL service for an unsupported service, save measurements,
then enter carrier, service, tracking, actual postage and receipt. Existing website
labels can be printed using the website until artifact ingestion is added; manual
recording does not purchase or import an external label automatically.

Choose USPS, UPS or FedEx for a manual purchase. Customer notifications and the
WooCommerce tracking link support only these carriers, so MushroomProcess refuses
any other carrier or a tracking number in the wrong format. Enter 0 as the actual
postage when the shipment had no postage cost, for example with a prepaid label,
and give the reason. ERPNext records a $0 shipment as no cost and creates no
Journal Entry.

### Correct a carrier or tracking number

To correct manually recorded postage, select the box in Shipment Preparation, or in
Delivery and Completion after handover. Choose the carrier, enter the tracking
number and the reason, then choose **Correct carrier or tracking** twice to confirm.
The fields start empty; the box summary shows the current values.
The old and new values, reason and operator are kept in the box audit.

| What | After a correction |
| --- | --- |
| Postage amount, receipt and ERPNext cost | Unchanged. The amount cannot be corrected here. |
| Stock and the ERPNext shipment | Unchanged |
| WooCommerce shipment tracking | Sent again after handover, using the same shipment |
| Customer notifications | A blocked notification can now be sent. A new tracking number is sent to the customer once, even if they received the old one. A changed carrier with the same number is not announced again. |

Purchased USPS labels cannot be corrected. A number for which the carrier has
already reported scans needs an administrator's review.

### Check automatic completion of $0 orders

An order that needs no payment is completed in WooCommerce without further action when
its ERPNext invoice, reservation, delivery or collection of every unit and both shipment
updates are recorded. RootedOps does this only while its reviewed completion policy is
active. In Delivery and Completion, select **Show costs, activity and sync** to see the
status and what a waiting order still needs. **Needs review** means an administrator must
look at the order; repeating the shipping action does not help.

### Prepare and label a box

What follows the preparation depends on the delivery method. Only the controls for that method are shown:

| Method | Finish the preparation | Then |
| --- | --- | --- |
| Customer pickup | **Mark ready for customer pickup** | **Next: confirm customer collection** in Delivery and Completion |
| Local delivery | **Confirm address and mark ready for delivery** | **Next: start local delivery**, then confirm the delivery |
| Carrier | **Save package**, postage and label | **Next: hand over to the carrier** in Carrier Pickup |

A finished step shows a check mark and cannot be repeated. To change a ready package, choose **Reopen ready package
for edits**. Saving a carrier package again stays possible while a quote is open or failed, because it clears the quote.

Select the order in Product Fulfillment. In Shipment Preparation, use the
**Operational fulfillment method** selector to choose Shipping, Pickup or
Local delivery. The Woo checkout service and customer shipping charge are shown
separately. Select unboxed units and choose **Create box with selected units**.
To add more, select the box and choose **Add selected units**. The contents
summary and Current box column show where each unit belongs.

For a method correction, reopen the prepared box if necessary, select the new
operational method, enter the reason, and choose **Change box method**.
The box must be an unpurchased draft awaiting handover with any pending print
resolved. The change updates the operational method for the box and its
assigned units and records the old and new values in the audit. Woo checkout
and payment records retain their original values.

Shipping requires a complete domestic recipient address, a mailing date,
positive external dimensions in inches, and a positive total weight of up to
70 lb. Enter whole pounds, fewer than 16 additional ounces and up to two
decimal places for ounces and dimensions. Local delivery requires a delivery
address. Pickup can be prepared without measurements or a delivery address.
Open **Show costs, activity and sync** to review the box history.

**Queue local delivery label** uses the saved recipient and address even on a
box whose operational method is Shipping. **Queue test label** prints a
watermarked test artifact on the current package. Both carry a box barcode
and a prominent NOT VALID FOR POSTAGE notice. Both use the shipping daemon
queue and retain the original bytes for deliberate reprint. Postage, tracking,
inventory movements and Woo/ERP delivery receipts are unaffected.

Use **Open this box in Print Queue** to open its shipping attempts and select
the current carrier label attempt. Print Queue can also open a single selected
shipping job directly. For
reprint or interrupted-print recovery, select its current attempt, enter a
reason, and attest that you inspected the output and the printer is idle.
Confirm physical output after a Submitted receipt. A queued internal label
must finish or be recovered before preparation or handover changes. A label
from an earlier box revision remains in the audit history. Carrier handover
requires manual postage evidence or a confirmed purchased carrier label.

Automatic grouped pickup scheduling, available-date selection/reschedule/cancel,
carrier tracking polling and automatic delivery updates are subsequent increments.
In **Carrier Pickup**, choose the calendar date and save the pickup confirmation
or drop-off details. After the carrier takes the box, record the actual date and
time, carrier or drop-off location, and any receipt or scan reference in the
text evidence field. Keep receipt files in approved private storage. Local
delivery and collection need no USPS access. Replacement requires confirmed cancellation/refund, release of unused box
membership with a reason, then a new box/purchase identity and fresh approval.

### Isolated installation and configuration

The following are commands to review/run on a disposable staging deployment after
its normal baseline through 064. Do not run the baseline on an installed database.
Back up its DB, Appsmith export, n8n workflow and daemon env first. Keep carriers,
printing and dispatch workers disabled until the independent gates below pass.

```sh
psql "$MP_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f schema/pgsql/migrations/archive/v1.5.0/066_shipment_preparation.sql
psql "$MP_DATABASE_URL" -X -v ON_ERROR_STOP=1 \
  -v operator_role=STAGING_APPSMITH_ROLE -v worker_role=STAGING_SHIPPING_WORKER_ROLE \
  -v daemon_role=STAGING_PRINT_ROLE -f schema/pgsql/operations/066_shipping_grants.sql
python3 scripts/render_shipping_appsmith.py --output /tmp/mushroomprocess-shipping-staging.json
```

For an installed migration, run the read-only catalog and location checks as the
database administrator before provisioning roles. The lifecycle suite rolls back
its synthetic changes and belongs on a disposable database.

```sh
psql -X -f schema/pgsql/operations/066_shipping_verify.sql
psql -X -f schema/pgsql/operations/066_shipping_provision.sql
psql -X -f schema/pgsql/operations/066_shipping_verify_roles.sql
```

On the production host, use the existing local Unix-socket connection in the
`mushroomprocess-bridge-postgres` container as `mushroomprocess_bridge`. Run
from the reviewed checkout. Provisioning and privilege verification use a
shared SQL include, so stream the combined source to psql.

```sh
set -euo pipefail
ops=schema/pgsql/operations
docker exec -i mushroomprocess-bridge-postgres psql -X -v ON_ERROR_STOP=1 -U mushroomprocess_bridge -d mushroomprocess_bridge < "$ops/066_shipping_verify.sql"
for operation in 066_shipping_provision.sql 066_shipping_verify_roles.sql; do
  awk -v sqlfile="$ops/066_shipping_verify_roles.inc" \
    '$0 == "\\ir 066_shipping_verify_roles.inc" { while ((getline line < sqlfile) > 0) print line; close(sqlfile); next } { print }' "$ops/$operation" |
    docker exec -i mushroomprocess-bridge-postgres psql -X -v ON_ERROR_STOP=1 -U mushroomprocess_bridge -d mushroomprocess_bridge
done
```

The installed check returns three counts without exposing order data. Before
shipping activation, investigate any nonzero count against known operational
records. The script rejects known synthetic fixture identifiers and unmatched
shipping queue records. If local socket authentication prompts for a password,
use the existing authorized interactive administrative access.

Open the interactive administrative session with
`docker exec -it mushroomprocess-bridge-postgres psql -X -U mushroomprocess_bridge -d mushroomprocess_bridge`.
For RootedOps installations, keep the authoritative secrets in the private
`~/RootedOps/.env` (`MP_SHIPPING_OPERATOR_PASSWORD`, `MP_SHIPPING_PRINT_PASSWORD`,
and `MP_SHIPPING_PRINT_API_KEY`). Generate independent random values locally,
keep the file mode 0600, preserve existing values on repeat deployments, and
include the file in the existing private backup/restore process. Never commit
actual values. The daemon's `SHIPPING_PRINT_API_KEY` is the same value as
`MP_SHIPPING_PRINT_API_KEY`; it does not need either database password.
Use a private administrative psql session with SCRAM password encryption and
`\password mp_shipping_operator` and `\password mp_shipping_print` to set
the corresponding operator and print passwords from the private RootedOps environment (or equivalent private secret store). Enable LOGIN
for those two roles after review with
`ALTER ROLE mp_shipping_operator LOGIN;` and `ALTER ROLE mp_shipping_print LOGIN;`.
Repeat read-only role verification after enabling the two logins. Keep `mp_shipping_worker` NOLOGIN and without
members or a configured credential. The roles receive distinct shipping
function grants without direct table grants. If verification reports inherited
privileges, investigate before enabling logins. Keep the original Appsmith
datasource and its existing bindings.

#### Install shipment operations after migration 066

Use the accepted source revision on the production host. Back up PostgreSQL
and export the active application before applying migration 068. Keep the
existing n8n print webhook and daemon bindings. Migration 068 relies on 066.
It does not replace the worker function owned by the pending USPS migration
067, so both installation orders are supported.

```sh
set -euo pipefail
ops=schema/pgsql/operations
backup="mushroomprocess-before-068-$(date -u +%Y%m%dT%H%M%SZ).dump"
umask 077
docker exec mushroomprocess-bridge-postgres pg_dump -Fc -U mushroomprocess_bridge -d mushroomprocess_bridge > "$backup"
docker exec -i mushroomprocess-bridge-postgres pg_restore --list < "$backup" >/dev/null
docker exec -i mushroomprocess-bridge-postgres psql -X -v ON_ERROR_STOP=1 -U mushroomprocess_bridge -d mushroomprocess_bridge < schema/pgsql/migrations/archive/v1.5.0/068_shipment_operations.sql
docker exec -i mushroomprocess-bridge-postgres psql -X -v ON_ERROR_STOP=1 -U mushroomprocess_bridge -d mushroomprocess_bridge < "$ops/066_shipping_verify.sql"
```

Use the canonical Appsmith export from the same revision. Import a private
candidate before promotion and verify that the existing PostgreSQL datasource
and the restricted shipping datasource resolve to their intended databases.
Keep the shipping carrier configuration disabled during this rollout.

#### Install ZIP+4 support and shipping target after migration 068

Production acceptance of migration 068 and its Appsmith export included an
internal 4 × 6 test label generated, queued, claimed and physically printed on
the JADENS JD-268BT. The Zebra daemon ignored the job. Migration 069 corrects
the shared queue view so existing and new shipping jobs project as `SHIPPING`.
Appsmith displays and filters this target as **Shipping (JADENS)**. The
dedicated shipping claim path continues to use the existing artifacts and attempts.

From the reviewed merged checkout, export the current Appsmith app and run:

```sh
set -euo pipefail
umask 077
backup="mushroomprocess-before-069-$(date -u +%Y%m%dT%H%M%SZ).dump"
docker exec mushroomprocess-bridge-postgres pg_dump -Fc -U mushroomprocess_bridge -d mushroomprocess_bridge > "$backup"
docker exec -i mushroomprocess-bridge-postgres pg_restore --list < "$backup" >/dev/null
docker exec -i mushroomprocess-bridge-postgres psql -X -v ON_ERROR_STOP=1 -U mushroomprocess_bridge -d mushroomprocess_bridge < schema/pgsql/migrations/archive/v1.5.0/069_shipping_zip_and_print_target.sql
docker exec -i mushroomprocess-bridge-postgres psql -X -v ON_ERROR_STOP=1 -U mushroomprocess_bridge -d mushroomprocess_bridge < schema/pgsql/operations/066_shipping_verify_roles.sql
docker exec mushroomprocess-bridge-postgres psql -X -v ON_ERROR_STOP=1 -U mushroomprocess_bridge -d mushroomprocess_bridge -c "SELECT print_target, count(*) FROM public.vc_print_queue WHERE source_kind = 'shipping' GROUP BY print_target"
```

Existing shipping rows should appear under `SHIPPING`. Import
`appsmith/MushroomProcess.json` as a private candidate using the existing
datasources. If the candidate fails acceptance, retain the previous Appsmith app
and keep migration 069 installed. The migration can be installed before or
after 067, provided 068 is already installed. Keep the Windows desktop shortcut
startup arrangement and leave carrier purchasing disabled.

Verify that a synthetic Woo order prefills the complete `01234-0056` postal
code. Save a local delivery box with the mailing date and measurements blank.
Check the full ZIP+4 on its internal label. Confirm the **Shipping (JADENS)**
filter includes the attempt and the Zebra filter excludes it. Use the shipping
attempt controls in Print Queue for physical confirmation, interrupted-print
recovery and deliberate reprinting.

Verify these points in the private candidate against an isolated database and
synthetic Woo data, using the existing Appsmith, n8n and Windows installation.

- Open all four fulfillment stages. Verify global navigation, readable
  table headers, purchased names, strain and size when present, and box context.
- Create a box with selected units and add more units to that draft. Attempt
  to add a unit already in a different box and check the error and both boxes.
- Change an operational method with a reason. Verify the audit and the
  original Woo service and charge.
- Try a missing mailing date, 16 loose ounces, zero dimensions and an
  incomplete address. Confirm that pickup needs neither measurements nor
  address and local delivery requires an address.
- Queue both internal label types. Observe the claim, printed 4 × 6 label,
  Submitted receipt and operator confirmation. Scan the box barcode and
  compare it with the printed identifier. Inspect the non-postage marking.
- Use Print Queue to recover an interrupted attempt and reprint with a reason.
  Verify the new queue row and matching hash and confirm that generic queue
  status controls refuse the shipping selection.
- Verify that internal labels did not add carrier cost, tracking, stock or
  Woo/ERP delivery events. Confirm the carrier quote and approval controls
  are disabled. Run the established Zebra and Xerox print checks.

For application rollback, put the prior native export back into service.
Pause the dedicated shipping daemon and webhook if there are ambiguous
attempts. Keep the migration and persisted artifacts so the current shipping
print pipeline can still recover and audit them. Restore service using the
matching reviewed application and resume the webhook after inspecting any
jobs left in Printing.

#### Shipment Preparation operator controls

Use **Select unit** or **Deselect unit** on each row. The selection persists
across table pages. **Select all unboxed** includes every page
for the open order, including rows outside a table search. Boxed units stay
visible with their box reference. Create a box from the current selection, or
add the selection to an eligible draft box for that order.

The selected box remains open after saving the package. **Refresh** requires
saving pending package edits or using **Discard package edits and reload**.
Changing package details or reopening the box clears pending and existing
quotes. Request a fresh quote after saving the updated package. An uncertain
purchase requires reconciliation under the original purchase identity.

The ready quote shows its amount, service, expiry and the order shipping charge
minus this box's quoted postage beside approval. Review the quote and check the
acknowledgment before approving. The page checks for carrier progress every four
seconds for up to one minute while the package form has no unsaved changes. Use
**Refresh carrier status** for another check. The customer charge is shown once
per order. Actual postage totals recorded production and manual
postage across that order's boxes, less recorded refunds. TEM postage is
excluded from the comparison. **Queue internal test label (no postage)** is
available under the details toggle. USPS labels use the saved carrier
artifact, and the local delivery label action is shown for local delivery.

Deploy `076_shipping_operator_readiness.sql` after carrier provenance
migration 072 and before importing the updated Appsmith export. Use the
existing shipping datasource and Appsmith identity. To revert the UI, restore
the saved prior Appsmith export. The additive RPC can remain installed with
the prior UI. If the database change also needs to be reverted, run
`schema/pgsql/rollback/076_shipping_operator_readiness.sql` as the migration
owner after restoring the prior UI. This restores the prior list RPC and
retains shipment records and carrier receipts.

#### Private Appsmith import acceptance

1. Save a native export of the live app and record the current app identity. Run
   the renderer against the approved source and import its output as a new
   private app on the installed Appsmith instance. Record the Appsmith version,
   import outcome, and any sanitized error. Keep the production app in service.
   To capture a failure, open browser DevTools → Network, enable Preserve log,
   and retry the private import. Inspect the failed import request and record
   the UTC time, HTTP status, Appsmith error code, request ID if returned, and
   redacted server message. If the response is generic, use
   `docker ps --format '{{.Names}} {{.Image}}'` on the Appsmith host to identify
   the Appsmith container and search its server logs for the same request ID or
   the import time window. Record the exception class and JSON field/path if
   present. Share only those sanitized details, without a HAR, headers, request
   body, datasource configuration, or full logs.
2. Bind `mushroomprocess-shipping` to `mp_shipping_operator`. For test mutations,
   bind both PostgreSQL datasources to the same isolated synthetic database.
   Disable external workflow calls or point them to fixture responses.
3. In **Product Fulfillment**, open an isolated Woo fixture, select assigned
   units, and check next-stage routing. In **Shipment Preparation**, create a
   box, assign the units, save its dimensions and destination, inspect the
   persisted artifact, and test queue/confirmation using synthetic data.
   In **Carrier Pickup**, verify that a confirmed or manual box offers handover
   and an unconfirmed box stays in preparation. In **Delivery and Completion**,
   check handed-over shipment and local collection/delivery states. Test saved
   changes and a reload in both editor and published views. Import the same
   export again in the isolated environment and repeat the pagination, quote
   review, box-specific print confirmation, and pickup calendar interactions.
   Verify a missing
   selection, a refused SQL operation, and a retry after a connection failure
   report errors without navigating unexpectedly or duplicating the operation.
4. Record each stage separately from the static renderer tests. Re-export the
   accepted native app and diff it against the candidate and the original.
   Review identity remapping, navigation, permissions, prepared query bindings
   and both page states. Preserve unrelated pages and omit private connection
   data from the canonical artifact. Retain the original app/export for rollback.

#### Shipping Print webhook and Windows

In the imported workflow, bind **Shipping print** to an n8n Header Auth
credential with name field `X-MP-Shipping-Print` and value field set to a
new random secret of at least 32 characters. Bind **Atomic print claim or receipt**
to a different private PostgreSQL credential using `mp_shipping_print`.
Keep successful, failed, and manual execution payload retention disabled.
Use HTTPS on the private route and restrict ingress to the Windows print host.
Use the active webhook URL ending in `/webhook/mushroomprocess/shipping/print`
(or the installation's equivalent prefix). Confirm missing or incorrect
credentials are rejected without running the database node before testing
valid credentials.

Set these values in the ACL-restricted environment file for the Windows
shipping service account. Resolve the printer name with `Get-Printer` and
configure portrait 4 × 6 media in Windows. Use the existing pinned installation.

```dotenv
DAEMON_INSTANCE_ID=mp-shipping-jadens
SHIPPING_ONLY=true
SHIPPING_PRINT_ENABLED=true
ENABLE_STERI_SHEETS=false
SHIPPING_PRINTER_NAME=<exact JADENS Windows spooler name>
SHIPPING_PRINT_API_URL=<private HTTPS active webhook URL>
SHIPPING_PRINT_API_KEY=<same secret as the n8n header value>
PRINT_DRY_RUN=false
LP_DRY_RUN=false
```

Run `node print-daemon.js --env-file <private-env-file> --check-config`
from the daemon directory before restarting its dedicated instance. Keep the
file, credentials and archived PDFs off Git and out of acceptance logs.
The shipping daemon validates the checksum and one-page portrait size and sends
the PDF to the Windows spooler without scaling.

#### Isolated physical print acceptance

Use the installed PostgreSQL, n8n and Windows daemon with a disposable
`mp_shipping_acceptance` database rebuilt from the source migrations. Use
a private temporary copy of the Shipping Print workflow with a distinct
webhook path and private credentials bound to that database. No Test3
application deployment is needed. Pause the dedicated Windows shipping instance
before changing its endpoint and save its previous configuration. Keep external
Woo/ERP writers and USPS workers disconnected from the disposable database.

From a checkout with the pinned print dependencies, generate the existing
watermarked 4 × 6 test artifact and seed precisely one print-only job. Point
psql to the disposable database before running these commands.

```sh
export MP_SYNTHETIC_LABEL_BASE64="$(node -e 'require("./print-daemon/shipping-labels").createTestArtifact().then(x => process.stdout.write(x.pdf_base64))')"
psql -X -f schema/pgsql/operations/066_shipping_print_acceptance.sql
unset MP_SYNTHETIC_LABEL_BASE64
```

The fixture uses a synthetic provider and label, has no assigned stock, and
creates no carrier request or cost record. Start the daemon with the temporary
HTTPS route. Check the claim token exists without recording its value, verify
`claimed_by` is the dedicated instance, inspect the physical border and
watermark, and confirm the receipt reports `submitted` and the queue reports
`Printed`. Wait through another poll to confirm the same job is not printed
again. After you inspect the physical output, run
`psql -X -f schema/pgsql/operations/066_shipping_print_confirm.sql` on the
disposable database. This confirms the submitted attempt through the shipping
operator role and reports the job state without returning its token.
With the printer idle, call `mp_shipping_action` for the fixture box
using `action=reprint`, `site_key=print-acceptance`, an operator name, and a
deliberate reason. Confirm the new queue ID and second physical copy, equal
artifact hash, and two submitted receipts. Confirm the second physical output with the same
confirmation script.
For a controlled failure, direct only the temporary daemon configuration to an
invalid spooler name; verify the database records Error/failed, restore the
printer, and use deliberate reprint. To exercise acknowledgement loss without
printing a duplicate, stop the daemon and claim one queued fixture through the
temporary authenticated webhook without sending its result. A second claim
must return an empty object. Verify the printer is idle and the job remains
Printing, then invoke `recover_print` with `operator_confirmed_idle=true` and
an inspection reason before deliberate reprint. Keep claim responses private.
Confirm both the shipment delivery
and shipping cost event tables are empty. Record sanitized IDs, transitions
and physical observations. Pause the daemon, deactivate the temporary webhook,
restore the daemon configuration, and retire the disposable database and
temporary credentials. Enable the production print workflow only after the
restricted bindings and acceptance are verified. For rollback, pause only the
shipping daemon and deactivate the Shipping Print workflow, revert the shipping
binding or retain the original Appsmith application, and use
`ALTER ROLE mp_shipping_print NOLOGIN;` and
`ALTER ROLE mp_shipping_operator NOLOGIN;` if disabling access is required.
Leave migration 066 and existing production records in place. If a job was
claimed, inspect actual output before recovery; no generic queue reset is needed.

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
Use the dedicated shipping controls in **Print Queue** to preserve attempt history. A timed-out cancellation remains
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

### Packing slips

Product Fulfillment ends with a **Packing slips** section (migration 126). A slip is a US Letter PDF with a revision number.

| Document | Content | When |
| --- | --- | --- |
| Whole order | Ordered items with a box to tick, prices, discounts, shipping, tax, total and payment state | One automatic copy when the order becomes ready; or **Prepare** |
| Package | Ordered, in this box, in other boxes, still to follow. No prices | **Prepare** for a package that has units |

The whole-order slip says what was ordered, not what was packed. Put the package slip in a parcel that holds only a part of the order.

- **Prepare** reads the order again. Unchanged facts keep the revision. Changed facts make a new one and never print by themselves.
- **Download PDF** works without the print service and never queues a print. Older revisions stay available.
- **Print on sheet printer** queues one copy. *Accepted by the printer* does not prove that paper came out: use **Confirm paper copy**.
- After an error, print again. A print without any answer stays closed to retries: look at the printer, enter what you found and use
  **Close unanswered print**.
- An order that is cancelled or refunded before its automatic copy prints is not printed.

The facts come from the sales channel through the n8n workflow *MushroomProcess - Packing Slips - PGSQL*. The database accepts them
only when currency, total, lines and quantities equal the admitted order and the sums are right; otherwise the section shows the
reason and nothing is printed. Payment state comes only from payment evidence in MushroomProcess. Another sales channel needs its
own reader that sends the same facts to `mp_packing_slip_worker`.

ERPNext was reviewed as the source of the template. Its Packing Slip needs a Delivery Note, which this integration does not create,
and its Sales Order has no original product names, coupons or recipient of the order. The document is therefore made here.

#### Set up printing

1. Import the workflow, check its credentials (*MP Shipping Print*, its webhook header and *WP DankMushrooms*) and activate it.
   It stores no execution data because orders contain addresses.
2. On the computer that prints Sterilizer Sheets, set `PACKING_SLIPS_ENABLED=true`, `PACKING_SLIP_API_URL` (the workflow's private webhook
   URL) and `PACKING_SLIP_API_KEY` (the same header secret as the shipping labels). The printer is `STERI_SHEET_PRINTER`. Run
   `--check-config`, then restart the service. The shipping-only instance refuses this setting.
3. As the database owner, run the set-up. It also binds printing to this database server:

```sql
SELECT public.mp_packing_slip_configure(jsonb_build_object(
  'merchant', '<merchant name>', 'contact', jsonb_build_array('<email>', '<web address>'),
  'timezone', 'America/Denver', 'logo_base64', '<logo>', 'automatic', false));
```

`logo` is a baseline JPEG, dark on white, as one line of base64. The storefront logo is light on transparent, so convert it:
`convert logo.png -alpha extract -negate -colorspace Gray -interlace none -quality 85 logo.jpg && base64 -w0 logo.jpg`.
Print one synthetic or test order by hand first. Then run the same call with `'automatic', true`.

A database restored on another server, or under another name, does not match the set-up: it neither requests nor prints slips. Running
the set-up there would allow it. A physical copy of the same server files keeps its identity, so leave the workflow inactive there.

Slips contain names and addresses. They stay in the database, in a table without direct access, and the print computer deletes its
temporary file after each print. There is no automatic deletion of old slips yet.

### Delivery photo store

Migration 127 can keep one private photo for each local delivery package. **No page or customer email uses it yet.** The rules it enforces:

- A photo can be added, replaced or removed only between departure and the recorded delivery, and only with the matching order and
  package. It never completes a delivery. A delivery without a photo stays valid.
- Recording the delivery makes the photo final. Repeating an upload after a lost answer never stores a second one.
- Only baseline JPEG up to 6 MB and 12,000 pixels a side is accepted. Location, device, comments, embedded previews and data after the
  picture are removed before storage; only the orientation is kept. The uploaded original is not kept.
- The photo goes to the customer only when that was chosen. The text for the customer is separate from the private delivery note.
- Uploads, removals and views are recorded in the shipping audit, without the picture.

Removing a photo erases the picture at once. To erase older ones, the database owner runs for example
`SELECT public.mp_delivery_photo_purge(180);`. It keeps who, when and the hash. Nothing runs it automatically, and backups keep their copies.

### Carton selection and USPS Ground Advantage Cubic

Choose a carton that fits the assigned items, required orientation, and protective
packing. Pack first, then enter the filled parcel's maximum outside length, width,
height, and total weight. Catalog dimensions can guide carton selection. Save the
measured parcel values before requesting a quote. If the fit or carton changes,
update the measurements and obtain fresh approval before purchasing the label.

#### Carton suggestion and stock

**Suggest carton** on Shipment Preparation shows the smallest active carton in stock that holds the units of the box
(migration 123). It is optional. Packing, quotes and postage work the same without it, and it never fills in the measured
package. The suggestion uses inside dimensions to test the fit and outside dimensions to compare cartons.

1. Open **Manage cartons and packed sizes** once to add each carton: stock code, inside and outside dimensions in inches and
   empty weight in ounces. Measure a real carton; a supplier's nominal size is usually the inside.
2. Select the carton in the table and use **Add received cartons**. **Set counted stock** corrects the number and needs a reason.
3. Save the packed size of each product and package size, with the padding that it needs on every side. Select **Keep
   upright** for products that must not lie down. The size is used again for every later order.
4. Use **Suggest carton**, then **Use this carton** for the one you really pack, suggested or not. This takes one from stock.
   Another choice, or **Return carton to stock**, puts it back.
5. Pack, measure the filled parcel and enter its outside size and total weight.

A recorded carton can be changed until **Save package**; afterwards reopen the package, which also clears its quote. Using a
carton with no counted stock is allowed. Its stock then goes below zero and the page asks for a count.

A suggestion means that an arrangement was found in which every unit, with its padding, rests on the bottom or on another
unit. It does not know how much weight a unit can carry or how fragile it is: the packer decides. *No arrangement was
found* is not proof that a tight one is impossible. The check supports 30 units per box and does not split an order.

USPS Ground Advantage Commercial Cubic permits eligible parcels up to 20 lb,
22 inches along the longest side, and 1 cubic foot across ten tiers. Rolls and tubes
are excluded. For rigid parcels, USPS floors each outside dimension to a quarter
inch for the cubic tier calculation. Soft packs use separate measurement rules.
See [USPS DMM 283 §1.3](https://pe.usps.com/Text/DMM300/283.htm).

The carrier worker currently requests ordinary machinable single-piece pricing.
Keep `MP_SHIPPING_USPS_RATE_INDICATOR=SP` and
`MP_SHIPPING_USPS_PROCESSING_CATEGORY=MACHINABLE` in the private RootedOps
configuration. The worker sends measured dimensions to USPS and binds the label
request to the approved quote. Cubic selection would require separate verification
of account eligibility, exact USPS pricing and label request behavior, and postage
reconciliation in TEM. Keep carton-fit checks and any cubic estimates local.

## USPS carrier adapter (TEM staging)

Manual shipment recording remains independent of USPS. Reuse an approved developer application and private credentials without changing Woo checkout rates. Default Access supports quote development; label purchases and cancellations require additional API privileges and confirmed payment arrangements. Use the [RootedOps commerce guide](https://github.com/RayzorDuff/RootedOps/blob/main/docs/operations/commerce.md) for credential-presence inventory when available. Do not expose keys in Appsmith, logs or issue comments.

### Account readiness (operator-reported, 2026-12-10)

USPS approved Shipping Suite 0 on December 9 with a quota of 100 label API calls per day. USPS advised that OAuth and payment authorization tokens are valid for eight hours and should be reused, not regenerated for each API call. EPS is reported active with a verified primary credit card; TEM OAuth/payment, three-service pricing and standalone Ground Advantage 4x6 label generation passed on December 10; production authorization and actual funding behavior remain unverified. Preserve the existing Woo application credentials and rates. Operator standalone TEM OAuth and payment authorization returned HTTP 200 on December 10. The private runtime cache now supports expiry-aware reuse across invocations and a local rolling 24-hour label-call budget; recurring/live carrier operation still requires acceptance. Production access requires separate authorization and a single-box database scope.

### Worker configuration and approval

After installing migrations 066–068, apply migration 072 in isolated staging and enable the TEM capability as the database owner:

```sh
psql "$MP_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f schema/pgsql/migrations/archive/v1.5.0/072_usps_carrier_provenance.sql
psql "$MP_DATABASE_URL" -X -v ON_ERROR_STOP=1 -c "INSERT INTO public.mp_shipping_carrier_config (singleton,enabled,environment) VALUES (true,true,'tem') ON CONFLICT (singleton) DO UPDATE SET enabled=true,environment='tem',heartbeat_at=NULL,production_box_id=NULL"
python3 -m pip install 'psycopg[binary]>=3.2,<4'
# Inject MP_SHIPPING_DATABASE_URL for the restricted worker role, and a private
# RootedOps .env using the EXISTING developer application.
python3 integrations/shipping/worker.py --env-file ~/RootedOps/.env --environment tem
```

Run one invocation after a request/approval, or wire it to the existing private
staging job runner. RootedOps provides an opt-in systemd timer for recurring operation.
Quote requests do not call Payments or Labels. Label purchase/cancellation
requires the additional privileges and a confirmed USPS payment arrangement.
Review sender, account type, rate indicator, processing category, mailing date and
USPS Ship/MID enrollment against the account's actual capabilities. The example
does not establish an EPS account or assume the submitted credit card funds it.

The worker commits a DB claim before purchase, uses the original purchase UUID and
approved payload, persists returned PDF/receipt/cost before printing, and never
automatically retries a purchase on any HTTP/transport/parse/DB error. Use the controlled acceptance below for the first separately authorized production charge.

USPS explicitly documents that its create-label endpoint is **not idempotent**:
resubmitting the UUID can produce another charged label. Use retrieval for an
uncertain original purchase, never a second purchase:

```sh
python3 integrations/shipping/worker.py --env-file ~/RootedOps/.env \
  --environment tem --reconcile-id ORIGINAL_BOX_UUID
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
worker and revoke its EXECUTE grant; retain migration 072 and all evidence. No
destructive down migration resets pending purchases or removes paid artifacts.

Standalone address, quote and explicitly approved TEM label diagnostics: see `integrations/shipping/README.md`. No database access is needed for these diagnostics.

### Controlled production USPS label acceptance

1. Obtain explicit operator approval for one eligible WooCommerce order, one
   prepared box, and one charge. Confirm USPS production Domestic Prices,
   Domestic Labels and Payments access with the existing EPS account, and
   separately verify isolated migration 072, worker roles and the print daemon.
   Leave RootedOps postage posting disabled during this procedure.
2. Install reviewed code and the disabled RootedOps systemd definitions. Apply
   072 as the migration owner. Record the selected box UUID privately. Take a
   baseline WooCommerce checkout rate preview for the same address and cart.
3. In the private RootedOps `.env`, set the worker environment to `production`,
   explicitly authorize production and enable the worker. Regenerate its private
   projection. As the database owner, configure only the approved box.

   ```sql
   INSERT INTO public.mp_shipping_carrier_config
     (singleton,enabled,environment,production_box_id,heartbeat_at)
   VALUES (true,true,'production','APPROVED_BOX_UUID',NULL)
   ON CONFLICT (singleton) DO UPDATE SET enabled=true, environment='production',
     production_box_id=EXCLUDED.production_box_id, heartbeat_at=NULL;
   ```

4. Start `dank-usps-label@production.timer` for this window without enabling it
   at boot. Confirm a fresh database heartbeat in Shipment Preparation. Request
   a quote and review the approved service, mailing date, address including
   ZIP+4 where applicable, package measurements, and exact postage. Approve the
   quote once. The worker can claim only the selected box. A heartbeat verifies
   database connectivity. A fresh quote verifies pricing access.
5. Verify purchase state, tracking, exact charged amount and persisted receipt,
   and the saved PDF/checksum before queuing. If the worker reports uncertainty
   or stops in `purchasing`, drain the timer and retrieve the same purchase by
   its original identity with `--environment production --reconcile-id`. Use
   the private configuration for the same USPS account and endpoint. Never
   approve again or run a diagnostic create-label request to recover. If
   retrieval fails, retain the identity and resolve with USPS.
6. Queue the saved 4 × 6 label through the existing shipping queue. Inspect
   the physical JADENS output and confirm it. For interruption, inspect printer
   output and mark recovery before requesting a deliberate reprint with a
   reason. Review the exact postage cost event through
   `public.mp_shipping_actual_cost_events`. Leave posting to the reviewed
   RootedOps accounting workflow. Record handover only after the physical
   package changes custody, when separately authorized.
7. Stop the timer and drain the worker, disable the DB capability and clear its
   scope and heartbeat, and revert the private worker enable and authorization
   settings. Compare the same WooCommerce checkout rate preview. Retain only
   the private receipts needed for order and account reconciliation. Legacy
   unknown-provenance labels require operator reconciliation before shipment or
   accounting. TEM labels can be test-printed and are ineligible for handover.

### Grouped USPS Carrier Pickup in isolated TEM

Carrier Pickup uses the existing shipping datasource and worker account. USPS
[Carrier Pickup v3.1.10](https://developers.usps.com/carrierpickupv3) requires OAuth
client credentials with Carrier Pickup access (Shipping Suite). It uses the
`/pickup/v3/carrier-pickup` family on `apis-tem.usps.com`. A valid eligibility
reply standardizes the facility origin. USPS v3 has no date-list endpoint.
MushroomProcess shows 30 days of candidates using Monday–Saturday and the
2 a.m. Central cutoff. USPS confirms the actual date and accounts for holidays
and local availability. The operator may allow the carrier to find the next
available date. Cancellation and changes use a fresh inquiry ETag as `If-Match`.

1. Use an isolated, disposable commerce database with external dispatch,
   accounting, and print writers disabled. Apply the accepted 066, 067, 068 and 072 carrier provenance
   migrations, then `schema/pgsql/migrations/archive/v1.5.0/073_usps_pickups.sql`. Apply
   `schema/pgsql/operations/073_pickup_provision.sql` after the existing shipping
   roles are provisioned. Bind a restricted operator login to the Appsmith
   shipping datasource and a separate restricted worker login to
   `MP_SHIPPING_DATABASE_URL`. Verify the database target before starting the
   worker. The database routines do not grant direct table access.
2. In the existing private, mode-0600 RootedOps `.env`, keep
   `MP_SHIPPING_USPS_ENVIRONMENT=tem` and reuse the approved TEM app credentials
   and facility origin settings. Set `MP_SHIPPING_USPS_ENABLED=true`,
   `MP_SHIPPING_USPS_PICKUP_ENABLED=true`,
   `MP_SHIPPING_USPS_PICKUP_SITE_KEY` to the isolated storefront key,
   `MP_SHIPPING_USPS_PICKUP_PHONE` to a ten-digit TEM contact and
   `MP_SHIPPING_USPS_PICKUP_LOCATION` to an allowed USPS location such as
   `OFFICE`. Optional `MP_SHIPPING_USPS_PICKUP_DOG_PRESENT` accepts `true` or
   `false`. `MP_SHIPPING_USPS_PICKUP_INSTRUCTIONS` is required for `OTHER`.
   The site remains bound to its original private facility settings and USPS
   app. Use a fresh isolated site if those settings change.
3. On the restricted worker host, run the same carrier entrypoint with
   `python3 integrations/shipping/worker.py --environment tem --pickup --env-file /path/to/RootedOps/.env`.
   Use the isolated RootedOps worker schedule to invoke this mode roughly once
   a minute after checkout, database and environment verification. The existing
   token cache is reused and a pickup invocation claims at most one pickup.
   Keep this mode disabled on production infrastructure. It does not poll or
   process the postage queue.
4. Import the canonical Appsmith export privately with the isolated datasource
   binding. Prepare synthetic boxes through normal shipment preparation and
   confirm actual label output against known TEM receipts. Unknown-provenance
   labels, internal labels, unconfirmed prints and manually purchased postage
   are excluded from the automated TEM selection. Only a persisted USPS
   receipt with immutable `carrier_environment=tem` is eligible.
5. In **Carrier Pickup**, use **Refresh USPS pickups**, select one or more
   eligible boxes, choose a candidate date, and choose **Schedule
   selected boxes**. Refresh for the USPS confirmation and date. Select the
   grouped request to reschedule, cancel, or view its audit. The box list and
   rounded-up aggregate pounds come from stored shipment data. Existing manual
   pickup and post-office drop-off evidence remains available in the original
   controls. Actual handover is a separate operator confirmation and TEM labels
   cannot be handed over.

If a request is still queued before its first submission, withdraw it to
release its boxes. If a carrier write times out, keep the box group reserved.
Check the USPS TEM confirmation independently. Enter the recovered confirmation
and evidence, and choose **Check confirmation with USPS**. This submits only an
inquiry. If USPS confirms no active pickup, record the evidence and release the
boxes. An inquiry returning 404 after an ambiguous cancellation also releases
the group. If a worker stopped after claiming a request, stop and verify that
worker is idle before recovering the claim after ten minutes. An expired
heartbeat disables new scheduling. To disable the increment, stop the pickup
timer and unset its pickup enable flag. Retain the database and audit for
recovery and include both in the PostgreSQL backup.

### Inventory & Commerce Mapping (`074_inventory_commerce_mapping.sql`)

Migration `074_inventory_commerce_mapping.sql` adds versioned lifecycle state
(`mp_catalog_mappings`), immutable audit history (`mp_catalog_mapping_revisions`),
durable cross-system requests (`mp_catalog_requests`), and trusted origin
configuration (`mp_catalog_channel_config`) without replacing `public.ecommerce`
or altering the `058`/`059` shared-pool inventory functions.

- **Ownership**: MushroomProcess owns physical inventory, mappings, reservations,
  and fulfillment. ERPNext (`Item`, `Item Price`, `Commercial Product Content`,
  `Commerce Channel Mapping`) owns commercial identity, pricing, canonical public
  titles, descriptions, SEO metadata and reviewed channel overrides. WordPress/WooCommerce
  projects ERPNext content and MushroomProcess availability and retains storefront
  imagery and presentation management.
- **Roles**: Provision separate least-privilege roles `mp_catalog_operator`
  (Appsmith datasource `mushroomprocess-catalog`) and `mp_catalog_worker`
  (RootedOps server-side catalog/stock worker) with
  `schema/pgsql/operations/074_catalog_provision.sql` and verify with
  `schema/pgsql/operations/074_catalog_verify_roles.sql`. Do not reuse shipping
  roles or store WooCommerce/ERPNext credentials in Appsmith.
- **Pause vs Disable**: Pausing synchronization (`pause_sync`) temporarily skips
  stock updates while keeping the mapping active. Disabling sellability
  (`disable`) requires live-impact confirmation, sets `disable_pending=true`,
  and queues a remote zero-stock/non-purchasable verification so stale stock is
  never left purchasable while existing reservations and open orders remain intact.
- **Editorial projection**: Production editorial writes are not enabled by mapping
  activation; `editorial_sync_mode` defaults to `staging_draft_only` and reports
  observed canonical-versus-channel drift read-only.

#### Publish and activate a product

**Publish & Activate Product** is the ordinary way to sell a product. It works for a new product
and for a draft that is already linked to ERPNext and WooCommerce.

1. Choose the inventory. For a new product, select a row in **Inventory Not in the Store** and choose **Start
   New Product from Selected Inventory**, or choose **New Product** and pick the inventory item. For an
   existing product, select its row in **Products**.
2. For another option of an existing product page, choose its **Product Family** and enter the variation values
   that the inventory does not already carry. See [product families](inventory.md#product-families-variable-products).
3. For a new product, enter the title, ERPNext Item Group and descriptions. A blank line starts a new
   paragraph. ERPNext keeps this content; later changes are made there. Optionally choose WooCommerce categories
   and enter a search title and search description for search engines. Without a category WooCommerce shows the
   product as *Uncategorized*.
4. Enter the price, storefront visibility and tax classification. A family decides the visibility of its variations.
5. Check **I approve creation of this product and confirm it is eligible for sale**. If the page lists points
   under *To decide*, read them and accept them, or correct their cause.
6. Choose **Publish & Activate Product**. If something is missing, the text below the button names it.

What you typed is kept while the page refreshes and after a refused submission. The lists from ERPNext and
WooCommerce are read again when the form opens and they are missing or out of date.

*Accepted* means that the request was stored. Automatic processing then works through six steps, and
the page refreshes while it runs. Only the last step, *Available to customers*, means that customers can buy
the product: it is active, published and has stock that was read back from WooCommerce.

| Status | What to do |
| --- | --- |
| Processing, Waiting | Nothing. The text says what it waits for, for example ERPNext or stock |
| Your decision is needed | Approve or correct what is named, then choose the button again |
| Stopped | Correct the cause that is shown, then choose the button again. Completed steps are not repeated |
| Active, no stock | Nothing. Customers see the product as out of stock. It becomes available when sellable stock is added |
| Expired | The product was not active after seven days. Review the inputs and submit again |

A product can be created before there is stock. Check **Include items without stock** to list such inventory. This
changes no physical inventory.

The **Channel** filter starts with **Active channels**, the channels named in the `commerce.active_channels`
setting. Choose **All channels** to see history, for example of a retired store. A product that the search or
filters hide cannot be acted on until it is shown again.

The product table shows one status: *Preparing product*, *Publishing*, *Available* with the stock, *Published – out of
stock* (WooCommerce confirmed zero), *Published – stock not yet verified*, *Decision needed*, *Needs attention*, *Draft*, *Paused* or *Disabled*. Identifiers, synchronization columns and
the readiness details are in Advanced Administration.

Submitting twice does not create a second product. An existing draft for the same inventory is reused;
if there are several, select the right one. **Cancel Publication** withdraws steps that have not
started and leaves completed ones as they are. When price in ERPNext and WooCommerce differ, the page
asks you to correct the wrong one; it never picks one.

*Technical readiness* covers identities, stock and open requests. *Commercial readiness* covers content,
price, classification and publication. **Check WooCommerce Again** appears when automatic checks of a
publication stopped. It reads the product and writes nothing that is already correct. Your own
publication then continues from there. *Last verified* is the last state
that matched; *Latest check* is what WooCommerce showed most recently, with the difference.

*Needs attention* with *WooCommerce content differs* means that a stock run saw texts other than the verified
ones. It names the fields, for example *parent title* or *variation description*. Correct them in WooCommerce,
or publish again from ERPNext; the next stock run clears the notice when the texts match. The texts compared
against are the ones read by the last successful **Publish** or **Check Editorial Content**. A product verified
before migration 117 records them on its first stock run instead, so run **Check Editorial Content** on each
such family variation after the upgrade: it compares the parent and variation with ERPNext.

WooCommerce removes some markup from descriptions when it saves them. The page reports this and treats
the content as equal when the text, links, images and formatting are the same.

##### Tax classification

The list comes from ERPNext and includes classifications added there later. **Refresh Lists** loads it again, together with the ERPNext Item Groups and the WooCommerce categories.
The page shows the stored lists at once and asks the **RootedOps - Catalog Lookup** n8n workflow to read the new ones.
It then reports each list as read, unchanged, busy or failed, and keeps the stored list after a failure. If the
workflow is not available, the request stays queued for the next scheduled run. Opening a list that was never read
does the same. The page sends no search text, address or identity to n8n.
The text below shows what ERPNext returned: the classification, its effective date and reviewer.
*Not classified*, *not read yet* and *ERPNext not available* are different states. The page never
chooses a classification itself.

**Save Classification** records a review in ERPNext in your name, effective today, and reads it back.
If the product already has a review from today, the correction takes effect tomorrow. Saving the same
classification again changes nothing. You need an ERPNext user with your email address and the role
Accounts Manager or System Manager. Other effective dates and the full history are in ERPNext under
**Item > Commerce > Tax Classification**.

A classification is not a tax exemption. The last line says whether checkout enforces it.

#### Advanced Administration

Check **Advanced Administration** (beside the view buttons) to show the individual operations below the
ordinary section. The choice is remembered. Use them for troubleshooting, reconciliation and
exceptions: editing or linking a draft, visibility, publication and activation,
pausing, disabling or re-enabling a mapping, cancelling or retrying a request, clearing a stale
shutdown, and the raw history in **Synchronization & Activity**. The sections below describe them.

When the selected product needs one of these operations, the ordinary view explains it in one line and
offers **Show Advanced**. The switch changes only what is shown. Every operation keeps its own review,
confirmation and server-side checks, and access is unchanged.

Buttons that do not apply to the selected mapping are hidden. A button that applies but is not yet
available is disabled, with the reason beside its group. **Public Product Page** and **Preview Draft**
show why they are unavailable as text below them. The **State** panel shows each track as *Declared*
(MushroomProcess intends it), *Pending* (a request is open) or *Verified* (confirmed by readback). The
automatic processing line reports whether processing is active, idle, failing or not running.

#### What a specification sells

The **Sellable Inventory** choice decides which physical units a mapping can sell. The
list, preview, unit drill-down, stock pool, reservations, publication and fulfillment
all use the same rule:

| Choice | Units counted |
| --- | --- |
| Products only (no lots) | Eligible Products of the item (and strain). No Lots. |
| *Stage* lots + matching Products | Eligible Lots in that stage (Sterilized also counts Sealed) plus the item's eligible Products |

Lots without a supported status are listed in **Inventory Not in the Store** as
*unsupported lot status*, for example Fruiting lots. They are not counted and cannot be
sold in that stage. You can still start a product from such a row: the item and strain are
taken over, and you choose what will be sold later. The lots are not changed, and the
product is out of stock until matching inventory exists.

#### Work with a draft step by step (Advanced Administration)

Use this only when the single action above does not fit.

The page shows a product workflow checklist and a readiness panel for the selected
mapping. Each line of the checklist is a separate track, marked ✓ done, ▶ ready,
⚠ advisory, ! needs attention, ✗ blocking or ○ outstanding:

| Track | Done when |
| --- | --- |
| Create or link products | A WooCommerce product is recorded for the mapping |
| Verify identities | Automatic processing read the SKU, IDs and source key back from ERPNext and WooCommerce |
| Canonical content | ERPNext content is Published and WooCommerce shows the same title, descriptions and SEO |
| Price | The ERPNext Item Price equals the WooCommerce regular price at the last readback |
| Tax classification | ERPNext and WooCommerce tax readback is verified (otherwise advisory, see below) |
| Storefront visibility | The declared visibility was read back from WooCommerce |
| Publish storefront product | A reviewed publication was read back: WooCommerce status *publish* |
| Activate mapping (stock sync) | The mapping is active |
| Storefront availability | Active, published and with verified stock: customers can buy it |

**Blocking** requirements prevent activation (for example unverified identities or an
open request). **Advisory** items, such as unverified tax classification while the
channel does not enforce tax policy, do not block activation but must each be
acknowledged when activating; the acknowledgement is recorded in the mapping history.
Unverified tax is never an approved tax exemption. Activation and publication are
separate: activating starts stock synchronization and does not publish the product,
and publishing never activates the mapping. Buttons stay unavailable until their
prerequisites pass, and the missing items are shown as text beside each button group.

1. **Select an unmapped specification.** In **Inventory Not in the Store**, select the row and
   choose **Show Physical Units** to see eligible and excluded units with reasons.
2. Choose **Start New Product from Selected Inventory**. Nothing is selected in the
   mappings table while the new draft is prepared.
3. Choose **Preview Inventory**. The preview names the specification it evaluated, its
   eligible Products and Lots, and any active mapping or draft that already covers it.
   Changing the item, strain, status, recipe or channel makes the preview stale.
4. Choose **Create Draft**. The new local draft is created and selected. If the
   response is lost and you choose **Create Draft** again, the same request is
   recognised and the existing draft is selected instead of creating a second one.
   When a draft already covers the specification, select that draft instead. To
   create another deliberately, choose **Show Advanced**, check **Create another
   draft** and enter a reason.
5. **Create the products** with [Publish & Activate](#publish-and-activate-a-product); the selected draft is
   used. There is one product form. Under Advanced Administration you can also enter a **SKU override** or an
   **ERP Item override** before you submit.
6. The *request status* line keeps the result of the creation request: queued, processing, uncertain, completed
   or failed, with its error.
7. **Wait for automatic processing.** Usually within a minute it creates the ERPNext
   Item, draft content and Item Price, and a draft WooCommerce product with the declared
   visibility, then reads both back. While a request is outstanding the page refreshes
   itself every 15 seconds for up to 10 minutes; **Refresh Status** checks again at any
   time without changing the selected mapping.
8. When the read-back identities match, *Verify identities* and *Storefront visibility*
   are ✓. Content, price and publication remain outstanding.
9. **Edit the canonical content in ERPNext.** Open **ERPNext Item** and use
   **Commerce > Edit Commerce Content**, or open **Edit Title & Description**. Edit the
   public title, short and full description, SEO title and SEO description. When the
   content is approved, set **Publication Status** to *Published* there. Saving in
   ERPNext never changes or publishes WooCommerce.
10. **Configure images and layout** with **Edit Images in WooCommerce**. WooCommerce owns
    product images, gallery and page layout. Do not edit the title, descriptions or
    status there: publication replaces them with ERPNext's content.
11. **Review price, tax and visibility.** The ERPNext Item Price must equal the
    WooCommerce regular price. Record the tax classification in ERPNext (*Commercial
    Compliance* below); until it is verified it is an advisory item. Check the
    visibility in **Storefront Visibility**.
12. **Preview the draft** with **Preview Draft (Woo sign-in)**; it needs a browser signed
    in to WooCommerce as an administrator. **Public Product Page** stays unavailable
    until publication is verified, because WooCommerce answers "not found" for drafts.
13. **Request publication.** Under **Storefront Publication (reviewed)**, enter a review
    reason, confirm the review and choose **Request Publication**. Automatic processing
    publishes it, usually within a minute. It requires ERPNext content marked Published
    and a matching price,
    then writes only the ERPNext title, descriptions and SEO, status *publish* and the
    declared visibility, and reads them back. Price, tax, stock, images and categories are
    not changed. If it fails, the publication section shows why (for example *ERPNext
    content is Draft*); correct it and request again. If WooCommerce's response is lost,
    automatic reconciliation reads the product back on the following runs. After five attempts without a
    definite answer, the section reports that reconciliation stopped: check the product in
    WooCommerce, choose **Show Advanced**, check **I checked the product in WooCommerce** and choose **Cancel
    Publication Request**, then request again if needed. **Check Editorial Content** queues
    a read-only comparison at any time.
14. **Activate** once *Activate mapping* is ▶. Activation is refused while any blocking
    requirement remains: an open request, unverified identities, failed or pending tax
    readback, unverified visibility, or another active mapping already selling the pool.
    Review the advisory list, check **I reviewed and acknowledge the advisory items** and
    choose **Activate Mapping**.
15. Stock then synchronizes through the existing stock publication. *Storefront
    availability* is ✓ once the product is published, active and its stock verified.

**Identity strategy.** Unless an operator enters an override, the request uses:

| Identity | Default |
| --- | --- |
| SKU | `MP-<ITEM CODE>-<STRAIN CODE>-<mapping ID>`, upper case, letters/digits/hyphens, at most 64 characters |
| ERPNext Item code | Same as the SKU |
| Source key | `mushroomprocess:<site key>:ecommerce:<mapping ID>` (stored on the Woo product as `_rootedops_source_key`) |

Overrides are checked for uniqueness before anything is queued. The identities are
reserved on the draft when the request is queued and stay the same on every retry.

**When a request does not complete:**

| Panel shows | Meaning and action |
| --- | --- |
| Submitted / Queued | Automatic processing picks it up on its next run (about every minute). **Cancel Request** (Advanced Administration) withdraws it while it is still queued. |
| Processing now | Wait; the page updates itself. |
| Retry scheduled (attempt n of 5) | A response was lost or processing was interrupted. Automatic reconciliation searches by source key and SKU and never creates a second product. Do not resubmit. |
| Queued, but automatic processing is not running | Processing is disabled in this environment or unavailable. The request stays queued and runs when processing resumes; tell the administrator. The banner under the summary shows the same state. |
| Reconciliation stopped; review ERPNext and Woo | Five automatic attempts gave no definite answer. Search ERPNext and WooCommerce for the reserved SKU and source key. Then, with Advanced Administration shown, check the confirmation, enter a reason and choose **Cancel Request**, and either **Retry Failed Request** (it searches before creating) or abandon the draft. |
| Request failed | Read the error, correct the product information, then show Advanced Administration and **Retry Failed Request** (same identities) or abandon the draft. |

New products are created as simple products. To sell a variation, create it in WooCommerce
and use **Link existing products**.

**Link existing products** is a separate workflow for products that already exist in
ERPNext and WooCommerce. Enter the existing SKU, numeric Woo product (and variation) ID,
ERP Item code and, if known, the source key, then choose **Save Link + Request
Verification**. If the Woo product has no source key yet, check **Write the canonical
source key** so it may be added; without that confirmation the link fails
instead of changing the product. The values are saved locally at once but are *not verified*:
automatic processing reads the Woo product and ERP Item and confirms they match before the
panel reports them as verified. Editing linked identities later requires verification again.
Submitting **Save Link + Request Verification** with exactly the identities already
verified changes nothing and queues no request; the page reports that they are already
verified. Linked products have no declared visibility: save one in **Storefront
Visibility** before requesting publication. MushroomProcess never infers it from
WooCommerce.

#### Abandon a duplicate or mistaken draft

**Abandon Draft** (Advanced Administration) retires an unlinked draft without deleting it. It requires a reason of
at least ten characters and confirmation, and is refused for a draft with a WooCommerce
product, a created or open request, or any order history. The draft keeps its record and
audit history, is listed as *Abandoned (audit only)* and no longer counts as a draft that
covers its specification.

To clean up duplicate drafts:

1. Filter the mappings by **Draft** and search for the item. Compare the duplicates'
   specification, identities and activity.
2. Keep the draft with the most complete reviewed information. Select each other draft
   and confirm the readiness panel allows abandonment.
3. Enter a reason that names the kept mapping (for example, *Duplicate of mapping 87*),
   confirm, and choose **Abandon Draft**. Never delete mapping rows directly.

A *disabled* mapping can also be abandoned when it never reached ERPNext or WooCommerce
(see the next section) and has no pending shutdown.

#### Disable a mapping that never reached WooCommerce (097)

Disabling normally queues a remote shutdown: the mapping stays *Disable pending stock
confirmation* until the stock publication reads zero stock back from WooCommerce. A
mapping that never had a WooCommerce product can never be read back, so since migration
097 **Disable Sellability** completes it at once when MushroomProcess can prove it is
local only, and records that evidence in the mapping history.

The evidence, shown as *Local-only evidence* in the readiness panel, requires all of:

- the mapping is managed and has no WooCommerce product, variation or public URL;
- no creation, link, read-back or editorial request was ever claimed, completed, pending
  or uncertain;
- it was never active and has no synchronization evidence;
- it has no order history and no open orders, and no storefront visibility change was
  sent;
- no remote shutdown was ever claimed, completed or left uncertain.

If any check fails, disabling keeps the normal remote shutdown and the stock publication
stays fail closed.

**Clear a stale shutdown.** A mapping disabled before 097 may still show *Stale shutdown:
never reached WooCommerce*. The stock publication refuses to publish while any mapping
has a pending shutdown, so this blocks stock publication (and checks that depend on it).
Correct it only through the page, never by editing mapping rows or flags:

1. Select the mapping and read the readiness panel. Confirm the stage is *Stale shutdown:
   never reached WooCommerce* and every local-only evidence item is ✓. Compare the
   mapping with ERPNext and WooCommerce: no Item or product should exist for its title,
   SKU or source key.
2. Show Advanced Administration. Enter a reason of at least ten characters (for example, *Never-linked draft; stale
   shutdown from disable before 097*), check **I confirm this mapping never reached
   ERPNext or WooCommerce** and choose **Clear Stale Shutdown**.
3. MushroomProcess re-checks the evidence in the same transaction, cancels the
   never-claimed shutdown request, clears the pending flag and records the reason,
   operator, evidence and cancelled request in the mapping history. It refuses if
   anything changed, if the shutdown was ever claimed, or if any evidence fails.
4. Optionally abandon the mapping (above) if it is a duplicate.
5. Ask the RootedOps operator to rerun the stock publication preview. It no longer
   reports the mapping.

A mapping that may exist remotely cannot be cleared this way: run the stock publication
so it confirms zero stock, or investigate the remote product.

#### Storefront visibility and direct purchase links (`094_catalog_visibility.sql`)

Each WooCommerce mapping can declare its intended catalog visibility. It is separate
from the mapping lifecycle, stock and the reviewed active cohort. Changing it never
changes the mapping revision, stock, holds or which listings orders can claim.

| Visibility | Storefront effect |
| --- | --- |
| Visible | Shown in the shop and in search |
| Catalog only | Shown in the shop, not in search |
| Search only | Shown in search, not in the shop |
| Hidden | Not shown in the shop or search; purchasable through a direct link |

A hidden product is still an ordinary published Woo product. Checkout, order
admission, reservation, ERP accounting and fulfillment work exactly as for a
visible product. Woo stores visibility on the parent product, so every variation
of one parent shares it. The editor lists the affected mappings and requires
confirmation.

To create a hidden product sold only through a direct link:

1. Create and preview the draft mapping for the exact inventory specification.
2. [Create new draft products](#publish-and-activate-a-product) with **Storefront Visibility
   (declared)** set to *Hidden*, which declares the intent; or link the reviewed
   existing ones, then in **Storefront Visibility** choose **Hidden: direct link
   only**, enter a reason, confirm the review and choose **Save Visibility**.
3. Complete the content review and **Request Publication**. Publication sets the
   declared visibility with the status and reads both back. To change visibility
   later, save the new intent and choose **Apply to Woo**; automatic processing writes
   only the catalog visibility, usually within a minute, and records Woo's readback
   (*verified on Woo*). A lost response is retried by readback up to five times. If it
   still has no definite answer, check the product in WooCommerce, check **I checked the
   catalog visibility in WooCommerce**, enter a reason and choose **Cancel Visibility
   Change**. A change that is still queued can be cancelled the same way without the
   check.
4. Activate the mapping as usual. Activation is refused while a declared
   visibility is unverified, pending, failed or different on Woo.
5. After the next stock publication, choose **Copy Purchase Link**. The link uses
   the configured storefront origin and the verified Woo ID:
   `https://<storefront>/?add-to-cart=<id>&quantity=1`.

No link is produced for a draft, disabled or unpublished listing, an unverified or
failed readback, a variable parent product, or a variation with an unspecified
("Any") attribute. The reason is shown instead. A zero-stock or paused listing
produces a link with a warning, because checkout refuses it until stock publishes.

Stock and editorial publication never change visibility. When a Woo readback
reports a visibility other than the saved intent, the status shows **WOO DIFFERS**
and the activity view records the change once. Correct it with **Apply to Woo**
or save the new intent; nothing is changed back automatically. A mapping without a
declared visibility is an advisory item at activation; publication requires one.

The panel distinguishes the saved intent, Woo's observed value, a pending change, drift
and a failed readback. Visibility is a storefront listing setting, not access control:
anyone with the direct link can buy a hidden product.

### Publication and order handoff

Apply `074_inventory_commerce_mapping.sql` and `077_preserve_disabled_order_holds.sql` in the coordinated sequence in [Upgrading](../UPGRADING.md#commerce-migration-order). A mismatch with the recorded 059 ingestion definition stops migration 077 for review. Provision and verify the restricted 074 roles separately. Before enabling any writer, verify the 24 identities, remote quantities and current reservations. Do not grant direct table writes to catalog roles.

Stock and editorial publishers hold transaction advisory lock 520075 on a dedicated session through readback. Lifecycle changes take 520075 then 520074 then inventory lock 520052. Admission takes shared 520074 before inventory. Stock receipts require the observed mapping_revision per result and a newer stock revision. A disabled target needs verified zero stock to drain. Keep existing holds until cancellation or handoff. An unchanged order may progress after disablement. New sales cannot claim the disabled listing. Pause writers on uncertainty and reconcile receipts before retry. Preserve both migrations and all ledger history during application rollback.

### Reviewed carrier scope invocation (078)

After installing migration 078, grant the dedicated scope login access with
`schema/pgsql/operations/078_shipping_carrier_scope_grants.sql`. Keep it distinct
from worker, shipment operator and printer logins. Configure its private libpq
service and set `MP_REVIEWED_DATABASE` to the verified target name. This identity
can evaluate readiness, arm one prepared and confirmed Woo shipment for at
most 24 hours, and drain that same box. It cannot approve the quote or call the
carrier worker.

```sh
bash scripts/shipping_carrier_scope.sh status
bash scripts/shipping_carrier_scope.sh arm "$REVIEWED_BOX" "$REVIEWED_WOO_ORDER" "$EXPIRY_WITH_TIMEZONE" "$APPROVAL_REFERENCE"
bash scripts/shipping_carrier_scope.sh drain "$REVIEWED_BOX" "$DRAIN_REASON"
```

Host worker activation remains a separately approved step. Wait for a fresh
heartbeat, request a quote, and explicitly approve its exact scope and amount
through Shipment Preparation. Drain the database scope before stopping intake
to the service. Drain prevents new claims and clears unclaimed approvals and
quotes. In-flight purchases keep their receipt and recovery identity. Verify
carrier reconciliation before any new scope when the drain reports an unresolved
carrier effect. Review the restored carrier configuration and keep the timer
disabled on restore targets. Migration 078 preserves any pre-existing legacy
scope so its owner can drain it explicitly.

#### Commercial Compliance

The mapping editor shows the last verified ERP Item tax review and Woo tax
status. **Review in ERPNext** opens the linked Item in the operator's own
ERPNext session. In the Item's **Commerce** menu, select **Tax Classification**.
Only ERP accounting reviewers can record an effective-dated review. Item
classification is shared between channels and is not a stock setting.
Refresh to view a new readback after the catalog synchronization runs.

Apply `080_catalog_tax_readiness.sql` after 079, then `081_catalog_tax_commit.sql` and `082_catalog_activation_upsert.sql`.
Reapply `074_catalog_provision.sql` and verify
`074_catalog_verify_roles.sql` before importing the canonical application.
This migration adds derived readiness to the existing roles and does not
change the sellability of existing mappings. Leave the site's
`tax_policy_digest` empty until checkout, Woo, admission and ERP policy
readbacks match the same approved revision. Once separately enabled, new
activation and re-enablement require verified tax readiness. Pausing and
disabling preserve review history and keep existing fulfillment controls.

The restricted worker submits an exact cohort, previous digest, matching
participant observations and per-mapping evidence together. A concurrent
mapping edit or missing active result rolls back the transaction. Only the
worker can submit observations. The database trusts that caller to obtain
them independently. A NULL digest prevents automated enrollment. Restore
the commit history with the readbacks and keep publishers fenced until
the active revisions are compared. A pending or failed synchronization
requires verification before activating a new mapping.

The Geographic Eligibility section is separate from tax. Until coordinated
channel and dispatch enforcement is reviewed and enabled, the mapping page
does not infer that a destination is eligible.
