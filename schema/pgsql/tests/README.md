# PostgreSQL component and commerce tests

Tests call real operational functions using synthetic fixtures and transaction/rollback safeguards. They are for isolated databases, not production. Some integration/concurrency runners create committed temporary fixtures or need additional dependencies; inspect the selected test rather than assuming every file is read-only.

The aggregate `000_run_component_smoke_tests.sql` requires explicit `-v allow_schema_modification=true` and uses relative `\ir`. Despite its historical variable name, the opt-in authorizes rollback-protected mutation, not a blanket schema deployment. Use `psql -X -v ON_ERROR_STOP=1 -v allow_schema_modification=true -f schema/pgsql/tests/000_run_component_smoke_tests.sql` with an independently verified private isolated connection. Do not pipe it in a way that breaks include resolution.

The [native PostgreSQL CI workflow](../../../.github/workflows/commerce-postgres.yml) is the executable clean-rebuild/synthetic-seed, regression and concurrency recipe. `commerce_ci_seed.sql` refuses anything except an empty disposable commerce_test database; it is not a production or browser-fixture installer. The standalone Ecwid job deliberately tests its restricted prerequisite path separately from the full Woo schema.

Exact-named tests cover lifecycle/labels/components, Product return, reconciliation, reporting, admission, shared stock, cash, Product IDs and Woo assignment. UI state, browser/camera, OS spooler and provider acceptance require their own scoped checks. Historical issue coverage tables remain in the source archive and must not override implemented later behavior.

`catalog_review.py` checks the read-only listing review on a synthetic catalog from before lifecycle rows. It rolls back.
