# Recipes, reporting and personnel administration

## Maintain recipes

On **Recipes - Manage**, use **Recipes** to create/update metadata, structured Ingredients and ordered instruction sections. Select the row before editing; missing selection is not a numeric ID of zero. Legacy imported ingredient text remains read-only rather than being overwritten by structured editing.

**Ingredients** maintains the ingredient master, units and preferred source information. **Item Component Plans** maintains allowed/default components for an existing Item, including required Component Set for a multi-recipe Item. **Lot Component History** is read-only actual production history, not an editable recipe plan.

**Recipe Preview** has an independent recipe selection. Review quantities, nested/alternative ingredients and instructions, then use **Print** to download a self-contained HTML recipe sheet for browser printing/PDF. **Include Admin Notes** defaults off and affects both preview and print; inspect it before sharing. This print action is separate from inventory label printing and does not create stock.

## Use Reporting

**Lifecycle Trace** selects a Lot and shows normalized lifecycle milestones, timeline/event detail and explicit adjacent upstream/downstream relationships, including resulting Products and returned-Lot edges. Inspect provenance and quality flags when direct fields and events disagree. It is not an inferred full family tree based on matching names/dates.

**Cohort analytics** starts idle. Choose date basis, range, category, Item, Strain and grain/substrate inputs, then **Apply Cohort Filters**. All reports use the same applied filter snapshot; editing a selector does not partially update the cohort. Inspect summary, distributions, yield by cohort month, contamination incidence and the bounded cohort-lot table. Yield is attributed to the selected cohort-basis month, not automatically the physical harvest month. The Strain selector is a preserved strain label, not an independently normalized species taxonomy.

**Inventory Snapshot** separates active/terminal state from expired/expiring/current/unknown use-by classification. It defaults to active inventory and a 30-day expiring horizon; use **Refresh Snapshot** after changes elsewhere. Unknown locations remain represented. The in-process Lot-stage summary is independent of finished-Product filters. Changing an as-of date classifies expiration; it cannot reconstruct historical mutable storage/tray state.

Reporting is read-only. Correct inventory through the responsible operational action. Historical migration counts are scoped audit facts, not current production acceptance thresholds. Detailed precedence/filter rules are in [reporting specifications](../engineering/specifications/reporting.md).

## Review QR usage and apply its retention

The QR resolver records every public scan, successful or failed, with what the Product or Lot was at that moment. Usage reports read a minimized view of that log: outcome, company, Item, Strain, country, region, city, browser, operating system and device, and the network a request came from rather than the visitor's address. There is no QR usage page yet; the reports are PostgreSQL functions (`mp_qr_analytics_summary`, `mp_qr_analytics_series`, `mp_qr_analytics_breakdown`, `mp_qr_analytics_recent`) that share one filter selection.

Two things need a decision rather than a default:

- **How long identifying request detail is kept.** `qr_analytics.raw_ip_retention_days` (default 30 days) covers the visitor address, forwarded-for chain, coordinates, postal code, request ray, user agent, referrer, accepted language and raw query. `qr_analytics.scan_log_retention_days` (default 0) keeps the redacted record itself indefinitely, which is what makes long-term usage history possible.
- **How small a geography group may be shown.** `qr_analytics.min_geography_group_size` (default 1, every group shown) folds smaller groups into one suppressed bucket, so a single scan from a small place is not identifiable in a report.

Nothing is removed automatically. Run retention deliberately; the default is a dry run that only reports what it would do, and it needs the `settings.write` permission:

```sql
SELECT jsonb_pretty(public.mp_qr_log_apply_retention('admin@example.com'));            -- dry run
SELECT jsonb_pretty(public.mp_qr_log_apply_retention('admin@example.com', false));     -- apply
```

Every run, including a dry run, is recorded in `qr_scan_log_retention_runs` with the policy values in force. Applying retention cannot be undone.

## Record personnel observations

**Personnel - Reviews** records one observation at a time. Select the person, source, note type and category, write a factual summary and optional detail, choose intended visibility/follow-up and **Save Entry**. Review recent entries to avoid duplicating a note. Record observable behavior and context, including positive observations as well as coaching.

The database retains the entered-by identity snapshot and links the shared operator subject where available. Appsmith permissions and database grants must protect personnel information; manager-only/shared visibility values do not independently enforce access. Review packets, employee self-service, reminders, acknowledgment and future OrgWorks transfer are outside this baseline. Do not claim those future uses as current interfaces.

## Manage application settings

**Administration → Settings** (`Settings`) manages application-policy settings stored in PostgreSQL (`public.application_settings`) without editing code or deployment files for ordinary policy values.

