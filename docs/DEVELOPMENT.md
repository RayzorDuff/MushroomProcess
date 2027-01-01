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

`schema/pgsql/` is bounded by release: `base/` is the generated current schema for new installations, the top level holds only the migrations since the previously published release (`published_release` in the registry), `migrations/archive/v<release>/` holds earlier batches by destination release, and `history/` keeps the original bootstrap. Released files never change. After adding a migration, regenerate the base with `python3 scripts/generate_base_schema.py --write` (it needs a disposable PostgreSQL 16 server) and commit the result; CI runs it with `--check`. See [upgrading](UPGRADING.md).

Every numbered file in `schema/pgsql/` and every operations upgrade belongs in the ordered registry `schema/pgsql/migrations.json`. Its list order is execution order; never infer the next number from the largest filename.

1. Start from current `main` and run `python3 scripts/migration_manifest.py next-id`. It skips allocated, loader, backfill and reserved numbers. While other migration branches are open, run `git fetch` and use `next-id --refs`: it also skips every number claimed on an unmerged `origin` branch. Push the branch early, because the pushed registry entry is the reservation; also record the number in the issue or draft PR.
2. Add the migration file, its same-name upgrade state query in `schema/pgsql/operations/upgrade_checks/` and (for a root migration) its same-name regression in `schema/pgsql/tests/`. Append one registry entry with its `kind`, `path`, `sha256`, `released: false` and `requires` naming the earlier entries whose objects it guards. Use kind `operation` only for an auxiliary grant/provision upgrade under `schema/pgsql/operations/`; manual operator scripts stay unregistered and unnumbered by the helper.
3. Run `python3 scripts/migration_manifest.py check --base origin/main`. The registry workflow runs the same comparison on every pull request. It compares with the base branch only; run `python3 scripts/migration_manifest.py survey` after `git fetch` to see what all open branches claim. It fails when two different migrations claim one number, or when a branch's registry cannot be read.
4. When the merge commit is reviewed, set `released: true`. A released file is immutable: correct it with a new migration.

If another branch merged the same number first, the base comparison reports that the number is already allocated. Rename your unreleased files and entry to the next free number, update their requirements and hashes, and rebase; never renumber a released entry. When two open branches claim one number, the branch that pushed it later moves. Merge migration branches in ascending number order: once a higher number is on `main`, a lower one is refused and must be renumbered. Two root files share a number only through a documented `legacy_exceptions` entry (051, and 089 with its grants). A released revision installed before review (093) is listed in `superseded_sha256` with a `revision_note`; its state query must report the earlier revision as pending. Inspect actual installed definitions before deployment. Do not rename applied files, conflate two numeric prefixes or regenerate baseline Airtable views onto live native data. Preserve unknown-signature refusal and invoker/role boundaries. Current source and reviewed contracts override archived plans. Production and main must be compared before work; patch-equivalent commits need not be reimported merely because SHAs differ.

### Rotating a published batch

After tag `vX.Y.Z` exists, the operator runs `make rotate-migrations NEXT=x.y.z`. Rotation archives exactly what the tag contains and refuses without the tag or when a tagged file changed. An entry merged after the tag moves to the next transition, so installations of the published release still receive it. `check` prints a notice while a published batch is still open. Workflows that name migration files by path must be updated in the same change. After rotation, open branches rebase and change `release` in their own entries to the new target; the base comparison names each one.

## Application settings registry

Migration `108_application_settings.sql` establishes the single canonical registry (`public.application_settings`) and append-only audit log (`public.application_setting_history`). Do not create a competing settings table for a new subsystem.

### Registering settings in a feature migration

Use the owner-only idempotent registration helper `public.mp_setting_register(...)` with namespaced lowercase keys (`<domain>.<setting_name>`):

```sql
SELECT public.mp_setting_register(
  p_setting_key         => 'forecasting.enabled',
  p_setting_group       => 'Forecasting',
  p_display_name        => 'Enable lifecycle forecasting',
  p_description         => 'Controls whether workflows calculate lifecycle forecasts.',
  p_value_type          => 'boolean',             -- boolean | integer | numeric | text | json
  p_default_value_json  => 'true'::jsonb,
  p_allowed_values      => NULL,                  -- optional JSON array for select options
  p_min_value           => NULL,                  -- optional lower bound (integer/numeric)
  p_max_value           => NULL,                  -- optional upper bound (integer/numeric)
  p_validation_schema   => NULL,                  -- optional JSON/text schema (allowed_keys, properties, url_schemes, etc.)
  p_admin_editable      => true,
  p_restart_required    => false,
  p_sort_order          => 10,
  p_implementation_status => 'implemented',       -- 'implemented' | 'prospective'
  p_registered_by       => 'migration NNN'
);
```

