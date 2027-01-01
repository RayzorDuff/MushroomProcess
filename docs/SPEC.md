# Maintained specifications

Use these contracts with actual implementation definitions and tests. User actions belong in the [User guide](USER_GUIDE.md); rollout evidence belongs in the archive.

| Contract | Reference |
| --- | --- |
| Schema ownership, identities, reads/writes and migration ordering | [Database](engineering/specifications/database.md) |
| Material lineage, lifecycle transactions, recipes, labels and reconciliation | [Production](engineering/specifications/production.md) |
| Canonical lifecycle, cohort and inventory reporting | [Reporting](engineering/specifications/reporting.md) |
| Provider identities, admission, shared inventory, assignment and financial boundaries | [Commerce](engineering/specifications/commerce.md) |

Proposed, not implemented — contracts an implementation must meet, with their tests and operator gates: [native Appsmith Git source](engineering/specifications/appsmith-git-source.md) (#219), [organization packaging profiles and lineage identifiers](engineering/specifications/packaging-profiles.md) (#89), [image attachments](engineering/specifications/image-attachments.md) (#13).

Do not weaken validation, fingerprint/rollback guards, stock ownership or receipt uniqueness to accommodate a documentation example. Generated Airtable-era field maps describe retained source metadata, not every current PostgreSQL column. Exact SQL, actual Appsmith bindings and workflow definitions take precedence over archived statements about future phases.
