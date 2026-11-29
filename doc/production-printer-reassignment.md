# Production label printer reassignment — #127

All existing 4 × 2 lot, product, tray and fresh mushroom labels use the installed
`ZEBRA` route. This is a compatibility token for production media, not a new printer
service. The JD-268BT is reserved for later carrier-issued 4 × 6 shipping labels.
No label rendering, stock, queue retry or driver fallback code changes here.

Main at `80aeb1d` already contains the two production-only commits' behavior:
Ecwid accepts PAID creations/transitions and Appsmith uses `http://n8n:5678/webhook`.
Their ancestry diverges, but neither operational fix needs to be reapplied.

## Deployment after authorization

Do this on isolated staging first. Back up the database and both daemon env files.
Stop both tray and Zebra daemon services and let in-flight work finish. Keep the
former tray service stopped. Apply only the incremental migration to an installed
database; never rebuild it from the baseline scripts.

```sh
psql "$MP_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f schema/pgsql/065_production_printer_routing.sql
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

## Acceptance and rollback

Synthetic routing tests cover freezer_tray, fresh_tray, fresh_mushrooms, other
products and lots. Existing QR/label tests exercise unchanged field handling.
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
