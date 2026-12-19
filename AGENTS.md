# MushroomProcess development instructions

## Integration architecture (normative)

Follow the [RootedOps integration architecture specification](https://github.com/RayzorDuff/RootedOps/blob/main/docs/engineering/specifications/integration-architecture.md) for all new or materially changed integrations. External means an independent application even on the same host (including ERPNext and WordPress/WooCommerce). Appsmith uses guarded owning-database operations internally; external business orchestration defaults to n8n. Preserve durable domain state, native application logic, authorization and idempotency. New standalone cross-application workers/timers or bypasses require documented justification and explicit operator approval before implementation. Specialized hardware/infrastructure workers remain appropriate. Provide remotely accessible correlated diagnostics and safe resume; use configurable authenticated API boundaries. Existing drift is tracked in [RootedOps #293](https://github.com/RayzorDuff/RootedOps/issues/293); do not undertake unapproved migrations or production changes.

## Scope and ownership

MushroomProcess owns cultivation, production, inventory lineage, PostgreSQL operations, its Appsmith export, n8n workflows and local label tooling. RootedOps owns shared hosting/recovery and authenticated commerce/accounting adapters. ERPNext owns commercial content/accounting; SignatureGate and SignatureGate-Appsmith retain participant/application UI ownership. Do not import unfinished runtime branches during documentation work.

## Find the source of truth

Start at [docs/README.md](docs/README.md), [Architecture](docs/ARCHITECTURE.md) and [SPEC](docs/SPEC.md). Actual implementation lives in `schema/pgsql/`, `appsmith/MushroomProcess.json`, its scoped JS/overlays/renderers, `appsmith/navigation/navigation_manifest.json`, `n8n/workflows/` and `print-daemon/`. Airtable code/exports and source archives are provenance, not current development authority. Inventory/disposition and review records are under engineering context.

## Database and application changes

Use additive exact-named migrations with guarded prerequisites and focused tests. Never renumber applied migrations or conflate the two `051_*` files. Never replay destructive baselines, personnel rebuild SQL or installed assignment migration 064 over existing data. Do not use the historical CSV loader as a seed. Business operations belong in one PostgreSQL transaction with validation, events, lineage and queueing; preserve shared stock locks, role boundaries, retries and immutable receipts.

The committed Appsmith export is canonical for review/import; scoped renderers own selected sections and must preserve unrelated pages. Keep published/editor actions synchronized, stable page names/slugs and custom-navigation identity. Preserve datasource/workflow IDs, private bindings, route owners and activation state. Internal actions prefer prepared PostgreSQL; external systems use n8n. Never restore retired SQL-only webhooks or old exports merely to satisfy a widget binding.

## Validation

```bash
make validate
make release-check
python3 scripts/check_documentation.py
node appsmith/woo_fulfillment_smoke.js
node appsmith/fulfillment_provider_neutral_smoke.js
git diff --check
git diff --stat
git diff --summary
```

Select additional affected suites from [Development](docs/DEVELOPMENT.md). Database mutation tests require an isolated synthetic target; rollback is not permission to test against production. Source/CI validation does not establish browser, merchant, printer or carrier acceptance.

## Safety and production

Follow [Contributing](CONTRIBUTING.md); do not self-merge. Compare current main and production, including patch equivalence, before changes. Preserve unreconciled operational fixes and use the reviewed main-to-production promotion path; a Git merge does not deploy or migrate.

A repository task does not authorize production imports, migrations, inventory movements, financial posting, mail, postage or carrier pickups. Do not use historical completed orders/assignments as fixtures. Preserve original recovery inputs and failed target evidence, disable external writers/printers in test restores and verify saved datasource destinations. Shared operator identity and personnel visibility metadata are not authorization controls.

## Documentation and releases

Maintain `docs/` as the one primary documentation directory. Update authoritative guides instead of creating competing issue/date documents or permanent CHATGPT_HANDOFF/session files. AGENTS is the AI instruction entry point, supported by maintained specs and engineering context. Keep legitimate code-adjacent READMEs, schemas, fixtures and deliberate machine contracts. Update consumers atomically before removing old paths; use the consolidated historical lookup rather than placeholders. Preserve original bytes/revisions/hashes in indexed archives. Resolve immutable historical links at their original revisions. Credentials/private evidence do not belong in Git.

Routine development uses Git SHAs and root CHANGELOG Unreleased entries, not a version bump or directory per phase. Formal milestones and annotated tags require operator review. Keep temporary preparation separate from public release notes and archive completed packets. Never rewrite published tags/assets or an existing release body without approval. Formal documentation milestones may intentionally increment the minor version without changing runtime artifacts.
