# Orders and fulfillment

MushroomProcess owns physical inventory, lineage and operational availability. ERPNext owns reviewed commercial content and accounting documents; storefronts capture orders and customer-facing delivery information. RootedOps owns the shared authenticated intake/accounting adapters. Use its [commerce guide](https://github.com/RayzorDuff/RootedOps/blob/main/docs/operations/commerce.md) for that side of the integration.

## Assign inventory to a Woo order

1. On **Fulfillment**, choose **Load Woo orders** and select the intended order. Review customer, date and purchased items. The current list shows at most the newest 100 orders and warns when truncated.
2. Select a purchased item and review required, assigned and remaining quantities. An intake/payment/accounting review warning blocks assignment; it is not a request to recreate or manually mark the order paid.
3. Select the actual delivery method: shipping, pickup or local delivery. Use **Search matching stock**, select the correct eligible unit and **Assign selected product**, or **Scan QR and assign** for a Product/sellable whole Lot.
4. Review the assignment result and refreshed progress. Partial assignment leaves remaining units open. The order and purchased line are retained for repeated scans where still applicable.
5. Use **Open order in WordPress** for the external order/shipping work. Check physical handoff and customer-facing completion through the separately reviewed workflow.

Assignment revalidates the order, line, pool/specification and current unit availability. It moves that unit to MP's Shipped location and converts its reservation in the same transaction, recording unit/operator/time and a stable receipt. Retrying the same unit/order/line/method returns the existing assignment; changing identity fails. Do not assign an additional unit after an uncertain response before inspecting the receipt.

**Shipped in MP is the inventory boundary here, not proof of carrier handoff or delivery.** Assignment leaves `handoff_at` unset, enqueues no Woo/ERP delivery, posts no payment/accounting and buys no postage. The old dispatch API's label/tracking checks remain for existing callers; they are not a new action on this page. Do not bypass Woo completion-proof guards merely to make an order appear complete.

Cash receipt, Clover matching and detailed legacy shipment forms are absent from the current canonical Fulfillment page. Cash orders need their independently reviewed receipt/accounting flow before inventory assignment becomes eligible. Unlike-product substitutions, destructive unassignment and automatic returns are not supported by this interface.

## Maintain catalogs and availability

Maintain reviewed ERP Item/SKU and MP ecommerce mappings before enabling publication. A MushroomProcess Item alone cannot identify every sellable strain/packaging variant. The ecommerce administration navigation destination is disabled; use reviewed administration and native ERP forms, not a promised mapping wizard.

Shared inventory uses reviewed specification pools and a selected owner. Keep gross physical counts, ledger reservations, legacy holds and published provider stock distinct. The current Ecwid compatibility path uses initialized finite-stock readback and durable delta receipts. Do not reset its baseline after sales, resend uncertain deltas or enable an old absolute-stock writer beside it. Unknown provider outcome requires reconciliation against its existing receipt. Switching a pool owner is a guarded reviewed operation, not an operator stock adjustment.

Woo order snapshots and payment/accounting evidence arrive through trusted adapters. A Woo completed flag does not create inventory movement; a refund does not restock a Product. Partial refunds, changed commercial lines, ambiguous mapping and identity drift require review. Keep outstanding holds and assignments while diagnosing a failed worker.

## Legacy and financial boundaries

Legacy Ecwid allocation and explicit dispatch functions remain for established callers. Allocation does not itself move a unit; dispatch uses its stable movement reference and audited transaction. These semantics differ from current Woo assignment. Do not revive the old auto-ship-on-Assign API from archived instructions.

Cash receipts are explicit full-amount evidence, separate from packing, dispatch and Clover capture. A trusted accounting worker acknowledges committed ERP references; a bank deposit is later cash transfer/reconciliation, not another sale. Split tender, refunds, fees, settlement, carrier authorization and unattended complete end-to-end operation are not established merely by these contracts. Configure roles, credentials, workers and provider acceptance separately. Never test with completed real orders or historical stock movements.

Implementation and retry/locking invariants are in [commerce specifications](../engineering/specifications/commerce.md); upgrades follow [Upgrading](../UPGRADING.md).
