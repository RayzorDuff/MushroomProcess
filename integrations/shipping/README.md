# Carrier adapter source

The server-side USPS TEM adapter is implemented in `carriers.py` and `worker.py`; private configuration uses RootedOps `.env` (the JSON example is a synthetic test fixture only). The recurring worker supports separately authorized production mode. See [carrier operations](../../docs/operations/commerce.md#usps-carrier-adapter-tem-staging) and [purchase recovery contracts](../../docs/engineering/specifications/commerce.md#usps-adapter-and-purchase-recovery). Run synthetic tests with `python3 -m unittest discover -s integrations/shipping/tests -v`. No live carrier authorization is implied.

The RootedOps systemd unit passes `%d/shipping.env` with `LoadCredential=`. The worker accepts the root-owned 0440 projection directly in that service's root-owned directory under `/run/credentials`, as named by `CREDENTIALS_DIRECTORY`. Ordinary dotenv files must remain private to the file owner, such as mode 0600.

## Standalone TEM diagnostics

Run from the reviewed checkout as the same private Linux account that will execute the worker:

```sh
python3 integrations/shipping/diagnostic.py --env-file ~/RootedOps/.env
```

Standalone Addresses API access is optional and defaults to disabled (`MP_SHIPPING_USPS_ADDRESS_VALIDATION_ENABLED=false`). Quotes use supplied ZIP codes and retain the supplied destination without claiming USPS validation. Domestic Labels requests still submit the full address and propagate carrier rejection; no automatic fallback on address rejection. Set the flag true only with authorized Addresses API access. Uses configured business address for both endpoints, a 1 lb 9×6×3 inch parcel and today's date. No DB, order, payment authorization request or label purchase. To explicitly generate a TEM-only label:

```sh
umask 077
mkdir -p ~/private-backups/usps-tem
chmod 700 ~/private-backups/usps-tem
python3 integrations/shipping/diagnostic.py --env-file ~/RootedOps/.env --label-service USPS_GROUND_ADVANTAGE --confirm-tem-label --output ~/private-backups/usps-tem/test-label.pdf
```

Inspect the actual watermark and media before printing; never mail TEM labels. Output is exclusive; retain the private .attempt marker and do not repeat an uncertain label request. Tokens and local rolling 24-hour 100-label-call budget persist in ~/.cache/mushroomprocess/usps-tem (0700 directory, 0600 state). This is disposable runtime state, not configuration; never publish or back up tokens. Limits only cover invocations under this account on this host, not Woo or other applications. Worker requires MP_SHIPPING_USPS_ENABLED=true, --environment tem, isolated database URL via MP_SHIPPING_DATABASE_URL and migration 072. Keep production disabled.

TEM pricing acceptance (2026-12-10): native responses returned multiple rate options and totalBasePrice, not totalPrice. Match exactly one commercial machinable single-piece rate for the requested service, with SP/NONE/no extras; reject missing, duplicate or inconsistent rates. Cubic, flat rate and PMOD pricing are not automatically selected. Quote-only diagnostics test all services independently; label diagnostics quote only the explicitly selected service. Actual label response acceptance remains pending.
