# Reporting contracts

The current Reporting page has three supported modes: Lifecycle Trace, Cohort analytics and Inventory Snapshot. The checker and database tests enforce that current implementation; archived prototype audits describe earlier states.

## Lifecycle and lineage

`v_reporting_lot_lifecycle` is one row per Lot. It combines direct lifecycle fields with dated Events under explicit milestone precedence. Direct fields remain canonical when available; event timestamps, provenance, mismatches and quality flags remain visible. Record creation time is not universally the physical beginning of migrated material. Missing/undated events do not become fabricated dates. Harvest-event weights and flush aggregates provide evidence where direct tray timestamps are historically incomplete.

`v_reporting_lot_lineage` exposes explicit adjacent source/parent, grain/substrate and resulting Product relationships, including Product-to-returned-Lot edges. Do not infer ancestry from equal strain, Item or date. Timeline detail works for canonical rows without an Event ID. The UI is adjacent traversal, not a promised radial full-lineage visualization.

## Production lineage graph (migration 120)

`v_reporting_lineage_nodes` is one row per Lot or Product that can appear in a lineage graph. It carries the existing lifecycle measures rather than recalculating them, and classifies a presentation `node_type` from the canonical Item category through `mp_reporting_lineage_node_type(entity_type, item_category)`; an unrecognised category degrades to the generic `lot` node instead of failing.

`v_reporting_lineage_edges` is the canonical directed edge interface: one row per explicit relationship, oriented in production order. Its relationship vocabulary is `grain_input`, `substrate_input`, `source_lot`, `parent_lot`, `product_origin_lot`, `origin_product`, `returned_lot` and `merged_into_product`. Lot-rooted edges are the downstream half of `v_reporting_lot_lineage`, so the two interfaces cannot disagree; `returned_lot` re-orients the explicit Product-to-returned-Lot relationship, and `merged_into_product` is the explicit merged-tray provenance written when trays are merged (`products1_id` consumed, `products_id` resulting). Self-links and duplicate semantic edges are excluded. Nothing is inferred from a shared strain, Item, recipe, vendor or date.

MushroomProcess has no Harvest entity. A flush is recorded on the resulting Product and in the block's Harvest events, so the graph carries that evidence on the Product node (`harvested_at`, `harvest_flush_no`, `harvest_weight_g`) and invents no Harvest node.

`mp_reporting_lineage_graph(p_root_type, p_root_id, p_direction, p_max_depth, p_max_nodes, p_max_children, p_include_substrate, p_include_products)` returns one JSON document with `status`, `root`, `nodes`, `edges`, `node_count`, `edge_count`, `hidden_descendants`, `truncated`, `truncation_reasons`, the effective `limits`, the configured `policy_limits` and the `options` used. Traversal is breadth-first from the root in the requested direction (`upstream`, `downstream` or `both`); a node is expanded at most once, which makes historical cycles and reciprocal artifacts safe. Children of one node are expanded in a deterministic order and the remainder is reported per node as `hidden_children` and in total as `hidden_descendants`: an over-large graph is never silently truncated. A missing root returns `status = not_found` rather than an error. An unsupported root type or direction, a blank identifier and a limit below 1 are refused with `22023`.

Depth, total nodes and children per node are administrator policy in `application_settings` (`reporting.lineage_graph_max_depth`, `reporting.lineage_graph_max_nodes`, `reporting.lineage_graph_max_children`). A caller may request a smaller value; a larger one is clamped to the configured ceiling. Substrate lineage is off by default because it turns the tree into a multi-parent graph; Product nodes are on.

Progressive disclosure in a client is a second call rooted at the node being expanded; the function holds no server-side session state. The interface is read-only: no domain row is written, and the existing Lifecycle Trace, adjacent lineage table and Cohort analytics contracts are unchanged. The Appsmith custom-widget phases of `#88` (graph rendering, tree and radial layouts, Lifecycle Trace handoff) consume this contract and are not implemented yet.

## Lifecycle timestamp provenance and forecasting eligibility (migration 110)

State corrections recorded through `mp_lot_correct_lifecycle_state` separate **correction discovery time** (`corrected_at`, `LifecycleStateCorrected.timestamp`) from **actual biological transition time** (`actual_transition_at`, `actual_transition_time_known`). When the actual transition date is unknown, `lots.beganfruiting_at` is left untouched and no `FullyColonized` or `FruitingStart` event is emitted; `v_reporting_lot_lifecycle` also defensively ignores any milestone event flagged `actual_transition_time_known = false` or `timestamp_provenance = 'correction_discovery_unknown_actual'` and appends explicit `quality_flags` (`lifecycle_state_corrected_unknown_fruiting_start`, `lifecycle_state_corrected_unknown_fully_colonized`, `lifecycle_state_corrected_unknown_transition_time`).

