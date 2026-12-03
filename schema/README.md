# Schema source and historical migration tooling

`pgsql/` owns current PostgreSQL modules, additive migrations, operations/grants, tests and retained load data. Use [INSTALL](../INSTALL.md) for an empty database and [Upgrading](../docs/UPGRADING.md) for existing state. The [database specification](../docs/engineering/specifications/database.md) explains identifiers and read/write compatibility.

`export/`, `airtable_export_to_postgres_sql.js`, schema comparison and older NocoDB provisioning tools retain the final Airtable export/migration lineage. Their `schema/.env` inputs are tool-specific, not a universal application configuration. Historical exports/CSV data are not generic demo seeds. Do not regenerate/drop/recreate live native schema from those snapshots.

NocoDB can administer a reviewed external PostgreSQL base and expose computed label reads/base status writes. Metadata/view availability is not proof that generic CRUD preserves production events/lineage. Use canonical workflow functions for operations. Complete original migration lessons and generator details remain byte-preserved in the engineering archive.