Re-running `mp_setting_register(...)` updates metadata (`display_name`, `description`, `default_value_json`, constraints, and `implementation_status`) while preserving any administrator-selected `value_json`, `version`, `updated_at`, and `updated_by`. Refusing a `value_type` change or a constraint that invalidates the existing saved value protects deployments from silent breakage.

### Consuming settings safely

Feature SQL must read values through the canonical typed getters rather than querying `value_json` directly:

- `public.mp_setting_get_boolean(key, default_value)`
- `public.mp_setting_get_integer(key, default_value)`
- `public.mp_setting_get_numeric(key, default_value)`
- `public.mp_setting_get_text(key, default_value)`
- `public.mp_setting_get_json(key, default_value)`

Every getter returns `default_value` safely when an optional setting row is missing, and fails loudly if called with the wrong declared type.

### Structured allowlisted policies and security boundaries

- For structured `json` settings such as `qr_context.*` (`qr_context.harvest`, `qr_context.lots`, `qr_context.products`, `qr_context.inoculate`, `qr_context.spawn_to_bulk`, `qr_context.draw_syringes`), declare `validation_schema` with `allowed_keys`, `required_keys`, and `properties.<field>` (`type: "string_array"`, `allowed_values`, `required_values`, `unique_items`). Their defaults, required `strain_id`, and allowlisted dimensions match `QR_CONTEXT_POLICIES` in `appsmith/qr_scan_context.js` (`#204`); those six rows remain marked `implementation_status = 'prospective'` until a follow-up wires live QR queries to read `mp_setting_get_json('qr_context.<interface>')`. Never store arbitrary SQL, executable JavaScript, or overrides of mandatory operation eligibility, inventory safeguards, or transaction validation in settings.
- Never register secrets, API tokens, passwords, private keys, or provider credentials (`application_settings` rejects secret-like key segments at the table and registration layers). Keep machine-local printer/path settings in `print-daemon/.env`.
- Write authorization is centralized in `public.mp_setting_has_permission(p_operator, 'settings.write')`. When future RBAC (`permission_groups`, `permissions`, `group_permissions`, `user_permission_groups`) is added, replace only that function body rather than scattering permission logic across Appsmith widgets or settings tables.
- Dedicated non-owner PostgreSQL roles receive least-privilege API execution via `schema/pgsql/ops/settings_role_grants.sql`; all `SECURITY DEFINER` settings routines revoke `PUBLIC` execution so restricted shipping, catalog, and stock-publisher roles never inherit access.

## Documentation maintenance

Maintain one primary `docs/` directory and update the authoritative guide when behavior changes. Write for readers without earlier chats. Keep operating instructions, specifications, decisions, acceptance and historical evidence distinct; descriptive task names replace permanent issue/date rollout files. Do not create CHATGPT_HANDOFF or equivalent AI-session files. Agent instructions belong in AGENTS.md with links to maintained contracts.

Archive superseded/completed working packets with original paths, source revisions and hashes. Use the consolidated [historical lookup](engineering/archive/README.md), not individual obsolete-path placeholders. Keep legitimate code-adjacent READMEs, migrations, schemas, fixtures and configuration beside their consumers. Machine inventories live deliberately under `config/deployment/`; discovery SQL lives under `schema/pgsql/operations/`. Update actual consumers atomically before retiring paths. Exact archived bytes and historical relative links resolve against their original Git revision. A nested directory is not privacy protection; credentials/private evidence stay outside Git.

The inventory and disposition are engineering context; do not turn them into the user landing page. Run the documentation integrity check and walk the getting-started/installation/operator/developer paths as a new reader. Syntax and source review do not establish live setup or provider acceptance.

## Release maintenance

VERSION marks a prepared or accepted milestone. Routine development uses Git SHAs, CI build identity and a meaningful Unreleased changelog entry; do not bump the version or create a release directory per phase. Use a minor milestone for accepted capability sets, a patch for an accepted correction and a major for an incompatible contract when warranted. Existing versions/tags are never retroactively renumbered.

From a clean reviewed development branch, use `make prepare-release VERSION=x.y.z RELEASE_DATE=YYYY-MM-DD`, complete root CHANGELOG and `releases/vX.Y.Z/RELEASE_NOTES.md`, then `make release-check` and focused checks. These commands do not commit, tag or deploy. Owner review/merge precedes annotated tagging of the exact final reviewed commit and publication. Read notes from that tagged revision; preserve existing tags/assets.

Versioned release notes are concise human announcements: overview, meaningful behavior, upgrade needs, compatibility and limitations. Archive detailed phase notes and completed preparation packets separately. Coordinated releases record exact component identities without requiring matching version numbers; RootedOps owns the [coordination/receipt procedure](https://github.com/RayzorDuff/RootedOps/blob/main/docs/DEVELOPMENT.md#release-maintenance). Historical baseline validation must use recorded revisions rather than freeze future candidate artifacts.

This reconciliation keeps VERSION 1.3.0. A later coordinated documentation milestone requires separate acceptance across all four projects; no future version/tag is prepared here.
