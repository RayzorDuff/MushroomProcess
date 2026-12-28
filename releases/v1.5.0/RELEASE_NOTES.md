# MushroomProcess v1.5.0 — Commerce Operations and Liquid Culture

This release connects cultivation inventory to selling. An operator can publish a product with one action, group products into variable product families, sell lawful gourmet and functional liquid culture syringes that are packaged after the order, and follow an order through payment, preparation and shipment.

## Highlights

- **Publish & Activate Product** creates or verifies the store product, publishes it and waits for the storefront readback. The ERPNext tax classification and WooCommerce categories are chosen in the same form.
- **Product families**: a family declares its own attributes, and only the combinations an operator enrols are sold. Every variation keeps its own SKU, ERPNext Item, price, tax classification and stock. Changing families requires the `settings.write` permission.
- **Culture Preparation**: availability comes from reviewed flask volume, an order holds specific flasks, and syringes become real Products when they are prepared. Nothing is sold this way until a specification is saved and enabled.
- **Cash**: orders entered by an administrator and orders paid at handover show what is due, what was received and whether ERPNext has posted it.
- **Operations**: multiple-lot harvest, detection of missed lot lifecycle steps, scanning within pages, clearer fulfillment and shipment steps, and an application settings page.

## Upgrading from 1.4.0

This release contains database migrations 101–116 in registry order. It requires the matching **RootedOps 1.8.0** worker, ERPNext app and WordPress plugin; upgrade MushroomProcess first.

1. Record the installed revision, back up and verify that the backup can be restored.
2. Pause catalog processing, order intake, the stock publisher and other writers that the upgrade affects.
3. Run `bash scripts/deploy_latest_migrations.sh --dry-run`, review the list, then run it without `--dry-run`.
4. Re-run the role files with the installed role names (`schema/pgsql/operations/074_catalog_provision.sql`, `schema/pgsql/ops/commerce_role_grants.sql`), and follow the role steps for migrations 104 and 114.
5. Grant `settings.write` to the administrators who may change settings, families and culture specifications: `SELECT public.mp_setting_grant_admin('<Appsmith user email>');`. Until someone holds it, nobody can change them.
6. Install RootedOps 1.8.0, import the Appsmith export and the changed workflows, verify the pages read-only, then resume the writers.

The details for each migration are in [Upgrading](../../docs/UPGRADING.md).

## Compatibility and limitations

- To roll back the application, restore the previous Appsmith export and RootedOps release; keep the migrations and their records. First set published family parents to **Private** in WooCommerce, because an earlier RootedOps release cannot publish stock to their variations. The rollback scripts for 115 and 116 refuse while holds, preparation records or storefront variations exist.
- The database trusts the operator identity that the application supplies.
- The family and culture fields are reset by **Refresh Status**.
- Existing standalone culture listings are not converted. Retiring them is a separate, reviewed operator procedure in RootedOps.
