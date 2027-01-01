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

## Shared cohort population

`mp_reporting_cohort(...)` is the single membership boundary, based on `v_reporting_cohort_lifecycle` and normalized dimension options. All cohort KPIs/charts/tables must share the same parameters. Supported date bases cover record creation, lifecycle start, receipt, processing, inoculation, full colonization, spawning, fruiting start, first/last harvest, contamination and terminal state. Ranges are inclusive lower/exclusive upper; invalid bases or reversed/empty ranges fail. Blank text filters are unfiltered; dimensions use exact case-insensitive equality and individual grain/substrate edges, never array-rendering substrings.

The UI stores one applied filter snapshot when **Apply Cohort Filters** is pressed. Reports are manual, initially idle and surface query errors. Visible dimensions are date basis/range, category, Item, Strain, grain and substrate. Recipe, regulation and origin filters exist in the SQL contract but are not all exposed in the current UI. `species_strain` is the preserved strain label; there is no independent normalized species field.

Grain age at spawn uses source inoculation to output spawn; substrate age uses source processing to output spawn. Negative historical deltas remain flagged. A known contamination outcome can count without a dated milestone; duration remains null when the timestamp is unknown.

Yield by Cohort Month sums eventual actual Harvest-event weights but groups them by the selected cohort-basis month. Contamination incidence uses the same population/month basis. Do not present these as physical output by harvest month. Distributions retain sample counts and missing-data scope; the lot-inspection table is bounded to 100, not a complete export of every cohort record.

## QR usage analytics, minimization and retention (migration 122)

Migration 030 records one `qr_scan_log` row per public QR request, successful or failed, with the Product or Lot identity, the resolver outcome, the destination, the ecommerce mapping and a scan-time snapshot of company, Item, Strain, location, regulation and status. That snapshot is what reporting reads, so a later inventory move or mapping change cannot rewrite a past report. Cookies and authorization headers are never recorded.

`v_qr_scan_analytics` is the minimized projection reporting uses. It carries the outcome, the scan-time snapshot, country, region, city, timezone, metro, the parsed browser, operating system and device, and a masked client network (IPv4 `/24`, IPv6 `/48`) from `mp_qr_mask_client_ip(inet)`. It deliberately omits the visitor address, the forwarded-for chain, coordinates, the postal code, the Cloudflare ray, the full user agent, the referrer, the accepted language, the raw query and the destination URL.

`mp_qr_analytics_rows(...)` is the single filter boundary: date range (inclusive lower, exclusive upper), entity type, company, Item, Strain, inventory identifier, route kind, resolution status, success, country, region, city, browser, operating system and device. Blank text filters nothing; text matches are exact and case-insensitive; a reversed range fails. `mp_qr_analytics_summary(...)`, `mp_qr_analytics_series(...)` (hour, day, week or month), `mp_qr_analytics_breakdown(dimension, ...)` and `mp_qr_analytics_recent(...)` all apply it, so four reports of one selection always describe the same population.

**Access and minimization policy.** Geography breakdowns fold groups below `qr_analytics.min_geography_group_size` into one suppressed bucket, reported as `suppressed_scans` and `suppressed_groups`, so a single scan from a small place is not a row in a report; operational dimensions such as resolution status are never suppressed, because a single failure is exactly what a diagnosis needs. A detail row carries the masked network; the unmasked address is released only when the caller asks for it **and** holds the `settings.write` administrator boundary, and asking without it is refused rather than quietly downgraded. `qr_analytics.detail_rows_max` bounds the troubleshooting list, which is a diagnosis aid and not an export of the log.

**Retention policy.** `qr_analytics.raw_ip_retention_days` (default 30) is how long a scan keeps its identifying request detail; `qr_analytics.scan_log_retention_days` (default 0, unlimited) is how long the redacted record itself is kept. Neither expires by itself: `mp_qr_log_apply_retention(operator, dry_run, as_of)` is an explicit operator action that requires the administrator boundary, defaults to a dry run, and appends every run, dry or not, to `qr_scan_log_retention_runs` with the policy values in force. Applying it removes only the identifying detail of older scans, keeping the scan, its outcome, its inventory snapshot and its aggregate geography, so usage history survives the removal of personal data. Whole records are deleted only when a record retention is configured. Retention is not reversible; restore from backup if a policy was wrong.

Not implemented here: the **Reports - QR Usage** interface. These functions are the contract it will bind to.

## Inventory scope and temporal limits

`v_reporting_product_inventory` centralizes active/terminal state. Normalized terminal tray state and terminal locations exclude Products independently from expiration. A Product can be active and expired. `mp_reporting_inventory_expiration_status(...)` classifies expired/expiring/current/unknown using an explicit as-of date/horizon; it does not retire stock.

`mp_reporting_product_inventory(...)` provides shared exact filters for scope/category/Item/Strain/location/expiration. Unknown location is a represented bucket, not a dropped join. All Product tables/KPIs use that filter contract. The in-process Lot stage summary derives independently from `v_reporting_lot_inventory` and is not filtered by finished-Product selectors.

An as-of expiration calculation cannot reconstruct historical mutable tray state/location. Snapshot audit counts are not reproducible live historical inventory after operations change those fields. Preserve data-origin/quality flags and actual source precedence rather than normalizing away inconvenient records.

Sources are migrations 036–039, lineage extension 043, corresponding SQL tests including `040_reporting_integration_smoke.sql`, current Appsmith bindings and `scripts/reporting_appsmith_check.py`. Original audit facts and complete earlier measure explanations remain preserved in the [source archive](../archive/README.md).
