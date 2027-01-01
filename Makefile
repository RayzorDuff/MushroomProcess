.PHONY: version validate release-check prepare-release rotate-migrations

version:
	@cat VERSION

validate:
	@python3 -m json.tool appsmith/MushroomProcess.json >/dev/null
	@python3 -m py_compile scripts/*.py
	@python3 scripts/migration_manifest.py check
	@node --test scripts/tests/pretty-json.test.mjs
	@node scripts/sync_navigation.js --check
	@python3 scripts/reporting_appsmith_check.py
	@python3 scripts/check_appsmith_deployment.py
	@python3 scripts/appsmith_identities.py

release-check: validate
	@python3 scripts/prepare_release.py --check

prepare-release:
	@if [ -z "$(VERSION)" ]; then echo "Usage: make prepare-release VERSION=x.y.z [RELEASE_DATE=YYYY-MM-DD]"; exit 1; fi
	@python3 scripts/prepare_release.py --version "$(VERSION)" $(if $(RELEASE_DATE),--release-date "$(RELEASE_DATE)",)

# Operator-triggered after a release is published; normal CI never runs it.
rotate-migrations:
	@if [ -z "$(NEXT)" ]; then echo "Usage: make rotate-migrations NEXT=x.y.z"; exit 1; fi
	@python3 scripts/migration_manifest.py rotate --next "$(NEXT)"
	@python3 scripts/migration_manifest.py check
