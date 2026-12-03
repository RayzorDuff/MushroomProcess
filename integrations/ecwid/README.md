# Legacy Ecwid and Airtable utilities

The adjacent Node scripts and shared library retain the former Airtable catalog/order sync implementation and UPC pool references. They remain code-adjacent historical compatibility utilities, not the PostgreSQL production publication path. Do not schedule them alongside current inventory workflows or use an old absolute-stock writer to reset a live publication baseline.

Current PostgreSQL Ecwid compatibility is implemented by SQL inventory/publication contracts, `scripts/ecwid_inventory_publish.py` and the reviewed n8n workflows. Use [commerce operations](../../docs/operations/commerce.md) and [commerce specifications](../../docs/engineering/specifications/commerce.md) for current ownership and retry rules. Original setup/environment details remain preserved in the engineering source archive for maintenance of a specifically reviewed legacy installation.
