"""Exercise the diagnostic CLI with synthetic endpoints and no credentials/network."""
import contextlib
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
import diagnostic
from carriers import SERVICES, RateSelectionError

class DiagnosticTests(unittest.TestCase):
    def test_entrypoint_help(self):
        result=subprocess.run([sys.executable,str(Path(diagnostic.__file__)),'--help'],capture_output=True,text=True)
        self.assertEqual(result.returncode,0,result.stderr)
        self.assertIn('--confirm-tem-label',result.stdout)

    def run_cli(self,args,carrier):
        config={'address_validation_enabled':False,'from_address':{}}
        out=io.StringIO()
        with patch.object(sys,'argv',['diagnostic.py']+args), patch.object(diagnostic,'config_from_file',return_value=config), patch.object(diagnostic,'RuntimeState'), patch.object(diagnostic,'USPS',return_value=carrier), contextlib.redirect_stdout(out):
            status=diagnostic.main()
        return status,out.getvalue()

    def test_all_quotes_continue_after_failure(self):
        from unittest.mock import Mock
        carrier=Mock()
        def quote(box):
            if box['details']['service']=='PRIORITY_MAIL':
                raise RateSelectionError('synthetic rate ambiguity')
            return {'amount':'8.01'}
        carrier.quote.side_effect=quote
        status,out=self.run_cli([],carrier)
        self.assertEqual(status,1)
        self.assertEqual(carrier.quote.call_count,len(SERVICES))
        self.assertIn('synthetic rate ambiguity',out)
        self.assertIn('USPS_GROUND_ADVANTAGE',out)
        carrier.purchase.assert_not_called()
        carrier.address.assert_not_called()

    def test_selected_label_only_and_attempt_marker(self):
        from unittest.mock import Mock
        import base64
        carrier=Mock()
        carrier.quote.return_value={'amount':'8.01'}
        with tempfile.TemporaryDirectory() as d:
            path=Path(d)/'label.pdf'
            marker=path.with_name('label.pdf.attempt')
            def purchase(box):
                self.assertEqual(json.loads(marker.read_text())['purchase_id'],box['purchase_id'])
                return {'amount':'8.01','pdf_base64':base64.b64encode(b'%PDF-synthetic').decode()}
            carrier.purchase.side_effect=purchase
            status,out=self.run_cli(['--label-service','USPS_GROUND_ADVANTAGE','--confirm-tem-label','--output',str(path)],carrier)
            self.assertEqual(status,0,out)
            self.assertEqual(carrier.quote.call_count,1)
            self.assertEqual(carrier.quote.call_args.args[0]['details']['service'],'USPS_GROUND_ADVANTAGE')
            self.assertEqual(path.read_bytes(),b'%PDF-synthetic')
            self.assertEqual(path.stat().st_mode&0o777,0o600)
            carrier.purchase.assert_called_once()
            carrier.address.assert_not_called()
            status,_=self.run_cli(['--label-service','USPS_GROUND_ADVANTAGE','--confirm-tem-label','--output',str(path)],carrier)
            self.assertEqual(status,1)
            carrier.purchase.assert_called_once()
