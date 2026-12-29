# MushroomProcess v1.5.0 — Commerce Operations and Liquid Culture

This release connects cultivation inventory to selling. An operator can publish a product with one action, group products into variable product families, sell lawful gourmet and functional liquid culture syringes that are packaged after the order, and follow an order through payment, preparation and shipment.

## Highlights

- **Publish & Activate Product** creates or verifies the store product, publishes it and waits for the storefront readback. The ERPNext tax classification and WooCommerce categories are chosen in the same form.
- **Product families**: a family declares its own attributes, and only the combinations an operator enrols are sold. Every variation keeps its own SKU, ERPNext Item, price, tax classification and stock. Changing families requires the `settings.write` permission.
- **Culture Preparation**: availability comes from reviewed flask volume, an order holds specific flasks, and syringes become real Products when they are prepared. Nothing is sold this way until a specification is saved and enabled.
- **Shipping**: staged shipment preparation, 4 × 6 printing, reviewed USPS labels, Carrier Pickup and tracking, manual UPS and FedEx records, and audited custody and delivery.
- **Catalog**: the Inventory & Commerce Mapping workspace with ERPNext tax classification, visibility control and automatic processing under restricted roles.
- **Everyday product creation**: one product form, families managed in the standard view, and verified variations no longer report false editorial drift.
- **Schema**: new installations load one current base schema, and upgrades run only the changes since the installed release.
- **Cash**: orders entered by an administrator and orders paid at handover show what is due, what was received and whether ERPNext has posted it.
- **Operations**: multiple-lot harvest, detection of missed lot lifecycle steps, scanning within pages, clearer fulfillment and shipment steps, and an application settings page.

## Upgrading from 1.4.0

This release contains all database migrations after 1.4.0, numbered 065 through 117, in registry order. Migration 117 (product mapping) must be installed before the new Appsmith export is imported: an older database ignores the chosen product family and would create a standalone product. It requires the matching **RootedOps 1.8.0** worker, ERPNext app and WordPress plugin; upgrade MushroomProcess first. Sources older than 1.3.0 are not supported.

1. Record the installed revision, back up and verify that the backup can be restored.
2. Pause catalog processing, order intake, the stock publisher and other writers that the upgrade affects.
3. Run `bash scripts/deploy_latest_migrations.sh --from 1.4.0 --dry-run`. If it reports that the source release is not proven, stop and keep its `MISSING:` lines; see [Upgrading](../../docs/UPGRADING.md#plan-apply-and-verify). Otherwise review the list, then apply it with `--backup-evidence` and `--maintenance-reference`, adding `--skip-verify` until the restricted roles exist.
4. Provision the restricted roles as described in [Upgrading](../../docs/UPGRADING.md#plan-apply-and-verify), re-run `schema/pgsql/ops/commerce_role_grants.sql`, follow the role steps for migrations 104 and 114, then run the same command with `--verify`.
5. Grant `settings.write` to the administrators who may change settings, families and culture specifications: `SELECT public.mp_setting_grant_admin('<Appsmith user email>');`. Until someone holds it, nobody can change them.
6. Install RootedOps 1.8.0, import the Appsmith export and the changed workflows, verify the pages read-only, then resume the writers.

An installation that already applied some or all of these migrations is still a 1.4.0 source: each one is checked and only missing ones run.

The details for each migration are in [Upgrading](../../docs/UPGRADING.md).

## Compatibility and limitations

- To roll back the application, restore the previous Appsmith export and RootedOps release; keep the migrations and their records. First set published family parents to **Private** in WooCommerce, because an earlier RootedOps release cannot publish stock to their variations. The rollback scripts for 115 and 116 refuse while holds, preparation records or storefront variations exist.
- The database trusts the operator identity that the application supplies.
- The family and culture fields are reset by **Refresh Status**.
- Existing standalone culture listings are not converted. Retiring them is a separate, reviewed operator procedure in RootedOps.
