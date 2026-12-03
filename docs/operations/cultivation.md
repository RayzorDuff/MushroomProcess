# Cultivation and production

Use the current Appsmith pages with reviewed Items, Recipes, Strains and Locations. The database validates selections and owns record creation, events, lineage and print jobs. These instructions describe software operations; they are not cultivation recipes or food-safety procedures.

## Prepare and complete runs

On **Sterilizer – In**, select the planned Item, recipe/component plan, process type and quantities. Check the size and component set before **Create Run**. Single-recipe Items use one selected recipe; multi-recipe Items require an active compatible component plan. A new run is a plan, not evidence that material has been processed.

After the actual process, open **Sterilizer – Out**, refresh runs and select the correct run. Confirm output count, completion information and destination, then use **Complete Run + Create Lots**. Inspect created Lot identifiers and queued labels/sheet. Do not create a second run merely to correct a missed notification.

**Cancel / Archive Run** requires the appropriate run and reason. A completed run with downstream Lots is not an empty draft that can be silently removed. Stop when a guard refuses cancellation; retain downstream history and seek an audited correction.

## Receive and prepare cultures

**Lab - Receive** records purchased syringes: select the correct syringe Item, strain, quantity and location before **Receive**. It is not a general vendor purchasing/receiving system. Maintain supplier/purchase accounting in the owning business system.

On **Lab - Agar**, refresh the agar flask sources, choose eligible material, set the plate output and destination, then use **Pour Plates**. Check the resulting Lots and labels against the physical batch. Recipe instructions and operational quantities are different fields; a recipe preview alone does not create inventory.

## Inoculate and propagate

On **Lab - Inoculate**, choose an eligible source and target material, the inoculation quantities/mode and destination. Check available source volume where applicable before **Inoculate**. Liquid and solid source modes have different validation; the operation must not leave partially updated targets when validation fails.

On **Lab - Draw Syringes**, select an LC flask, syringe output Item/type, volume/count and destination, then **Draw Syringes**. The source balance, output Lots, events and labels belong to the same database operation. Inspect actual outputs before repeating after a timeout.

On **Lab - Spawn to Bulk**, refresh grain and substrate lists, select compatible colonized grain and substrate inputs, set the block output plan, location and fruiting goal, and confirm **Spawn to Bulk**. Mixed incompatible strains or component plans require correction before submission. The function allocates actual component amounts and records explicit grain/substrate lineage. An override date changes the recorded operation date; do not use it to invent missing historical events.

**Show Eligible Products** lets these supported workflows reuse packaged grain, substrate or LC syringe inventory when structurally valid. **Show Expired Products** is a separate explicit opt-in and is disabled until eligible Products are shown. It does not permit an ordered, shipped, consumed, already-returned or otherwise unavailable unit. A Product returns through a new linked Lot in the same transaction as the cultivation action; the original consumed Lot is not reopened. Expiration provenance may shorten downstream dates, never extend them.

## Manage lots

On **Lots**, use category/status/strain and regulation filters to inspect material and its current location. Refresh before selecting **Shake Lots**, **Modify Lots**, **Transition Lots**, **Package Lots** or **Retire Lots**. Review all selected IDs, action-specific fields and confirmation text. A location transition is an operational event, not a rewrite of its earlier lineage.

Lots is the inspection/maintenance hub. Inoculation, spawning, syringe drawing and harvest use their dedicated pages; old plans for duplicate Lots modals are historical. Do not recreate missing legacy widgets from archived specifications.

## Harvest and process

On **Harvest**, refresh fruiting blocks, select the intended block, enter measured harvest weights/tray counts and the corresponding fresh/freezer storage locations, then **Harvest Lot**. Trays are Products linked to the source block, not new growing Lots. Lifecycle timestamps, flush information and event yield support Reporting.

Terminal blocks are hidden by default; **Show Retired / Contaminated / Composted / Expired Blocks** is an explicit inspection option, not general permission to harvest invalid material. Review the actual physical and recorded condition before an operation.

Use **Products** for **Move to Freeze Dryer**, tray retirement and **Package Freeze Dried**. **Start Extraction** accepts an eligible active freezer tray with positive available weight and records measured material, solvent type/volume/proof and notes into an identified extraction Lot. It queues the extraction label through the database. This baseline starts an in-process batch; it does not supply extraction completion, forecasting or commercial extract packaging. [Inventory](inventory.md) covers downstream package and reconciliation work.
