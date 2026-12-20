# Changelog

Meaningful milestones are summarized here. The [complete original changelog](docs/engineering/archive/source/doc/CHANGELOG.md) retains every earlier entry and its wording; [release records](releases/README.md) preserve exact phase identities and provenance.

## [Unreleased]

- Run catalog requests automatically, so products are managed in Inventory & Commerce Mapping, ERPNext and WooCommerce without terminal steps (migration 099, #145, RootedOps #297). Product creation, link verification, reviewed publication, editorial checks and visibility changes are executed by RootedOps automatic processing scheduled through n8n. The page shows each request as submitted, queued, processing, completed, retry scheduled (attempt n of 5), needs review, failed, cancelled or waiting because automatic processing is not running. A banner reports whether processing is active, and **Refresh Status** reloads without changing the selected mapping. While a request is outstanding the page refreshes itself every 15 seconds for up to 10 minutes. ERPNext Item Groups refresh every 12 hours and on **Refresh Item Groups**, with the last refresh time and any failure shown. Visibility changes gain stale-claim recovery, bounded reconciliation and a reviewed **Cancel Visibility Change**. Messages that told operators to run a worker are replaced. Approval, publication, tax and activation safeguards are unchanged; a queued draft is never published or activated automatically.
- Report product readiness accurately in Inventory & Commerce Mapping with migration 098 (#145). The workflow checklist shows identity, canonical content, price, tax, visibility, publication, activation and storefront availability as separate tracks instead of marking earlier steps complete. Blocking requirements and advisory items are shown separately; activating with advisory items (such as unverified tax classification, which is never an exemption) requires acknowledging each, and the acknowledgement is recorded. A creation request declares the chosen visibility (hidden by default) with the operator's name, so it is no longer shown as undeclared. Link Existing with already-verified identities changes nothing. A reviewed **Request Publication** publishes a draft through the catalog request worker after ERPNext content and price are verified, separate from activation; **Check Editorial Content** compares without writing. Drafts offer an authenticated WooCommerce preview, and the public product page is unavailable, with the reason, until publication is verified.
- Fix *Request New ERP + Woo Drafts* failing with "trim is not a function" in Inventory & Commerce Mapping (#145). Appsmith number inputs return numbers; every product and link field is now normalised, and price and weight distinguish missing, zero or negative, non-numeric and over-precise values. Prerequisite checks and request preparation report unexpected errors on the page instead of failing silently. The ERPNext Item Group is chosen from ERPNext's leaf groups (read by the catalog request worker, never with ERP credentials in the browser), with a suggested group, loading, unavailable and stale states, and required confirmation. A persistent request-status line reports validation problems, refused submissions and the queued request's ID, attempt, live status and error.
- Stop never-linked mappings from blocking stock publication with migration 097 (#145). Disabling a mapping that provably never reached ERPNext or WooCommerce completes locally with recorded evidence instead of waiting forever for a WooCommerce read-back. Mappings already stuck can be cleared through a reviewed **Clear Stale Shutdown** action that re-checks the evidence and records the reason and cancelled request; anything that may exist remotely stays fail closed. Creation requests must name an Item Group from the latest ERPNext snapshot, and the request worker no longer claims shutdown requests it cannot process.
- Fix Inventory & Commerce Mapping failing to initialise in Appsmith ("Cyclic dependency, node was: CatalogMapping.selectedId") (#145). The selected mapping is now held only in the page store: selecting a row passes its ID to the page, and the table's default selection reads the store, so selection still survives drafts, updates, links, refresh, filters and returning to the view. The product-weight check no longer triggers Appsmith's "Confusing use of '!'" warning and still refuses zero, negative and non-numeric weights. Heat Treatment – In shows Refresh Lists beside Create Run again, and Refresh Lists runs only when clicked, removing the "Found a Promise() during evaluation" warning (#148). Appsmith export tests now check every page for reactive dependency cycles, asynchronous calls in data fields, handler registration and this lint rule.
- Complete the reviewed new-product workflow in Inventory & Commerce Mapping with migration 096 (#145). The page keeps the selected mapping by ID, shows the current stage, next action and every outstanding activation requirement, previews with a specification echo and conflicts, and separates *Create New ERP + Woo Drafts* from *Link Existing*. Draft creation and creation requests are idempotent, so a lost response cannot create a duplicate; drafts that duplicate a specification need a reviewed override, and mistaken drafts can be abandoned with their history kept. New products receive a stable generated SKU, ERP Item code and source key (operator overrides are checked). Link requests report "saved locally; verification pending" until the RootedOps worker verifies them, and interrupted requests are only reconciled, never re-created. Specification counts now match the stock pool: a blank status means Products only. Activation stays unavailable until readiness passes.
- Place the configured-treatment explanation on its own row on Heat Treatment – In so it no longer covers the Start Time label and input (#148).
- Configure the intended heat treatment per Item and recipe with migration 095 (#148). Coco coir/CVG and peat casing pasteurize; grain, hardwood and Masters Mix sterilize. The Sterilizer pages become Heat Treatment – In/Out: they show the configured treatment, require a reason and confirmation to override it, never preselect Sterilize, and complete runs once with the recorded treatment. Each run records the configured treatment, its source, any override reason and the confirming operator.
- Correct reviewed historical Lot treatment status (Sterilized ↔ Pasteurized) for exact Lot IDs. A correction requires an authorized reviewer, a preview, a reason and typed confirmation, and is protected against stale or duplicate submissions. It refuses reserved, assigned, dispatched or consumed Lots, keeps Lot identity, quantities and relationships, and records history without touching Woo products, mappings or ERPNext.

- Register every numbered PostgreSQL schema file in the ordered `schema/pgsql/migrations.json` (#186). The deploy helper, clean rebuild and test plan derive their sequence from it; validation refuses duplicate or reserved numbers, ambiguous order, missing state queries or tests, unregistered files, unknown or later requirements, edits to released migrations and collisions with the base branch, and the helper refuses installed state that is applied out of order.

- Declare WooCommerce catalog visibility (visible, catalog only, search only or hidden) per mapping with migration 094. Apply it through a reviewed, read-back catalog worker request, report unintended Woo changes and copy a verified direct add-to-cart link for simple products and fully specified variations. Visibility does not affect stock, the reviewed cohort, admission or fulfillment.

- Discover reviewed forward PostgreSQL migrations and matching isolated tests; verify installed state before applying, including manually applied migration 092.

- Enlarge the order number and recipient address on newly generated local delivery labels with migration 092. Existing print receipts stay unchanged.

- Clarify package readiness, confirm audited method changes, restore order scope from facility queues and flag assignment failures.

- Add guided admission decisions and five operational admission states to Product Fulfillment (`#170`): replace generic administrator-approval messages with human-readable status, redacted monetary summaries, typed business questions (owner gifts, approved promotional distributions, discretionary shipping exceptions), accessible tooltips, and server-enforced delegated decision submission (`Fulfillment_apiWooAdmissionDecision` on the existing `mushroomprocess-commerce-admission` datasource) via scoped renderer `scripts/render_woo_admission_decisions.py` and smoke suite `appsmith/woo_admission_decisions_smoke.js`, without modifying unrelated pages or requiring a new MP database migration.
- Implement USPS tracking persistence and carrier custody/delivery automation (`#166`), cross-order facility-queue discoverability and bulk manual carrier custody confirmation (`#169`), and shipping operational defect fixes (`#167`, `#168`, `#172`):
  - Make `public.mp_shipping_carrier_policy('{"action":"status"}')` genuinely read-only ahead of singleton initialization (`088_shipping_policy_readonly_and_roles.sql`) and add an opt-in `reviewed_direct_login` profile (`-v worker_login_profile=reviewed_direct_login`) to `066_shipping_verify_roles.sql`/`.inc` while preserving default `NOLOGIN` checks.
  - Decouple the read-only `--check-pickup-eligibility` probe from live pickup scheduling authorization and accept root-owned systemd `LoadCredential` files (`env_runtime.py`, `pickup.py`, `worker.py`).
  - Add durable USPS Tracking v3r2/v3 normalization (`integrations/shipping/tracking.py`, `089_usps_tracking_and_custody.sql`) distinguishing label creation, pre-advice, scheduled pickup, actual acceptance, in-transit, out-for-delivery, delivery, exceptions, and return-to-sender with timezone/precision preservation, non-regressive transitions, manual custody evidence preservation, explicit historical reconciliation, and independence from postage purchase authority.
  - Add server-validated cross-order `bulk_handover` manual carrier custody confirmation (`090_bulk_manual_custody_confirmation.sql`) with actual event time/date-only precision distinct from recorded-at time, optional supporting reference, explicit per-box results, explanatory facility-queue tooltips and accessible scope banners, logical scope retention across stages, and operator-visible tracking links across Shipment Preparation, Carrier Pickup, and Delivery and Completion (`appsmith/shipping_ops.js`, `appsmith/shipping_carrier_ops.js`, `appsmith/shipping_delivery_ops.js`, `scripts/render_shipment_operations.py`, regenerated `appsmith/MushroomProcess.json`).
- Harden Commerce Release B Appsmith UI, permanent ordinary USPS production shipping, and production Carrier Pickup (`#163`, `#165`, `#127`, `#144`): eliminate reactive dependency misuse across all six commerce/shipping Appsmith pages via store-scoped snapshots, monotonic refresh tokens, and page-specific `ShippingOps` modules (`shipping_ops.js`, `shipping_carrier_ops.js`, `shipping_delivery_ops.js`, `shipping_print_queue.js`, `carrier_pickup.js`, `catalog_mapping.js`, `woo_fulfillment_ui.js`); fix Print Queue modal button alignment, navigation button staggering, attempt table column widths, local order timestamp formatting, Billing customer vs. Shipping recipient distinction, and persisted package size display (`084_shipping_unit_display_size.sql` + `woo_fulfillment_orders.sql`); add permanent ordinary production USPS shipping policy with per-box/daily spend limits and administrative pause/drain (`085_production_shipping_policy.sql`, `scripts/shipping_carrier_policy.sh`); and extend grouped USPS Carrier Pickup to explicitly authorized production hosts with read-only `--check-pickup-eligibility` verification (`086_production_carrier_pickup.sql`).
- Support durable catalog tax readiness revocation (`083_catalog_tax_revocation.sql`) on failed participant observation or interrupted rollout while preserving immutable commit history and strict role isolation.
- Commit catalog tax readiness atomically across an enrolled channel and display synchronization failures in Mapping.
- Show ERP commercial tax review and storefront readiness in Inventory & Commerce Mapping, with opt-in activation fencing.
- Gate Appsmith publication on persistent datasource bindings and require confirmation for admission retry.
- Improve fulfillment unit selection, missing-stock diagnostics, carrier quote and purchase progress, current-box print confirmation, and manual pickup records (#144).

- Restore existing shipping attempts in Print Queue, make physical confirmation retry-safe, and record manual carrier pickup separately from handover (#127).

- Add the Inventory & Commerce Mapping workspace, restricted catalog roles and guarded lifecycle operations. Retain admitted orders and existing holds during listing disablement.
- Record the installed nominal one-ounce dried mushroom eligibility rule in migration 075.
- Preserve the selected shipment and saved package details, show per-box postage readiness and enable queueing of eligible purchased labels.

- Accept the private `shipping.env` credential delivered by systemd to the dynamic USPS worker (#127).
- Accept five-digit ZIP and ZIP+4 in shipment preparation and display the dedicated shipping printer target in Print Queue.
- Allow the reviewed Woo worker to confirm zero-balance reservations using separate ERP accounting evidence.
- Add grouped USPS TEM pickup scheduling, inquiry, rescheduling and cancellation to Carrier Pickup (#127).
- Add USPS TEM address/quote and approved label adapter with retrieval-only recovery of uncertain purchases; add separately authorized single-box production operation, durable carrier provenance and a production-only handover gate.

- Prefer stable Product and Lot business identifiers when hydrating print queue sources from NocoDB computed views. Keep Record ID lookup for links that lack a business identifier.

- Correct shipping Appsmith import metadata and use a separate shipping datasource. Verify installed migration 066 and shipping-role grants independently of synthetic lifecycle and print acceptance.

- Add staged shipment preparation, manual shipping records, separate 4 × 6 print attempts, actual handover and delivery tracking, preserving existing inventory assignments. Production browser, printer and carrier acceptance remain separate.

- Route tray and fresh production labels to the existing Zebra production queue, reserving the shipping printer for separate 4 × 6 media.

- Improve shipment preparation and box membership controls, add non-postage internal labels, and manage shipping confirmation and recovery in Print Queue.

## [1.4.0] - 2026-12-03

- Reconcile the product overview, installation, production user guide, administration and maintained engineering contracts under one docs/ tree.
- Preserve original source records and phase release notes with indexed hashes/revisions; remove obsolete doc/ and active page-planning copies after updating consumers.
- Move the canonical changelog and deployment inventory consumers atomically; add documentation/source/archive integrity checks. Application runtime artifacts remain unchanged.

## [1.3.0] - 2026-12-03

- Consolidate provider-neutral commerce admission, shared inventory publication and replay/partial-fulfillment safeguards.
- Add current Woo order/item selection, matching inventory search and atomic physical Product/whole-Lot assignment while retaining lineage and reservation integrity.
- Harden Product identifiers, fulfillment search/performance, prepared direct SQL and explicit environment-aware WordPress order links.
- Preserve cultivation, recipes, reporting and labeling; repair Products navigation registrations without changing action identity.
- Keep carrier handoff, financial posting and full provider lifecycle acceptance separate from assignment.

## [1.2.0] - 2026-08-13

- Establish a PostgreSQL/Appsmith operational baseline beyond the final Airtable reference, with recipe administration, reconciliation, stable QR routing and canonical reporting.
- Retain Ecwid/Clover compatibility while defining provider-neutral integration boundaries.

## [1.1.0] - 2026-08-05

- Preserve the final Airtable migration/parity boundary and the PostgreSQL operational foundation.

Detailed cultivation, harvest, printing and historical test/acceptance work remains in the original changelog rather than a competing current deployment chronology.
