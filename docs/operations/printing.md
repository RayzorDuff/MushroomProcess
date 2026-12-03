# Labels and printing

Database actions create queue records; the local print daemon renders and submits labels. `printed_at` belongs to the daemon when it processes a job, not to enqueue logic. The UI and operating-system spooler cannot prove that a physical label attached to a package is correct.

## Inspect the queue

On **Print Queue**, refresh and filter by status, target, source kind or label type; use **Errors only** to investigate failures. Inspect the intended Lot/Product, routing target and error before **Requeue Selected** or **Apply Status**. Requeue can cause another physical print. Do not mark Printed merely to clear an error, and do not replay the entire queue after recovery.

Production labels generally use 4×2-inch media. LC syringe output can render cuttable mini-panels; Sample/package labels use their own dense layout. Product company information can produce a second label. Sterilizer sheets use a separate letter-size printer. These are production labels, not a carrier postage implementation.

## Configure a daemon

Run the Node.js daemon on a reviewed printer host. Install the modules used by source (`dotenv`, `axios`, `pdfkit`, `qrcode`; Windows printing additionally uses the supported PDF helper). Install the pinned daemon dependencies with `npm ci --prefix print-daemon --ignore-scripts` from the repository root; review them on an isolated host before production adoption.

For current PostgreSQL printing, select NocoDB mode explicitly: `DB_BACKEND=NocoDB`, `NOCODB_API_VERSION=v3`, the private `NOCODB_URL`, token and `NOCODB_BASE_ID`. The daemon otherwise defaults to legacy Airtable mode. Base ID is the first ID after `/api/v3/data/` in the API snippet. Prefer metadata auto-resolution; if metadata permission is unavailable configure exact table IDs privately.

Read computed label data from `vc_print_queue`, but write status/audit fields to writable `print_queue`, using the actual writable ID field (the normal PostgreSQL mapping is `nocopk`). Sterilizer sheets use `vc_sterilization_runs`/`vc_lots` where available. Manual IDs and view filters must match this installation, not values copied from historical examples.

Set a unique `DAEMON_INSTANCE_ID`, intended `PRINT_TARGET_VALUE`/queue filters and exact OS `PRINTER_NAME`. Multiple instances must not compete for the same route/printer. Set `ENABLE_STERI_SHEETS=false` on a labels-only instance. Select dimensions and driver-specific CUPS options after inspecting the printer; a successful `lp` exit means submitted to the spooler, not physically completed.

From `print-daemon/`, check private configuration before polling:

```bash
node print-daemon.js --env-file .env --check-config
```

This contacts NocoDB for table resolution but does not claim/change jobs. Once an administrator approves the configured printer route, foreground polling is `node print-daemon.js --env-file .env`; Windows service helpers remain adjacent to source. Polling can claim/update jobs and print. `LP_DRY_RUN` suppresses physical CUPS submission, not necessarily all queue-state mutation; use a synthetic isolated queue when testing.

## QR routing and failures

Labels derive stable Product/Lot scan identifiers, not old Airtable public-link fields. Configure a reviewed `QR_RESOLVER_BASE_URL` for the environment and the corresponding authenticated/internal versus public routing. The resolver needs published Appsmith Lot/Product destinations and provider mappings. Missing/ambiguous mappings must fail visibly rather than route arbitrarily. Label creation does not prove every public QR route is accepted.

If output is missing, inspect queue status, NocoDB access, read/write table identities, exact printer name, media and OS job/error state. Preserve failed PDFs/logs privately. Resolve the cause before a deliberate retry; a spooler retry and a new queue job can both print the same label.

## Shipping labels

Shipping printing is disabled by default. Use the private shipping webhook, distinct restricted daemon credentials and installed 4 × 6 printer name. The carrier PDF is a one-page portrait passthrough with SHA-256 and media validation; preserve production label dimensions. Shipping claims are atomic and separate from the generic production queue. Reprint persisted bytes through Shipment Preparation, never the generic Print Queue. Driver submission is not physical confirmation; confirm output and barcode before handover. See [shipment configuration and recovery](commerce.md#shipment-preparation-and-handover).
