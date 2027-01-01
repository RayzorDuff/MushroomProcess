# Commerce and fulfillment contracts

## Identity, admission and trusted roles

Provider/site/external order and source line identities are scoped durable keys. RootedOps authenticates Woo raw-body signatures and normalizes authoritative snapshots; only a trusted worker calls `mp_commerce_ingest(jsonb)` with bound parameters. No caller may fabricate a newer revision to overcome a conflict. Duplicate/stale deliveries are durable; divergent same-revision snapshots, changed commercial lines/totals/currency and established payment-identity drift require authoritative review.

Admission serializes under the shared transaction advisory lock. Reservations conservatively cover the shared Item/Strain/specification pool, not arbitrary individually picked packages. Pending/active order states reserve under the installed rules; cancellation/failure/full refund releases unfulfilled holds, while partial refunds and uncertain changes require review. A storefront completed state never moves inventory; refunds never generate return stock.

Payment verification is a distinct role from order receipt and operational fulfillment. Verified capture, unrefunded state and reviewed ERP document links establish confirmation where required. Names/status alone do not prove accounting. Separate cash receipt UUIDs record explicit full tender and immutable commercial snapshots, with accounting acknowledgment only after ERP commits. Packing is not receipt; cash is not Clover capture; bank deposits are not another sale. Invoker helpers revoke PUBLIC execution; install reviewed minimal rights for actual roles rather than public endpoints or guessed grants.

Card processors (118): Clover is always accepted. Any other processor needs a reviewed row in `mp_commerce_capture_accounts` with its environment and merchant account; one account per processor can be enabled. `mp_commerce_capture_processors()` returns the accepted names, and RootedOps reads it before it admits such an order. `mp_commerce_match_payment` applies the same checks to every processor, and for a processor other than Clover the evidence must also name a listed account. A disabled account takes no new orders but still matches payments of orders already admitted.

An admitted order keeps its tender. A snapshot that changes `payment_processor` from cash or from a card processor is refused with nothing changed, whatever the order status; only an order without a tender (`manual_unpaid`) may still take one. Cash and a card payment cannot both be recorded for one order. These rules are triggers on the order, match and receipt tables, so they cover every writer.

## Shared stock and publication

ERPNext owns commercial Item/price/content. MP owns unit eligibility, packages and lineage. Human-reviewed `erp_item_code` and SKU/variant mappings are required; one MP Item is insufficient to infer every commercial variant. Storefront stock must not be copied back into physical inventory.

Migration 058 centralizes inventory specifications, eligible units, pool ownership, reservations/legacy holds and Ecwid finite-stock publication. Initialization requires reviewed current-provider readback. Delta planning/resolution uses a durable token, pending basis and outcome; an uncertain provider response cannot be blindly resent or reset after a sale. The delta basis avoids double-subtracting Ecwid's own checkout decrement. One reviewed owner per pool prevents competing public definitions from publishing the same stock independently.

059 extends shared-pool eligibility/admission and guarded Woo owner selection/restoration. Do not run old absolute publication beside the reviewed delta writer or switch ownership by arbitrary mapping edits. Preserve pending receipts, holds and preexisting legacy links during cutover or rollback.

## Movement, acknowledgments and partial operations

The early string-only fulfillment reference is superseded by explicit physical Product acknowledgments. Product/location mutation and acknowledgment must share one transaction; the helper validates actual location, Item/Strain and reuse, decrements only acknowledged holds and preserves committed history through cancellation/refund. Later Product and whole-Lot packing/dispatch contracts retain stable package/movement references, partial quantities and guarded downstream delivery identities. Do not generalize a Product-unit acknowledgment into unsupported fractional/bulk stock movement.

Legacy allocation 060 rechecks eligibility under the shared lock and a unit lock; allocation does not move stock. Explicit dispatch moves inventory, records Events/receipt and retains reference identity on retry. 063 changes search/progress performance with guarded definitions and function-local JIT settings; it does not authorize weaker eligibility or timeout-based success.

Current Woo assignment 064 is a different user contract. `mp_commerce_assignment_search(jsonb)` reads confirmed, active, unrefunded remaining lines and eligible units. `mp_commerce_assign_inventory(jsonb)` revalidates and atomically picks/moves the Product or whole Lot to Shipped, converts the reservation and records unique unit/order/line/method identity. Repeated matching identity returns its receipt; mismatches fail. Assignment creates neither handoff timestamp nor Woo/ERP delivery queue entries or payments. Existing dispatch route label/tracking gates remain for legacy callers.

The canonical page uses prepared direct SQL for search/assignment and authenticated n8n for Woo list/open-order. Live Woo metadata is reconciled against MP identities, quantities and totals; changed/unprocessed orders remain visible for review without assignment. The list is bounded to 100. Unlike substitutions, destructive undo, returns, end-to-end settlement and carrier operations are not inferred from assignment completion.

## Compatibility and deployment

Preserve provider-neutral aliases alongside legacy Ecwid/Clover fields where installed; non-Clover processor rows must not be projected into Clover history. Exact source migration order and existing function definitions matter, especially the two `051` files and non-idempotent 064. Review grants under `ops/` and `operations/`; source installation does not activate gateways, pollers or posting workers. Production promotion remains separately authorized.

Tests include rollback-protected commerce SQL 052–064, admission/fulfillment/Product-ID concurrency, n8n request guards and scoped Appsmith regressions. They establish synthetic contract behavior, not production merchant, refund, settlement, camera or carrier acceptance. Complete historical walkthroughs remain byte-preserved in the [archive lookup](../archive/README.md).

## Shipment preparation contracts

