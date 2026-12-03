# MushroomProcess documentation reconciliation

This is engineering context, not an operating procedure. Current tasks start at [docs/README.md](../../README.md).

## Baseline and scope

RootedOps reference: merged PR #183, merge commit `28719a155da708bdea631f1d0a9b31dfb4a8444c`, reviewed candidate `d503f60f1181e1147ef584eeb428fab2dc453e8b`. Its actual overview, evaluation, installation, changelog, contribution/agent conventions, documentation/development/archive and release indexes informed this structure; no representative pilot was repeated.

MushroomProcess starts at main `cf23e5974fa50d68b5f806aa30f39143d68eb69d`, after merged #134. The published v1.3.0 commit is `54c3a89f48515cce1d83aad26fa9be60fb528783`; the only intervening changes are four documentation link corrections. They remain effective through current RootedOps guide links and immutable historical URLs. The two production-only commit identities are patch-equivalent to changes already in main (`git cherry` reports both with minus), so no runtime reconciliation was imported. Unfinished shipping, forecasting, later extraction and other feature branches are excluded.

VERSION stays 1.3.0. Application JSON/JS, workflow JSON, existing SQL migrations/functions/data, printer runtime and integration implementation remain unchanged. Only documentation, contribution/agent instructions, documentation/release validation and deliberate machine-path consumers change. Published tags, assets and release body are not edited; production is not contacted.

## Inventory and disposition

[documentation-inventory.json](documentation-inventory.json) covers **411** tracked documents, schemas, manifests, workflow/application references, historical data and reference images. Records include source identities/hashes, audience/purpose, status, authoritative sources, overlap, unique preservation and references. [documentation-disposition.json](documentation-disposition.json) records the final retained, rewritten, archived or relocated destination. Classification names also support consolidation/retirement/restriction when needed; no private material is newly copied into public source.

The [source index](../archive/source-index.json) preserves **59** complete original sources: prose references, contribution checklist, sixteen obsolete Appsmith page plans, the binary historical test matrix/report and original v1.3.0 notes. Section identities, exact byte counts, SHA256 and original Git revision remain recoverable. Original data exports, Airtable scripts/images, schemas and fixtures stay code-adjacent. Their existence does not make them current operational defaults.

Root doc/ and active appsmith/spec planning files are removed after consumer review. No active AI handoff existed at baseline, and none is created. There are no legacy-path exceptions. The source-only historical doc/ mention in reporting SQL resolves against its original Git revision; it is not an executable or runtime file dependency. No SQL byte change was needed. All 424 unrelated baseline non-prose files are byte-identical, including the canonical Appsmith artifact (SHA256 e07e31412b2311f312e0ed71bfa01684fe54a1150706c1ec5929363388737fe5). Local Python validation caches are ignored, not committed.

## Release organization

Nine v1.2.1–v1.2.9 working directories are archived unchanged under releases/archive/1.2.x. Their own notes explicitly say untagged/phase-only work. v1.2.0 and v1.3.0 remain significant milestone directories; v1.2.9 retains its immediate pre-1.3.0 rollback/source context inside the archive, with original path, source revision and exact hash indexed. No release directory existed for v1.1.0, so none was invented. The RootedOps cutoff/version numbers were not reused.

The complete original changelog, including its empty Unreleased section, is preserved; root CHANGELOG summarizes meaningful milestones and the current documentation work. Original published v1.3.0 notes remain in the source archive; current versioned notes are the exact **254-word accepted replacement announcement for the subsequent publication stage including title/headings**, titled **v1.3.0 — Production and Commerce**. The title and body are accepted; the GitHub release remains untouched until the subsequent authorized publication stage. RootedOps owns the completed coordinated packet; no competing packet or new release is created here.

## Machine contracts and consumers

| Original | Current | Consumer |
| --- | --- | --- |
| doc/deployment/manifest.json | config/deployment/manifest.json | Deployment manifest CI; bytes retained |
| doc/deployment/readonly.sql | schema/pgsql/operations/deployment_readonly.sql | Reviewed administrator discovery input; bytes retained |
| doc/CHANGELOG.md | CHANGELOG.md | scripts/prepare_release.py and release CI |
| appsmith/spec/ page plans | Indexed original source archive | No runtime consumer; current export/specs supersede plans |

Existing deployment inventory hashes continue to validate against actual application/migration/workflow files. Future inventories can be deliberately reviewed with future source; the documentation checker does not freeze future runtime artifacts to this compatibility baseline. Archive integrity remains exact. Current RootedOps/SignatureGate/SignatureGate-Appsmith documentation has no additional dependency on the retired MP paths, so no companion PR is needed.

## Fresh-reader walkthrough and findings

- A prospective reader reaches a product-first README, understands Lots versus Products, supported lifecycle stages, inventory/commerce boundaries and how to evaluate the application. Existing images are Airtable references, not current Appsmith screenshots; none is misrepresented or manufactured.
- An administrator can follow the supported RootedOps service boundary or separately provisioned services, then the empty-only SQL file sequence and application import/binding. PostgreSQL 16 is the native CI target. There is no independent service installer or validated minimum Appsmith/n8n version matrix.
- Empty initialization skips organization-specific personnel seeds and historical CSV loading. Items/Locations/Strains still need reviewed manual configuration; recipe editing and optional synthetic recipe data are identified. The guarded commerce CI seed is not an onboarding/bootstrap shortcut.
- Existing data uses installed-definition/ACL reconciliation, not baseline replay. Destructive personnel rebuild SQL, relative include resolution, duplicate numeric migration prefixes and non-idempotent assignment history are explicit safeguards.
- Operators can find actual cultivation, inventory/reconciliation, recipe/reporting, personnel, fulfillment and print actions without issue chronology. Current Woo assignment moves stock to Shipped while handoff/accounting remain separate; old allocation-only behavior is identified as a different legacy contract.
- Developers/agents reach current source, exact migration/alias/lineage/locking invariants, source-export ownership and focused tests from SPEC/AGENTS. Historical knowledge remains linked by source identity instead of overriding current behavior.

Remaining software usability limits: no full generic catalog setup wizard; new-store Woo site/origin adaptation needs source review; explicit private role/credential setup; no complete extraction finishing, vendor receiving, mapping administration or QR analytics UI where navigation is disabled; no automatic full carrier/payment/refund/return/settlement pipeline. Personnel visibility fields do not establish ACL enforcement. Physical printers, cameras, application permissions and external providers require separate authorized acceptance.

## Validation scope

Documentation integrity checks current relative links/anchors, Bash syntax without execution, retired paths/AI-session file guards, all original source Git bytes/hashes, nine phase archives including indexed predecessor rollback notes, and required machine/artifact references. make release-check verifies export JSON, Python syntax, navigation and Reporting plus root changelog/version consistency. A disposable synthetic Git fixture exercises prepare/check with only the root changelog, without changing this repository's VERSION or creating tags. Deployment inventory hashes and both relocated machine inputs are independently compared with the baseline.

Source/command review is distinct from execution. No live fresh install, production workflow, provider transaction, printing or recovery was executed here. Existing native PostgreSQL/concurrency/UI/workflow CI supplies its own scoped regression evidence. Final-head CI results are attached to the PR, not manufactured as another historical acceptance gate.
