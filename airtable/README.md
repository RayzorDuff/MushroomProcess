# Airtable reference implementation

This tree retains the final Airtable-side automation, extensions and interface material around the v1.1.0 migration/parity boundary. It is historical implementation evidence, not the current production datastore or a prerequisite for a new installation.

- `automation/` retains action scripts and historical screenshots.
- `interfaces/` retains interface descriptions, exports and reference images.
- `extensions/` retains one-off administration/backfill scripts.

New operational work belongs in PostgreSQL, the current Appsmith export and n8n external integrations. Do not schedule these scripts alongside the PostgreSQL path or treat screenshots as the current UI. [Architecture](../docs/ARCHITECTURE.md) explains current ownership; [source preservation](../docs/engineering/archive/README.md) keeps the earlier explanations intact.
