# Carrier adapter source

The server-side USPS TEM adapter is implemented in `carriers.py` and `worker.py`; private configuration follows `usps.tem.example.json`. Production origins are blocked. See [carrier operations](../../docs/operations/commerce.md#usps-carrier-adapter-tem-staging) and [purchase recovery contracts](../../docs/engineering/specifications/commerce.md#usps-adapter-and-purchase-recovery). Run synthetic tests with `python3 -m unittest discover -s integrations/shipping/tests -v`. No live carrier authorization is implied.
