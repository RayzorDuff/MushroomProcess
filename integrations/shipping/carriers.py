"""Minimal carrier boundary. USPS endpoints are selected server-side.

Official contract: developers.usps.com/domesticlabelsv3 and USPS/api-examples.
The create-label endpoint is NOT idempotent; the worker must durably claim first.
"""
import base64
from decimal import Decimal
from email import policy
from email.parser import BytesParser
import json
import re
from pathlib import Path
from typing import Protocol
from urllib.parse import urlencode, quote
from urllib.request import Request, build_opener, HTTPRedirectHandler
from uuid import uuid4

SERVICES = {'USPS_GROUND_ADVANTAGE', 'PRIORITY_MAIL', 'PRIORITY_MAIL_EXPRESS'}


def usps_address(address):
    """Map the saved postal string to USPS address fields without modifying it."""
    postal = address.get('ZIPCode')
    match = re.fullmatch(r'([0-9]{5})(?:-([0-9]{4}))?', postal) if isinstance(postal, str) else None
    if not match:
        raise ValueError('Expected a five-digit ZIP code or ZIP+4')
    extra = address.get('ZIPPlus4') or match[2]
    if extra and (not isinstance(extra, str) or not re.fullmatch(r'[0-9]{4}', extra)
                  or (match[2] and extra != match[2])):
        raise ValueError('Expected a matching four-digit ZIP extension')
    result = dict(address, ZIPCode=match[1])
    if extra:
        result['ZIPPlus4'] = extra
    else:
        result.pop('ZIPPlus4', None)
    return result


def pricing_zip(address):
    return '-'.join(filter(None, (address['ZIPCode'], address.get('ZIPPlus4'))))


class RateSelectionError(ValueError):
    """Safe, non-sensitive rate selection failure."""


def require_single_piece(description):
    if (description['rateIndicator'], description['processingCategory'], description['destinationEntryFacilityType']) != ('SP', 'MACHINABLE', 'NONE') or description['extraServices']:
        raise RateSelectionError('Only ordinary machinable single-piece rates without extras are supported')


def select_single_piece(result, service, description):
    require_single_piece(description)
    names = {'USPS_GROUND_ADVANTAGE':'USPS Ground Advantage', 'PRIORITY_MAIL':'Priority Mail', 'PRIORITY_MAIL_EXPRESS':'Priority Mail Express'}
    expected = names[service] + ' Machinable Single-piece'
    matches = []
    for option in result.get('rateOptions', []):
        rates = option.get('rates', [])
        if len(rates) != 1:
            continue
        rate = rates[0]
        if rate.get('description') == expected and rate.get('mailClass') == service and rate.get('priceType') == 'COMMERCIAL':
            matches.append((option, rate))
    if len(matches) != 1:
        raise RateSelectionError('Expected exactly one matching commercial machinable single-piece rate; found ' + str(len(matches)))
    option, rate = matches[0]
    try:
        amount = money(option['totalBasePrice'])
        if amount != money(rate['price']):
            raise RateSelectionError('Base price differs from matched rate price')
        if option.get('totalPrice') is not None and amount != money(option['totalPrice']):
            raise RateSelectionError('Total price differs from base price; review surcharges')
    except (KeyError, TypeError, ArithmeticError):
        raise RateSelectionError('Missing or invalid single-piece base price') from None
    return amount, {'description': expected, 'sku': rate.get('SKU'), 'zone': rate.get('zone'), 'price_type': 'COMMERCIAL'}


def money(value):
    amount = Decimal(str(value))
    if not amount.is_finite() or amount < 0 or amount != amount.quantize(Decimal('.01')):
        raise ValueError('Invalid carrier amount')
    return format(amount, '.2f')


class Carrier(Protocol):
    def address(self, address): ...
    def quote(self, box): ...
    def purchase(self, box): ...
    def retrieve(self, purchase_id): ...
    def cancel(self, purchase_id): ...
    def tracking(self, tracking_number): ...


class CarrierHeaders(dict):
    include_response_headers = False


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        raise ValueError('Carrier redirect refused')


