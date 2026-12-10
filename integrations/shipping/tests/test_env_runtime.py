import json
import tempfile
import unittest
from pathlib import Path
import sys
sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from env_runtime import config_from_file, RuntimeState
from carriers import USPS
from test_carriers import MockEndpoints
from urllib.error import HTTPError

class RuntimeTests(unittest.TestCase):
    def test_env_guard(self):
        with tempfile.TemporaryDirectory() as d:
            p=Path(d)/'.env'
            p.write_text('MP_SHIPPING_USPS_ENVIRONMENT=production\n')
            p.chmod(0o600)
            with self.assertRaises(ValueError):
                config_from_file(p)
            p.write_text('MP_SHIPPING_USPS_ENVIRONMENT=tem\nMP_SHIPPING_USPS_ENABLED=false\n')
            with self.assertRaisesRegex(ValueError,'Worker disabled'):
                config_from_file(p,worker=True)
            p.write_text('MP_SHIPPING_USPS_ENABLED=false\nMP_SHIPPING_USPS_ENABLED=true\n')
            with self.assertRaisesRegex(ValueError,'Duplicate'):
                config_from_file(p)

    def test_tokens_across_invocations(self):
        config=json.loads((Path(__file__).resolve().parents[1]/'usps.tem.example.json').read_text())
        http=MockEndpoints()
        def send(*args):
            kind,body=http(*args)
            if args[1].endswith('/oauth2/v3/token'):
                data=json.loads(body)
                data['expires_in']=28800
                body=json.dumps(data).encode()
            return kind,body
        with tempfile.TemporaryDirectory() as d:
            for _ in range(2):
                with RuntimeState(config,d) as state:
                    USPS(config,send=send,state=state).cancel('synthetic')
            self.assertEqual(sum('/oauth2/' in r[1] for r in http.requests),1)
            self.assertEqual(sum('/payments/' in r[1] for r in http.requests),1)
            self.assertEqual((Path(d)/'state.json').stat().st_mode&0o777,0o600)

    def test_expiry_and_quota(self):
        with tempfile.TemporaryDirectory() as d:
            with RuntimeState({},d,clock=lambda:100000) as state:
                state.put('oauth','synthetic',30)
                self.assertIsNone(state.get('oauth'))
                state.state['label_calls']=[99999]*100
                with self.assertRaises(RuntimeError):
                    state.wrap(lambda *a: self.fail('network called'))('POST','https://apis-tem.usps.com/labels/v3/label',{})

    def test_rate_limit_cooldown(self):
        with tempfile.TemporaryDirectory() as d:
            with RuntimeState({},d,clock=lambda:100000) as state:
                def limited(*args):
                    raise HTTPError('https://apis-tem.usps.com',429,'synthetic',{'Retry-After':'1800'},None)
                with self.assertRaises(HTTPError):
                    state.wrap(limited)('GET','https://apis-tem.usps.com/test',{})
                self.assertEqual(state.state['blocked_until'],101800)
                with self.assertRaises(RuntimeError):
                    state.wrap(lambda *a:self.fail('network called'))('GET','https://apis-tem.usps.com/test',{})
