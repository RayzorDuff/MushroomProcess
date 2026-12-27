# Appsmith browser acceptance

Runs the committed `appsmith/MushroomProcess.json` in a disposable Appsmith CE container, against a
disposable PostgreSQL 16 built from the migration manifest, and drives it with a real browser. Coordinated
with #109. It runs only on GitHub-hosted runners; `run.sh` and `provision.py` refuse other environments.

`run.sh` creates each database, applies `fixtures.sql` (synthetic lawful culinary data) and `roles.sql`,
imports the export through Appsmith's own API, rebinds the three PostgreSQL datasources, invites one
operator and creates one uninvited user, then runs `journeys.py`. The two REST datasources keep their
unresolvable placeholder addresses, and the browser may reach only the disposable application.

Artifacts: `identity.txt` (revisions, export hash, image identities), one directory per database with
`report.json`, screenshots and traces, and the Appsmith log tail. Traces start after sign-in.

| Journey | Checks |
| --- | --- |
| `authorization` | anonymous and uninvited users cannot open the application; the operator cannot edit it |
| `navigation` | menu navigation; Basic and Advanced Administration |
| `families` | create and approve families; enrol one- and two-attribute variations, including one without stock |
| `specification` | eligibility confirmation is required; capacity comes from the recorded flask |
| `publish_errors` | Publish & Activate names what is missing and submits nothing |
| `restored` | after dump and restore, a fresh import and rebinding show the same families, specification and order |
| `preparation` | order identity, refusal before confirmation or beyond the order, one preparation, no repeats |

The publish-to-store journey needs a real catalog worker and store; RootedOps runs it through `E2E_EXTRA`
in its native WooCommerce and ERPNext job. Advanced Administration is a view setting, not a permission:
anyone who can use the application can turn it on.
