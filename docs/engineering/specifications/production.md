# Production, inventory and lineage contracts

Canonical station/action functions own validation and one transaction for related records, movement, Events, explicit lineage and queued labels. Appsmith must not independently update source stock, create output and enqueue a second label. Failed validation must not leave partial source consumption or orphan outputs.

Sterilizer plans distinguish `single_recipe` and `multi_recipe`, with reviewed component set/size and actual output component history. `item_recipe_components` defines allowed/default plans; `lot_recipe_components` records production fact. Recipe editing cannot rewrite actual Lot component history or imported legacy ingredient text. Document recipe quantities/instructions are separate from actual production consumption.

Inoculation supports source modes with their own quantity/volume validation. Spawn-to-Bulk retains exact grain/substrate edges and proportional actual component amounts across output plans. Strain compatibility, source sufficiency and output timestamps are validated centrally. Harvest records fresh/freezer tray Products linked to blocks, Harvest events and flush/yield metadata. Trays are not growing Lots.

Product return creates a new Lot with `lots.source_product_id` as the explicit return edge. It cannot reopen an old consumed Lot or silently reuse an already-ordered/unavailable Product. Contextual return plus inoculation/spawn is atomic. Expiration visibility is separate from structural eligibility; expired opt-in does not authorize terminal/order-linked inventory. Original/earliest expiration and provenance survive, and downstream dates may shorten but not extend. Operating calendar semantics currently use America/Denver through the shared date helper and pinned function settings.

Extraction starts from an eligible freezer tray into an identified in-process extraction Lot, retaining source Product/business identity, strain/vendor provenance, measured material and solvent properties. It is not a finished extract Product or complete extraction lifecycle. Source mutation and label enqueue are database-owned.

Product business ID generation preserves existing IDs/UUIDs and resolves future suffix collisions under its tested concurrency contract. Do not assume four-character tails are globally unique or truncate longer collision fallback identifiers. Stable QR routing uses canonical Product/Lot IDs, rejects ambiguous mappings and preserves internal/authenticated routing distinctions. Old `public_link*` values are not fallback QR payloads.

Inventory reconciliation snapshots expected units at a location, resolves found Product/Lot IDs and validates concurrent changes before finalization. Both scopes are submitted atomically, with explicit Missing or Lost and shipped-correction review. Reconciliation is not a substitute for commerce return/accounting reversal. The queue's `printed_at` is daemon-owned; OS submission is distinct from physical completion.

Source contracts span `007`–`011`, `024`–`025`, `032`–`035`, `042`–`053`, `062` and their exact named tests. Preserve both independently named `051` migrations. [Database](database.md) explains ordering; [Reporting](reporting.md) defines how events and direct fields combine without manufacturing history.
