# MushroomProcess v1.2.8

- Make the Woo Pack and Dispatch workflow independent of n8n environment-variable access, using the public canonical Woo origin and an explicit local fulfillment switch.
- Preserve authenticated webhooks, private credential bindings, order/QR validation and administrative link checks. Workflow imports remain inactive until configured and published.
- Exercise validation and URL expressions with environment reads blocked. Patch phase only; no tag.

