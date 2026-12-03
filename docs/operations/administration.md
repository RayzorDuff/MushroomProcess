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

## Record personnel observations

**Personnel - Reviews** records one observation at a time. Select the person, source, note type and category, write a factual summary and optional detail, choose intended visibility/follow-up and **Save Entry**. Review recent entries to avoid duplicating a note. Record observable behavior and context, including positive observations as well as coaching.

The database retains the entered-by identity snapshot and links the shared operator subject where available. Appsmith permissions and database grants must protect personnel information; manager-only/shared visibility values do not independently enforce access. Review packets, employee self-service, reminders, acknowledgment and future OrgWorks transfer are outside this baseline. Do not claim those future uses as current interfaces.
