# MushroomProcess v1.2.9

- Replace the visible Ecwid fulfillment flow with Woo order/item selection, named customer/date fields, matching inventory search and the existing QR scanner pattern.
- Add atomic physical Product/Lot assignment with stable receipt identity, reservation conversion and separate pending delivery metadata. Assignment does not enqueue Woo/ERP delivery or post accounting.
- Hide legacy payment matching and detailed label forms; retain a WordPress order link and preserve unrelated Appsmith pages/datasources.
- Include migration 064, a backed-up Linode setup script and assignment/UI regressions. Patch phase only; no tag; hosted import/physical acceptance remains required.


See [installation](../../doc/woo-fulfillment-assignment.md).
