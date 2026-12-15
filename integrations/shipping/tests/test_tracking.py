"""Synthetic USPS tracking v3r2/v3 normalization, timezone, failure, and worker tests."""
import json
from pathlib import Path
import sys
import tempfile
import unittest
from urllib.error import HTTPError

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from carriers import USPS
from env_runtime import config_from_file
from tracking import (
    classify_event,
    normalize_tracking_response,
    parse_event_time,
    run_tracking_poll,
    tracking_url,
)


class MockTrackingTransport:
    def __init__(self, handler=None):
        self.requests = []
        self.handler = handler

    def __call__(self, method, url, headers, payload=None):
        self.requests.append((method, url, headers, payload))
        if url.endswith('/oauth2/v3/token'):
            return 'application/json', b'{"access_token":"SYNTHETIC-TRACK-OAUTH","expires_in":3600}'
        if self.handler:
            return self.handler(method, url, headers, payload)
        raise AssertionError('Unhandled URL: ' + url)


class TrackingTests(unittest.TestCase):
    def setUp(self):
        self.config = {
            'environment': 'production',
            'production_authorized': True,
            'tracking_enabled': True,
            'tracking_api_version': 'v3r2',
            'client_id': 'synthetic',
            'client_secret': 'synthetic',
            'from_address': {
                'firstName': 'Synthetic', 'lastName': 'Shipper',
                'streetAddress': '1 Example St', 'city': 'Johnstown', 'state': 'CO', 'ZIPCode': '80534',
            },
        }

    def test_tracking_url_helper(self):
        self.assertEqual(
            tracking_url('9400100000000000000001'),
            'https://tools.usps.com/go/TrackConfirmAction?tLabels=9400100000000000000001',
        )
        self.assertIsNone(tracking_url(''))

    def test_event_classification_distinguishes_all_lifecycle_stages(self):
        self.assertEqual(classify_event('GX', 'Shipping Label Created, USPS Awaiting Item', 'Pre-Shipment'), 'label_created')
        self.assertEqual(classify_event('MA', 'Pre-Shipment Info Sent to USPS, USPS Awaiting Item', 'Pre-Shipment'), 'pre_advice')
        self.assertEqual(classify_event('', 'Carrier Pickup Scheduled', 'Pre-Shipment'), 'pickup_scheduled')
        self.assertEqual(classify_event('03', 'USPS picked up item', 'Accepted'), 'carrier_accepted')
        self.assertEqual(classify_event('10', 'Arrived at USPS Regional Origin Facility', 'In Transit'), 'in_transit')
        self.assertEqual(classify_event('OF', 'Out for Delivery', 'Out for Delivery'), 'out_for_delivery')
        self.assertEqual(classify_event('01', 'Delivered, Front Door/Porch', 'Delivered'), 'delivered')
        self.assertEqual(classify_event('02', 'Notice Left (No Authorized Recipient Available)', 'Delivery Attempt'), 'delivery_exception')
        self.assertEqual(classify_event('09', 'Insufficient Address - Return to Sender', 'Alert'), 'return_to_sender')
        self.assertEqual(classify_event('ZZ', 'Unrecognized Carrier Scan', ''), 'unknown')

    def test_timezone_and_precision_handling(self):
        # Synthetic equivalent of Johnstown CO pickup on Dec 14, 2026 at 3:13 PM MST (-07:00)
        ts, dt, prec, tz = parse_event_time({
            'eventTimestamp': '2026-12-14T15:13:00-07:00',
            'GMTOffset': '-07:00',
        })
        self.assertEqual(ts, '2026-12-14T15:13:00-07:00')
        self.assertEqual(dt, '2026-12-14')
        self.assertEqual(prec, 'exact')
        self.assertEqual(tz, '-07:00')

        # Naive local timestamp + GMTOffset attaches offset accurately
        ts2, dt2, prec2, tz2 = parse_event_time({
            'eventTimestamp': '2026-12-14T15:13:00',
            'GMTOffset': '-7:00',
        })
        self.assertEqual(ts2, '2026-12-14T15:13:00-07:00')
        self.assertEqual(dt2, '2026-12-14')
        self.assertEqual(prec2, 'exact')
        self.assertEqual(tz2, '-07:00')

        # Date-only never invents a midnight timestamp
        ts3, dt3, prec3, tz3 = parse_event_time({'eventDate': '2026-12-14'})
        self.assertIsNone(ts3)
        self.assertEqual(dt3, '2026-12-14')
        self.assertEqual(prec3, 'date_only')
        self.assertIsNone(tz3)

        # Missing timestamp produces unknown precision cleanly
        self.assertEqual(parse_event_time({}), (None, None, 'unknown', None))

    def test_summary_only_never_fabricates_custody(self):
        normalized = normalize_tracking_response(
            {'trackingNumber': '9400SYNTH1', 'status': 'Delivered', 'statusCategory': 'Delivered', 'trackingEvents': []},
            '9400SYNTH1',
        )
        self.assertEqual(len(normalized['events']), 1)
        self.assertEqual(normalized['events'][0]['normalized_status'], 'unknown')

    def test_v3r2_batch_poll_never_calls_payments_and_records_synthetic_johnstown_acceptance(self):
        def handler(method, url, headers, payload):
            self.assertEqual(method, 'POST')
            self.assertTrue(url.endswith('/tracking/v3r2/tracking'))
            self.assertNotIn('X-Payment-Authorization-Token', headers)
            return 'application/json', json.dumps([
                {
                    'trackingNumber': '9400SYNTH240',
                    'statusCategory': 'Accepted',
                    'status': 'USPS picked up item',
                    'trackingEvents': [
                        {
                            'eventCode': 'GX',
                            'eventType': 'Shipping Label Created, USPS Awaiting Item',
                            'eventTimestamp': '2026-12-13T18:00:00-07:00',
                            'GMTOffset': '-07:00',
                            'eventCity': 'JOHNSTOWN',
                            'eventState': 'CO',
                            'eventZIPCode': '80534',
                        },
                        {
                            'eventCode': '03',
                            'eventType': 'USPS picked up item',
                            'eventTimestamp': '2026-12-14T15:13:00-07:00',
                            'GMTOffset': '-07:00',
                            'eventCity': 'JOHNSTOWN',
                            'eventState': 'CO',
                            'eventZIPCode': '80534',
                        },
                    ],
                },
            ]).encode()

        http = MockTrackingTransport(handler)
        carrier = USPS(self.config, send=http)
        calls = []

        def rpc(packet):
            calls.append(packet)
            if packet['action'] == 'candidates':
                return {'candidates': [{
                    'id': '00000000-0000-4000-8000-000000000240',
                    'tracking': '9400SYNTH240',
                    'mailing_date': '2026-12-14',
                    'destination_zip': '80202',
                }]}
            return {'ok': True, 'custody_established': True}

        summary = run_tracking_poll(rpc, carrier, environment='production', historical_reconciliation=True)
        self.assertEqual((summary['polled'], summary['updated'], summary['errors']), (1, 1, 0))
        self.assertFalse(any('/payments/' in u or '/labels/' in u for _, u, _, _ in http.requests))
        record_call = calls[-1]
        self.assertEqual(record_call['action'], 'record')
        self.assertTrue(record_call['historical_reconciliation'])
        statuses = [e['normalized_status'] for e in record_call['events']]
        self.assertEqual(statuses, ['label_created', 'carrier_accepted'])
        accepted = record_call['events'][1]
        self.assertEqual(accepted['occurred_at'], '2026-12-14T15:13:00-07:00')
        self.assertEqual(accepted['event_timezone'], '-07:00')
        self.assertEqual(accepted['location'], 'JOHNSTOWN, CO 80534')

    def test_v3_fallback_and_http_error_classification(self):
        def handler(method, url, headers, payload):
            if '9400OK' in url:
                self.assertIn('?expand=DETAIL', url)
                return 'application/json', json.dumps({
                    'trackingNumber': '9400OK',
                    'trackingEvents': [{
                        'eventCode': '10',
                        'eventType': 'Arrived at USPS Facility',
                        'eventTimestamp': '2026-12-15T09:00:00-07:00',
                    }],
                }).encode()
            raise HTTPError(url, 403, 'insufficient_scope', {}, None)

        http = MockTrackingTransport(handler)
        carrier = USPS(self.config | {'tracking_api_version': 'v3'}, send=http)
        calls = []

        def rpc(packet):
            calls.append(packet)
            if packet['action'] == 'candidates':
                return {'candidates': [
                    {'id': '00000000-0000-4000-8000-000000000001', 'tracking': '9400OK'},
                    {'id': '00000000-0000-4000-8000-000000000002', 'tracking': '9400FORBIDDEN'},
                ]}
            return {'ok': True}

        summary = run_tracking_poll(rpc, carrier, environment='production')
        self.assertEqual((summary['polled'], summary['updated'], summary['errors']), (2, 1, 1))
        err_call = [c for c in calls if c['action'] == 'error'][0]
        self.assertEqual(err_call['error_kind'], 'capability_or_auth_unavailable')
        self.assertIn('403', err_call['error'])

    def test_tracking_config_independent_of_postage_purchase_authority(self):
        env_text = '\n'.join([
            'MP_SHIPPING_USPS_ENVIRONMENT=production',
            'MP_SHIPPING_USPS_PRODUCTION_AUTHORIZED=true',
            'MP_SHIPPING_USPS_ENABLED=false',
            'MP_SHIPPING_USPS_TRACKING_ENABLED=true',
            'MP_SHIPPING_USPS_CLIENT_ID=synthetic',
            'MP_SHIPPING_USPS_CLIENT_SECRET=synthetic',
            'MP_SHIPPING_FROM_FIRST_NAME=Synthetic',
            'MP_SHIPPING_FROM_LAST_NAME=Shipper',
            'MP_SHIPPING_FROM_STREET_ADDRESS="1 Example St"',
            'MP_SHIPPING_FROM_CITY=Johnstown',
            'MP_SHIPPING_FROM_STATE=CO',
            'MP_SHIPPING_FROM_ZIP_CODE=80534',
        ]) + '\n'
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / '.env'
            path.write_text(env_text)
            path.chmod(0o600)
            cfg = config_from_file(
                path,
                worker=False,
                allow_systemd_credential=True,
                require_enabled=False,
                environment='production',
                require_payment_account=False,
            )
            self.assertTrue(cfg['tracking_enabled'])
            self.assertIsNone(cfg['payment'])
            self.assertEqual(cfg['tracking_api_version'], 'v3r2')


if __name__ == '__main__':
    unittest.main()
