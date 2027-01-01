# Appsmith browser acceptance

Runs the committed `appsmith/MushroomProcess.json` in a disposable Appsmith CE container, against a
disposable PostgreSQL 16 built from the migration manifest, and drives it with a real browser. Coordinated
with #109. It runs only on GitHub-hosted runners; `run.sh` and `provision.py` refuse other environments.

`run.sh` creates each database, applies `fixtures.sql` (synthetic lawful culinary data) and `roles.sql`,
imports the export through Appsmith's own API, rebinds the three PostgreSQL datasources, invites an
ordinary operator and a manager (who holds `settings.write`), creates one uninvited user, then runs `journeys.py`. The two REST datasources keep their
unresolvable placeholder addresses, and the browser may reach only the disposable application.

Artifacts: `identity.txt` (revisions, export hash, image identities), one directory per database with
`report.json`, screenshots and traces, and the Appsmith log tail. Traces start after sign-in.

| Journey | Checks |
| --- | --- |
| `authorization` | anonymous and uninvited users cannot open the application; the operator cannot edit it |
| `navigation` | menu navigation; the new product form, unmapped inventory and Advanced Administration |
| `families` | create and approve families; enrol one- and two-attribute variations, including one without stock; **Add Variation** opens the product form with the family |
| `specification` | eligibility confirmation is required; capacity comes from the recorded flask |
| `restricted` | an ordinary operator is refused family and specification changes and nothing changes |
| `publish_errors` | Publish & Activate names what is missing and submits nothing |
| `restored` | after dump and restore, a fresh import and rebinding show the same families, specification and order |
| `preparation` | order identity, refusal before confirmation or beyond the order, one preparation, no repeats |

`reimport.py` then imports the same export over the existing application twice, imports a candidate with one
changed JS object, publishes it, and restores the original export (#159). After each import it compares
application, page, action, JS object and datasource identities, bindings, stored datasource settings, access and
a read-only query with the first import, and writes `repeat-import.json`. It runs with `E2E_RESTORE=1`;
`E2E_REIMPORT=0` or `1` overrides that. `scripts/appsmith_identities.py` checks the export itself for objects that
share an identity.

The publish-to-store journey needs a real catalog worker and store. RootedOps runs it in its native
WooCommerce and ERPNext job (`appsmith-publish`), on two separate runners, with its own journey file
(`scripts/commerce_appsmith_publish/`) and the variables below. It checks a new simple product with stock and
an enrolled variation without stock, then reads both back from the store and ERPNext. A second journey creates a
gourmet culture family and two strains through the page, then checks one parent with two variations, that later
stock runs report no drift, and that edits made in WooCommerce are still named.

```sh
E2E_DATABASES=e2e_publish E2E_JOURNEYS='publish_to_store family_two_strains' E2E_OUT="$out" \
  E2E_EXTRA=/path/to/journeys.py E2E_BEFORE='psql -f /path/to/fixtures.sql' e2e/appsmith/run.sh
```

A journey file defines `JOURNEYS`, a dictionary of functions that take the same context as the built-in ones.
`E2E_BEFORE` can also wait for a worker that runs beside the browser.

Advanced Administration is a view setting. The permission is enforced by the database: changing families or
culture specifications needs `settings.write` (`public.mp_setting_administrators`).

## Reusing the harness

Other Appsmith applications (SignatureGate, later MushroomProcess pages) can use the same structure. The parts
differ in how much of them is specific to this application:

| Part | Reusable as it is | Replace per application |
| --- | --- | --- |
| `run.sh` | pinned images, loopback Appsmith, readiness wait, one database per pass, restore pass, identity and log redaction | export path, database build, datasource names |
| `provision.py` | sign-up, workspace, import, datasource rebinding, publish, invitations | `EXPORT`, `POSTGRES`, user roles |
| `journeys.py` | `DB`, `App` and `Context` (browser isolation, widget helpers, screenshots, traces, report) | the journey functions and fixtures |

Rules that keep it safe: run only on disposable hosted runners, block every browser request outside the local
application, leave external datasources unresolvable, use synthetic lawful data, verify each action in the
database or store rather than by its message, and start traces after sign-in. Add an application-specific
journey module with `E2E_EXTRA` instead of copying the runner. Extract a shared package only when a second
application actually adopts it.

`run.sh` and `provision.py` take the application-specific parts from the variables listed at the top of
`run.sh`. An extra journeys file may set `REPLACE_JOURNEYS = True` and define `setup(ctx)`; it receives `App`,
`DB` and `TIMEOUT`, and may set `ctx.prepare_context`.

To adopt it elsewhere (SignatureGate #58): check out this directory at a pinned revision in the other
repository's workflow, as RootedOps does, and replace the parts in the third column. Point the variables at
the other checkout instead of copying the files. Database reset is by creating a new database per pass;
an application with a guarded reset of its own (SignatureGate's harness has one) keeps it in `E2E_BEFORE`.

## Appsmith behaviour the helpers account for

Each of these produced a false failure or hid a result. Keep them when adapting `App`.

| Behaviour | What the helper does |
| --- | --- |
| Clicks made while a page is loading are dropped, and an input is reset when the data behind it is read again. | `settle` waits for the page's queries to finish before a fill or a row selection. |
| An automatic refresh resets inputs while they are being typed in. | The application pauses it while the family section is open; a journey that fails only on a later pass may be seeing this. |
| A second click on the selected table row clears the selection. | `row` clicks only until the table marks the row. |
| A button's action is attached to the element around the button. | `click` clicks that element. |
| The network never goes idle. | Wait for a named widget, value or query, not for `networkidle`. |
| Playwright request interception runs only while the journey is calling Playwright. | External hosts are blocked with a browser resolver rule, so a save is not held while the database is polled. |

A helper that reads a message must match wording that no label on the page also contains.
