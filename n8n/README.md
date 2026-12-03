# MushroomProcess – n8n Workflows

This directory contains all n8n workflows used to orchestrate integrations between:

- Ecwid (order source)
- Clover (payment processor)
- PostgreSQL / NocoDB (primary operational datastore)
- Airtable (legacy compatibility only; deprecated after v1.1.0)
- Appsmith (UI layer via API endpoints)

---

## 🧠 Architecture Overview

Appsmith → n8n → PostgreSQL (current)
Airtable integrations remain legacy compatibility paths only.

n8n acts as:
- API layer for Appsmith
- Integration layer for Ecwid + Clover
- Reconciliation engine
- Reporting engine

---

## 📊 Current Workflows

### 1. Ecwid / PostgreSQL integration

Production Ecwid integration uses PostgreSQL-backed n8n workflows. A reviewed provider-neutral replacement is available but imports inactive:

- `MushroomProcess - Ecwid Order Updated - PGSQL`
  - receives Ecwid order webhooks;
  - persists orders through `mp_ecommerce_order_upsert(...)`.
- `MushroomProcess - Ecwid Catalog Sync - PGSQL`
  - runs hourly (and supports manual execution);
  - derives sellable Product/Lot inventory directly from PostgreSQL;
  - updates the matching Ecwid base Product or variation by exact SKU;
  - writes current Ecwid IDs, category, price, stock, public URL, and UPC back to `ecommerce`.
