# v1.3.0 — Production and Commerce

MushroomProcess 1.3.0 connects physical production inventory with a clearer WooCommerce fulfillment workflow while preserving the cultivation, recipe, reporting and labeling capabilities of the existing application.

## Highlights

- Select Woo orders and purchased items, search matching inventory, or scan a Product or sellable whole Lot for assignment. Partial assignments retain the order and remaining quantities for continued work.
- Record physical assignment and reservation conversion atomically, retaining unit identity, production lineage and retry receipts without deducting reserved stock twice.
- Use provider-neutral order admission and shared inventory safeguards, with explicit handling of duplicate deliveries, conflicting updates and publication ownership.
- Improve fulfillment search and future Product identifier allocation, preserve existing IDs and QR labels, and correct Products navigation registrations and environment-aware WordPress order links.

## Upgrade and compatibility

Review the installed database and application state before applying only missing, reviewed changes. Preserve existing Appsmith and workflow identities, private credentials, stock-publication baselines and historical receipts. Do not rerun baseline data loaders or an already-installed assignment migration. Existing source or version labels alone do not require redeployment.

The coordinated 2026.12 compatibility baseline pairs MushroomProcess **1.3.0** with RootedOps **1.6.0**, SignatureGate **1.3.0** and SignatureGate-Appsmith **1.3.0**.

## Boundaries

Assignment changes MP inventory to Shipped; it does not establish carrier handoff, complete customer delivery, purchase postage or post accounting. Cash receipts and verified financial references remain separate operations. Full payment, refund, return, settlement and carrier workflows require separately configured and accepted integrations. This release does not include unfinished shipping, forecasting or later extraction development.
