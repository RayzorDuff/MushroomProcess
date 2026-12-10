# Local print-daemon source

`print-daemon.js` polls a reviewed print queue, renders production labels/PDFs, submits to the configured OS printer and writes processing/audit state. PostgreSQL-backed installations use NocoDB v3: read computed `vc_print_queue`, write base `print_queue`. Legacy Airtable mode remains in code and is the default if backend selection is omitted.

The adjacent PowerShell helpers start/stop foreground instances or manage NSSM Windows services. macOS/Linux foreground submission uses CUPS `lp`; printer/media options are driver-specific. Multiple instances need distinct identities, routes and private env files. Production labels share the `ZEBRA` route; see the [routing procedure](../docs/operations/printing.md#production-printer-routing). `printed_at` is daemon-owned; spool acceptance is not proof of physical completion.

Use [printing operations](../docs/operations/printing.md) for setup, private configuration, QR behavior and deliberate retries. `--env-file` selects private config; `--check-config` resolves backend/table configuration and exits without claiming jobs. Ordinary polling and LP_DRY_RUN can still alter queue state, so testing needs a separate synthetic queue. The optional shipping-only consumer handles persisted 4 × 6 PDFs, not postage purchase. See [shipping labels](../docs/operations/printing.md#shipping-labels).

The adjacent `tests/` cover queue hydration, routing and label contracts. Keep failed PDFs, logs, tokens and printer-host configuration private.
