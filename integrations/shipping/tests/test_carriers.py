"""Synthetic USPS endpoints and durable-worker contract tests. No network/accounts."""
import base64
import json
from pathlib import Path
import sys
import unittest
sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from carriers import USPS, label_response, money, select_single_piece, RateSelectionError
from worker import run_one, reconcile

PDF=b'%PDF-1.4\nSynthetic adapter fixture; actual media validation is tested in the daemon.'


def multipart():
    body=b'--test\r\nContent-Type: application/json\r\nContent-Disposition: form-data; name="labelMetadata"\r\n\r\n'+json.dumps({'trackingNumber':'SYNTHETIC-TRACK','postage':7.50}).encode()
    body+=b'\r\n--test\r\nContent-Type: application/pdf\r\nContent-Disposition: form-data; name="labelImage"\r\n\r\n'+base64.b64encode(PDF)+b'\r\n--test--\r\n'
    return 'multipart/form-data; boundary=test',body


def rate_option(service, description, price):
    return {'totalBasePrice':price,'rates':[{'description':description,'priceType':'COMMERCIAL','price':price,'mailClass':service,'zone':'01','SKU':'SYNTHETIC'}]}


class MockEndpoints:
    def __init__(self): self.requests=[];self.fail_purchase=False
    def __call__(self,method,url,headers,payload=None):
        self.requests.append((method,url,headers,payload))
        if url.endswith('/oauth2/v3/token'): result={'access_token':'SYNTHETIC-OAUTH'}
        elif url.endswith('/payments/v3/payment-authorization'): result={'paymentAuthorizationToken':'SYNTHETIC-PAYMENT'}
        elif '/addresses/v3/address?' in url: result={'address':{'streetAddress':'45 L ST SW','city':'WASHINGTON','state':'DC','ZIPCode':'20024'}}
        elif url.endswith('/prices/v3/total-rates/search'):
            service=payload['mailClass']
            name={'USPS_GROUND_ADVANTAGE':'USPS Ground Advantage','PRIORITY_MAIL':'Priority Mail','PRIORITY_MAIL_EXPRESS':'Priority Mail Express'}[service]
            result={'rateOptions':[rate_option(service,name+' Machinable Cubic Non-Soft Pack Tier 1',7.25),rate_option(service,name+' Machinable Single-piece',7.50)]}
        elif url.endswith('/labels/v3/label') and method=='DELETE':result={'status':'CANCELED','trackingNumber':'SYNTHETIC-TRACK'}
        elif url.endswith('/labels/v3/label') or url.endswith('/labels/v3/label-reprint'):
            if self.fail_purchase and url.endswith('/label'): raise TimeoutError('synthetic timeout after carrier may have charged')
            return multipart()
        elif '/tracking/v3/tracking/' in url:result={'trackingNumber':'SYNTHETIC-TRACK','statusSummary':'Synthetic test status'}
        else:raise AssertionError('Unexpected endpoint: '+url)
        return 'application/json',json.dumps(result).encode()


