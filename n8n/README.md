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
- [MushroomProcess - Ingredient Receipts - PGSQL](workflows/MushroomProcess%20-%20Ingredient%20Receipts%20-%20PGSQL.json)
- [MushroomProcess - Packing Slips - PGSQL](workflows/MushroomProcess%20-%20Packing%20Slips%20-%20PGSQL.json) (inactive until set up; see [Packing slips](../docs/operations/commerce.md#packing-slips))
- [MushroomProcess - QR Resolver - PGSQL](workflows/MushroomProcess%20-%20QR%20Resolver%20-%20PGSQL.json)
- [MushroomProcess - Woo Pack and Dispatch - PGSQL](workflows/MushroomProcess%20-%20Woo%20Pack%20and%20Dispatch%20-%20PGSQL.json)

Current Woo source keeps list, pick, tracking, dispatch, open-order and unpick routes. The canonical UI only uses the relevant external list/open-order actions; do not recreate removed SQL-only search/assign webhook branches. Commercial Catalog Snapshot, Commercial Inventory Sync, Cash Receipts, Ingredient Receipts and Clover pollers each require separately reviewed prerequisites/activation. RootedOps owns authenticated Woo intake and ERP accounting adapters; its [canonical commerce guide](https://github.com/RayzorDuff/RootedOps/blob/main/docs/operations/commerce.md) replaces duplicated host procedures. The [original sync procedure](https://github.com/RayzorDuff/RootedOps/blob/v1.6.0/doc/commerce-inventory-sync.md) remains pinned for immutable historical detail.

QR resolution uses canonical Product/Lot IDs and configured internal/public destinations, records scan-time metadata and rejects missing/ambiguous mappings. QR/credential/browser acceptance is separate from offline workflow contract tests. Do not enable live payment, email, stock or shipping operations during source-only validation.

## Ingredient receipts

**MushroomProcess - Ingredient Receipts - PGSQL** reads received ingredients from ERPNext when an operator asks. It has no schedule. `POST mushroomprocess/purchasing/receipts/refresh` with header authentication takes `request_key`, `erp_company`, `posted_from`, `posted_to` and `operator`.

| Answer | Meaning | Next step |
| --- | --- | --- |
| 200 `succeeded` | Every line is usable | None |
| 200 `attention` | `held` lists lines with a code and a reason | Correct the link, unit or ERPNext receipt, then refresh with a new key |
| 502 `failed` | ERPNext or its answer failed; nothing changed | Send the same key again |
| 422 `refused` | Invalid request or operator | Correct the request |

The run ID is in the answer, in `mp_ingredient_receipt_runs` and, without dashes, in the ERPNext log as the request ID. Import it inactive and select the three private credentials. `MP_PURCHASING_ERP_BASE_URL` is the ERPNext address without a path. Test the graph with `node n8n/tests/ingredient_receipts_smoke.js`; `--database` uses an isolated `mp_receipts_e2e*` database.
