# Operations

Use the operating chapter for the task: [cultivation](operations/cultivation.md), [inventory](operations/inventory.md), [commerce](operations/commerce.md), [administration](operations/administration.md), [printing](operations/printing.md) or [application maintenance](operations/application-maintenance.md).

## Routine administration

Check application access and cold page loads, recent database/workflow errors, pending commerce reviews and print failures. Inspect the intended publisher/scheduler identities, not simply whether any workflow is running. Preserve outstanding reservations, assignment receipts and accounting references when diagnosing failures. Unknown inventory or order state calls for review, not a reset or synthetic replacement transaction.

Database maintenance uses standard PostgreSQL monitoring, backups and reviewed migrations. Do not rebuild generated views, rerun the historical loader, drop tables or execute synthetic mutation tests as routine housekeeping. Export private application and workflow state before updates.

## Backup and recovery responsibilities

[RootedOps backup and recovery](https://github.com/RayzorDuff/RootedOps/blob/main/docs/operations/backup-and-recovery.md) is authoritative for host bundles, consistency modes, image recovery, timer fencing and isolated restoration. Independently hosted installations must provide equivalent protection; MushroomProcess has no separate full-stack backup installer.

MushroomProcess-specific protection includes its PostgreSQL data/functions, Appsmith published and editor state, datasource/credential bindings, n8n workflow IDs/routes and encryption material, NocoDB metadata where used, printer configuration and pending queue state. A database dump alone does not reconstruct those identities.

Restore into a separate isolated target with external workflows, outbound integrations and printers disabled. Before enabling writers, verify schema/function versions, counts and key relationships, production lineage, exact inventory locations, reservations/allocations/assignments, order/accounting references and queue status. Inspect saved datasource destinations inside Appsmith and n8n; changing an environment file does not rewrite them. Do not replay historical orders, reprint the whole queue or use existing inventory as a recovery test fixture.

Application permission, authenticated integration and physical printing checks have different scopes from database restoration. Record which were actually performed. Preserve originals and failed target evidence; reconcile uncertain writes before returning an application to service.
