# MushroomProcess

Current version: **1.3.0**.

MushroomProcess is mushroom cultivation, production and inventory management software. It follows cultures and materials through laboratory work, production lots, harvest, packaging and order fulfillment, retaining the relationships between what went into a batch and what came out.

It is intended for growers and production teams that need more than a count of saleable stock: which culture supplied a lot, which grain and substrate became a block, where inventory is stored, and which physical units were assigned to an order. Administrators maintain the installation and catalog; operators work through an Appsmith interface.

## Manage the production lifecycle

The application provides working interfaces for sterilization runs, receiving purchased syringes, pouring agar plates, inoculation, drawing syringes and spawning grain to bulk substrate. Lots remain the central record for material in process. Operators can inspect, modify, transition, shake, package or retire eligible lots while retaining events and production lineage.

Harvest creates fresh or freezer tray Products linked to their source blocks. Products support freeze-dried packaging, tray transitions and the start of an extraction batch. Extraction is a starting-material transition; a complete extraction finishing and commercial packaging workflow is not supplied by this baseline.

Recipes and ingredients have a dedicated editor, component plans and printable recipe previews. Reporting provides lifecycle traces, cohort analysis and inventory snapshots. These views expose missing or conflicting historical information rather than inventing a complete production history.

## Track physical inventory

MushroomProcess distinguishes production **Lots** from physical **Products**, such as trays and finished packages. Their identifiers, storage locations, quantities, expiration information and explicit relationships support traceability across operations.

Inventory reconciliation compares the units found at a location with the system's recorded inventory. Product and Lot QR identifiers help operators find records and enter supported workflows. An optional label daemon prints queued production labels and sterilizer sheets through NocoDB access to PostgreSQL. A queued label or a successful spool submission is separate from a physically printed label.

## Fulfill orders with clear boundaries

The current Fulfillment interface displays WooCommerce orders and purchased items, searches matching stock, and assigns a Product or sellable whole Lot to an eligible order. Assignment records a receipt, changes MP inventory to Shipped and converts the reservation atomically. Partial assignments leave remaining quantities visible.

That inventory state does not prove carrier handoff or delivery. Operators open the order in WordPress for the external shipping workflow. This baseline does not buy postage, schedule carrier pickups, automatically complete Woo delivery or post accounting from the assignment action.

Provider-neutral commerce contracts support reservations, replay handling and integration with ERPNext. Ecwid and Clover compatibility remains in source for existing installations. Full payment, refund, settlement and return handling requires separately configured and accepted integrations; installing this repository does not enable those services.

## Get started

Start with [Getting started](GETTING_STARTED.md) to understand the installation choices and explore the interface using isolated data. [INSTALL](INSTALL.md) describes the administrator-led database, application, workflow and optional printing setup. There is no single-command MushroomProcess installer.

PostgreSQL owns operational records and transactions; Appsmith supplies the operator interface; n8n connects external systems. NocoDB is optional for administration and is used by the supported current print-daemon path. [RootedOps](https://github.com/RayzorDuff/RootedOps) provides a supported shared hosting, backup and recovery environment. Separately provisioned services can use the same application/database procedure, with the deployment-specific limitations described in INSTALL.

The [documentation index](docs/README.md) leads to the [User guide](docs/USER_GUIDE.md), operating procedures, configuration and technical contracts. Developers should read [Contributing](CONTRIBUTING.md) and [AGENTS.md](AGENTS.md). Changes are summarized in the [Changelog](CHANGELOG.md) and [release records](releases/README.md).

## License

MushroomProcess is licensed under [GNU GPL v3](LICENSE.txt), copyright Dank Mushrooms, LLC. Retained Airtable implementation and migration records are historical references; PostgreSQL and the committed Appsmith application define the current production model.