def transport(method, url, headers, payload=None):
    data = None if payload is None else json.dumps(payload).encode()
    request = Request(url, data=data, headers=headers, method=method)
    with build_opener(NoRedirect).open(request, timeout=30) as response:
        body = response.read(3 * 1024 * 1024 + 1)
        if len(body) > 3 * 1024 * 1024:
            raise ValueError('Carrier response too large')
        return (response.headers if getattr(headers, 'include_response_headers', False)
                else response.headers.get('Content-Type', '')), body


def label_response(content_type, body):
    message = BytesParser(policy=policy.default).parsebytes(
        b'Content-Type: ' + content_type.encode() + b'\r\nMIME-Version: 1.0\r\n\r\n' + body)
    if not message.is_multipart():
        raise ValueError('USPS multipart label response required; reconcile purchase')
    metadata, pdf = None, None
    for part in message.iter_parts():
        name = part.get_param('name', header='content-disposition')
        if name == 'labelMetadata':
            metadata = json.loads(part.get_payload(decode=True))
        elif name == 'labelImage':
            # USPS documents Base64 even when transfer-encoding headers disagree.
            pdf = base64.b64decode(''.join(part.get_payload().split()), validate=True)
    if not metadata or not pdf or not pdf.startswith(b'%PDF-') or len(pdf) > 2 * 1024 * 1024:
        raise ValueError('Missing label image/receipt; reconcile purchase')
    return {'tracking': metadata['trackingNumber'], 'carrier_reference': metadata['trackingNumber'],
            'amount': money(metadata['postage']), 'pdf_base64': base64.b64encode(pdf).decode(), 'carrier_receipt': metadata}


