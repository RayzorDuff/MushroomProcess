# Historical engineering records

These complete originals are **not current operating instructions**. Start at [the documentation index](../../README.md) and maintained [SPEC](../../SPEC.md). [source-index.json](source-index.json) records original paths, exact source revisions, bytes, SHA256 values, preserved sections and current guide destinations.

Files under source/ retain their original bytes, including historical whitespace, dated status and superseded commands. Relative links resolve from the original path at its recorded Git revision: `https://github.com/RayzorDuff/MushroomProcess/blob/<source_commit>/<original_path>`. Do not rewrite originals to disguise a changed interpretation or use them to override current source. Binary test matrices and reports preserve their identities in the same index. Historical operational data and credentials are not generic install seeds.

## Consolidated retired-path lookup

| Original path | Maintained guidance |
| --- | --- |
| `appsmith/spec/Appsmith_Dark_Room.txt` | [docs/USER_GUIDE.md](../../USER_GUIDE.md) |
| `appsmith/spec/Appsmith_Fruiting.txt` | [docs/USER_GUIDE.md](../../USER_GUIDE.md) |
| `appsmith/spec/Appsmith_Harvest.txt` | [docs/USER_GUIDE.md](../../USER_GUIDE.md) |
| `appsmith/spec/Appsmith_Inoculate.txt` | [docs/USER_GUIDE.md](../../USER_GUIDE.md) |
| `appsmith/spec/Appsmith_Landing.txt` | [docs/USER_GUIDE.md](../../USER_GUIDE.md) |
| `appsmith/spec/Appsmith_Lots_by_Status.txt` | [docs/USER_GUIDE.md](../../USER_GUIDE.md) |
| `appsmith/spec/Appsmith_Package_Freeze_Dried.txt` | [docs/USER_GUIDE.md](../../USER_GUIDE.md) |
| `appsmith/spec/Appsmith_Package_Grain-Substrate-Blocks.txt` | [docs/USER_GUIDE.md](../../USER_GUIDE.md) |
| `appsmith/spec/Appsmith_Package_Syringes.txt` | [docs/USER_GUIDE.md](../../USER_GUIDE.md) |
| `appsmith/spec/Appsmith_Pour_Plates.txt` | [docs/USER_GUIDE.md](../../USER_GUIDE.md) |
| `appsmith/spec/Appsmith_Print_Queue.txt` | [docs/operations/printing.md](../../operations/printing.md) |
| `appsmith/spec/Appsmith_Receive_Purchased_Syringes.txt` | [docs/USER_GUIDE.md](../../USER_GUIDE.md) |
| `appsmith/spec/Appsmith_Spawn_to_Bulk.txt` | [docs/USER_GUIDE.md](../../USER_GUIDE.md) |
| `appsmith/spec/Appsmith_Start_Extraction.txt` | [docs/USER_GUIDE.md](../../USER_GUIDE.md) |
| `appsmith/spec/Appsmith_Sterilizer_In.txt` | [docs/USER_GUIDE.md](../../USER_GUIDE.md) |
| `appsmith/spec/Appsmith_Sterilizer_Out.txt` | [docs/USER_GUIDE.md](../../USER_GUIDE.md) |
| `doc/Airtable-Postgres-NocoDB-Import.md` | [docs/engineering/specifications/database.md](../specifications/database.md) |
| `doc/Appsmith-Lot-Centric-UI.md` | [docs/USER_GUIDE.md](../../USER_GUIDE.md) |
| `doc/CHANGELOG.md` | [CHANGELOG.md](../../../CHANGELOG.md) |
| `doc/FIELD_MAP.md` | [docs/engineering/specifications/database.md](../specifications/database.md) |
| `doc/ISSUE_85_R0_FULFILLMENT_BASELINE.md` | [docs/operations/commerce.md](../../operations/commerce.md) |
| `doc/Lessons_Learned_and_Evolution_Report.pdf` | [docs/README.md](../../README.md) |
| `doc/MushroomProcess Appsmith N8N Test Matrix v1.1.0 release.ods` | [docs/DEVELOPMENT.md](../../DEVELOPMENT.md#release-maintenance) |
| `doc/N8N_WORKFLOW_RC4_TEST_PROCEDURE.md` | [docs/operations/application-maintenance.md](../../operations/application-maintenance.md) |
| `doc/NOTICE.md` | [README.md](../../../README.md#license) |
| `doc/Personnel-Reviews-and-10-Minute-Manager-Log.md` | [docs/operations/administration.md](../../operations/administration.md) |
| `doc/RELEASE_PROCESS.md` | [docs/DEVELOPMENT.md](../../DEVELOPMENT.md#release-maintenance) |
| `doc/Reporting-Data-Contract.md` | [docs/engineering/specifications/reporting.md](../specifications/reporting.md) |
| `doc/appsmith-e2e-extension-plan.md` | [docs/USER_GUIDE.md](../../USER_GUIDE.md) |
| `doc/commerce-canonical-domain.md` | [docs/operations/commerce.md](../../operations/commerce.md) |
| `doc/commerce-cash-receipts.md` | [docs/operations/commerce.md](../../operations/commerce.md) |
| `doc/commerce-shared-pool-cutover.md` | [docs/operations/commerce.md](../../operations/commerce.md) |
| `doc/deployment/README.md` | [docs/README.md](../../README.md) |
| `doc/ecwid-inventory-correction.md` | [docs/operations/commerce.md](../../operations/commerce.md) |
| `doc/fulfillment-allocation-launch.md` | [docs/operations/commerce.md](../../operations/commerce.md) |
| `doc/fulfillment-performance.md` | [docs/operations/commerce.md](../../operations/commerce.md) |
| `doc/product-id-collision.md` | [docs/README.md](../../README.md) |
| `doc/production-main-reconciliation.md` | [docs/README.md](../../README.md) |
| `doc/woo-fulfillment-assignment.md` | [docs/operations/commerce.md](../../operations/commerce.md) |
| `doc/woo-launch-batch.md` | [docs/operations/commerce.md](../../operations/commerce.md) |

## Machine inputs and release evidence

`doc/deployment/manifest.json` moved unchanged to [config/deployment/manifest.json](../../../config/deployment/manifest.json); its consumer is deployment-manifest CI. `doc/deployment/readonly.sql` moved unchanged to [the database operations directory](../../../schema/pgsql/operations/deployment_readonly.sql). There are no root doc/ or active page-planning/AI-handoff exceptions.

[Release records](../../../releases/README.md) index nine archived phase directories, including indexed immediate-predecessor rollback notes. Original published tags and assets remain untouched. RootedOps owns the completed coordinated packet; no duplicate release packet is invented here. [Inventory and disposition](../context/documentation-review.md) explain the full reconciliation.

Whitespace diagnostics are disabled only for byte-preserved source and release archive subtrees. Integrity validation verifies original Git bytes and hashes instead. Maintained documentation retains normal whitespace checks.
