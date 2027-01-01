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

## Production printer routing

All production lot, product, freezer tray and fresh mushroom labels share the `ZEBRA` queue route and 4 × 2 media. The JD-268BT is reserved for carrier-issued 4 × 6 labels; this routing change does not enable shipping. Preserve the separate sterilizer sheet printer.

### Deployment after authorization

Do this on isolated staging first. Back up the database and both daemon env files.
Stop both tray and Zebra daemon services and let in-flight work finish. Keep the
former tray service stopped. Apply only the incremental migration to an installed
database; never rebuild it from the baseline scripts.

```sh
psql "$MP_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f schema/pgsql/migrations/archive/v1.5.0/065_production_printer_routing.sql
```

Use `QUEUE_VIEW=Queue_All`, `PRINT_TARGET_VALUE=ZEBRA`, and the installed spooler
name for `PRINTER_NAME` (normally `Zebra GK420t`). Remove filters that exclude trays.
Preserve the existing 4 × 2 media, orientation, sheet printer and rendering settings.
For NocoDB v3 refresh its external-view metadata if necessary. Recheck configuration:

```powershell
node .\print-daemon\print-daemon.js --env-file .env.labels --check-config
```

Start just the Zebra production instance. The old `TRAYS` Appsmith filter will be
empty; use All or Zebra. Airtable is retained compatibility only: if it is still in
use, update its computed routing to ZEBRA before enabling this daemon version.

### Acceptance and rollback

Physical acceptance is pending explicit authorization: verify tray, fresh, lot,
standard and info labels on Zebra, scan barcodes, force a printer error, then retry
the same job through the existing queue action. Confirm JD-268BT receives no jobs.
Queue `Printed` means driver submission, not confirmed physical output.

To roll back, stop the daemon, run the scoped SQL below and restore both prior env
files and the previous daemon version. The SQL refuses to overwrite later view
changes. Restart the former services only after their old routing is restored.

```sh
psql "$MP_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f schema/pgsql/rollback/065_production_printer_routing.sql
```

## Packing slips

The daemon that prints Sterilizer Sheets can also print US Letter packing slips on `STERI_SHEET_PRINTER`. Set
`PACKING_SLIPS_ENABLED=true`, `PACKING_SLIP_API_URL` and `PACKING_SLIP_API_KEY`. Jobs come from their own authenticated endpoint, not
from `print_queue`, so a label printer can never receive one. See [Packing slips](commerce.md#packing-slips) for set-up and recovery.

## Shipping labels

Use a dedicated `.env.shipping` with `DAEMON_INSTANCE_ID=shipping`, `SHIPPING_ONLY=true`, `SHIPPING_PRINT_ENABLED=true`, `ENABLE_STERI_SHEETS=false`, and `SHIPPING_PRINTER_NAME` matching the installed 4 × 6 printer. Shipping-only mode skips production queue polling. Set the private shipping API URL and key before starting normal polling; `--check-config` validates configuration without claiming jobs. `--test-shipping-label` prints one clearly marked synthetic 4 × 6 PDF through the same validation and submission path, without contacting the shipping API or purchasing postage. Stop the shipping instance before running this command. Preserve production dimensions and configure the driver for portrait 4 × 6 media. Open the shipping attempt in Print Queue and use its dedicated recovery and reprint controls to preserve the attempt history and saved label. Driver submission is not physical confirmation. See [shipment configuration and recovery](commerce.md#shipment-preparation-and-handover).

For soft JADENS output, use the synthetic 4 × 6 test label to check the
shipping printer with the installed thermal stock. Verify the driver uses
100% scale, then adjust density and speed in the printer driver and scan
the test barcode after each change. Keep these settings specific to the
shipping printer.
