"""USPS Carrier Pickup 3.1.10 over the existing TEM or explicitly authorized production OAuth transport."""
from datetime import date, datetime, timedelta
import hashlib
import json
import re
from urllib.error import HTTPError
from urllib.parse import urlencode
from zoneinfo import ZoneInfo

PATH = '/pickup/v3/carrier-pickup'
ADDRESS_KEYS = ('streetAddress', 'secondaryAddress', 'city', 'state', 'ZIPCode', 'ZIPPlus4', 'urbanization')


def candidate_dates(now):
    central = now.astimezone(ZoneInfo('America/Chicago'))
    first = central.date() + timedelta(days=central.hour >= 2)
    return [(first + timedelta(days=i)).isoformat() for i in range(30)
            if (first + timedelta(days=i)).weekday() != 6]


class Pickup:
    def __init__(self, carrier, settings=None, *, read_only=False):
        env = carrier.config.get('environment')
        settings = settings or {}
        if env == 'tem':
            if carrier.base != 'https://apis-tem.usps.com':
                raise ValueError('TEM pickup requires USPS TEM endpoint')
        elif env == 'production':
            if carrier.base != 'https://apis.usps.com' or carrier.config.get('production_authorized') is not True:
                raise ValueError('Production pickup requires explicit USPS production authorization')
            if not read_only and settings.get('production_authorized') is not True:
                raise ValueError('Production pickup requires explicit USPS production pickup authorization')
        else:
            raise ValueError('Pickup requires USPS TEM or explicitly authorized production')
        self.environment = env
        self.read_only = read_only
        self.carrier = carrier
        self.settings = settings
        self.origin = carrier.config['from_address']
        self.identity = hashlib.sha256(json.dumps(
            [env, carrier.config['client_id'], self.origin, settings], sort_keys=True).encode()).hexdigest()

    def eligible_address(self):
        query = urlencode({key: self.origin[key] for key in ADDRESS_KEYS if self.origin.get(key)})
        response = self.carrier.json('GET', PATH + '/eligibility?' + query)
        address = response.get('pickupAddress', response)['address']
        if not all(address.get(key) for key in ('streetAddress', 'city', 'state', 'ZIPCode')):
            raise ValueError('USPS returned no eligible pickup address')
        return {key: address[key] for key in ADDRESS_KEYS if address.get(key)}

    def execute(self, job):
        if self.read_only:
            raise ValueError('Read-only pickup client cannot schedule, update or cancel pickups')
        if self.environment == 'production' and self.settings.get('production_authorized') is not True:
            raise ValueError('Production pickup requires explicit USPS production pickup authorization')
        operation = job['operation']
        confirmation = job.get('confirmation')
        if operation != 'schedule':
            if not re.fullmatch(r'[A-Za-z0-9-]{1,64}', confirmation or ''):
                raise ValueError('Valid USPS confirmation required')
            path = PATH + '/' + confirmation
            try:
                headers, raw = self.carrier.request('GET', path, response_headers=True)
            except HTTPError as error:
                if operation == 'inquire' and job['unresolved'] == 'cancel' and error.code == 404:
                    return {'status': 'absent'}
                raise
            existing = self.receipt(raw, confirmation, job['address'])
            if operation == 'inquire':
                return existing
            etag = headers.get('ETag')
            if not etag or len(etag) > 512 or '\n' in etag or '\r' in etag:
                raise ValueError('Missing USPS pickup ETag')
            if existing['counts'] != {p['packageType']: p['packageCount'] for p in job['packages']}:
                raise ValueError('USPS pickup package counts changed outside MushroomProcess')
            if operation == 'cancel':
                self.carrier.request('DELETE', path, if_match=etag)
                return {'status': 'cancelled'}

        payload = {
            'pickupDate': job['requested_date'], 'packages': job['packages'],
            'estimatedWeight': job['weight_lb'], 'pickupAddress': {
                'address': job['address'], 'firstName': self.origin['firstName'],
                'lastName': self.origin['lastName'], 'contact': self.settings['contact']},
            'pickupLocation': self.settings['location'], 'nextAvailablePickup': job['next_available'],
        }
        if operation == 'schedule':
            _, raw = self.carrier.request('POST', PATH, payload)
        else:
            _, raw = self.carrier.request('PUT', path, payload, if_match=etag)
        return self.receipt(raw, confirmation, job['address'])

    @staticmethod
    def receipt(raw, expected, address):
        response = json.loads(raw)
        confirmation = response['confirmationNumber']
        scheduled = date.fromisoformat(response['pickupDate']).isoformat()
        if not re.fullmatch(r'[A-Za-z0-9-]{1,64}', confirmation) or (expected and confirmation != expected):
            raise ValueError('USPS returned an invalid pickup confirmation')
        document = response.get('carrierPickupRequest', response)
        reported = document['pickupAddress']['address']
        for field in ('ZIPCode', 'streetAddress'):
            if reported[field].strip().casefold() != address[field].strip().casefold():
                raise ValueError('USPS pickup origin differs from the request')
        counts = {item['packageType']: int(item['packageCount'])
                  for item in document['packages'] if int(item['packageCount']) > 0}
        return {'status': 'scheduled', 'confirmation': confirmation,
                'confirmed_date': scheduled, 'counts': counts}


def run_pickup(call, pickup, now=None):
    now = now or datetime.now(ZoneInfo('America/Chicago'))
    scope = {'site_key': pickup.settings['site_key'], 'origin': pickup.identity, 'environment': pickup.environment}
    facility = call(scope | {'action': 'heartbeat'})
    if facility['refresh']:
        try:
            address = pickup.eligible_address()
        except Exception as error:
            call(scope | {'action': 'eligibility', 'error': type(error).__name__})
        else:
            call(scope | {'action': 'eligibility', 'address': address})
    job = call(scope | {'action': 'next', 'dates': candidate_dates(now)})
    if not job:
        return False
    try:
        result = pickup.execute(job)
    except Exception as error:
        # A mutation may have reached USPS. Only an explicit inquiry can follow.
        result = {'status': 'uncertain', 'error': type(error).__name__}
    call({'action': 'finish', 'environment': pickup.environment, 'id': job['id'], 'claim': job['claim']} | result)
    return True
