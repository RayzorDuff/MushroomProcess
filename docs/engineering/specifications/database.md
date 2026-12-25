# Database contracts

PostgreSQL owns current MushroomProcess operational state. `schema/pgsql/001_tables.sql` through the ordered migrations define the database; retained Airtable exports and generators explain origin but must not regenerate/replace a live native schema.

## Identity and compatibility

`nocopk` is the surrogate relational key; `nocouuid` is a separate stable UUID; business IDs such as `LOT-*`, `PROD-*`, Item/Recipe/Strain codes support operator identity and QR routing. `airtable_id` preserves migration provenance. Existing values must not be renumbered or relabeled during schema/import changes.

Generated IDs have the form `PREFIX-YYMMDD-xxxx`, where `xxxx` is the last four characters of the row's Airtable ID or UUID. A day has only 65,536 such values per table, so the short form can already be taken. Migration 062 (Products) and migration 101 (Lots, runs, recipe components, events, print jobs and personnel reviews) then append the row's `nocopk`, for example `LOT-261223-ab12-4512`. Match generated IDs by prefix or exact value; do not assume a fixed length. Migration 101 only tries an advisory lock on the short form and never waits for it: nearly every transaction writes events, and waiting in different table orders could deadlock. If the lock is taken, the longer form is used.

Materialized Item/Strain/business lookup fields support display, functions and NocoDB compatibility. Original nullable materialized ID columns allow normal insert/trigger ordering; do not add blanket NOT NULL constraints based on a historical export. Scalar location foreign keys and their retained junction representations must stay synchronized through canonical movement helpers. Arrays/relationships are not scalar strings: use appropriate typed comparisons, exact edges and explicit casts.

Read `v_*`/`vc_*` contracts for UI/reporting where applicable. Write base state through the owning operation rather than a view or independent client-side sequence. `vc_lots`, `vc_products` and `vc_print_queue` no longer expose legacy public-link formulas. Migration 031 checks known view fingerprints and downstream dependencies before replacement; unknown signatures and consumers of retired fields must stop, not trigger a CASCADE workaround.

## Migration discipline

[INSTALL](../../../INSTALL.md#initialize-an-empty-database) defines the empty-only sequence. Use full exact filenames in lexicographic order, skip organization-specific personnel seed data, omit the historical CSV loader, and apply the separate operator/review integration patch last. The two `051_*` files have different responsibilities; never deduplicate by numeric prefix. `051_extraction_batch_provenance.sql` uses a relative `\ir` and must be run with `psql -f` from a preserved file layout.

The ordered registry `schema/pgsql/migrations.json` names every numbered file's kind (baseline, migration, operation, loader, backfill), order, requirements and reviewed hash; `scripts/migration_manifest.py` validates it and the clean rebuild, upgrade helper and test plan read their sequences from it. Incremental deployment selects only missing reviewed changes after installed schema/function/ACL comparison. Existence alone is not a migration ledger. Baseline/personnel rebuild SQL and assignment-history migrations are not universally idempotent. Do not rerun destructive `021_*` or installed `064_*` against operational records. Review rollback guards and outstanding receipts before any consumer/database rollback.

Heat treatment (095): `sterilization_runs.process_type` is the actual treatment and, with the recorded configured treatment, its source, override reason and confirming operator, is immutable after creation. A run completes once and a cancelled run never completes. Lot treatment status changes after completion only through `mp_lot_treatment_correction`, which records append-only correction rows and lot events and never alters the run, Lot identity, quantities or commerce relations.

Application settings (107): `public.application_settings` is the canonical typed policy registry (`boolean`, `integer`, `numeric`, `text`, `json`) with validation metadata (`allowed_values`, `min_value`, `max_value`, `validation_schema`), optimistic concurrency (`version`), and `implementation_status` (`implemented` vs. `prospective`). `public.application_setting_history` is append-only audit history enforced by trigger. Direct table privileges and `SECURITY DEFINER` function execution are revoked from `PUBLIC`; dedicated non-owner application roles receive API execution through `schema/pgsql/ops/settings_role_grants.sql`. Writes and resets (`mp_setting_set`, `mp_setting_reset`, `mp_settings_admin_action`) require `mp_setting_has_permission(operator, 'settings.write')` backed by database-owner-managed `public.mp_setting_administrators` (fail-closed, linked to `personnel_review_subjects` active status) until replaced by normalized RBAC tables.

Invoker functions need appropriate function, table and sequence rights; commerce entry helpers revoke PUBLIC execution. Review `operations/*grants.sql`, `ops/commerce_role_grants.sql` and `ops/commerce_stock_read_grants.sql` with actual existing roles. Appsmith identity helpers normalize/record operator email/name; they do not implement application authentication or complete row-level authorization.

## Sources and validation

The exact [schema directory](../../../schema/pgsql/README.md), [tests](../../../schema/pgsql/tests/README.md) and [reviewed deployment inventory](../../../config/deployment/manifest.json) provide file-level detail. The inventory pins source hashes, not installed production state. The complete original field map and import lessons remain in the [archive lookup](../archive/README.md); the original reporting SQL header's `doc/` reference resolves at its recorded pre-reconciliation Git revision, not a current runtime input.

No production CSV/export is a generic install seed. Retain historical loaders/generators for provenance without scheduling them as current operation.
