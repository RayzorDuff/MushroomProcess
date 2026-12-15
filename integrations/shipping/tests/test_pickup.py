from datetime import datetime, timezone
import json
from pathlib import Path
import sys
import unittest
from urllib.error import HTTPError

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from carriers import USPS
from pickup import PATH, Pickup, candidate_dates, run_pickup


ADDRESS = {'streetAddress': '1 Example St', 'city': 'Example', 'state': 'CO', 'ZIPCode': '80000'}


class PickupTests(unittest.TestCase):
    def setUp(self):
        self.requests = []
        self.fail = None
        self.etag = '"pickup-tag"'
        self.boxes = [{'packageType': 'USPS_GROUND_ADVANTAGE', 'packageCount': 2}]
        self.body = {'confirmationNumber': 'TEM-123', 'pickupDate': '2026-12-12',
                     'carrierPickupRequest': {'pickupAddress': {'address': ADDRESS}, 'packages': self.boxes}}
        self.config = {'environment': 'tem', 'client_id': 'fixture', 'client_secret': 'fixture',
                       'from_address': ADDRESS | {'firstName': 'Test', 'lastName': 'Operator'}}
        self.carrier = USPS(self.config, send=self.send)
        self.pickup = Pickup(self.carrier, {'site_key': 'fixture', 'contact': [{'phone': '3035550100'}],
                                           'location': {'packageLocation': 'OFFICE'}})
        self.job = {'id': 'pickup', 'claim': 'claim', 'operation': 'schedule', 'address': ADDRESS,
                    'packages': self.boxes, 'requested_date': '2026-12-11', 'weight_lb': 3,
                    'next_available': True, 'confirmation': None, 'unresolved': None}

    def send(self, method, url, headers, payload):
        self.requests.append((method, url, headers, payload))
        if '/oauth2/' in url:
            return '', b'{"access_token":"mock"}'
        if '/eligibility?' in url:
            return '', json.dumps({'address': ADDRESS}).encode()
        if self.fail is not None and self.fail[0] == method:
            raise self.fail[1]
        if method == 'DELETE':
            return '', b''
        return {'ETag': self.etag}, json.dumps(self.body).encode()

    def test_candidates_use_central_cutoff_and_exclude_sunday(self):
        before = datetime(2026, 12, 12, 7, 59, tzinfo=timezone.utc)
        after = datetime(2026, 12, 12, 8, 0, tzinfo=timezone.utc)
        self.assertEqual(candidate_dates(before)[0], '2026-12-12')
        self.assertEqual(candidate_dates(after)[0], '2026-12-14')

    def test_eligibility_and_group_schedule_use_only_tem(self):
        self.assertEqual(self.pickup.eligible_address(), ADDRESS)
        self.assertIn('streetAddress=1+Example+St', self.requests[-1][1])
        reply = self.pickup.execute(self.job)
        self.assertEqual(reply['confirmed_date'], '2026-12-12')
        method, url, headers, payload = self.requests[-1]
        self.assertEqual((method, url), ('POST', 'https://apis-tem.usps.com' + PATH))
        self.assertEqual(payload['packages'], self.boxes)
        self.assertEqual(payload['estimatedWeight'], 3)
        self.assertTrue(payload['nextAvailablePickup'])
        self.assertNotIn('X-Payment-Authorization-Token', headers)
        self.carrier.base = 'https://apis.usps.com'
        with self.assertRaises(ValueError):
            Pickup(self.carrier, {})

    def test_update_and_cancel_each_use_fresh_etag(self):
        job = self.job | {'confirmation': 'TEM-123', 'operation': 'reschedule'}
        self.pickup.execute(job)
        self.assertEqual([r[0] for r in self.requests[-2:]], ['GET', 'PUT'])
        self.assertEqual(self.requests[-1][2]['If-Match'], self.etag)
        self.etag = '"changed-tag"'
        result = self.pickup.execute(job | {'operation': 'cancel'})
        self.assertEqual(result, {'status': 'cancelled'})
        self.assertEqual([r[0] for r in self.requests[-2:]], ['GET', 'DELETE'])
        self.assertEqual(self.requests[-1][2]['If-Match'], '"changed-tag"')

    def test_missing_etag_and_cancel_reconciliation(self):
        self.etag = None
        job = self.job | {'confirmation': 'TEM-123', 'operation': 'cancel'}
        with self.assertRaises(ValueError):
            self.pickup.execute(job)
        self.assertEqual(self.requests[-1][0], 'GET')
        self.fail = 'GET', HTTPError('https://apis-tem.usps.com', 404, '', {}, None)
        self.assertEqual(self.pickup.execute(job | {'operation': 'inquire', 'unresolved': 'cancel'}),
                         {'status': 'absent'})
        with self.assertRaises(HTTPError):
            self.pickup.execute(job | {'operation': 'inquire', 'unresolved': 'schedule'})

    def test_timeout_is_durable_uncertainty_and_has_no_retry(self):
        self.fail = 'POST', TimeoutError()
        messages = []
        def call(packet):
            messages.append(packet)
            return {'heartbeat': {'refresh': False}, 'next': self.job}.get(packet['action'])
        self.carrier.token = 'mock'
        self.assertTrue(run_pickup(call, self.pickup))
        self.assertEqual([r[0] for r in self.requests], ['POST'])
        self.assertEqual([p['action'] for p in messages], ['heartbeat', 'next', 'finish'])
        self.assertEqual(messages[-1]['status'], 'uncertain')
        self.assertEqual(messages[-1]['claim'], 'claim')

    def test_bad_confirmation_origin_is_refused(self):
        self.body['carrierPickupRequest']['pickupAddress']['address'] = ADDRESS | {'ZIPCode': '80001'}
        with self.assertRaises(ValueError):
            self.pickup.execute(self.job)

    def test_production_pickup_requires_explicit_authorization(self):
        prod_cfg = dict(self.config, environment='production', production_authorized=True)
        prod_carrier = USPS(prod_cfg, send=self.send)
        with self.assertRaises(ValueError):
            Pickup(prod_carrier, {'site_key': 'danks.store', 'contact': [{'phone': '3035550100'}],
                                  'location': {'packageLocation': 'OFFICE'}})
        prod_pickup = Pickup(prod_carrier, {'site_key': 'danks.store', 'production_authorized': True,
                                            'contact': [{'phone': '3035550100'}],
                                            'location': {'packageLocation': 'OFFICE'}})
        self.assertEqual(prod_pickup.environment, 'production')
        self.assertEqual(prod_pickup.eligible_address(), ADDRESS)
        self.assertTrue(self.requests[-1][1].startswith('https://apis.usps.com' + PATH + '/eligibility?'))

    def test_readonly_pickup_eligibility_probe_decoupled_from_scheduling_authorization(self):
        prod_cfg = dict(self.config, environment='production', production_authorized=True)
        prod_carrier = USPS(prod_cfg, send=self.send)
        probe = Pickup(prod_carrier, read_only=True)
        self.assertEqual(probe.eligible_address(), ADDRESS)
        self.assertTrue(self.requests[-1][1].startswith('https://apis.usps.com' + PATH + '/eligibility?'))
        with self.assertRaisesRegex(ValueError, 'Read-only pickup client'):
            probe.execute(self.job)
