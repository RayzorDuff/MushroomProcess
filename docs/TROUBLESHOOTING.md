# Troubleshooting

Start with the failed operation and the exact selected identifiers. Keep private logs and credential-bearing configuration out of issue reports. Do not retry uncertain inventory mutations until their committed effects are known.

| Symptom | Check |
| --- | --- |
| Empty new installation | An empty schema has no production catalog. Configure active Items, Recipes, Strains and Locations; do not load historical CSVs as defaults. |
| Missing rows or disabled cultivation action | Selection count, category/status, regulation filter, location, positive amount and source eligibility. Refresh after concurrent changes. |
| A packaged cultivation input is absent | Enable Show Eligible Products; expired but structurally eligible Products additionally require Show Expired Products. Ordered/consumed/unavailable units remain excluded. |
| Migration fails | Stop at the first error; check full filename, prerequisites, installed definition and whether this is truly an empty install. Never bypass signature guards. |
| Woo purchased items appear but assignment is blocked | Review intake reasons: payment/accounting confirmation, identity, SKU, line quantity, currency, totals, refunds or status. Reloading is not ledger reconciliation. |
| Woo order cannot open | Check selected ID, authenticated open-order route, returned WordPress admin origin and current environment guard. Do not allow arbitrary URLs. |
| Direct Woo SQL is denied | Confirm Appsmith database/current_user and both function and underlying invoker privileges with the DBA. No superuser workaround. |
| Older Woo order is missing | Current list reads the newest 100 and warns when truncated. Inspect older orders in WordPress; do not create a replacement order. |
| Assignment saved but refresh failed | Inspect its stable receipt and selected order; use the same unit/order identity on retry. Do not assign an extra unit to compensate. |
| Slow fulfillment | Inspect selected-order queries, eligibility search and installed performance definitions. Do not strip validation or raise timeouts as a substitute for diagnosis. |
| Reporting disagrees with an old audit count | Check date basis, applied cohort filters, active/terminal versus expiration scope, current mutable locations and provenance flags. Historical counts are not live assertions. |
| Missing printed output | Inspect Print Queue error, backend read/write tables, routing and OS queue. Spool acceptance is not physical completion. |
| Blank recipe editors | Select an actual row and inspect parameter-dependent queries; do not substitute the string NULL for a missing numeric identifier. |

## Current usability limits

There is no one-command independent installer, complete generic Item/Location catalog bootstrap or validated minimum Appsmith/n8n version matrix. Initial catalog setup and least-privilege grants require administration. New organization/store domains need reviewed source adaptation for the current Woo site key/origin guard; changing URLs alone is insufficient.

The export includes cultivation, inventory, recipe and reporting pages, but disabled navigation entries such as vendor-purchase receiving, ecommerce administration and QR Scan Analytics are not shipped operator interfaces. Extraction starts a batch; later extraction finishing is not implemented by this baseline. Personnel entry visibility metadata is not an access-control system.

Woo inventory assignment is not physical handoff, carrier tracking, payment proof or accounting. Full refund/return/settlement and carrier workflows remain separately scoped. Browser/camera/provider and printer acceptance must be performed on an authorized isolated installation; source contracts and CI do not establish those outcomes.
