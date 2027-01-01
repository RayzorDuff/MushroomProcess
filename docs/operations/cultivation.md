# Cultivation and production

Use the current Appsmith pages with reviewed Items, Recipes, Strains and Locations. The database validates selections and owns record creation, events, lineage and print jobs. These instructions describe software operations; they are not cultivation recipes or food-safety procedures.

## Prepare and complete runs

The navigation still lists these pages as **Sterilizer In** and **Sterilizer Out**; the pages are titled **Heat Treatment – In** and **Heat Treatment – Out** and handle both sterilization and pasteurization.

On **Heat Treatment – In**, select the planned Item, recipe/component plan and quantities. Check the size and component set. The page then shows the configured treatment and where it comes from, and selects it:

- A recipe's treatment applies first. A multi-recipe Item uses its component recipes when they all agree.
- Otherwise the Item's treatment applies. This also settles component recipes that disagree, such as an all-in-one bag that is sterilized as a whole.
- Otherwise casing material defaults to **Pasteurize** and other heat-treatable material to **Sterilize**.

Coco coir/CVG substrate and casing materials are configured to **Pasteurize**; grain, hardwood and Masters Mix to **Sterilize**. Materials configured as needing no treatment are not offered.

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

With **Apply Casing** in **Modify Lots** you can also choose the **Casing source lot**. It is optional and records only where the casing came from: nothing is deducted from the source, and one source can serve many blocks. The list leaves out casing that is not ready, retired, shipped or held for an order. Choosing no source keeps a source that was recorded earlier.

Lots is the inspection/maintenance hub. Inoculation, spawning, syringe drawing and harvest use their dedicated pages; old plans for duplicate Lots modals are historical. Do not recreate missing legacy widgets from archived specifications.

## Harvest and process

On **Harvest**, refresh fruiting blocks (or scan a fruiting lot QR code), select one or more currently **Fruiting** blocks of the same canonical strain, enter the **Total Harvest Weight (g)** and total physical fresh/freezer tray counts once, review the per-lot flush and weight allocation preview, and confirm **Harvest Lot** / **Harvest N Lots**.

