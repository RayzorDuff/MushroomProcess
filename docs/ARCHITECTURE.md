# Architecture

MushroomProcess is a PostgreSQL application with an Appsmith operator interface. Most internal actions call database functions directly; n8n handles external systems and asynchronous integrations. NocoDB is optional administration and a supported access path for the current print daemon. Airtable code/exports remain historical parity and migration evidence, not the authority for new production behavior.

```mermaid
flowchart TD
  UI["Appsmith operators"] --> DB["PostgreSQL operations and lineage"]
  UI --> API["n8n external integrations"]
  API --> DB
  API --> EXT["Storefronts and RootedOps adapters"]
  DB --> NC["NocoDB views and queue access"]
  NC --> PRINT["Local label daemon"]
```

## Data and transaction ownership

Items/Recipes/Strains define production intent; Lots carry in-process material; Products carry trays/packages; Events and explicit relationships retain history. PostgreSQL functions own validation, transactions, consumption, output creation, lineage and queueing. Appsmith collects inputs and displays state; it must not reproduce a multi-row operation as unrelated client writes.

`v_*` and `vc_*` views provide compatibility/display contracts. Base tables remain writable through reviewed operations. Materialized business identifiers, surrogate keys and Airtable provenance IDs have different roles; none may be casually rewritten during a move or import. See [database](engineering/specifications/database.md) and [production](engineering/specifications/production.md).

## Commerce and integration boundaries

MP owns physical stock and reservation/assignment receipts. ERPNext owns commercial content and reviewed accounting. RootedOps owns authenticated intake/accounting adapters and shared hosting. Storefront/provider identities are scoped, not interchangeable numeric order IDs. Current Woo inventory search/assignment are prepared SQL; Woo list/order-link work crosses n8n with private credentials. Inventory Shipped is distinct from handoff/delivery and financial posting.

SignatureGate consumes selected available-product and movement contracts for its own workflows; it does not own MP schema or grant permission to reset cultivation inventory. Its application and split UI source retain separate repository/release ownership.

## Source boundaries

| Location | Authority |
| --- | --- |
| `schema/pgsql/` | Installed exact SQL definitions, tests, guards and migration dependencies |
| `appsmith/MushroomProcess.json` | Committed application import artifact and both page states |
| Appsmith JS, overlays and renderers | Scoped source used to generate the relevant export sections |
| `appsmith/navigation/` | Logical labels/groups with stable page/slugs |
| `n8n/workflows/` | Workflow definitions; private credentials/activation remain installation state |
| `print-daemon/` | Local queue/label rendering and submission behavior |
| `schema/export/`, `airtable/` | Historical source/provenance and retained compatibility tooling |
| `docs/` | Current guides/contracts; indexed archives are non-authoritative history |

RootedOps supplies host-level TLS, backup and recovery procedures. Importing Git source alone does not restore application identities, private credentials, mounted data or provider acceptance.
