# Appsmith application source

`MushroomProcess.json` is the canonical complete application import/review artifact. It contains both published and unpublished page/action definitions. The `navigation/` manifest owns logical menus while stable existing page names/slugs retain deep-link identity. The native navbar stays disabled in favor of the custom navigation.

Scoped source includes `woo_fulfillment_ui.js`, other operation JS, overlays and the repository renderers. Use the complete current export as the base; historical allocation/packing renderers are not interchangeable replacements for the current Fulfillment page. Keep unrelated cultivation/extraction/reporting pages and datasource IDs unchanged.

Use [application maintenance](../docs/operations/application-maintenance.md) for import/update and private binding procedures. [User guide](../docs/USER_GUIDE.md) documents actual pages; [Development](../docs/DEVELOPMENT.md) covers normalization, navigation and checks. Earlier `spec/` planning files were archived after confirming no runtime consumer; use the consolidated lookup rather than recreating obsolete planned pages.

Internal writes call canonical PostgreSQL functions; current Woo search/assignment are prepared direct SQL, while Woo order metadata/order links use n8n. Stable `lot`/`product` query parameters focus a record without automatically mutating it. Preserve these contracts and both page states when exporting.

```bash
python3 -m json.tool appsmith/MushroomProcess.json >/dev/null
node scripts/sync_navigation.js --check
python3 scripts/reporting_appsmith_check.py
```

These checks are read-only; import/publish and isolated browser acceptance are separate operations.
