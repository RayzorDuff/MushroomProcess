# Configuration

Configuration spans the database catalog, Appsmith server-side datasources, n8n credentials/environment and the printer host. There is no single MushroomProcess `.env` that configures the whole application. Keep credentials and deployment receipts private.

| Owner | Configuration |
| --- | --- |
| PostgreSQL | Items, recipe/component plans, strains, locations, provider mappings, roles and installed exact migration definitions. |
| Appsmith | Login/workspace permissions and existing PostgreSQL/n8n datasource bindings. Both published and editor definitions matter. |
| n8n | PostgreSQL/provider credentials, authenticated webhook owners, URLs, schedules and explicit activation. |
| NocoDB | External PostgreSQL base metadata/access and read-view versus writable-table identities. |
| Print host | Private daemon env file, printer queues, dimensions, routing and instance identity. |
| RootedOps or hosting administrator | Containers, private database secrets, network/TLS, service accounts and backup/recovery configuration. |

## Application and integration identity

The canonical export uses `mushroomprocess-postgres` for internal database actions. REST datasources include `mushroomprocess-n8n`, `mushroomprocess-cash-n8n` and `mushroomprocess-commerce-n8n`. A familiar datasource name is not proof of the correct database or credential. Verify actual server identity privately; never embed provider tokens in browser code.

Current Woo actions use ledger site key `danks.store` and an explicit production WordPress origin. The order-link guard accepts a separate Test3 origin only for the exact Test3 Appsmith host and local browser rehearsal hosts. Lookalike names are not test mode. These values are current implementation constraints, not neutral defaults for a new organization; review `appsmith/woo_fulfillment_ui.js`, its renderer and the Woo workflow together before adapting them. Do not weaken URL or order-identity validation to make a different domain work.

The cultivation operating date is centralized in `mp_cultivation_operating_date()` and currently uses America/Denver. PostgreSQL session/server timezone alone does not change that rule. General installation timezone settings do not implement a per-organization cultivation calendar.

## Workflow settings

Review required variables from the exact selected workflow, not a combined legacy environment list. Ecwid uses `ECWID_STORE_ID` and `ECWID_SECRET_TOKEN`; Clover integrations require their separately reviewed merchant credentials. QR routing uses `MP_APP_LOTS_URL`, `MP_APP_PRODUCTS_URL` and `MP_REGULATED_BUSINESS_URL`. Reports have sender/recipient/timezone settings. Missing credentials must stop the affected integration rather than borrowing production values for tests.

Stock publication is controlled by the reviewed current publisher and its owner/mapping rules. Never enable both old absolute-stock publication and the shared-pool delta publisher. ERPNext and Woo branches require explicit reviewed configuration; source files and active flags are not deployment instructions. [Commerce](operations/commerce.md) explains acceptance limits.

Legacy schema-export tooling can load `schema/.env`; the print daemon reads its selected private env file. Neither is a replacement for Appsmith/n8n credentials. Do not copy example values over an existing installation.

## Application policy settings vs. local and secret configuration

Application-level policy settings live in PostgreSQL (`public.application_settings`, managed through **Administration → Settings**) and are strictly separated from deployment secrets and machine-local runtime files:

| Category | Belongs in | Examples |
| --- | --- | --- |
| Application policy defaults | PostgreSQL `public.application_settings` | Forecasting thresholds (`forecasting.*`), allowlisted QR candidate grouping rules (`qr_context.*`), prospective provider defaults (`commerce.default_provider`, `payments.default_processor`), shared non-secret label defaults (`printing.qr_resolver_base_url`, label dimensions) |
| Secrets and provider credentials | Private `.env`, Appsmith encrypted datasource auth, n8n credentials, systemd `LoadCredential` | `NOCODB_API_TOKEN`, `AIRTABLE_API_KEY`, `ECWID_SECRET_TOKEN`, WooCommerce/ERPNext/USPS/Clover credentials, database passwords |
| Machine-local print daemon config | Host-local `print-daemon/.env` | `NOCODB_URL`, `NOCODB_BASE_ID`, `DAEMON_INSTANCE_ID`, `PRINTER_NAME`, `STERI_SHEET_PRINTER`, `SUMATRA_EXE`, `LOG_DIR`, `TEMP_DIR`, `LOCK_DIR`, OS/CUPS/Sumatra driver options |
| Authorization and RBAC | Dedicated authorization tables (`mp_setting_administrators`, future RBAC tables) and PostgreSQL role grants | `settings.write` operator grants, PostgreSQL role execution grants |

Print daemons must always retain safe local startup defaults if optional database-sourced settings are unavailable. Registering prospective settings in `public.application_settings` does not activate new commerce providers, payment processors, or unimplemented runtime behavior, and global defaults never replace per-record `provider` or payment-processor fields.