Migration 066 adds physical boxes linked to existing 064 assignments; migration 065 is independent. Preparation, approval, postage, printing, handover and delivery do not create another inventory movement. Unit membership is exclusive; existing reservation/lineage identities remain authoritative. Actual handover queues per-assignment Woo/ERP receipts, not another stock decrement. The legacy fulfilled flag describes assignment, not delivery. The Woo compatibility bridge supports per-movement quantities and tracking; replacement requires installed-version acceptance. Server-side Woo order metadata supplies address, checkout service and customer shipping charge. Existing site keys must not be changed merely to rename domains.

Purchase claims commit before HTTP; purchasing/uncertain cannot be reclaimed for another purchase. Approved amount mismatch blocks printing. Persisted label bytes, digest and purchase identity are immutable; reprint creates an attempt, not postage. Operator, worker and daemon roles are separate; deny PUBLIC callback execution. Cost events and confirmed refunds are independent of customer revenue and inventory; ERP mapping/acknowledgment is a separate contract. See [shipment operations](../../operations/commerce.md#shipment-preparation-and-handover). Implementation: migration 066, `appsmith/shipping_ops.js`, `scripts/render_shipping_appsmith.py`, shipping workflows and daemon. Lifecycle, concurrency and renderer tests cover synthetic behavior; browser, physical printer and carrier acceptance remain separate.

Manual postage (102): the `mp_shipping_guard_manual_carrier` trigger accepts only USPS, UPS and FEDEX with the tracking formats that RootedOps notifications and the WooCommerce plugin accept; keep the three definitions equal. `mp_shipping_correct_manual(jsonb)` changes carrier, tracking and service of a `manual` box under the shared lock, requires the previously displayed values and a reason, writes a `correct_manual` audit row with both versions, and requeues only the `woo` shipment delivery. It never touches cost events, stock or the ERP delivery, and refuses boxes with carrier tracking events. Notification identity includes the tracking number, so a new number has its own receipts and order completion uses the receipts of the current number.

Order completion (103): `mp_commerce_completion_evidence(site, order)` returns `ready` or the first unmet reason for an order without payment. It requires an active $0.00 USD order with zero tax and shipping and no refund, dispute, processor identity, Payment Entry or payment match; an ERPNext receipt equal to the current commercial digest, Sales Order, Sales Invoice and site with a reviewed treatment; a confirmed reservation; every ordered unit in a delivered or collected box; and an `erp` and `woo` acknowledgment without error for every movement. `mp_commerce_record_completion(jsonb)` keeps one current state and an append-only audit. `authorized` repeats the evidence check in the same transaction, `completed` requires the authorized evidence digest, and a completed record is final. Only the RootedOps notifications login may check and record (`schema/pgsql/ops/commerce_completion_grants.sql`); shipping operators only read `mp_commerce_completion_status`. WooCommerce completion itself belongs to RootedOps.

## USPS adapter and purchase recovery

The server-side adapter implements OAuth, address validation, three domestic service quotes, approved purchase, multipart PDF receipt extraction, original-label retrieval, cancellation and tracking. Production origins are blocked. Quote requests do not call Payments or Labels. USPS create-label is not idempotent even with the original UUID: after an uncertain outcome, retrieve the original label only. Migration 067 separates refund dispute identity from purchase identity and provides restricted worker inspection and receipt replay. Persisted bytes are reused for printing. A pending refund request is not confirmed returned funds. Grouped pickup and automatic tracking polling remain outside this increment.

### Tests and provider references

```sh
python3 -m unittest discover -s integrations/shipping/tests -v
```

Synthetic endpoint tests cover all three requested domestic services, OAuth and
Payments separation, exact approved request/UUID, multipart label extraction,
purchase timeout without repeat, retrieval-only recovery, cancellation and tracking.
No TEM calls with real credentials have been made. API compatibility, account
permissions and funding remain acceptance gates; mocked success is not proof of
USPS authorization. Native PostgreSQL lifecycle/concurrency and restored-data
tests are separate from carrier mocks. The Appsmith runtime import, actual printer
barcode and fresh-host restore/operator workflow still need isolated acceptance.

Official specifications consulted November 29, 2026:

- [Getting started and TEM](https://developers.usps.com/getting-started)
- [Domestic Labels v3: multipart response, purchase/reprint/cancel and UUID behavior](https://developers.usps.com/domesticlabelsv3)
- [Domestic Prices v3](https://developers.usps.com/domesticpricesv3)
- [Payments v3: PAYER/LABEL_OWNER, enrollment and authorization tokens](https://developers.usps.com/paymentsv3)
- [USPS official request/response examples](https://github.com/USPS/api-examples)
- [Tracking v3](https://developers.usps.com/trackingv3)

Tracking v3 is now documented as legacy with retirement July 31, 2027. Verify
v3r2 enrollment/response acceptance before enabling automatic tracking polling;
do not infer delivery by parsing a free-text summary.

## Product families and culture syringes (migrations 115, 116)

Operator contract `mp_product_family(jsonb)`: `list`, `save`, `approve`, `retire`, `add_variation`,
`retire_variation`. A family is presentation: it never owns stock, price or an ERPNext sales Item, and only enrolled
combinations exist. Each variation is one `ecommerce` mapping.

`mp_lc_admin(jsonb)` saves or disables a specification; `mp_lc_queue(jsonb)` and `mp_lc_fulfillment(jsonb)` serve
order preparation (`prepare` is idempotent by request identity; also `reconcile` and `record_loss`). Availability is
eligible finished units plus, per eligible flask, `floor((remaining - dead - reserve) / (syringe + loss))`, minus
reservations. Holds are allocated to specific flasks in the intake transaction, draws cannot take held volume, and
packaging creates real Products. These contracts add no writer, stock authority or fulfillment path outside
MushroomProcess. The design decision is recorded in RootedOps `docs/engineering/decisions/variable-product-families.md`.
