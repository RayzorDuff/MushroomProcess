# PostgreSQL source reference

Current installation is in [INSTALL](../../INSTALL.md), upgrades in [Upgrading](../../docs/UPGRADING.md), and invariants in [database specifications](../../docs/engineering/specifications/database.md). Do not run any file list here as a script.

The ordered [migration registry](migrations.json) is authoritative for every numbered file's kind, release, order, requirements and reviewed hash; the lists below are a convenience index. Allocate numbers with the procedure in [Development](../../docs/DEVELOPMENT.md#allocating-a-postgresql-migration).

## Release-bounded layout

| Location | Contents | Used by |
| --- | --- | --- |
| `base/` | Generated current schema, safe reference data and constraints | Empty databases only |
| `migrations/` | Published release 1.4.0 to target 1.5.0 | Upgrades |
| `migrations/archive/v<release>/` | Earlier transitions, grouped by destination release | Upgrades from older releases |
| `history/bootstrap/` | First PostgreSQL release, loader and backfill history | Provenance and CI replay; never an upgrade |

Upgrades are supported from releases 1.3.0 and 1.4.0. Transitions into 1.2.0 and 1.3.0 are preserved but cannot run: released migration 031 refuses the schema produced by the earlier files.

`scripts/generate_base_schema.py --write` regenerates `base/` after a migration is added; CI fails if it differs from the replayed history. After a release is published and tagged, `make rotate-migrations NEXT=x.y.z` archives the batch its tag contains.

## Current base

- [001_schema.sql](base/001_schema.sql)
- [002_reference_data.sql](base/002_reference_data.sql)
- [003_constraints.sql](base/003_constraints.sql)

## Active migrations (1.5.0 → 1.6.0)

Files in `migrations/`. The registry lists the current batch.

- [118_capture_processors.sql](migrations/118_capture_processors.sql)
- [119_inventory_transitions.sql](migrations/119_inventory_transitions.sql)
- [120_reporting_lineage_graph.sql](migrations/120_reporting_lineage_graph.sql)
- [121_lifecycle_forecasting.sql](migrations/121_lifecycle_forecasting.sql)
- [122_ingredient_receipts.sql](migrations/122_ingredient_receipts.sql)
- [123_shipping_cartons.sql](migrations/123_shipping_cartons.sql)
- [125_material_transformations.sql](migrations/125_material_transformations.sql)
- [126_packing_slips.sql](migrations/126_packing_slips.sql)
- [127_delivery_photos.sql](migrations/127_delivery_photos.sql)
- [128_qr_scan_analytics.sql](migrations/128_qr_scan_analytics.sql)

## Released in 1.5.0

