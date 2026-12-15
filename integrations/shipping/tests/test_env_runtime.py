import json
import os
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch
import sys
sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from env_runtime import config_from_file, RuntimeState
from carriers import USPS
from test_carriers import MockEndpoints
from urllib.error import HTTPError

SYNTHETIC_ENV = """MP_SHIPPING_USPS_ENVIRONMENT=production
MP_SHIPPING_USPS_PRODUCTION_AUTHORIZED=true
MP_SHIPPING_USPS_ENABLED=true
MP_SHIPPING_USPS_CLIENT_ID=synthetic
MP_SHIPPING_USPS_CLIENT_SECRET=synthetic
MP_SHIPPING_USPS_CRID=123456
MP_SHIPPING_USPS_MID=123456
MP_SHIPPING_USPS_MANIFEST_MID=123456
MP_SHIPPING_USPS_ACCOUNT_NUMBER=123456
MP_SHIPPING_FROM_FIRST_NAME=Synthetic
MP_SHIPPING_FROM_LAST_NAME=Shipper
MP_SHIPPING_FROM_STREET_ADDRESS='1 Example St'
MP_SHIPPING_FROM_CITY=Example
MP_SHIPPING_FROM_STATE=NY
MP_SHIPPING_FROM_ZIP_CODE=10001
"""


class RuntimeTests(unittest.TestCase):
    def test_private_file_and_production_authorization(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / '.env'
            path.write_text(SYNTHETIC_ENV)
            path.chmod(0o600)
            self.assertTrue(config_from_file(path, worker=True, environment='production')['production_authorized'])
            path.write_text(SYNTHETIC_ENV.replace('AUTHORIZED=true', 'AUTHORIZED=false'))
            with self.assertRaisesRegex(ValueError, 'separate authorization'):
                config_from_file(path, worker=True, environment='production')

    def test_reject_ordinary_group_read_even_with_spoofed_environment(self):
        with tempfile.TemporaryDirectory() as d:
            directory = Path(d) / 'fake.service'
            directory.mkdir()
            path = directory / 'shipping.env'
            path.write_text(SYNTHETIC_ENV)
            with patch.dict(os.environ, CREDENTIALS_DIRECTORY=str(directory)):
                for mode in (0o440, 0o640, 0o604, 0o660):
                    path.chmod(mode)
                    with self.subTest(mode=oct(mode)), self.assertRaisesRegex(ValueError, 'Private regular'):
                        config_from_file(path, worker=True, environment='production')

    def test_systemd_credential_metadata(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d).resolve()
            directory = root / 'synthetic.service'
            directory.mkdir()
            path = directory / 'shipping.env'
            path.write_text(SYNTHETIC_ENV)
            path.chmod(0o440)
            actual_fstat, actual_lstat = os.fstat, Path.lstat
            file_owner = 0
            directory_owner, directory_mode = 0, 0o550

            def file_info(fd):
                return SimpleNamespace(st_uid=file_owner, st_mode=actual_fstat(fd).st_mode)

            def directory_info(parent):
                info = actual_lstat(parent)
                if parent == directory:
                    return SimpleNamespace(st_uid=directory_owner, st_mode=(info.st_mode & ~0o777) | directory_mode)
                return SimpleNamespace(st_uid=0, st_mode=info.st_mode & ~0o022)

            with (patch('env_runtime.SYSTEMD_CREDENTIALS_ROOT', root),
                  patch.dict(os.environ, CREDENTIALS_DIRECTORY=str(directory)),
                  patch('env_runtime.os.fstat', side_effect=file_info),
                  patch.object(Path, 'lstat', directory_info)):
                self.assertTrue(config_from_file(path, worker=True, environment='production')['production_authorized'])
                # Read-only pickup eligibility probe accepts systemd credentials without requiring live pickup flags.
                probe_cfg = config_from_file(
                    path,
                    worker=False,
                    allow_systemd_credential=True,
                    require_enabled=False,
                    environment='production',
                    pickup=False,
                    pickup_probe=True,
                    require_payment_account=False,
                )
                self.assertTrue(probe_cfg['production_authorized'])
                self.assertIsNone(probe_cfg['payment'])
                with self.assertRaisesRegex(ValueError, 'Private regular'):
                    config_from_file(path, environment='production')
                with patch.dict(os.environ, CREDENTIALS_DIRECTORY=str(root)):
                    with self.assertRaisesRegex(ValueError, 'Private regular'):
                        config_from_file(path, worker=True, environment='production')
                for file_owner, directory_owner, directory_mode in (
                    (1000, 0, 0o550), (0, 1000, 0o550), (0, 0, 0o570), (0, 0, 0o555)
                ):
                    with self.subTest(file_owner=file_owner, directory_owner=directory_owner, mode=directory_mode):
                        with self.assertRaisesRegex(ValueError, 'Private regular'):
                            config_from_file(path, worker=True, environment='production')

    def test_pickup_probe_does_not_require_scheduling_authorization(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / '.env'
            path.write_text(SYNTHETIC_ENV.replace('MP_SHIPPING_USPS_ENABLED=true', 'MP_SHIPPING_USPS_ENABLED=false'))
            path.chmod(0o600)
            # Live pickup scheduling must fail closed when pickup flags are absent.
            with self.assertRaisesRegex(ValueError, 'pickup worker disabled'):
                config_from_file(path, worker=False, environment='production', pickup=True)
            # Read-only eligibility probe succeeds without pickup scheduling authorization or enabled worker.
            cfg = config_from_file(
                path,
                worker=False,
                allow_systemd_credential=True,
                require_enabled=False,
                environment='production',
                pickup_probe=True,
                require_payment_account=False,
            )
            self.assertEqual(cfg['environment'], 'production')
            self.assertNotIn('pickup', cfg)

    def test_reject_symlink_and_nonregular_files(self):
        with tempfile.TemporaryDirectory() as d:
            private = Path(d) / '.env'
            private.write_text(SYNTHETIC_ENV)
            private.chmod(0o600)
            link, fifo = Path(d) / 'shipping.env', Path(d) / 'fifo'
            link.symlink_to(private)
            os.mkfifo(fifo, 0o600)
            for path in (link, fifo, Path(d)):
                with self.subTest(path=path.name), self.assertRaisesRegex(ValueError, 'Private regular'):
                    config_from_file(path, worker=True, environment='production')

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
