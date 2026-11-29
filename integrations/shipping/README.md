# USPS TEM adapter — #127

This server-side carrier boundary implements USPS address validation, domestic
quotes, purchase, original-label retrieval, cancellation and tracking. Manual
shipment recording in the operational UI is independent of these API privileges.
Only USPS is implemented. Grouped Carrier Pickup API integration follows access
and eligibility acceptance; manual pickup/drop-off records remain available.

## Current onboarding (operator-reported, 2026-11-29)

| Item | Status |
| --- | --- |
| Existing developer app | **DANK MUSHROOMS**, approved, created November 15, 2026; reuse it |
| Current product | **Default Access**; OAuth, domestic pricing/shipping options, address and tracking development can proceed |
| Shipping location | Ready to Ship |
| JADENS compatible 4 × 6 stock | Already available; stock acquisition is not a blocker |
| Business credit card configuration | Submitted with $500 preauthorization selection; payment account confirmation pending |
| Additional API products | Domestic Labels v3, Payments v3 and Carrier Pickup v3 requested; acceptance pending |
| Existing Woo credentials | Likely used by checkout rates; storage/presence not yet verified in the running installation |

Do not regenerate credentials or change WooCommerce settings. No USPS credential
configuration was found in tracked RootedOps sources. RootedOps supplies a read-only
redacted plugin/settings inventory script to check presence in the authorized
WordPress environment without displaying values. Reuse verified private credentials
through a server-side secret file; do not put them in Appsmith or an issue/comment.

## Worker and approval

Apply 066 from the operational-stage PR, then incremental migration 067:

```sh
psql "$MP_DATABASE_URL" -X -v ON_ERROR_STOP=1 -f schema/pgsql/067_usps_worker_recovery.sql
python3 -m pip install 'psycopg[binary]>=3.2,<4'
# Inject MP_SHIPPING_DATABASE_URL for the restricted worker role, and a private
# config based on usps.tem.example.json using the EXISTING developer application.
python3 integrations/shipping/worker.py --config /PRIVATE/usps-tem.json --enabled-tem
```

Run one invocation after a request/approval, or wire it to the existing private
staging job runner. No recurring schedule, new HTTP listener or printing service is
created. Quote requests do not call Payments or Labels. Label purchase/cancellation
requires the additional privileges and a confirmed USPS payment arrangement.
Review sender, account type, rate indicator, processing category, mailing date and
USPS Ship/MID enrollment against the account's actual capabilities. The example
does not establish an EPS account or assume the submitted credit card funds it.

The worker commits a DB claim before purchase, uses the original purchase UUID and
approved payload, persists returned PDF/receipt/cost before printing, and never
automatically retries a purchase on any HTTP/transport/parse/DB error. Production
API origins are deliberately disabled. This remains true even with working keys.
User authorization and acceptance must precede any future production implementation.

USPS explicitly documents that its create-label endpoint is **not idempotent**:
resubmitting the UUID can produce another charged label. Use retrieval for an
uncertain original purchase, never a second purchase:

```sh
python3 integrations/shipping/worker.py --config /PRIVATE/usps-tem.json \
  --enabled-tem --reconcile-id ORIGINAL_BOX_UUID
```

USPS label-reprint retrieval has limits (mailing date and number of retrievals).
Normal local print retry reads persisted bytes and consumes no carrier retrieval.
If retrieval fails, keep the package uncertain and reconcile with USPS; do not
reset it to approved. A cancellation timeout stays refund_pending. Confirm its
result using USPS evidence and the restricted worker callback; do not repeat it
blindly. A refund request/dispute is separate from confirmation that funds returned.
Actual paid amount changes are recorded and block printing until operator review.

The callback's durable identity makes a replayed identical receipt a no-op.
Migration 067 separates refund dispute identifiers from the original purchase
reference and adds worker-only inspect/recovery. To roll back adapter use, stop the
worker and revoke its EXECUTE grant; retain migration 067 and all evidence. No
destructive down migration resets pending purchases or removes paid artifacts.

## Tests and acceptance limits

```sh
python3 -m unittest discover -s integrations/shipping/tests -v
```

Synthetic endpoint tests cover all three requested domestic services, OAuth and
Payments separation, exact approved request/UUID, multipart label extraction,
purchase timeout without repeat, retrieval-only recovery, cancellation and tracking.
No TEM calls with real credentials have been made. API compatibility, account
permissions and funding remain acceptance gates; mocked success is not proof of
USPS authorization. Native PostgreSQL lifecycle/concurrency and restored-data
tests are separate from carrier mocks. The Appsmith runtime import, actual printer
barcode and fresh-host restore/operator workflow still need isolated acceptance.

Official specifications consulted November 29, 2026:

- [Getting started and TEM](https://developers.usps.com/getting-started)
- [Domestic Labels v3: multipart response, purchase/reprint/cancel and UUID behavior](https://developers.usps.com/domesticlabelsv3)
- [Domestic Prices v3](https://developers.usps.com/domesticpricesv3)
- [Payments v3: PAYER/LABEL_OWNER, enrollment and authorization tokens](https://developers.usps.com/paymentsv3)
- [USPS official request/response examples](https://github.com/USPS/api-examples)
- [Tracking v3](https://developers.usps.com/trackingv3)

Tracking v3 is now documented as legacy with retirement July 31, 2027. Verify
v3r2 enrollment/response acceptance before enabling automatic tracking polling;
do not infer delivery by parsing a free-text summary.
