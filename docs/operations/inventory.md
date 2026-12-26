# Inventory, packaging and reconciliation

A Lot records work in process; a Product records a physical tray/package or other output. Stable `LOT-*` and `PROD-*` identifiers are not storefront SKUs. Do not rename existing identifiers or regenerate UUIDs to repair a mapping or print issue.

## Find and move inventory

Use **Lots** and **Products** filters for category, strain, location and active state, then refresh. A stable QR deep link selects the identified record even when normal filters would hide it; it does not automatically run a mutation. Products and Lots remain distinct selections.

Check physical location before a transition. Terminal locations and tray state affect eligibility. Expiration and active/terminal classification are separate: a Product can be recorded active while past its use-by date until an operational action retires or moves it. Do not interpret a reporting filter as an inventory correction.

## Package and process output

Use **Package Lots** on Lots for eligible lot-to-product packaging. Review selected source Lots, output count/size and storage destination before confirming. Actual source/output relationships and component history must survive packaging; moving a number between spreadsheet columns is not an equivalent operation.

For dried material, select eligible tray Products on **Products** and use **Package Freeze Dried**, with the intended package Item, size and location. Review measured weights and created Product identifiers after saving. Multi-source/tray relationships are retained by the operation; avoid manual edits that sever origin links. Tray retirement/spoilage/composting uses **Retire / Spoil / Compost Tray** with a reason.

Production labels are queued by the database as part of the appropriate action. Do not add a second print job from a UI workaround. Check [Print Queue](printing.md) before reprinting.

## Reconcile a location

1. Open **Inventory - Reconcile**, select the actual physical location and choose **Start Reconciliation**. The session snapshots expected Products and Lots and loads any configured expected lot lifecycle state for that location.
2. Scan a supported Product/Lot QR or enter its canonical identifier using **Add Entered Product / Lot** (or select expected rows and use **Mark Selected Found**). Inspect the resolved unit; unresolved identifiers remain for review.
3. If an identified **Lot** has a persisted lifecycle state that differs from the location's active expected state (initially `Dark Room → Colonizing`, `Fruiting Chamber → Fruiting`, `Fridge → Fridge`), MushroomProcess immediately presents the **Lifecycle State Discrepancy** dialog showing the Lot ID, location, current recorded state, and proposed state:
   - Choose **Confirm State Change** to update the lot's persisted lifecycle state immediately through the shared audited correction operation (`mp_lot_correct_lifecycle_state`), refresh the displayed state in the active session, and continue reconciling without losing progress or duplicating reconciliation counts. Physical location movement still waits for **Finalize Reconciliation**.
   - Choose **Leave Unchanged** to defer the discrepancy without modifying the lot. The lot remains flagged in the **State Check** column, counted as an unresolved discrepancy in the session summary, and listed in the pre-finalization and completion summaries.
   - Correctly classified lots, Products, unmapped locations, and disabled location rules reconcile normally with no extra prompt. Terminal lots remain blocked and incompatible lot types/stages are flagged for manual review rather than silently mutated.
4. Use **Mark Selected Found** and **Remove Selected** to correct the session's found list. Scan duplicate suppression is not evidence of a second physical unit.
5. Inspect unexpected units, any unresolved state discrepancies, and any proposed movement. **Allow correction of Products currently recorded as Shipped** is a deliberate correction option; it does not authorize reversing a real fulfilled sale or accounting record.
6. Choose **Review & Finalize**. Inspect every Product/Lot that will move to Missing or Lost and any unresolved lot lifecycle state discrepancies, confirm the explicit review checkbox and then **Finalize Reconciliation**.

Until finalization, the session's scan list is a proposed comparison, not committed location movement (confirmed lifecycle state corrections commit atomically when confirmed and record the actual biological transition time as unknown rather than fabricating milestone dates). Product and Lot location reconciliation are submitted together in one PostgreSQL statement so either scope failing rolls back the whole finalization. Concurrent changes after the snapshot can require a new reviewed session; do not force stale expected locations. Clear/reset abandons session state, not a committed transaction or already-confirmed state correction.

## Corrections and traceability

Prefer a supported action that records the reason and event. Returns from commerce and destructive unassignment are not generic reconciliation shortcuts. An unlike-item order substitution needs separate audited mapping/accounting review. Product reuse for cultivation is constrained to eligible categories and creates a new linked Lot; see [cultivation](cultivation.md#inoculate-and-propagate).

When numbers differ, separate gross physical units, reserved/allocated units, provider-published availability and shipped/consumed inventory. They answer different questions. Ask an administrator to inspect [commerce contracts](../engineering/specifications/commerce.md) rather than overwriting storefront quantity or resetting a publication baseline.
