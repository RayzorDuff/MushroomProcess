# n8n workflow source

PostgreSQL-backed workflows connect external providers and asynchronous operations. Internal cultivation and current Woo search/assignment call PostgreSQL directly from Appsmith. Airtable definitions remain historical compatibility, not a second active production path.

Use [application maintenance](../docs/operations/application-maintenance.md) for identity-preserving imports and [Configuration](../docs/CONFIGURATION.md) for credential/URL boundaries. Preserve existing IDs/routes/activation, keep new imports inactive and never enable competing schedules or webhook owners. Credentials remain private. A checked-in active flag is not deployment permission.

## PostgreSQL and current integration definitions

- [MushroomProcess - Cash Receipts - PGSQL](workflows/MushroomProcess%20-%20Cash%20Receipts%20-%20PGSQL.json)
- [MushroomProcess - Clover Payment Reconciliation Poller - PGSQL](workflows/MushroomProcess%20-%20Clover%20Payment%20Reconciliation%20Poller%20-%20PGSQL.json)
- [MushroomProcess - Commercial Catalog Snapshot - PGSQL](workflows/MushroomProcess%20-%20Commercial%20Catalog%20Snapshot%20-%20PGSQL.json)
- [MushroomProcess - Commercial Inventory Sync - PGSQL](workflows/MushroomProcess%20-%20Commercial%20Inventory%20Sync%20-%20PGSQL.json)
- [MushroomProcess - Daily Reconciliation Report Email + PDF - PGSQL](workflows/MushroomProcess%20-%20Daily%20Reconciliation%20Report%20Email%20%2B%20PDF%20-%20PGSQL.json)
- [MushroomProcess - Ecwid Catalog Sync - PGSQL](workflows/MushroomProcess%20-%20Ecwid%20Catalog%20Sync%20-%20PGSQL.json)
- [MushroomProcess - Ecwid Order Updated - PGSQL](workflows/MushroomProcess%20-%20Ecwid%20Order%20Updated%20-%20PGSQL.json)
- [MushroomProcess - Fulfillment API - PGSQL](workflows/MushroomProcess%20-%20Fulfillment%20API%20-%20PGSQL.json)
- [MushroomProcess - Packing Slips - PGSQL](workflows/MushroomProcess%20-%20Packing%20Slips%20-%20PGSQL.json) (inactive until set up; see [Packing slips](../docs/operations/commerce.md#packing-slips))
- [MushroomProcess - QR Resolver - PGSQL](workflows/MushroomProcess%20-%20QR%20Resolver%20-%20PGSQL.json)
- [MushroomProcess - Woo Pack and Dispatch - PGSQL](workflows/MushroomProcess%20-%20Woo%20Pack%20and%20Dispatch%20-%20PGSQL.json)

Current Woo source keeps list, pick, tracking, dispatch, open-order and unpick routes. The canonical UI only uses the relevant external list/open-order actions; do not recreate removed SQL-only search/assign webhook branches. Commercial Catalog Snapshot, Commercial Inventory Sync, Cash Receipts and Clover pollers each require separately reviewed prerequisites/activation. RootedOps owns authenticated Woo intake and ERP accounting adapters; its [canonical commerce guide](https://github.com/RayzorDuff/RootedOps/blob/main/docs/operations/commerce.md) replaces duplicated host procedures. The [original sync procedure](https://github.com/RayzorDuff/RootedOps/blob/v1.6.0/doc/commerce-inventory-sync.md) remains pinned for immutable historical detail.

QR resolution uses canonical Product/Lot IDs and configured internal/public destinations, records scan-time metadata and rejects missing/ambiguous mappings. QR/credential/browser acceptance is separate from offline workflow contract tests. Do not enable live payment, email, stock or shipping operations during source-only validation.
