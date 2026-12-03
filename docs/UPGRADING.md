# Upgrade or roll back

A source checkout is separate from database migration, application import, workflow publication and production promotion. A documentation-only update does not require any of those runtime actions.

## Plan from the installed state

1. Record the installed source revision, database identity, Appsmith application/workspace URL and published/editor exports, workflow IDs/activation, private bindings and current inventory publisher.
2. Compare the target release notes and exact migration filenames with installed definitions, constraints, ownership and effective privileges. Use [deployment_readonly.sql](../schema/pgsql/operations/deployment_readonly.sql) as a reviewed diagnostic input, keeping its output private.
3. Do not infer migration application from order/business receipts or object existence alone. There is no universal migration ledger that proves every file has been applied.
4. Back up and verify recovery prerequisites through the hosting administrator. Restrict only affected writers under the reviewed deployment plan.
5. Apply only genuinely missing reviewed migrations and grants in their dependency order. Unknown signatures or partial installation require protected-clone investigation or a forward correction.
6. Update existing Appsmith/n8n identities through the supported import mechanism, preserving private bindings. Cold-load/read first; enable affected writers only after scoped acceptance.

The baseline modules and `100_load.sql` are not incremental upgrade commands. `021_personnel_reviews.sql` contains destructive rebuild statements; it must not be replayed over existing personnel data. Both `051_*` migrations retain their full names. The `064_woo_inventory_assignment.sql` migration clones guarded installed dispatch definitions and creates history tables; do not rerun it when assignment objects already exist. The old deployment helper is not a generic upgrade installer.

Review grant files under `schema/pgsql/operations/` and `schema/pgsql/ops/` with the actual existing role names. Invoker rights require both function execution and appropriate underlying rights. Never grant to PUBLIC or invent a role from a historical example.

## Verify and roll back deliberately

Use isolated synthetic fixtures for mutation tests. On the real installation inspect existing identities, read-only page loads, schema compatibility, workflow authentication and intended origins first. Do not repeat a completed physical assignment or sale as acceptance.

Rollback scripts under `schema/pgsql/rollback/` have individual guards and dependencies. Later function changes, active allocations, cash receipts or assignment history can make rollback unsafe or intentionally refused. Prefer reverting the affected consumer and a reviewed forward correction. Restoring a pre-sale database is not normal application rollback: account for every write since the snapshot. Retain reservations, IDs, labels and financial/dispatch history; never delete receipts to bypass a guard.

See [application maintenance](operations/application-maintenance.md) for import safeguards and [release records](../releases/README.md) for original historical notes and retained rollback metadata.

The immediate pre-1.3.0 v1.2.9 notes are preserved with the other eight incremental phases in the [1.2.x archive](../releases/archive/1.2.x/README.md). Its index retains original paths, source revision, checksums and rollback context. Archival changes navigation only; it does not remove rollback evidence or authorize replaying those historical instructions.
