# Cultivation and production

Use the current Appsmith pages with reviewed Items, Recipes, Strains and Locations. The database validates selections and owns record creation, events, lineage and print jobs. These instructions describe software operations; they are not cultivation recipes or food-safety procedures.

## Prepare and complete runs

The navigation still lists these pages as **Sterilizer In** and **Sterilizer Out**; the pages are titled **Heat Treatment – In** and **Heat Treatment – Out** and handle both sterilization and pasteurization.

On **Heat Treatment – In**, select the planned Item, recipe/component plan and quantities. Check the size and component set. The page then shows the configured treatment and where it comes from, and selects it:

- A recipe's treatment applies first. A multi-recipe Item uses its component recipes when they all agree.
- Otherwise the Item's treatment applies. This also settles component recipes that disagree, such as an all-in-one bag that is sterilized as a whole.
- Otherwise heat-treatable materials default to **Sterilize**.

Coco coir/CVG substrate and peat moss casing are configured to **Pasteurize**; grain, hardwood and Masters Mix to **Sterilize**. Materials configured as needing no treatment are not offered.

If the physical process differs, choose the other treatment, enter the reason and tick the confirmation before **Create Run**. When component recipes disagree and nothing settles them, the page selects nothing until you choose and explain. A new run is a plan, not evidence that material has been processed. Repeated clicks on **Create Run** create one run.

After the actual process, open **Heat Treatment – Out**, refresh runs and select the correct run. The table shows the recorded treatment, the configured treatment and any override reason. Confirm the good and destroyed counts, completion time and destination, then use **Complete Run + Create Lots**. Good units become **Sterilized** or **Pasteurized** Lots according to the recorded treatment; destroyed units create no Lots. Inspect created Lot identifiers and queued labels/sheet. A run completes once; do not create a second run merely to correct a missed notification.

**Cancel / Archive Run** requires the appropriate run and reason and creates no Lots. A completed run with downstream Lots is not an empty draft that can be silently removed. Stop when a guard refuses cancellation; retain downstream history and seek an audited correction.

### Change a configured treatment

Configured treatments belong to the database owner. Change one with `public.mp_heat_treatment_set_default`, naming the Item or recipe code, the new value (`Sterilize`, `Pasteurize`, `None` or null), the value you expect it to have now, your identity and a reason:

```sql
SELECT public.mp_heat_treatment_set_default(jsonb_build_object(
  'kind', 'recipe', 'code', 'REC-SUB-CVG-V2', 'treatment', 'Pasteurize',
  'expected_current', NULL, 'operator', 'reviewer@example.com', 'reason', 'Coir substrate is pasteurized'));
```

Every change is kept in `mp_heat_treatment_default_changes`. Runs that already exist keep the treatment they recorded.

### Correct historical treatment status

Use **Correct historical status** on **Heat Treatment – Out** only for a reviewed record of material that was processed differently from its recorded status. Only authorized reviewers can apply a correction; the database owner maintains them in `mp_lot_treatment_correction_reviewers`.

1. Enter the exact Lot IDs, one per line, and choose the recorded status. The corrected status is the other treatment.
2. Use **Preview correction**. Every listed Lot must be eligible. Lots that are reserved, assigned or dispatched for an order, already inoculated, spawned, cased or used by another Lot, retired, or not bulk heat-treated material are refused, and the whole batch is refused with them.
3. Record the reason and type the confirmation shown, then use **Apply correction**. If anything about the listed Lots changed after the preview, the correction is refused; preview again.

A correction changes only the Lot's status and recorded process type. Identity, quantity, recipe, size, location, run and order relationships stay as they were, and the original run keeps the treatment it recorded. Each Lot receives a **HeatTreatmentCorrected** event; `mp_heat_treatment_lot_provenance` shows the run, configured and recorded treatment, override reason and latest correction for every Lot. A corrected Lot moves between the sterilized and pasteurized inventory pools at the next inventory read; publishing stock changes to WooCommerce is still a separate, reviewed publication step. A correction never creates Woo products, activates mappings, publishes listings or changes ERPNext.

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