`public.v_reporting_lot_timestamp_provenance` (plus `public.mp_lot_milestone_is_reliable_for_forecast(lot_nocopk, duration_kind)`) provides the canonical contract for `#90` historical forecasting and `#87` reporting consumers:

- Classifies each milestone timestamp (`inoculated`, `spawned`, `fully_colonized`, `fruiting_start`, `first_harvest`) as `recorded`, `verified_correction`, `unknown_after_correction`, or `missing`.
- Computes `days_inoculation_to_fully_colonized`, `days_spawn_to_fully_colonized`, `days_spawn_to_fruiting`, `days_fruiting_to_first_harvest`, and `days_in_fruiting` strictly from reliable actual endpoints (`NULL` whenever an endpoint is missing or unknown after correction).
- Exposes granular per-duration reliability flags (`inoculation_to_colonization_reliable`, `spawn_to_colonization_reliable`, `spawn_to_fruiting_reliable`, `fruiting_to_first_harvest_reliable`) and explicit exclusion reasons alongside `yield_measurements_available`, so an unknown `fruiting_start_at` excludes only fruiting-dependent durations (`spawn_to_fruiting`, `fruiting_to_first_harvest`) while preserving valid colonization durations and harvest yield observations on the same lot.
- **Historical data limitations**: Pre-migration 110 historical records that were previously corrected via manual `mp_lots_move` calls cannot retroactively distinguish whether an older `beganfruiting_at` or `FruitingStart` timestamp was recorded on-time or late; migration 110 does not perform bulk historical rewrites and preserves all existing historical timestamps unchanged.

## Shared cohort population

`mp_reporting_cohort(...)` is the single membership boundary, based on `v_reporting_cohort_lifecycle` and normalized dimension options. All cohort KPIs/charts/tables must share the same parameters. Supported date bases cover record creation, lifecycle start, receipt, processing, inoculation, full colonization, spawning, fruiting start, first/last harvest, contamination and terminal state. Ranges are inclusive lower/exclusive upper; invalid bases or reversed/empty ranges fail. Blank text filters are unfiltered; dimensions use exact case-insensitive equality and individual grain/substrate edges, never array-rendering substrings.

The UI stores one applied filter snapshot when **Apply Cohort Filters** is pressed. Reports are manual, initially idle and surface query errors. Visible dimensions are date basis/range, category, Item, Strain, grain and substrate. Recipe, regulation and origin filters exist in the SQL contract but are not all exposed in the current UI. `species_strain` is the preserved strain label; there is no independent normalized species field.

Grain age at spawn uses source inoculation to output spawn; substrate age uses source processing to output spawn. Negative historical deltas remain flagged. A known contamination outcome can count without a dated milestone; duration remains null when the timestamp is unknown.

Yield by Cohort Month sums eventual actual Harvest-event weights but groups them by the selected cohort-basis month. Contamination incidence uses the same population/month basis. Do not present these as physical output by harvest month. Distributions retain sample counts and missing-data scope; the lot-inspection table is bounded to 100, not a complete export of every cohort record.

## Inventory scope and temporal limits

`v_reporting_product_inventory` centralizes active/terminal state. Normalized terminal tray state and terminal locations exclude Products independently from expiration. A Product can be active and expired. `mp_reporting_inventory_expiration_status(...)` classifies expired/expiring/current/unknown using an explicit as-of date/horizon; it does not retire stock.

`mp_reporting_product_inventory(...)` provides shared exact filters for scope/category/Item/Strain/location/expiration. Unknown location is a represented bucket, not a dropped join. All Product tables/KPIs use that filter contract. The in-process Lot stage summary derives independently from `v_reporting_lot_inventory` and is not filtered by finished-Product selectors.

An as-of expiration calculation cannot reconstruct historical mutable tray state/location. Snapshot audit counts are not reproducible live historical inventory after operations change those fields. Preserve data-origin/quality flags and actual source precedence rather than normalizing away inconvenient records.

Sources are migrations 036–039, lineage extension 043, corresponding SQL tests including `040_reporting_integration_smoke.sql`, current Appsmith bindings and `scripts/reporting_appsmith_check.py`. Original audit facts and complete earlier measure explanations remain preserved in the [source archive](../archive/README.md).