- `MushroomProcess - Commercial Inventory Sync - PGSQL` (new, imports inactive):
  - retains the exact Ecwid nodes and introduces a provider switch defaulting to Ecwid on;
  - combines the reservation-adjusted commercial snapshot with separate default-off ERPNext and WooCommerce branches;
  - ERP writes a non-ledger operational availability read model; Woo updates only reviewed hidden draft simple products on `shop-test.danks.store`;
  - do not activate the old and new hourly workflows together. See [RootedOps commerce operations](https://github.com/RayzorDuff/RootedOps/blob/main/docs/operations/commerce.md); the [original sync procedure](https://github.com/RayzorDuff/RootedOps/blob/v1.6.0/doc/commerce-inventory-sync.md) remains available at its immutable release revision.

The scripts under `integrations/ecwid` remain as Airtable-era reference/compatibility utilities and should not be scheduled in the PostgreSQL production path.

---

### 2. Clover Reconciliation Poller

The Clover reconciliation workflow:

1. Retrieves pending market orders from Airtable.
2. Retrieves Clover payments within a configurable time window.
3. Attempts automatic reconciliation using:
   - payment amount
   - timestamp proximity
   - tender type
4. Prevents reuse of Clover payment IDs already reconciled.
5. Flags unresolved orders for review.

#### Reconciliation States

| State | Meaning |
|---|---|
| reconciled | Clover payment matched automatically or manually |
| pending | No valid Clover payment found |
| needs_review | Multiple or ambiguous candidate payments |
| accounted | Manually resolved without Clover reconciliation |

#### Manual Reconciliation Actions

The Fulfillment interface supports:

##### Mark Cash / Accounted

Used for:
- cash market sales
- offline/manual transactions
- administrative overrides

##### Manual Match Clover Payment

Used when:
- duplicate payment amounts exist
- multiple Clover candidates exist
- operator confirmation is required

---

### 3. Daily Reconciliation Report
- Generates:
  - plain text report
  - PDF attachment
- Includes:
  - reconciled orders
  - unreconciled orders
  - unmatched Clover payments
  - Ecwid product tally
- Sends via email

---

### 4. Fulfillment API

The `MushroomProcess - Fulfillment API` workflow provides operational fulfillment services to the Appsmith interface.

#### Responsibilities

The workflow handles:

- fulfillment-ready order listing
- order detail retrieval
- inventory product search
- product assignment
- Clover reconciliation review
- manual reconciliation actions
- inventory state transitions

#### Fulfillment Order States

##### Website Orders

Website orders become fulfillment-ready when:

```text
payment_status = PAID
```

##### Market Orders

Market (`Sell on the Go`) orders become fulfillment-ready when:

```text
clover_reconciliation_status = reconciled
```

##### Reviewable Orders

Orders may remain visible in review mode when:

```text
clover_reconciliation_status IN ('pending', 'needs_review')
```

##### Accounted Orders

Cash/manual market orders may be resolved using:

```text
clover_reconciliation_status = accounted
```

This state indicates:
- payment handled manually
- no Clover card reconciliation required
- operationally resolved

#### Fulfillment Product Search

The fulfillment workflow excludes products located in:

- Shipped
- Consumed
- Compost
- Expired

This prevents reassignment of inventory already completed or discarded.

#### Fulfillment Assignment

When a product is assigned:

1. Product is linked to the ecommerce order.
2. Product storage location is updated to `Shipped`.
3. Duplicate assignment is prevented.

#### Endpoints for Appsmith:

##### `/fulfillment/orders/list`
Returns:
- fulfillment-ready orders needing product assignment
- fully assigned market orders that still need reconciliation
- completed orders for audit/history when no order-date filter is supplied
- supports:
  - farmers market orders
  - website orders (paid)
  - optional review inclusion for unassigned pending/needs-review market orders

##### `/fulfillment/order/detail`
Returns:
- full order detail
- parsed `items_json`

##### `/fulfillment/products/search`
Search available products by:
- `product_id`
- filters out shipped inventory

##### `/fulfillment/assign-product`
- links product → order
- moves product → `Shipped` location

---

## ⚠️ Key Rules

### ❌ DO NOT set Ecwid orders to PAID via API
- Causes duplicate Clover "External Payment"
- Clover is the source of truth for payments

### ✅ Payment Truth Model
- Clover = payment system of record
- Ecwid = order capture
- Airtable = reconciliation + fulfillment (temporary)

---

## 🔄 PostgreSQL replacements for Airtable nodes

These workflows duplicate the Airtable-backed workflows listed in MushroomProcess issue #37 and replace Airtable HTTP API nodes with n8n PostgreSQL nodes.

Generated workflows:

- `MushroomProcess - Clover Payment Reconciliation Poller - PGSQL.json`
- `MushroomProcess - Fulfillment API - PGSQL.json`
- `MushroomProcess - Daily Reconciliation Report Email + PDF - PGSQL.json`

The inactive `MushroomProcess - Clover Payment Reconciliation Webhook` was not duplicated because issue #37 explicitly marks it as `No Implementation - Not Used`.

## Import notes

1. Import the JSON files into n8n.
2. Assign your PostgreSQL credential to each `PGSQL - ...` node.
3. Keep the original Airtable workflows inactive during validation, or use distinct webhook paths before switching Appsmith/webhook callers.
4. Validate with non-production data first.

## Compatibility notes

The PGSQL nodes intentionally return Airtable-shaped JSON where downstream code expects Airtable responses, for example:

- list queries return `{ records: [{ id, fields }] }`
- detail/update queries return `{ id, fields }`

This minimizes workflow churn while removing Airtable API dependencies.


---

## 🧪 Environment Variables

```bash
AIRTABLE_BASE_ID=
AIRTABLE_API_TOKEN=
AIRTABLE_ECOMMERCE_ORDERS_TABLE_ID=
AIRTABLE_PRODUCTS_TABLE_ID=
AIRTABLE_LOCATIONS_TABLE_ID=

ECWID_STORE_ID=
ECWID_SECRET_TOKEN=

CLOVER_MERCHANT_ID=
CLOVER_API_TOKEN=

REPORT_FROM_EMAIL=
REPORT_TO_EMAIL=
REPORT_TIMEZONE=America/Denver
```


## Issue #12 provider-neutral commerce transition

The PostgreSQL Ecwid order webhook now emits both the legacy `ecwid_*` order identifiers and provider-neutral aliases (`provider`, `site_key`, `external_order_id`, `external_skus`). The PostgreSQL upsert persists both sets during the Ecwid transition.

The Airtable compatibility workflow remains legacy-safe by default. It only emits the provider-neutral alias fields when `AIRTABLE_PROVIDER_NEUTRAL_ECOMMERCE_FIELDS=true`; do not enable that flag unless matching Airtable fields have been created. PostgreSQL is the production path for this phase.

### Issue #12 Phase 1B: PostgreSQL → Ecwid catalog synchronization

`MushroomProcess - Ecwid Catalog Sync - PGSQL` replaces the catalog half of the former Airtable cron integration.

Required n8n environment variables:

```bash
ECWID_STORE_ID=
ECWID_SECRET_TOKEN=
```

The workflow uses the standard MushroomProcess PostgreSQL credential (`Postgres account 2`) and calls:

- `mp_ecommerce_ecwid_catalog_sync_candidates()` to derive current sellable inventory;
- `mp_ecommerce_reserve_upc(...)` when a listing needs a UPC;
- `mp_ecommerce_ecwid_catalog_sync_writeback(...)` after a successful Ecwid update.

Inventory is derived from `ecommerce.item_id`, optional `strain_id`, current Products, and current Lots rather than from Airtable-era `ecommerce.products` / `ecommerce.lots` link rollups. Products in terminal/exception locations such as Shipped, Expired, Consumed, Compost, Retired, or Missing or Lost are excluded. Lot availability follows the existing ecommerce status map (`Sterilized`, `Pasteurized`, `FullyColonized`, `Inoculated`) and excludes expired Lots.

Before activating the imported workflow, run:

```bash
node n8n/tests/ecwid_catalog_sync_pgsql_smoke.js
```

Then execute the workflow manually once and compare the candidate `desired_quantity` values with expected physical inventory before enabling its hourly schedule.

### MushroomProcess - QR Resolver - PGSQL

Issue #12 Phase 2 stable QR resolver. The production webhook is `GET /webhook/mushroomprocess/qr/resolve?i=PROD-...` (or `LOT-...`). RootedOps NGINX exposes that webhook as `https://qr.danks.store/r?i=...`, so printed QR codes never contain an n8n URL.

- Products are resolved by `mp_qr_resolve_inventory(...)` to the provider-neutral `ecommerce.public_url`; the redirect appends `mp_product=<PROD-ID>&source=qr`.
- Lots are validated in PostgreSQL and redirected to `$MP_APP_LOTS_URL` with `lot=<LOT-ID>&source=qr`. Phase 3 makes the Lots page consume that parameter and select the scanned Lot.
- Successful scans use HTTP `302` plus `Cache-Control: no-store` so a future Ecwid → WooCommerce migration does not strand previously printed labels.
- Unknown, malformed, unmapped, or ambiguous identifiers return controlled 4xx responses. Missing `MP_APP_LOTS_URL` returns 503 for Lot scans.

Run `node n8n/tests/qr_resolver_pgsql_smoke.js` before importing/publishing the workflow.

### QR resolver Product routing (Issue #12)

The QR resolver also reads these n8n environment variables:

- `MP_APP_PRODUCTS_URL` — static published Appsmith Products page URL used for fresh/freezer tray Products.
- `MP_REGULATED_BUSINESS_URL` — regulated organization base website used for regulated freeze-dried mushroom/capsule Products.

Normal saleable Products continue to resolve through provider-neutral `ecommerce.public_url`; Lots continue to use `MP_APP_LOTS_URL`.

### QR resolver scan analytics

The QR resolver records every request through `mp_qr_log_scan(jsonb)` before returning the redirect/error response. `qr_scan_log` preserves the requested Product/Lot identifier, resolver outcome, destination, company assignment and inventory metadata at scan time, plus client/browser/device information available from the HTTP request.

For requests proxied through Cloudflare, the workflow prefers `CF-Connecting-IP` as the visitor IP. Country is read from `CF-IPCountry`. Detailed city/region/postal/timezone/latitude/longitude fields are populated when Cloudflare's **Add visitor location headers** Managed Transform is enabled for the QR hostname/zone. When those headers are absent, the corresponding database fields remain null rather than performing a separate geolocation lookup.

The logging path intentionally does not store cookies or authorization headers. The full user-agent string is retained together with parsed browser, OS, and device-type fields for later aggregate reporting.
