"""Standalone TEM diagnostics: no database access or production API endpoints."""
import argparse
import base64
from datetime import date
import hashlib
import json
import os
from pathlib import Path
from urllib.error import HTTPError
from uuid import uuid4
from carriers import USPS, SERVICES, RateSelectionError
from env_runtime import config_from_file, RuntimeState

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--env-file',type=Path,default=Path.home()/'RootedOps/.env')
    parser.add_argument('--label-service',choices=sorted(SERVICES))
    parser.add_argument('--output',type=Path)
    parser.add_argument('--confirm-tem-label',action='store_true')
    args=parser.parse_args()
    if bool(args.label_service)!=bool(args.output) or bool(args.label_service)!=args.confirm_tem_label:
        parser.error('Label generation requires service, output and --confirm-tem-label together')
    stage='configuration'
    try:
        config=config_from_file(args.env_file)
        with RuntimeState(config) as state:
            carrier=USPS(config,state=state)
            address=config['from_address']
            if config['address_validation_enabled']:
                stage='address validation'
                carrier.address(address)
                print('TEM standalone address validation: passed',flush=True)
            else:
                print('TEM standalone address validation: disabled; using supplied address',flush=True)
            quotes={}
            failed = False
            for service in ([args.label_service] if args.label_service else sorted(SERVICES)):
                stage='quote '+service
                box={'details':{'to_address':address,'service':service,'weight_oz':16,
                     'length':9,'width':6,'height':3,'mailing_date':date.today().isoformat()}}
                try:
                    quotes[service]=carrier.quote(box)
                    print(service,'
            if args.label_service:
                stage='TEM label preparation'
                if stat_private_dir(args.output.parent) is False:
                    raise ValueError('Private output directory required')
                fd=os.open(args.output,os.O_WRONLY|os.O_CREAT|os.O_EXCL|os.O_NOFOLLOW,0o600)
                with os.fdopen(fd,'wb') as out:
                    identity=str(uuid4())
                    marker=args.output.with_name(args.output.name+'.attempt')
                    with os.fdopen(os.open(marker,os.O_WRONLY|os.O_CREAT|os.O_EXCL|os.O_NOFOLLOW,0o600),'w') as log:
                        json.dump({'purchase_id':identity,'environment':'tem','service':args.label_service},log)
                        log.flush()
                        os.fsync(log.fileno())
                    stage='TEM label request (do not retry uncertain outcomes)'
                    result=carrier.purchase({'quote':quotes[args.label_service],'purchase_id':identity})
                    pdf=base64.b64decode(result['pdf_base64'],validate=True)
                    out.write(pdf)
                    out.flush()
                    os.fsync(out.fileno())
                print('TEM PDF saved; inspect watermark and 4x6 media before printing')
                print('PDF SHA256:',hashlib.sha256(pdf).hexdigest())
                print('TEM postage amount:',result['amount'])
        return 0
    except HTTPError as exc:
        print(stage,'HTTP',exc.code)
    except Exception as exc:
        print(stage,'failed:',type(exc).__name__)
    return 1

def stat_private_dir(path):
    return path.is_dir() and not path.is_symlink() and path.stat().st_uid==os.getuid() and not path.stat().st_mode&0o077

if __name__=='__main__':
    raise SystemExit(main())
+quotes[service]['amount'],flush=True)
                except RateSelectionError as exc:
                    print(service, 'rate selection failed:', str(exc), flush=True)
                    failed = True
                except HTTPError as exc:
                    print(service, 'HTTP', exc.code, flush=True)
                    failed = True
                except Exception as exc:
                    print(service, 'failed:', type(exc).__name__, flush=True)
                    failed = True
            if failed:
                return 1
            if args.label_service:
                stage='TEM label preparation'
                if stat_private_dir(args.output.parent) is False:
                    raise ValueError('Private output directory required')
                fd=os.open(args.output,os.O_WRONLY|os.O_CREAT|os.O_EXCL|os.O_NOFOLLOW,0o600)
                with os.fdopen(fd,'wb') as out:
                    identity=str(uuid4())
                    marker=args.output.with_name(args.output.name+'.attempt')
                    with os.fdopen(os.open(marker,os.O_WRONLY|os.O_CREAT|os.O_EXCL|os.O_NOFOLLOW,0o600),'w') as log:
                        json.dump({'purchase_id':identity,'environment':'tem','service':args.label_service},log)
                        log.flush()
                        os.fsync(log.fileno())
                    stage='TEM label request (do not retry uncertain outcomes)'
                    result=carrier.purchase({'quote':quotes[args.label_service],'purchase_id':identity})
                    pdf=base64.b64decode(result['pdf_base64'],validate=True)
                    out.write(pdf)
                    out.flush()
                    os.fsync(out.fileno())
                print('TEM PDF saved; inspect watermark and 4x6 media before printing')
                print('PDF SHA256:',hashlib.sha256(pdf).hexdigest())
                print('TEM postage amount:',result['amount'])
        return 0
    except HTTPError as exc:
        print(stage,'HTTP',exc.code)
    except Exception as exc:
        print(stage,'failed:',type(exc).__name__)
    return 1

def stat_private_dir(path):
    return path.is_dir() and not path.is_symlink() and path.stat().st_uid==os.getuid() and not path.stat().st_mode&0o077

if __name__=='__main__':
    raise SystemExit(main())