- [065_production_printer_routing.sql](migrations/archive/v1.5.0/065_production_printer_routing.sql)
- [066_shipment_preparation.sql](migrations/archive/v1.5.0/066_shipment_preparation.sql)
- [067_usps_worker_recovery.sql](migrations/archive/v1.5.0/067_usps_worker_recovery.sql)
- [068_shipment_operations.sql](migrations/archive/v1.5.0/068_shipment_operations.sql)
- [069_shipping_zip_and_print_target.sql](migrations/archive/v1.5.0/069_shipping_zip_and_print_target.sql)
- [071_woo_zero_balance.sql](migrations/archive/v1.5.0/071_woo_zero_balance.sql)
- [072_usps_carrier_provenance.sql](migrations/archive/v1.5.0/072_usps_carrier_provenance.sql)
- [073_usps_pickups.sql](migrations/archive/v1.5.0/073_usps_pickups.sql)
- [074_inventory_commerce_mapping.sql](migrations/archive/v1.5.0/074_inventory_commerce_mapping.sql)
- [075_dried_weight_eligibility.sql](migrations/archive/v1.5.0/075_dried_weight_eligibility.sql)
- [076_shipping_operator_readiness.sql](migrations/archive/v1.5.0/076_shipping_operator_readiness.sql)
- [077_preserve_disabled_order_holds.sql](migrations/archive/v1.5.0/077_preserve_disabled_order_holds.sql)
- [078_shipping_carrier_scope.sql](migrations/archive/v1.5.0/078_shipping_carrier_scope.sql)
- [079_shipping_print_confirmation_retry.sql](migrations/archive/v1.5.0/079_shipping_print_confirmation_retry.sql)
- [080_catalog_tax_readiness.sql](migrations/archive/v1.5.0/080_catalog_tax_readiness.sql)
- [081_catalog_tax_commit.sql](migrations/archive/v1.5.0/081_catalog_tax_commit.sql)
- [082_catalog_activation_upsert.sql](migrations/archive/v1.5.0/082_catalog_activation_upsert.sql)
- [083_catalog_tax_revocation.sql](migrations/archive/v1.5.0/083_catalog_tax_revocation.sql)
- [084_shipping_unit_display_size.sql](migrations/archive/v1.5.0/084_shipping_unit_display_size.sql)
- [085_production_shipping_policy.sql](migrations/archive/v1.5.0/085_production_shipping_policy.sql)
- [086_production_carrier_pickup.sql](migrations/archive/v1.5.0/086_production_carrier_pickup.sql)
- [088_shipping_policy_readonly_and_roles.sql](migrations/archive/v1.5.0/088_shipping_policy_readonly_and_roles.sql)
- [089_usps_tracking_and_custody.sql](migrations/archive/v1.5.0/089_usps_tracking_and_custody.sql)
- [090_bulk_manual_custody_confirmation.sql](migrations/archive/v1.5.0/090_bulk_manual_custody_confirmation.sql)
- [091_method_specific_fulfillment_milestones.sql](migrations/archive/v1.5.0/091_method_specific_fulfillment_milestones.sql)
- [092_local_delivery_label.sql](migrations/archive/v1.5.0/092_local_delivery_label.sql)
- [093_catalog_list_performance.sql](migrations/archive/v1.5.0/093_catalog_list_performance.sql)
- [094_catalog_visibility.sql](migrations/archive/v1.5.0/094_catalog_visibility.sql)
- [095_heat_treatment.sql](migrations/archive/v1.5.0/095_heat_treatment.sql)
- [096_catalog_product_workflow.sql](migrations/archive/v1.5.0/096_catalog_product_workflow.sql)
- [097_catalog_local_lifecycle.sql](migrations/archive/v1.5.0/097_catalog_local_lifecycle.sql)
- [098_catalog_publication_readiness.sql](migrations/archive/v1.5.0/098_catalog_publication_readiness.sql)
- [099_catalog_automatic_processing.sql](migrations/archive/v1.5.0/099_catalog_automatic_processing.sql)
- [101_generated_id_collisions.sql](migrations/archive/v1.5.0/101_generated_id_collisions.sql)
- [102_manual_shipment_correction.sql](migrations/archive/v1.5.0/102_manual_shipment_correction.sql)
- [103_order_completion.sql](migrations/archive/v1.5.0/103_order_completion.sql)
- [104_stock_publisher.sql](migrations/archive/v1.5.0/104_stock_publisher.sql)
- [105_publish_and_activate.sql](migrations/archive/v1.5.0/105_publish_and_activate.sql)
- [106_catalog_storefront_details.sql](migrations/archive/v1.5.0/106_catalog_storefront_details.sql)
- [107_harvest_multiple_lots.sql](migrations/archive/v1.5.0/107_harvest_multiple_lots.sql)
- [108_application_settings.sql](migrations/archive/v1.5.0/108_application_settings.sql)
- [109_cash_orders.sql](migrations/archive/v1.5.0/109_cash_orders.sql)
- [110_lifecycle_state_reconciliation.sql](migrations/archive/v1.5.0/110_lifecycle_state_reconciliation.sql)
- [111_cash_deferral_shipping_methods.sql](migrations/archive/v1.5.0/111_cash_deferral_shipping_methods.sql)
- [114_cash_collection.sql](migrations/archive/v1.5.0/114_cash_collection.sql)
- [115_product_families.sql](migrations/archive/v1.5.0/115_product_families.sql)
- [116_lc_package_to_order.sql](migrations/archive/v1.5.0/116_lc_package_to_order.sql)
- [117_mapping_stabilization.sql](migrations/archive/v1.5.0/117_mapping_stabilization.sql)

## Archived transition 1.3.0 (from 1.2.0)

- [041_payment_provider_neutral.sql](migrations/archive/v1.3.0/041_payment_provider_neutral.sql)
- [042_product_return_to_lot.sql](migrations/archive/v1.3.0/042_product_return_to_lot.sql)
- [043_product_return_lineage.sql](migrations/archive/v1.3.0/043_product_return_lineage.sql)
- [044_product_cultivation_context.sql](migrations/archive/v1.3.0/044_product_cultivation_context.sql)
- [045_product_cultivation_phase2_corrections.sql](migrations/archive/v1.3.0/045_product_cultivation_phase2_corrections.sql)
- [046_expired_product_cultivation_opt_in.sql](migrations/archive/v1.3.0/046_expired_product_cultivation_opt_in.sql)
- [047_product_spawn_storage_fallback.sql](migrations/archive/v1.3.0/047_product_spawn_storage_fallback.sql)
- [048_product_inoculate_product_target_storage.sql](migrations/archive/v1.3.0/048_product_inoculate_product_target_storage.sql)
- [049_spawn_to_bulk_component_weight_normalization.sql](migrations/archive/v1.3.0/049_spawn_to_bulk_component_weight_normalization.sql)
- [050_extraction_batch_phase_1.sql](migrations/archive/v1.3.0/050_extraction_batch_phase_1.sql)
- [051_erp_commerce_catalog.sql](migrations/archive/v1.3.0/051_erp_commerce_catalog.sql)
- [051_extraction_batch_provenance.sql](migrations/archive/v1.3.0/051_extraction_batch_provenance.sql)
- [052_commerce_order_ledger.sql](migrations/archive/v1.3.0/052_commerce_order_ledger.sql)
- [053_preserve_product_spawn_timezone.sql](migrations/archive/v1.3.0/053_preserve_product_spawn_timezone.sql)
- [054_commerce_operational_bridge.sql](migrations/archive/v1.3.0/054_commerce_operational_bridge.sql)
- [055_commerce_atomic_shipment.sql](migrations/archive/v1.3.0/055_commerce_atomic_shipment.sql)
- [056_commerce_pack_dispatch.sql](migrations/archive/v1.3.0/056_commerce_pack_dispatch.sql)
- [057_commerce_lot_dispatch.sql](migrations/archive/v1.3.0/057_commerce_lot_dispatch.sql)
- [058_ecwid_shared_inventory.sql](migrations/archive/v1.3.0/058_ecwid_shared_inventory.sql)
- [059_commerce_shared_pool_fulfillment.sql](migrations/archive/v1.3.0/059_commerce_shared_pool_fulfillment.sql)
- [060_fulfillment_allocation.sql](migrations/archive/v1.3.0/060_fulfillment_allocation.sql)
- [061_commerce_cash_receipts.sql](migrations/archive/v1.3.0/061_commerce_cash_receipts.sql)
- [062_product_id_collision.sql](migrations/archive/v1.3.0/062_product_id_collision.sql)
- [063_fulfillment_search_performance.sql](migrations/archive/v1.3.0/063_fulfillment_search_performance.sql)
- [064_woo_inventory_assignment.sql](migrations/archive/v1.3.0/064_woo_inventory_assignment.sql)

