# Contributing to MushroomProcess

Start with [Development](docs/DEVELOPMENT.md), [Architecture](docs/ARCHITECTURE.md) and the maintained [specifications](docs/SPEC.md). Current production behavior is PostgreSQL/Appsmith/n8n; Airtable material is historical parity reference.

## Branches and review

`main` contains reviewed development source. `production` represents operational promotion history; it is not automatically the same as main or the installed host. Compare both and preserve unreconciled operational fixes before new runtime changes. Check patch equivalence before replaying commits with different identities. Use topic branches from current main; substantial/high-risk work requires a PR and final owner merge. Never replace production with an older snapshot or change it directly for ordinary features.

Choose review by risk/scope, not line count. Trivial prose and small localized low-risk fixes may use direct main commits after inspection. Features, broad restructuring/deletions, schema/data changes, integration/authentication, payments, deployment and operational changes require a topic branch and PR. Before submission inspect the complete modified/deleted/renamed list, `git diff --stat`, `git diff --check` and appropriate tests. Preserve unrelated files; document validation and rollback limits. Open ready for review and leave final merge to the owner; do not self-merge. Source merge does not authorize deployment.

Repository workflow conventions must not be misrepresented as GitHub-enforced branch protection. If rules change, inspect actual repository enforcement rather than assuming CI/review is mandatory at the platform level.

## Implementation discipline

Business rules and multi-row operational effects belong in PostgreSQL functions. Preserve events, lineage, unit IDs, shared inventory locks and idempotent receipts. Use additive exact-named migrations and installed-state reconciliation; do not rebuild production from historical generated schema or data. Appsmith owns interaction/prepared inputs, n8n external/asynchronous work. Preserve published/editor parity, application/datasource/workflow identity and private bindings.

Run `make validate`, `make release-check`, `python3 scripts/check_documentation.py` and affected existing smoke/concurrency suites. Database tests use isolated synthetic targets; no real order, Product, printer or provider transaction is a general fixture. Remove obsolete advice to run a nonexistent root npm lint script; use actual CI/scripts documented in Development.

## Documentation and release policy

Keep one primary `docs/` tree and update the authoritative guide when behavior changes. Current user instructions must work without previous chats or issue history. Maintain specifications, decisions, scoped acceptance and archived evidence separately. Use descriptive topic names, not a permanent rollout file per issue.

Do not create CHATGPT_HANDOFF or equivalent development-session files. AI development instructions belong in AGENTS.md with linked maintained contracts. Preserve historical originals with source identities/hashes; use the consolidated lookup, not individual retired-path pointers. Keep code-adjacent technical references, schemas/fixtures and deliberate machine contracts where their consumers need them, updating dependencies atomically on relocation. Archive completed release working packets away from prominent software version notes. Credentials and private evidence remain outside Git.

Routine work uses Git SHAs and an Unreleased changelog entry. Only a separately reviewed formal milestone changes VERSION and versioned notes. Human release notes become the proposed GitHub announcement; engineering closeout is not its body. Published tags, source history and assets are immutable. Owner approval is required for final tagging/publication or existing release-body edits.
