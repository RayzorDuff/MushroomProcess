# Plan: native Appsmith Git source for MushroomProcess (#219)

Status: proposed. Nothing here creates a repository, connects Git to an installed application or changes production. Each gate marked **operator** needs explicit approval.

## Target

Follow SignatureGate's arrangement:

| Concern | Owner | Artifact |
| --- | --- | --- |
| UI source (pages, actions, JS objects, widgets, identities) | `MushroomProcess-Appsmith` | Appsmith's native Git layout |
| Domain SQL, n8n contracts, datasource manifest | MushroomProcess | unchanged |
| Installation, recovery and CI artifact | MushroomProcess | `appsmith/MushroomProcess.json`, generated from two exact commits, with provenance |
| Routine update | existing application | Git Pull (publishes immediately) after isolated review |

The packaged JSON stops being edited. It is never the routine publication route.

## Isolated qualification results

Disposable Appsmith CE 2.4.2 with the committed export and a throwaway SSH Git server (`e2e/appsmith/git_connect.py`; run by the RootedOps workflow `appsmith-git-qualification.yml`). Nothing here describes the installed application, which stage 1 must record.

| Question | Result |
| --- | --- |
| Connect the existing application in place | Application, page, action and JS object IDs, slugs, datasource bindings, access and permissions unchanged |
| Links | Slug links keep their query (for example `?lot=`); Appsmith adds `branch=`. The `/applications/{id}/pages/{id}` form drops the query both before and after connecting |
| Pull | **Publishes immediately.** There is no preview before users see the change |
| Repository content | No datasource password |
| Committed export | **Loses `Lots/qPackageLots` on Pull.** It shares one `gitSyncId` with five other actions; with unique IDs nothing is lost |
| SSH | Appsmith CE accepts any server host key |

Consequences:

- Give every object a unique `gitSyncId`, in the export, its renderers and **the installed application**, and verify that before connecting production. Changing the export alone does not change the installed application's IDs.
- Treat Pull as publication: review in an isolated instance, and pull only in an approved window.
- Appsmith pushes back to the repository after Pull, so the production connection needs write access.

## Where this differs from SignatureGate

- The export is about 19 MB: 22 pages, about 1,260 actions, 33 JS objects and five datasources (three PostgreSQL, two REST). SignatureGate has one PostgreSQL datasource to rebind.
- Twelve `scripts/render_*.py` tools write into the JSON, and about two dozen smoke tests and checks read it. Once Git source is canonical, a renderer that edits the JSON would create a second authority.
- `appsmith/*.js` helpers and overlays are partial sources for sections of that JSON.
- SignatureGate's preparer and exporter assume its application name and datasource; do not copy them unchanged.

## Stages

Each stage is its own reviewable change. Stages 1–3 need no new repository.

1. **Record the installed application** (operator, read-only): Appsmith version, application, page and action IDs, URL and slugs, printed QR links, permissions, datasource names and targets, published versus editor state, and any edits absent from the committed export. Reconcile those edits into the export first.
2. **Qualify the identity question** (isolated Appsmith CE at the installed version, private copy): can Git be connected to the existing application in place, keeping IDs and URL? Record what Pull and Deploy preserve. If in-place connection is not possible, stop and present the options and their effect on URLs, QR labels, permissions and bindings (**operator** decision). Never delete and recreate the production application.
3. **Prove the round trip:** export the isolated Git-connected copy to native layout, package it back to JSON and compare semantically with the reviewed export (pages, actions, bodies, bindings, datasource references). Unexplained differences block.
4. **Create the repository** (**operator**: name, visibility, licence, app access) and commit the source from the connected copy, recording the originating export hash and commit.
5. **Move authority in one change:** add the packager (two clean, full commit SHAs; deterministic output and provenance; no test datasource references), retarget checks and smoke tests to the packaged JSON, and remove each renderer whose section now lives in Git source. Until this merges, the committed JSON stays canonical.
6. **Accept:** existing static and SQL checks; two fresh browser runs on the packaged artifact; an in-place update rehearsal showing unchanged URL, IDs, bindings and permissions; a fresh-import restore.
7. **Connect production** (**operator**, maintenance window): private export first, connect by the method proven in stage 2, verify identities, keep the previous export for rollback.

## Deployment integration

RootedOps treats publication as an operator gate until a supported Appsmith CE method for publishing a Git-connected application is qualified; private endpoints are not an option. The deployment plan records the approved UI commit, and the gate requires confirming that commit as published. Order: database migrations, n8n workflows, then Pull and Deploy.

## Decisions needed

1. Approve creating `RayzorDuff/MushroomProcess-Appsmith`, its visibility and worker access.
2. Provide, or authorize collecting, the read-only inventory of stage 1.
3. Approve an isolated Appsmith instance for stages 2 and 3.
4. Choose what happens if identity cannot be preserved.
