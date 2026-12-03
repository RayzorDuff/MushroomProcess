# Getting started

Use a separate evaluation installation with synthetic data. MushroomProcess changes inventory, creates labels and can contact external systems; opening a production-connected test application is not an isolated evaluation.

## Choose an installation

| Your situation | Start here |
| --- | --- |
| You want to understand the workflow | Read the [User guide](docs/USER_GUIDE.md) and explore a privately provisioned test app. |
| You have no hosting environment | Use [RootedOps evaluation](https://github.com/RayzorDuff/RootedOps/blob/main/GETTING_STARTED.md), then install MushroomProcess below. |
| You have separate PostgreSQL/Appsmith services | Follow [INSTALL](INSTALL.md); you own service security, backups and networking. |
| You have existing MushroomProcess data | Follow [Upgrading](docs/UPGRADING.md) or the recovery responsibilities in [Operations](docs/OPERATIONS.md). Do not run the empty-database sequence. |

## Prepare an empty application

1. Obtain reviewed source: clone `https://github.com/RayzorDuff/MushroomProcess.git` and select the published `v1.3.0` tag for the accepted runtime baseline. The documentation changes on this branch do not require application import or migrations on an existing installation.
2. Follow [INSTALL](INSTALL.md#initialize-an-empty-database) to initialize an empty PostgreSQL database. Do not load historical production CSVs or personnel seeds.
3. Import the committed Appsmith JSON into a private test workspace and bind only its test PostgreSQL datasource. Review the optional n8n bindings before any external action.
4. Establish synthetic Items, Recipes, Strains and Locations with administrator review. The empty schema is not a ready-made cultivation catalog. Use [initial configuration](INSTALL.md#configure-initial-reference-data) to identify required fields and the supported recipe editor.
5. Verify read-only page loads and the installed database identity. Keep all integration workflows inactive and printers disconnected until explicitly testing them.

## Explore the interface

Start on **Recipes - Manage** to inspect structured ingredients, instructions and previews. Use **Lots** and **Products** to understand the distinction between work in process and finished inventory. **Reporting** offers Lifecycle Trace, Cohort analytics and Inventory Snapshot. An empty installation has no production history, so empty tables are expected.

When synthetic reference data is ready, an administrator can authorize a disposable production exercise: create a sterilizer run, complete it into Lots, then use the Lab and Harvest pages for the stages appropriate to those Items. The [cultivation guide](docs/operations/cultivation.md) explains required selections and confirmation points. Do not use live Products, historical sales or production stock as fixtures.

A working database connection and visible pages establish basic setup only. They do not prove physical printing, authenticated external order intake, finance integration or every mutation path. [Troubleshooting](docs/TROUBLESHOOTING.md) describes the remaining setup gaps and integration boundaries.
