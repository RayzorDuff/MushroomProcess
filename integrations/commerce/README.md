# Commerce implementation boundary

MushroomProcess owns operational stock, packages, lineage and the PostgreSQL admission/reservation/assignment ledger. ERPNext owns reviewed commercial content/accounting, while RootedOps owns authenticated Woo intake and financial adapters.

`schema/pgsql/migrations/archive/v1.3.0/051_erp_commerce_catalog.sql` exposes reviewed Item/SKU mappings and operational quantity; 052–064 add the exact-named order, shared-pool, movement, cash and assignment contracts. Nullable ERP links require human review, not inference from Item alone. The current publisher and historical alias compatibility must be reviewed together before ownership/cutover changes.

Use [commerce specifications](../../docs/engineering/specifications/commerce.md) for invariants, [operator fulfillment](../../docs/operations/commerce.md) for the current page, and [upgrading](../../docs/UPGRADING.md) for installed-state reconciliation. The historical Airtable-based tools in `../ecwid/` are not the current stock authority.
