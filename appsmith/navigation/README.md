# Navigation source contract

`navigation_manifest.json` stores logical groups, labels, ordering, enabled state and existing Appsmith page/slugs. An enabled destination must match both published and unpublished definitions in the canonical export. Disabled future destinations with null page/slug are not shipped pages.

Groups render no control for zero enabled items, a direct button for one, and a menu for multiple. Changing a label does not authorize changing a stable page name or slug. The native Appsmith navbar remains disabled; `navMainNavigation` is the supported replacement.

From the repository root, `node scripts/sync_navigation.js --check` validates without writing and `--dry-run` previews changes. Run without either only after an intentional manifest change. Synchronization owns group buttons and required dynamic binding/trigger metadata, preserves widget IDs/keys/geometry and surrounding page content, and refuses missing/duplicate navigation widgets. Comparison is structural so import/export property ordering is not drift.

See [Development](../../docs/DEVELOPMENT.md) and [application maintenance](../../docs/operations/application-maintenance.md) before export/promotion.
