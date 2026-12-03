# Reviewed source inventory

[manifest.json](manifest.json) retains the original reviewed source hashes and migration dependency metadata, not a record of what production has installed. CI reads this deliberate machine path; the original doc/deployment location is retired. Deliberately revise candidate inventory with future source changes rather than treating an old hash baseline as a requirement on all future development.

Read-only discovery SQL is [schema/pgsql/operations/deployment_readonly.sql](../../schema/pgsql/operations/deployment_readonly.sql). Review it and keep results private. Follow [Upgrading](../../docs/UPGRADING.md) for installed-state comparison and [application maintenance](../../docs/operations/application-maintenance.md) for identity-preserving import. An inventory is not an apply-all migration selection or authorization to publish workflows.
