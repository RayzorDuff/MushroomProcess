# Develop MushroomProcess

Read [Architecture](ARCHITECTURE.md) and [SPEC](SPEC.md), then inspect the exact source and affected tests. PostgreSQL owns internal operational rules; Appsmith collects inputs; n8n owns external/asynchronous work. Source generation must preserve unrelated application pages, credentials, IDs and workflow routes.

## Focused validation

From the repository root:

```bash
make validate
make release-check
python3 scripts/check_documentation.py
python3 -m unittest discover -s scripts/tests -p 'test_ecwid_inventory*.py' -v
node appsmith/woo_fulfillment_smoke.js
node appsmith/fulfillment_provider_neutral_smoke.js
git diff --check
git diff --stat
git diff --summary
```

Choose affected suites; this list is not permission to contact production. `make validate` parses the canonical export, compiles Python, checks navigation and verifies Reporting. PostgreSQL 16 CI rebuilds an empty synthetic database and runs SQL/concurrency contracts; it does not import production CSVs. The component test runner requires `allow_schema_modification=true` for real rollback-protected mutation; use it only on an isolated fixture. SQL rollback does not make production testing harmless.

Use `scripts/pretty-json.mjs` for intentional export normalization and `scripts/sync_navigation.js` only after reviewed navigation changes. Keep both published/unpublished definitions synchronized. The custom navigation replaces the disabled native navbar and owns only documented fields; never change stable page/slugs merely to shorten a label. New widgets/pages normally come from an Appsmith export; scoped renderers must retain the complete current base.

## Migrations and source review

Use additive exact-named changes with rollback/forward-correction scope and tests.

### Allocating a PostgreSQL migration

Every numbered file in `schema/pgsql/` and every operations upgrade belongs in the ordered registry `schema/pgsql/migrations.json`. Its list order is execution order; never infer the next number from the largest filename.

1. Start from current `main` and run `python3 scripts/migration_manifest.py next-id`. It skips allocated, loader, backfill and reserved numbers. Record the number in the issue or draft PR so concurrent work can see it.
2. Add the migration file, its same-name upgrade state query in `schema/pgsql/operations/upgrade_checks/` and (for a root migration) its same-name regression in `schema/pgsql/tests/`. Append one registry entry with its `kind`, `path`, `sha256`, `released: false` and `requires` naming the earlier entries whose objects it guards. Use kind `operation` only for an auxiliary grant/provision upgrade under `schema/pgsql/operations/`; manual operator scripts stay unregistered and unnumbered by the helper.
3. Run `python3 scripts/migration_manifest.py check --base origin/main`. The registry workflow runs the same comparison on every pull request.
4. When the merge commit is reviewed, set `released: true`. A released file is immutable: correct it with a new migration.

If another branch merged the same number first, the base comparison reports that the number is already allocated. Rename your unreleased files and entry to the next free number, update their requirements and hashes, and rebase; never renumber a released entry. Two root files share a number only through a documented `legacy_exceptions` entry (051, and 089 with its grants). A released revision installed before review (093) is listed in `superseded_sha256` with a `revision_note`; its state query must report the earlier revision as pending. Inspect actual installed definitions before deployment. Do not rename applied files, conflate two numeric prefixes or regenerate baseline Airtable views onto live native data. Preserve unknown-signature refusal and invoker/role boundaries. Current source and reviewed contracts override archived plans. Production and main must be compared before work; patch-equivalent commits need not be reimported merely because SHAs differ.

## Documentation maintenance

Maintain one primary `docs/` directory and update the authoritative guide when behavior changes. Write for readers without earlier chats. Keep operating instructions, specifications, decisions, acceptance and historical evidence distinct; descriptive task names replace permanent issue/date rollout files. Do not create CHATGPT_HANDOFF or equivalent AI-session files. Agent instructions belong in AGENTS.md with links to maintained contracts.

Archive superseded/completed working packets with original paths, source revisions and hashes. Use the consolidated [historical lookup](engineering/archive/README.md), not individual obsolete-path placeholders. Keep legitimate code-adjacent READMEs, migrations, schemas, fixtures and configuration beside their consumers. Machine inventories live deliberately under `config/deployment/`; discovery SQL lives under `schema/pgsql/operations/`. Update actual consumers atomically before retiring paths. Exact archived bytes and historical relative links resolve against their original Git revision. A nested directory is not privacy protection; credentials/private evidence stay outside Git.

The inventory and disposition are engineering context; do not turn them into the user landing page. Run the documentation integrity check and walk the getting-started/installation/operator/developer paths as a new reader. Syntax and source review do not establish live setup or provider acceptance.

## Release maintenance

VERSION marks a prepared or accepted milestone. Routine development uses Git SHAs, CI build identity and a meaningful Unreleased changelog entry; do not bump the version or create a release directory per phase. Use a minor milestone for accepted capability sets, a patch for an accepted correction and a major for an incompatible contract when warranted. Existing versions/tags are never retroactively renumbered.

From a clean reviewed development branch, use `make prepare-release VERSION=x.y.z RELEASE_DATE=YYYY-MM-DD`, complete root CHANGELOG and `releases/vX.Y.Z/RELEASE_NOTES.md`, then `make release-check` and focused checks. These commands do not commit, tag or deploy. Owner review/merge precedes annotated tagging of the exact final reviewed commit and publication. Read notes from that tagged revision; preserve existing tags/assets.

Versioned release notes are concise human announcements: overview, meaningful behavior, upgrade needs, compatibility and limitations. Archive detailed phase notes and completed preparation packets separately. Coordinated releases record exact component identities without requiring matching version numbers; RootedOps owns the [coordination/receipt procedure](https://github.com/RayzorDuff/RootedOps/blob/main/docs/DEVELOPMENT.md#release-maintenance). Historical baseline validation must use recorded revisions rather than freeze future candidate artifacts.

This reconciliation keeps VERSION 1.3.0. A later coordinated documentation milestone requires separate acceptance across all four projects; no future version/tag is prepared here.
