# Order ledger implementation reference

Canonical functions and tables live in exact SQL migrations 052–064. Provider/site/order/line identities, source event revisions, shared admission locks and immutable movement/financial receipts are separate from legacy ecommerce display links.

The current [commerce specification](../../docs/engineering/specifications/commerce.md) consolidates admission, payment-role, reservation, shared-pool and partial movement rules. Read it with actual function definitions and tests before changing the envelope or acknowledgment contract. Do not apply the original string-only completion model to the later explicit Product acknowledgment or Woo assignment paths.

Receiver, operational and payment/accounting verifier responsibilities stay distinct. RootedOps verifies external intake/accounting; private grants and activation remain installation state. Preserved original design/validation notes are in the consolidated engineering archive, not a second current deployment sequence.