- Single-lot harvests record the entered weight as individually measured yield.
- Multi-lot harvests allocate total weight evenly across selected blocks at 0.01 g precision with deterministic remainder assignment (lowest Lot PK first) so per-lot allocations conserve the exact total; per-lot weights in multi-lot batches are recorded as estimated allocations (`even_estimated`), not individually measured per-block yields.
- Physical tray counts are entered once for the whole batch and are never multiplied by the number of selected blocks. A single shared tray may link multiple contributing fruiting blocks in `_m2m_products_lots_origin_lots` and `origin_lot_ids_json`, and downstream **Package Freeze Dried** retains all contributing origin lots.
- Next flush numbers are derived independently per block from authoritative per-lot harvest history. When selected blocks have differing flush histories, each block records its own flush number on `lots` and its `Harvest` event, and the shared tray product leaves `harvest_flush_no` blank rather than inventing a common flush.
- Mixed strains, duplicate lots, non-fruiting blocks, terminal blocks, invalid destinations, and stale previews (after a concurrent harvest) are rejected atomically. Duplicate clicks with the same submission key replay safely without creating duplicate trays, events, or print jobs.
- **Colonizing-lot harvest safeguard**: When an operator selects (manually or via QR scan) a non-terminal, harvest-compatible lot (`fruiting_block`, `cordyceps_substrate`, or `all_in_one_bag` with a canonical strain) that is still recorded as **Colonizing**, MushroomProcess immediately opens the shared **Lifecycle State Discrepancy** dialog asking whether to change its state to **Fruiting** before harvesting. Confirming invokes the shared database correction (`mp_lot_correct_lifecycle_state` with `correction_source = 'harvest_selection'`), refreshes the selected lot (or loads the strain's Fruiting QR cohort), preserves any entered harvest weight, tray counts, locations, and notes, and allows harvesting to continue without reselecting. Declining leaves the lot as **Colonizing** and preserves harvest eligibility blocks so the operator can cancel or reselect. The state correction alone never creates a `Harvest` event, yield, Product, inventory consumption, location movement, or fabricated `beganfruiting_at` / `FruitingStart` milestone timestamp, and operates independently of inventory reconciliation location settings. Already-fruiting lots produce no prompt, and terminal or incompatible lots are never reactivated.

Terminal blocks are hidden by default; **Show Retired / Contaminated / Composted / Expired Blocks** is an explicit inspection option, not general permission to harvest invalid material. Review the actual physical and recorded condition before an operation.

## Context-aware QR scanning

**Harvest**, **Lab - Spawn to Bulk**, **Lab - Inoculate**, **Lab - Draw Syringes**, **Lots**, and **Products** each provide a top **QR Context** bar with a camera scanner (**Scan QR**), a manual ID input (**Scan or Enter ID** + **Find**) for damaged labels or camera denial, a **Clear QR** reset control, and a live context status banner. Scanning never executes a production transaction and never navigates to arbitrary URLs.

Supported payloads include canonical `LOT-*` and `PROD-*` business IDs (including migration 101 collision-extended IDs), label footers (`Lot: LOT-...`), resolver URLs (`https://qr.danks.store/r?i=...`), deep-link query parameters, and legacy `rec...` IDs. Unknown, malformed, ambiguous, wrong-type, or ineligible labels show an actionable error without changing selection. When additional manual selections or unsaved form inputs exist, scanning a different label warns and requires a confirming repeat scan or **Clear QR** before replacing context.

| Interface | Accepted scan target | Default candidate cohort (applied in SQL before LIMIT) | Default selection |
| --- | --- | --- | --- |
| **Harvest** | Currently Fruiting eligible Lot (`fruiting_block`, `cordyceps_substrate`, `all_in_one_bag`) | All currently Fruiting eligible lots of the exact same canonical `strain_id` (excludes terminal rows) | Scanned lot only; manually add compatible peers for one #102 multi-lot harvest; QR context stays active after completion while stale selections reset |
| **Lab - Spawn to Bulk** | Eligible colonized/fridge `grain` Lot | Eligible colonized/fridge grain sources of the exact same canonical `strain_id` in the grain source table | Scanned grain source only; unlabeled substrate target selections remain independent |
| **Lab - Inoculate** | Eligible active source Lot with positive liquid volume where applicable | Eligible active sources of the exact same canonical `strain_id` and compatible source group (`lc_flask`/`lc_syringe` grouped as liquid culture; solid categories matched directly) | Scanned source only; unlabeled grain/substrate target selections and Product opt-in checkboxes remain untouched |
| **Lab - Draw Syringes** | Active `lc_flask` Lot with positive `remaining_volume_ml` | Eligible `lc_flask` lots of the exact same canonical `strain_id` with positive remaining volume | Scanned LC flask only (single-source transaction preserved) |
| **Lots** | Any existing Lot | Peers matching canonical `strain_id`, recorded `status`, `item_category`, and `location_id` (explicit `NULL` equality, never wildcarded; no rack field) | Scanned lot only |
| **Products** | Existing Product, or origin Lot | For Product scans: peers matching canonical `strain_id`, `item_category`, `storage_location_id`, and `tray_state`. For Lot scans: Products linked via `_m2m_products_lots_origin_lots` (never treating a Lot as a Product) | Scanned Product only (or manual selection of linked Products when a Lot is scanned) |

Default per-interface cohort dimensions are centralized in `appsmith/qr_scan_context.js` under the `qr_context.*` allowlisted policy keys so future **Administration → Settings** (#91) can configure optional peer-grouping dimensions without editing individual pages or weakening mandatory eligibility and transaction guards. Camera scanning on physical mobile devices requires operator acceptance on the target hardware; manual entry remains available as fallback.

Use **Products** for **Move to Freeze Dryer**, **Retire / Spoil / Compost** ([Inventory](inventory.md#retire-products)) and **Package Freeze Dried**. **Start Extraction** accepts an eligible active freezer tray with positive available weight and records measured material, solvent type/volume/proof and notes into an identified extraction Lot. It queues the extraction label through the database. This baseline starts an in-process batch; it does not supply extraction completion, forecasting or commercial extract packaging. [Inventory](inventory.md) covers downstream package and reconciliation work.
Use **Products** for **Move to Freeze Dryer**, tray retirement and **Package Freeze Dried**. **Start Extraction** accepts an eligible active freezer tray with positive available weight and records measured material, solvent type/volume/proof and notes into an identified extraction Lot. It queues the extraction label through the database. This baseline starts an in-process batch; it does not supply extraction completion, forecasting or commercial extract packaging. The database can record the later steps ([contract](../engineering/specifications/production.md#material-transformations-migration-125)), but no page uses them yet. [Inventory](inventory.md) covers downstream package and reconciliation work.
