# Reporting contracts

The current Reporting page has three supported modes: Lifecycle Trace, Cohort analytics and Inventory Snapshot. The checker and database tests enforce that current implementation; archived prototype audits describe earlier states.

## Lifecycle and lineage

`v_reporting_lot_lifecycle` is one row per Lot. It combines direct lifecycle fields with dated Events under explicit milestone precedence. Direct fields remain canonical when available; event timestamps, provenance, mismatches and quality flags remain visible. Record creation time is not universally the physical beginning of migrated material. Missing/undated events do not become fabricated dates. Harvest-event weights and flush aggregates provide evidence where direct tray timestamps are historically incomplete.

`v_reporting_lot_lineage` exposes explicit adjacent source/parent, grain/substrate and resulting Product relationships, including Product-to-returned-Lot edges. Do not infer ancestry from equal strain, Item or date. Timeline detail works for canonical rows without an Event ID. The UI is adjacent traversal, not a promised radial full-lineage visualization.

## Lifecycle timestamp provenance and forecasting eligibility (migration 110)

State corrections recorded through `mp_lot_correct_lifecycle_state` separate **correction discovery time** (`corrected_at`, `LifecycleStateCorrected.timestamp`) from **actual biological transition time** (`actual_transition_at`, `actual_transition_time_known`). When the actual transition date is unknown, `lots.beganfruiting_at` is left untouched and no `FullyColonized` or `FruitingStart` event is emitted; `v_reporting_lot_lifecycle` also defensively ignores any milestone event flagged `actual_transition_time_known = false` or `timestamp_provenance = 'correction_discovery_unknown_actual'` and appends explicit `quality_flags` (`lifecycle_state_corrected_unknown_fruiting_start`, `lifecycle_state_corrected_unknown_fully_colonized`, `lifecycle_state_corrected_unknown_transition_time`).

`public.v_reporting_lot_timestamp_provenance` (plus `public.mp_lot_milestone_is_reliable_for_forecast(lot_nocopk, duration_kind)`) provides the canonical contract for `#90` historical forecasting and `#87` reporting consumers:

- Classifies each milestone timestamp (`inoculated`, `spawned`, `fully_colonized`, `fruiting_start`, `first_harvest`) as `recorded`, `verified_correction`, `unknown_after_correction`, or `missing`.
- Computes `days_inoculation_to_fully_colonized`, `days_spawn_to_fully_colonized`, `days_spawn_to_fruiting`, `days_fruiting_to_first_harvest`, and `days_in_fruiting` strictly from reliable actual endpoints (`NULL` whenever an endpoint is missing or unknown after correction).
- Exposes granular per-duration reliability flags (`inoculation_to_colonization_reliable`, `spawn_to_colonization_reliable`, `spawn_to_fruiting_reliable`, `fruiting_to_first_harvest_reliable`) and explicit exclusion reasons alongside `yield_measurements_available`, so an unknown `fruiting_start_at` excludes only fruiting-dependent durations (`spawn_to_fruiting`, `fruiting_to_first_harvest`) while preserving valid colonization durations and harvest yield observations on the same lot.
- **Historical data limitations**: Pre-migration 110 historical records that were previously corrected via manual `mp_lots_move` calls cannot retroactively distinguish whether an older `beganfruiting_at` or `FruitingStart` timestamp was recorded on-time or late; migration 110 does not perform bulk historical rewrites and preserves all existing historical timestamps unchanged.

## Historical lifecycle forecasting (migration 121)

`v_forecasting_lot_ancestry` walks explicit inoculation ancestry only (an explicit source lot and an explicit grain input), cycle-safe and bounded to depth 8. `v_forecasting_lot_identity` is the cultivation identity a forecast matches on for every lot: strain, target Item, recipe, a component signature, the explicit source lot, its medium and vendor, the explicit grain and substrate input Items, and that ancestry. The component signature prefers recorded `lot_recipe_components` rows and otherwise falls back to the materialized recipe; the two signature kinds never compare equal, so a mixed-component output cannot claim an exact single-recipe match.

`v_forecasting_lot_observations` is one row per **completed** duration: `inoculation_to_colonization`, `spawn_to_colonization` and `fruiting_to_first_harvest`. Eligibility is the migration 110 contract: an observation appears only when the duration exists, is non-negative and its per-duration reliability flag is true, so a lot that contaminated before Fully Colonized contributes nothing and a duration excluded by a state correction does not remove the other valid durations of the same lot.

`mp_forecast_duration(lot, duration_kind, as_of)`, with `mp_predict_colonization(lot, basis, as_of)` and `mp_predict_first_flush(lot, as_of)` over it, is the `historical_cohort_v1` model. It tries cumulative match tiers from the most specific (`strain+medium+components+source_medium+vendor+ancestor+source_lot`) down to `strain+medium`, and uses the first tier holding at least the configured minimum observations. Strain and target medium are in every tier, so a mixed-strain output with no single strain returns unknown rather than a species-wide guess; a spawn forecast additionally requires the same explicit grain and substrate input sets. The statistic is the median with quartiles. Confidence is `tier weight + sample support − dispersion penalty`, clamped to 0–100: the tier weights are cumulative so a stronger match never scores lower, support rises with the sample size and saturates, and the penalty follows the inter-quartile spread relative to the median so one extreme observation cannot dominate. The answer carries `match_tier`, `sample_count`, `median_days`, `p25_days`, `p75_days`, `iqr_days`, `support_points`, `dispersion_penalty`, `excluded_unreliable_count` and the effective settings, so a confidence value can be explained months later.

An absolute `anticipated_date` is produced only for the colonization forecasts. First flush stays a duration measured from an actual Fruiting Start. An empty or below-threshold cohort returns `status = unknown` with a reason and no number; forecasting switched off returns `status = disabled`.

Operational policy lives in `application_settings` (`forecasting.enabled`, `forecasting.colonization_min_observations`, `forecasting.first_flush_min_observations`, `forecasting.minimum_confidence_to_display`, `forecasting.history_window_days`), registered as prospective by migration 108 and marked implemented by 121. Model coefficients are versioned SQL, not settings, so `historical_cohort_v1` keeps one reproducible meaning.

Staged, not implemented here: persisting a forecast and its provenance on the lot at inoculation and Spawn to Bulk, the `vc_lots` label fields and the print-daemon lines. Because the layer is read-only, a forecast calculated today is not yet retained for later accuracy analysis; persistence at workflow time is what makes prediction-versus-actual comparison possible and belongs with that change.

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