class Tests(unittest.TestCase):
    def setUp(self):
        self.http=MockEndpoints()
        self.config=json.loads((Path(__file__).resolve().parents[1]/'usps.tem.example.json').read_text())
        self.carrier=USPS(self.config,send=self.http)
        self.box={'id':'box','purchase_id':'00000000-0000-4000-8000-000000000001','postage':'approved','version':2,
          'details':{'to_address':self.config['from_address'],'service':'USPS_GROUND_ADVANTAGE','weight_oz':20,'length':9,'width':6,'height':3,'mailing_date':'2026-12-01'}}
    def test_observed_tem_rate_selection(self):
        for service,name,price in [
            ('USPS_GROUND_ADVANTAGE','USPS Ground Advantage',8.01),
            ('PRIORITY_MAIL','Priority Mail',9.44),
            ('PRIORITY_MAIL_EXPRESS','Priority Mail Express',32.99)]:
            options=[rate_option(service,name+' Flat Rate Envelope',11.97),
                     rate_option(service,name+' Machinable Cubic Non-Soft Pack Tier 1',7.85),
                     rate_option(service,name+' Machinable Single-piece',price)]
            desc={'rateIndicator':'SP','processingCategory':'MACHINABLE','destinationEntryFacilityType':'NONE','extraServices':[]}
            amount, selected=select_single_piece({'rateOptions':options},service,desc)
            self.assertEqual(amount,format(price,'.2f'))
            self.assertEqual(selected['description'],name+' Machinable Single-piece')
            for bad in (options[:-1], options+[options[-1]]):
                with self.assertRaises(RateSelectionError):
                    select_single_piece({'rateOptions':bad},service,desc)
            options[-1]['totalPrice']=price+1
            with self.assertRaises(RateSelectionError):
                select_single_piece({'rateOptions':options},service,desc)

    def test_unsupported_rate_candidate_never_contacts_usps(self):
        for overrides in ({'rate_indicator': 'CP'}, {'processing_category': 'NON_MACHINABLE'}):
            with self.subTest(overrides=overrides):
                carrier = USPS(self.config | overrides | {'address_validation_enabled': True}, send=self.http)
                with self.assertRaisesRegex(RateSelectionError, 'single-piece'):
                    carrier.quote(self.box)
                self.assertEqual(self.http.requests, [])

    def test_measured_dimensions_are_preserved_in_quote_and_purchase(self):
        self.box['details'].update(length='12.37', width='9.12', height='7.24')
        self.box['quote'] = self.carrier.quote(self.box)
        self.carrier.purchase(self.box)
        pricing = next(payload for _, url, _, payload in self.http.requests if '/prices/' in url)
        label = self.http.requests[-1][3]['packageDescription']
        for dimensions in (pricing, label):
            self.assertEqual([dimensions[key] for key in ('length', 'width', 'height')], [12.37, 9.12, 7.24])

    def test_three_services_and_measurements(self):
        for service in ['USPS_GROUND_ADVANTAGE','PRIORITY_MAIL','PRIORITY_MAIL_EXPRESS']:
            self.box['details']['service']=service
            q=self.carrier.quote(self.box)
            self.assertEqual(q['amount'],'7.50');self.assertEqual(q['service'],service)
            self.assertEqual(q['payload']['packageDescription']['weight'],1.25)
            self.assertEqual(q['payload']['imageInfo']['labelType'],'4X6LABEL')
    def test_default_access_quote_does_not_request_labels_or_payments(self):
        self.carrier.quote(self.box)
        self.assertFalse(any('/payments/' in u or '/labels/' in u for _,u,_,_ in self.http.requests))

    def test_address_validation_disabled_by_default(self):
        q=self.carrier.quote(self.box)
        self.assertIsNone(q['validated_address'])
        self.assertEqual(q['address_validation_status'],'not_validated')
        self.assertEqual(q['payload']['toAddress'],self.box['details']['to_address'])
        self.assertFalse(any('/addresses/' in u for _,u,_,_ in self.http.requests))
        with self.assertRaisesRegex(ValueError,'disabled'):
            self.carrier.address(self.box['details']['to_address'])
        self.box['quote']=q
        self.carrier.purchase(self.box)
        self.assertFalse(any('/addresses/' in u for _,u,_,_ in self.http.requests))

    def test_zip_plus_four_maps_to_each_endpoint_and_preserves_saved_value(self):
        address = self.box['details']['to_address'] | {'ZIPCode': '01234-0056'}
        self.box['details']['to_address'] = address
        quote = self.carrier.quote(self.box)
        self.assertEqual(address['ZIPCode'], '01234-0056')
        self.assertEqual(quote['payload']['toAddress']['ZIPCode'], '01234')
        self.assertEqual(quote['payload']['toAddress']['ZIPPlus4'], '0056')
        pricing = next(payload for _, url, _, payload in self.http.requests if '/total-rates/' in url)
        self.assertEqual(pricing['destinationZIPCode'], '01234-0056')
        carrier = USPS(self.config | {'address_validation_enabled': True}, send=self.http)
        validated = carrier.quote(self.box)
        self.assertTrue(any('ZIPCode=01234&ZIPPlus4=0056' in url for _, url, _, _ in self.http.requests))
        self.assertEqual(validated['payload']['toAddress']['ZIPCode'], '20024')
        self.assertNotIn('ZIPPlus4', validated['payload']['toAddress'])

    def test_invalid_zip_rejected_before_http(self):
        for postal in ('01234-005', '012340056', 12345):
            self.box['details']['to_address'] = self.config['from_address'] | {'ZIPCode': postal}
            with self.assertRaisesRegex(ValueError, 'ZIP'):
                self.carrier.quote(self.box)
        self.assertEqual(self.http.requests, [])

    def test_explicit_address_validation(self):
        carrier=USPS(self.config|{'address_validation_enabled':True},send=self.http)
        q=carrier.quote(self.box)
        self.assertEqual(q['address_validation_status'],'usps_validated')
        self.assertEqual(q['validated_address']['streetAddress'],'45 L ST SW')
        self.assertTrue(any('/addresses/' in u for _,u,_,_ in self.http.requests))

    def test_enabled_address_rejection_does_not_fall_back(self):
        from urllib.error import HTTPError
        def denied(method,url,headers,payload=None):
            if '/addresses/' in url:
                raise HTTPError(url,403,'synthetic',{},None)
            return self.http(method,url,headers,payload)
        carrier=USPS(self.config|{'address_validation_enabled':True},send=denied)
        with self.assertRaises(HTTPError):
            carrier.quote(self.box)
        self.assertFalse(any('/prices/' in u or '/labels/' in u for _,u,_,_ in self.http.requests))

    def test_invalid_zip_rejected_without_address_api(self):
        self.box['details']['to_address']=dict(self.box['details']['to_address'],ZIPCode='invalid')
        with self.assertRaisesRegex(ValueError,'five-digit'):
            self.carrier.quote(self.box)
        self.assertEqual(self.http.requests,[])

    def test_authorized_production_quote_uses_fixed_endpoint_and_zip_plus_four(self):
        carrier = USPS(self.config | {'environment': 'production', 'production_authorized': True}, send=self.http)
        self.box['details']['to_address'] = self.box['details']['to_address'] | {'ZIPCode': '20024-1234'}
        quote = carrier.quote(self.box)
        self.assertEqual(quote['payload']['toAddress']['ZIPPlus4'], '1234')
        self.assertEqual(quote['payload']['toAddress']['ZIPCode'], '20024')
        self.assertEqual(self.http.requests[-1][3]['destinationZIPCode'], '20024-1234')
        self.assertTrue(all(url.startswith('https://apis.usps.com/') for _, url, _, _ in self.http.requests))

    def test_purchase_exact_approved_payload(self):
        self.box['quote']=self.carrier.quote(self.box)
        receipt=self.carrier.purchase(self.box)
        self.assertEqual(base64.b64decode(receipt['pdf_base64']),PDF)
        req=self.http.requests[-1]
        self.assertEqual(req[2]['X-Idempotency-Key'],self.box['purchase_id'])
        self.assertEqual(req[2]['X-Payment-Authorization-Token'],'SYNTHETIC-PAYMENT')
        self.assertEqual(req[3],self.box['quote']['payload'])
    def test_timeout_never_retries_purchase(self):
        self.box['quote']=self.carrier.quote(self.box);self.http.fail_purchase=True
        packets=[]
        def call(p):
            packets.append(p)
            return self.box if p['action']=='next' else {'ok':True}
        with self.assertRaises(TimeoutError):run_one(call,self.carrier)
        self.assertEqual(packets[0],{'action':'next'})
        self.assertEqual(packets[-1]['action'],'error')
        self.assertEqual(sum(url.endswith('/labels/v3/label') for _,url,_,_ in self.http.requests),1)
    def test_reconcile_only_retrieves(self):
        packets=[]
        reconcile(lambda p:packets.append(p),self.carrier,self.box)
        self.assertTrue(self.http.requests[-1][1].endswith('/labels/v3/label-reprint'))
        self.assertEqual(packets[-1]['action'],'purchased')
        self.assertFalse(any(url.endswith('/labels/v3/label') for _,url,_,_ in self.http.requests))
    def test_purchase_persisted_before_return(self):
        self.box['quote']=self.carrier.quote(self.box)
        packets=[]
        def call(p):
            packets.append(p)
            return self.box if p['action']=='next' else {'ok':True}
        self.assertTrue(run_one(call,self.carrier));self.assertEqual(packets[-1]['action'],'purchased')
        self.assertEqual(packets[-1]['purchase_id'],self.box['purchase_id'])
    def test_no_job_no_network(self):
        self.assertFalse(run_one(lambda p:{},self.carrier));self.assertEqual(self.http.requests,[])
    def test_cancel_and_tracking(self):
        self.assertEqual(self.carrier.cancel(self.box['purchase_id'])['status'],'CANCELED')
        self.assertEqual(self.carrier.tracking('SYNTHETIC-TRACK')['trackingNumber'],'SYNTHETIC-TRACK')
    def test_production_blocked(self):
        with self.assertRaises(ValueError):USPS(self.config|{'environment':'production'})
    def test_bad_media_requires_reconciliation(self):
        with self.assertRaises(ValueError):label_response('application/json',b'{}')
    def test_money_is_exact(self):
        for value in ['NaN','-1','1.001','Infinity']:
            with self.assertRaises(ValueError):money(value)

if __name__=='__main__':unittest.main()
