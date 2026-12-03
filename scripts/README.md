# Repository maintenance utilities

Run these utilities from the repository root and review their CLI help/source before use.

| Utility | Responsibility |
| --- | --- |
| `pretty-json.mjs` | Intentional JSON export normalization; can preserve order or sort keys. |
| `sync_navigation.js` | Read-only --check/--dry-run or deliberate propagation of owned navigation fields. |
| `reporting_appsmith_check.py` | Read-only current Reporting widget/action/page parity contract. |
| `reporting_data_audit.py` | Read-only historical CSV analysis with explicit/derived as-of date; no live DB access. |
| `render_woo_fulfillment_page.py` | Scoped current Woo page export from the complete selected base. |
| Other fulfillment/cash renderers | Historical/scoped integration composition; not interchangeable full-app upgrade commands. |
| `ecwid_inventory_preview.py`, `ecwid_inventory_publish.py` | Reviewed shared-stock preview/publication contracts; publication can contact providers and change state. |
| `deploy_woo_fulfillment_assignment.sh` | Installation-specific guarded assignment rollout helper; not permission to rerun installed migrations. |
| `prepare_release.py` | Release preparation or --check against root VERSION/CHANGELOG/versioned notes. |
| `check_documentation.py` | Current links/anchors/shell syntax and original source/release archive integrity. |

[Development](../docs/DEVELOPMENT.md) documents supported checks and ownership. [Reporting specification](../docs/engineering/specifications/reporting.md) defines audit interpretation. Preserve private receipts/logs and inspect side effects before running a utility; a filename containing preview, test or dry-run is not itself proof of production safety.