## Archived transition 1.2.0 (from 1.1.0)

- [024_inventory_reconciliation.sql](migrations/archive/v1.2.0/024_inventory_reconciliation.sql)
- [025_inventory_reconciliation_lots.sql](migrations/archive/v1.2.0/025_inventory_reconciliation_lots.sql)
- [026_ecommerce_provider_neutral.sql](migrations/archive/v1.2.0/026_ecommerce_provider_neutral.sql)
- [027_ecommerce_ecwid_catalog_sync.sql](migrations/archive/v1.2.0/027_ecommerce_ecwid_catalog_sync.sql)
- [028_qr_resolver.sql](migrations/archive/v1.2.0/028_qr_resolver.sql)
- [029_qr_product_routing.sql](migrations/archive/v1.2.0/029_qr_product_routing.sql)
- [030_qr_scan_log.sql](migrations/archive/v1.2.0/030_qr_scan_log.sql)
- [031_remove_legacy_public_links.sql](migrations/archive/v1.2.0/031_remove_legacy_public_links.sql)
- [032_recipe_management.sql](migrations/archive/v1.2.0/032_recipe_management.sql)
- [033_recipe_document_model.sql](migrations/archive/v1.2.0/033_recipe_document_model.sql)
- [034_recipe_admin_document_wiring.sql](migrations/archive/v1.2.0/034_recipe_admin_document_wiring.sql)
- [035_native_postgres_views.sql](migrations/archive/v1.2.0/035_native_postgres_views.sql)
- [036_reporting_lifecycle.sql](migrations/archive/v1.2.0/036_reporting_lifecycle.sql)
- [037_reporting_lineage.sql](migrations/archive/v1.2.0/037_reporting_lineage.sql)
- [038_reporting_cohort.sql](migrations/archive/v1.2.0/038_reporting_cohort.sql)
- [039_reporting_inventory.sql](migrations/archive/v1.2.0/039_reporting_inventory.sql)

The [1.4.0 transition](migrations/archive/v1.4.0/transition.json) changed no schema.

## Bootstrap history

- [001_tables.sql](history/bootstrap/001_tables.sql)
- [002_links.sql](history/bootstrap/002_links.sql)
- [003_views.sql](history/bootstrap/003_views.sql)
- [004_computed_views.sql](history/bootstrap/004_computed_views.sql)
- [005_helpers.sql](history/bootstrap/005_helpers.sql)
- [006_triggers.sql](history/bootstrap/006_triggers.sql)
- [007_sterilizer.sql](history/bootstrap/007_sterilizer.sql)
- [008_lot_actions.sql](history/bootstrap/008_lot_actions.sql)
- [009_harvest_actions.sql](history/bootstrap/009_harvest_actions.sql)
- [010_spawn_to_bulk.sql](history/bootstrap/010_spawn_to_bulk.sql)
- [011_print_queue_actions.sql](history/bootstrap/011_print_queue_actions.sql)
- [012_ecommerce_order_upsert.sql](history/bootstrap/012_ecommerce_order_upsert.sql)
- [021_personnel_reviews.sql](history/bootstrap/021_personnel_reviews.sql)
- [022_personnel_reviews_seeds.sql](history/bootstrap/022_personnel_reviews_seeds.sql)
- [023_operator_identity.sql](history/bootstrap/023_operator_identity.sql)
- [100_load.sql](history/bootstrap/100_load.sql)
- [124_operator_identity_backfill_and_review_integration.sql](history/bootstrap/124_operator_identity_backfill_and_review_integration.sql)

[Tests](tests/README.md), [optional synthetic recipe data](data/README.md), [operations](operations/) and [rollback](rollback/) remain code-adjacent. The separately applied operator/review integration (124) and the historical loader (100) are never part of a clean install or upgrade.