- **Browse and filter**: Filter by logical group (`System`, `Forecasting`, `QR Context`, `Commerce`, `Payments`, `Printing`), search across keys/names/descriptions, or show only values modified from their defaults. Each row displays its current value, default value, operational status (`Implemented` vs. `Prospective`, `Read-only`, `Modified`, `Restart required`), last-changed timestamp, and operator.
- **Prospective vs. implemented settings**: Prospective settings (such as lifecycle forecasting thresholds, per-interface QR candidate grouping rules `qr_context.*`, or provider defaults) are registered in advance so future features consume one canonical registry. The `#204` QR scanning pages currently use their matching centralized local defaults in `appsmith/qr_scan_context.js` and do not yet read `qr_context.*` overrides from PostgreSQL at scan time, so those rows remain marked **Prospective**. Editing a prospective setting does not activate unimplemented commerce providers, payment processors, forecasting calculations, or runtime QR overrides.
- **Metadata-driven editing and validation**: Selecting a row displays its full description, constraints, and an editor matching its declared type (checkbox for boolean, dropdown for allowlisted values, numeric input with min/max bounds for integer/numeric, text input with format/URL validation, multi-select allowlist for QR context grouping dimensions, or structured JSON). Read-only settings cannot be edited or reset.
- **Save, reset, and change history**: Saving and **Reset to Default** write through validated PostgreSQL functions (`mp_settings_admin_action` → `mp_setting_set` / `mp_setting_reset`) with optimistic version checks (`expected_version`) so concurrent edits never silently overwrite each other. Every change appends an immutable record to `public.application_setting_history` with old value, new value, timestamp, normalized operator identity, and optional reason.
- **Write authorization**: Viewing settings does not grant write access. Write and reset operations are enforced at the PostgreSQL API boundary by `public.mp_setting_has_permission(operator, 'settings.write')` (fail-closed by default). Until full RBAC lands, the database owner grants or revokes `settings.write` via `public.mp_setting_grant_admin('<operator_email>', '<granted_by>', '<note>')` and `public.mp_setting_revoke_admin('<operator_email>')`; deactivating a linked `personnel_review_subjects` row immediately revokes write access.
- **Secrets and local configuration boundary**: Never store API tokens, passwords, private keys, provider credentials, or machine-local printer/path `.env` variables in application settings.

### Configure inventory reconciliation location-to-state mappings

Location-based lifecycle state checks during **Inventory - Reconcile** are controlled by:

1. Global switch `reconciliation.location_state_check_enabled` (`Inventory Reconciliation` group in **Administration → Settings**, default `true`, `implemented`).
2. Per-location mappings in `public.mp_reconciliation_location_state_policies` keyed by canonical `public.locations(nocopk)` (at most one mapping per physical location, with append-only audit history in `public.mp_reconciliation_location_state_policy_history`).

Initial seeded mappings (seeded idempotently without overwriting administrator overrides or deletions):

| Canonical location | Expected lifecycle state |
| --- | --- |
| `Dark Room` | `Colonizing` |
| `Fruiting Chamber` | `Fruiting` |
| `Fridge` | `Fridge` |

Locations without an enabled mapping retain existing reconciliation behavior without state prompts. Because `public.locations` is currently flat (no parent-child hierarchy), every mapped location requires its own explicit `location_id` row (`inheritance_mode = 'exact_location_only'`).

**Expected lot state by location**, at the bottom of **Administration → Settings**, lists every location that can have a mapping. Anyone who can open the page can read it; changes need the `settings.write` permission and apply to the next reconciliation check. They never change existing lots or events.

1. Select the location. Locations without a mapping show **Not mapped**.
2. Choose **Expected state**, set **Enabled**, and optionally enter notes and a reason. Then use **Save Mapping**.
3. To pause a check, clear **Enabled** and save. To delete the mapping, tick **Confirm removal** and use **Remove Mapping**.

If somebody else changed or created the mapping since you loaded the page, nothing is saved and the page reloads. Check the new values and save again. **Location mapping history** shows who changed what and why. Saved notes can be replaced but not cleared.

The database owner can use the same functions in SQL:

```sql
-- List current mappings and available non-terminal locations:
SELECT public.mp_reconciliation_location_state_list(true, true);

-- Add or update a fourth location (e.g., Fruiting Chamber (Trailer)) by canonical location_id:
SELECT public.mp_reconciliation_location_state_admin_action(jsonb_build_object(
  'action', 'upsert',
  'location_id', (SELECT nocopk FROM public.locations WHERE name = 'Fruiting Chamber (Trailer)' LIMIT 1),
  'expected_status', 'Fruiting',
  'enabled', true,
  'operator', 'admin@example.com',
  'reason', 'Enable fruiting state check for trailer chamber'
));

-- Disable or delete a mapping:
SELECT public.mp_reconciliation_location_state_admin_action(jsonb_build_object(
  'action', 'disable',
  'location_id', 25,
  'expected_version', 1,
  'operator', 'admin@example.com',
  'reason', 'Temporarily pause state check during reorganization'
));
```
