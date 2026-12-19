# Using MushroomProcess

MushroomProcess records production as **Lots** and physical output as **Products**. A Lot may become several Products; a Product eligible for further cultivation can return through a new Lot with its original relationship preserved. Do not recreate records merely to change their current state.

Sign in through your assigned Appsmith account. The custom navigation groups stable page destinations under Lots, Products, Sterilizer, Lab, Harvest, Inventory, Reporting and Administration. Some navigation groups are menus; a group with one enabled destination is a direct button. Disabled future destinations are not available features.

## Find your task

| Task | Interface | Instructions |
| --- | --- | --- |
| Prepare and complete a sterilization or pasteurization run | Heat Treatment – In / Out (navigation: Sterilizer In / Out) | [Cultivation](operations/cultivation.md#prepare-and-complete-runs) |
| Correct a reviewed historical treatment status | Heat Treatment – Out | [Cultivation](operations/cultivation.md#correct-historical-treatment-status) |
| Receive purchased syringes or pour agar | Lab - Receive / Lab - Agar | [Cultivation](operations/cultivation.md#receive-and-prepare-cultures) |
| Inoculate, draw syringes or spawn to bulk | Dedicated Lab pages | [Cultivation](operations/cultivation.md#inoculate-and-propagate) |
| Inspect or transition material | Lots | [Cultivation](operations/cultivation.md#manage-lots) |
| Harvest into trays | Harvest | [Cultivation](operations/cultivation.md#harvest-and-process) |
| Package or inspect finished inventory | Lots / Products | [Inventory](operations/inventory.md#package-and-process-output) |
| Verify physical storage | Inventory - Reconcile | [Inventory](operations/inventory.md#reconcile-a-location) |
| Assign stock to a Woo order | Fulfillment | [Commerce](operations/commerce.md#assign-inventory-to-a-woo-order) |
| Maintain recipes or view production reports | Recipes - Manage / Reporting | [Administration](operations/administration.md) |
| Inspect or retry labels | Print Queue | [Printing](operations/printing.md) |

## Work with selections and confirmations

Refresh lists after another operator changes inventory. Check the selected identifiers, quantities, strain, location, dates and output plan before confirming. Buttons depend on valid selection and current eligibility; a disabled action is not permission to bypass its checks through direct table edits. A stale selection can fail safely when the database revalidates it.

A successful save can create linked records, consume material and queue labels in one operation. If a response times out, inspect resulting records and events before repeating a production action. Commerce assignment has a stable retry receipt, but not every cultivation action is a universal idempotent command. Never create duplicate lots or packages merely because a notification was missed.

Inventory state, physical movement, label printing, payment/accounting and carrier delivery are separate facts. In particular, Woo assignment uses MP's Shipped inventory location while carrier handoff remains pending. Read the action-specific chapter before interpreting a status as completion.

## Interpret reports and history

Use Reporting to inspect recorded facts; it does not repair inventory. Missing dates and relationships can remain unknown, and an expiration classification is distinct from active/terminal state. Use the operational page responsible for a correction and retain its audit trail.

Personnel notes are sensitive. A visibility value on a review entry describes its intended use; it is not proof that database or application permissions enforce that audience. Administrators must configure access separately.