class USPS:
    """Server-side OAuth/payment tokens, no tokens or payment accounts in Appsmith."""
    endpoints = {'tem': 'https://apis-tem.usps.com', 'production': 'https://apis.usps.com'}

    def __init__(self, config, send=transport, state=None):
        self.environment = config.get('environment', 'tem')
        if self.environment not in self.endpoints or (
            self.environment == 'production' and config.get('production_authorized') is not True
        ):
            raise ValueError('USPS environment invalid or production unauthorized')
        self.base = self.endpoints[self.environment]
        self.config, self.state = config, state
        self.send = state.wrap(send) if state else send
        self.token, self.payment_token = None, None

    def request(self, method, path, payload=None, *, payment=False, purchase_id=None, if_match=None, response_headers=False):
        if self.state:
            self.token = self.state.get('oauth')
            self.payment_token = self.state.get('payment')
        if self.token is None:
            _, raw = self.send('POST', self.base + '/oauth2/v3/token', {'Content-Type': 'application/json'},
                {'grant_type': 'client_credentials', 'client_id': self.config['client_id'],
                 'client_secret': self.config['client_secret']})
            result = json.loads(raw)
            self.token = result['access_token']
            self.payment_token = None
            if self.state:
                self.state.put('oauth', self.token, result.get('expires_in', 0))
        headers = CarrierHeaders({
            'Authorization': 'Bearer ' + self.token, 'Content-Type': 'application/json', 'Accept': 'application/json'})
        headers.include_response_headers = response_headers
        if if_match:
            headers['If-Match'] = if_match
        if payment:
            if self.payment_token is None:
                _, raw = self.request('POST', '/payments/v3/payment-authorization', self.config['payment'])
                result = json.loads(raw)
                self.payment_token = result['paymentAuthorizationToken']
                if self.state:
                    self.state.put('payment', self.payment_token, result.get('expires_in', 25200))
            headers['X-Payment-Authorization-Token'] = self.payment_token
        if purchase_id:
            headers['X-Idempotency-Key'] = str(purchase_id)
        # No automatic retry, including 429, 401, 5xx or transport failure.
        return self.send(method, self.base + path, headers, payload)

    def json(self, *args, **kwargs):
        _, raw = self.request(*args, **kwargs)
        return json.loads(raw)

    def address(self, address):
        if self.config.get('address_validation_enabled', False) is not True:
            raise ValueError('Standalone USPS address validation disabled')
        address = usps_address(address)
        params = {k: address[k] for k in ('streetAddress', 'secondaryAddress', 'city', 'state', 'ZIPCode', 'ZIPPlus4')
                  if address.get(k)}
        result = self.json('GET', '/addresses/v3/address?' + urlencode(params))['address']
        if (result.get('ZIPCode', address['ZIPCode']) != address['ZIPCode']
                or result.get('streetAddress', '').casefold() != address.get('streetAddress', '').casefold()):
            address.pop('ZIPPlus4', None)
        return usps_address(address | result)

    def quote(self, box):
        d = box['details']
        if d['service'] not in SERVICES:
            raise ValueError('Unsupported USPS domestic service')
        description = {
            'mailClass': d['service'], 'weightUOM': 'lb', 'weight': float(Decimal(str(d['weight_oz'])) / 16),
            'dimensionsUOM': 'in', 'length': float(d['length']), 'width': float(d['width']), 'height': float(d['height']),
            'mailingDate': d['mailing_date'], 'processingCategory': self.config.get('processing_category', 'MACHINABLE'),
            'rateIndicator': self.config.get('rate_indicator', 'SP'), 'destinationEntryFacilityType': 'NONE', 'extraServices': []}
        require_single_piece(description)
        destination = usps_address(d['to_address'])
        origin = usps_address(self.config['from_address'])
        validated = self.config.get('address_validation_enabled', False) is True
        if validated:
            destination = self.address(destination)
        for field in ('streetAddress', 'city', 'state', 'ZIPCode'):
            if not isinstance(destination.get(field), str) or not destination[field].strip():
                raise ValueError('Missing destination field: ' + field)
        pricing = {k: v for k, v in description.items() if k not in ('weightUOM', 'dimensionsUOM')}
        pricing.update(originZIPCode=pricing_zip(origin), destinationZIPCode=pricing_zip(destination),
                       priceType='COMMERCIAL', accountType=self.config['account_type'], accountNumber=self.config['account_number'])
        result = self.json('POST', '/prices/v3/total-rates/search', pricing)
        amount, selected_rate = select_single_piece(result, d['service'], description)
        payload = {'toAddress': destination, 'fromAddress': origin,
                   'packageDescription': description, 'imageInfo': {'imageType': 'PDF', 'labelType': '4X6LABEL', 'receiptOption': 'SEPARATE_PAGE'}}
        return {'id': str(uuid4()), 'amount': amount, 'selected_rate': selected_rate, 'service': d['service'], 'validated_address': destination if validated else None,
                'address_validation_status': 'usps_validated' if validated else 'not_validated', 'payload': payload}

    def purchase(self, box):
        # Reuse exactly the approved quote payload. Never generate a new UUID here.
        content_type, raw = self.request('POST', '/labels/v3/label', box['quote']['payload'], payment=True, purchase_id=box['purchase_id'])
        return label_response(content_type, raw)

    def retrieve(self, purchase_id):
        content_type, raw = self.request('POST', '/labels/v3/label-reprint',
            {'imageInfo': {'imageType': 'PDF', 'labelType': '4X6LABEL'}}, payment=True, purchase_id=purchase_id)
        return label_response(content_type, raw)

    def cancel(self, purchase_id):
        return self.json('DELETE', '/labels/v3/label', payment=True, purchase_id=purchase_id)

    def tracking(self, tracking_number, *, mailing_date=None, destination_zip=None, version=None):
        api_version = version or self.config.get('tracking_api_version', 'v3')
        if api_version == 'v3r2':
            item = {'trackingNumber': tracking_number}
            if mailing_date:
                item['mailingDate'] = mailing_date
            if destination_zip:
                item['destinationZIPCode'] = destination_zip
            result = self.tracking_batch([item], version='v3r2')
            if isinstance(result, list):
                for entry in result:
                    if isinstance(entry, dict) and entry.get('trackingNumber') == tracking_number:
                        return entry
                return result[0] if result else {}
            return result
        if api_version == 'v3':
            return self.json('GET', '/tracking/v3/tracking/' + quote(tracking_number, safe='') + '?expand=DETAIL')
        raise ValueError('Unsupported USPS tracking API version: ' + str(api_version))

    def tracking_batch(self, items, *, version='v3r2'):
        if version != 'v3r2':
            raise ValueError('Batch tracking requires USPS tracking v3r2')
        if not items or len(items) > 35:
            raise ValueError('USPS tracking v3r2 accepts 1 to 35 tracking items per batch')
        return self.json('POST', '/tracking/v3r2/tracking', list(items))

    def pickup(self, *args):
        raise NotImplementedError('Carrier pickup scheduling follows USPS access/eligibility acceptance; use manual pickup notes/drop-off')
