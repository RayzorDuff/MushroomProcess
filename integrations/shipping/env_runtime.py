"""Private USPS environment configuration and Linux runtime cache."""
import fcntl
import hashlib
import json
import os
import re
import shlex
import stat
import tempfile
import time
from pathlib import Path
from urllib.error import HTTPError

SYSTEMD_CREDENTIALS_ROOT = Path('/run/credentials')


def _systemd_credential(path, metadata):
    directory = path.parent
    if (path.name != 'shipping.env'
            or str(directory) != os.environ.get('CREDENTIALS_DIRECTORY')
            or directory.parent != SYSTEMD_CREDENTIALS_ROOT
            or not directory.name.endswith('.service')
            or metadata.st_uid != 0
            or stat.S_IMODE(metadata.st_mode) != 0o440):
        return False
    # The service environment alone does not confer trust. Require the system
    # manager's root-owned directory chain without writable or symlink components.
    for parent in (directory, *directory.parents):
        info = parent.lstat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o022:
            return False
        if parent == directory and info.st_mode & 0o007:
            return False
    return True


def config_from_file(path, worker=False, environment="tem", pickup=False, *,
                     allow_systemd_credential=None, require_enabled=None, pickup_probe=False,
                     require_payment_account=True):
    path = Path(path)
    allow_credential = worker if allow_systemd_credential is None else allow_systemd_credential
    check_enabled = worker if require_enabled is None else require_enabled
    try:
        if not stat.S_ISREG(path.lstat().st_mode):
            raise ValueError('Private regular dotenv file required')
        # Recheck the same descriptor we read, including if the path was replaced.
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_NOCTTY)
        with os.fdopen(fd) as source:
            info = os.fstat(source.fileno())
            if not stat.S_ISREG(info.st_mode) or (
                    info.st_mode & 0o077 and not (allow_credential and _systemd_credential(path, info))):
                raise ValueError('Private regular dotenv file required')
            lines = source.read().splitlines()
    except OSError:
        raise ValueError('Private regular dotenv file required') from None
    env={}
    for line in lines:
        key,sep,value=line.partition('=')
        key=key.strip()
        if sep and key.startswith('MP_SHIPPING_'):
            if key in env:
                raise ValueError('Duplicate setting: '+key)
            try:
                env[key]=' '.join(shlex.split(value,comments=True))
            except ValueError:
                raise ValueError('Invalid setting syntax: '+key) from None
    def get(key,default=None):
        value=env.get('MP_SHIPPING_'+key,default)
        if not value:
            raise ValueError('Missing setting: MP_SHIPPING_'+key)
        return value
    def u(key,default=None):
        return get('USPS_'+key,default)
    if environment not in ('tem','production') or u('ENVIRONMENT') != environment:
        raise ValueError('Explicit environment must match private USPS configuration')
    production_authorized = u('PRODUCTION_AUTHORIZED','false')
    if production_authorized not in ('true','false') or u('ENABLED','false') not in ('true','false'):
        raise ValueError('Invalid USPS authorization flag')
    if environment == 'production' and production_authorized != 'true':
        raise ValueError('Production USPS access requires separate authorization')
    if check_enabled and u('ENABLED','false')!='true':
        raise ValueError('Worker disabled')
    address_validation=u('ADDRESS_VALIDATION_ENABLED','false')
    if address_validation not in ('true','false'):
        raise ValueError('Invalid USPS address validation enable flag')
    payment = None
    typ = u('ACCOUNT_TYPE','EPS')
    account = env.get('MP_SHIPPING_USPS_ACCOUNT_NUMBER')
    if require_payment_account:
        crid,mid,manifest,account=[u(k) for k in ('CRID','MID','MANIFEST_MID','ACCOUNT_NUMBER')]
        if not all(v.isdigit() for v in (crid,mid,manifest,account)) or len(mid) not in (6,9) or len(manifest) not in (6,9):
            raise ValueError('Invalid account identifier format')
        if typ!='EPS':
            raise ValueError('Expected EPS account')
        payment={'roles':[{'roleName':'LABEL_OWNER','CRID':crid,'MID':mid,'manifestMID':manifest},
                          {'roleName':'PAYER','CRID':crid,'accountType':typ,'accountNumber':account}]}
    address={target:get('FROM_'+source) for target,source in (
        ('firstName','FIRST_NAME'),('lastName','LAST_NAME'),('streetAddress','STREET_ADDRESS'),
        ('city','CITY'),('state','STATE'),('ZIPCode','ZIP_CODE'))}
    if env.get('MP_SHIPPING_FROM_SECONDARY_ADDRESS'):
        address['secondaryAddress']=env['MP_SHIPPING_FROM_SECONDARY_ADDRESS']
    if not re.fullmatch(r'[0-9]{5}',address['ZIPCode']):
        raise ValueError('Expected five-digit origin ZIP')
    tracking_enabled = u('TRACKING_ENABLED', 'false')
    if tracking_enabled not in ('true', 'false'):
        raise ValueError('Invalid USPS tracking enable flag')
    config = dict(environment=environment,production_authorized=production_authorized=='true',address_validation_enabled=address_validation=='true',
        tracking_enabled=tracking_enabled=='true',
        tracking_api_version=u('TRACKING_API_VERSION', 'v3r2'),
        client_id=u('CLIENT_ID'),client_secret=u('CLIENT_SECRET'),
        account_type=typ,account_number=account,from_address=address,
        rate_indicator=u('RATE_INDICATOR','SP'),processing_category=u('PROCESSING_CATEGORY','MACHINABLE'),
        database_url=env.get('MP_SHIPPING_DATABASE_URL'),
        payment=payment)

    if pickup and not pickup_probe:
        pickup_prod_auth = u('PICKUP_PRODUCTION_AUTHORIZED', 'false')
        if pickup_prod_auth not in ('true', 'false'):
            raise ValueError('Invalid USPS pickup production authorization flag')
        if u('PICKUP_ENABLED', 'false') != 'true':
            raise ValueError('USPS pickup worker disabled')
        if environment == 'production' and pickup_prod_auth != 'true':
            raise ValueError('USPS production pickup requires MP_SHIPPING_USPS_PICKUP_PRODUCTION_AUTHORIZED=true')
        site, phone, location = [u('PICKUP_' + key) for key in ('SITE_KEY', 'PHONE', 'LOCATION')]
        if not re.fullmatch(r'[A-Za-z0-9_.:-]{1,120}', site) or not re.fullmatch(r'[0-9]{10}', phone):
            raise ValueError('Valid isolated site key and ten-digit pickup phone required')
        instructions = env.get('MP_SHIPPING_USPS_PICKUP_INSTRUCTIONS', '')
        dog = u('PICKUP_DOG_PRESENT', 'false')
        if (location not in ('FRONT_DOOR', 'BACK_DOOR', 'SIDE_DOOR', 'KNOCK_ON_DOOR',
                             'MAIL_ROOM', 'OFFICE', 'PORCH', 'RECEPTION', 'MAILBOX', 'OTHER')
                or dog not in ('true', 'false') or (location == 'OTHER' and not instructions)):
            raise ValueError('Invalid USPS pickup location details')
        config['pickup'] = {
            'site_key': site,
            'production_authorized': environment == 'production' and pickup_prod_auth == 'true',
            'contact': [{'phone': phone}],
            'location': {'packageLocation': location, 'dogPresent': dog == 'true',
                         'specialInstructions': instructions},
        }
    return config


class RuntimeState:
    """Serialize invocations under one OS user; no cross-host quota guarantee."""
    def __init__(self,config,directory=None,clock=time.time):
        cache_root = Path(os.environ.get('XDG_CACHE_HOME') or Path.home()/'.cache')
        self.directory = Path(directory or cache_root/'mushroomprocess'/('usps-'+config.get('environment','tem')))
        self.clock=clock
        self.identity=hashlib.sha256(json.dumps(config,sort_keys=True).encode()).hexdigest()
    def __enter__(self):
        self.directory.mkdir(parents=True,exist_ok=True,mode=0o700)
        if self.directory.is_symlink() or self.directory.stat().st_uid!=os.getuid() or stat.S_IMODE(self.directory.stat().st_mode)&0o077:
            raise ValueError('Private cache directory required')
        self.lock=os.fdopen(os.open(self.directory/'lock',os.O_CREAT|os.O_RDWR|os.O_NOFOLLOW,0o600),'r+')
        try:
            fcntl.flock(self.lock,fcntl.LOCK_EX)
            self.path=self.directory/'state.json'
            if self.path.exists():
                if self.path.is_symlink() or not self.path.is_file() or stat.S_IMODE(self.path.stat().st_mode)&0o077:
                    raise ValueError('Private cache file required')
                self.state=json.loads(self.path.read_text())
            else:
                self.state={}
            if self.state.get('identity')!=self.identity:
                self.state={k:v for k,v in self.state.items() if k in ('label_calls','blocked_until')}
                self.state['identity']=self.identity
            return self
        except BaseException:
            self.lock.close()
            raise
    def __exit__(self,*args):
        self.lock.close()
    def save(self):
        fd,name=tempfile.mkstemp(dir=self.directory)
        try:
            with os.fdopen(fd,'w') as out:
                json.dump(self.state,out)
                out.flush()
                os.fsync(out.fileno())
            os.replace(name,self.path)
        finally:
            if os.path.exists(name):
                os.unlink(name)
    def get(self,key):
        entry=self.state.get(key,{})
        return entry.get('token') if entry.get('expires',0)>self.clock()+60 else None
    def put(self,key,token,seconds):
        self.state[key]={'token':token,'expires':self.clock()+min(int(seconds),28800)}
        if key=='oauth':
            self.state.pop('payment',None)
        self.save()
    def wrap(self,send):
        def guarded(method,url,headers,payload=None):
            now=self.clock()
            if self.state.get('blocked_until',0)>now:
                raise RuntimeError('USPS rate-limit cooldown active')
            if '/labels/' in url:
                calls=[t for t in self.state.get('label_calls',[]) if t>now-86400]
                if len(calls)>=100:
                    raise RuntimeError('Local label-call budget exhausted')
                calls.append(now)
                self.state['label_calls']=calls
                self.save()
            try:
                return send(method,url,headers,payload)
            except HTTPError as exc:
                if exc.code==429:
                    retry=exc.headers.get('Retry-After','') if exc.headers else ''
                    self.state['blocked_until']=now+max(900,int(retry) if retry.isdigit() else 0)
                    self.save()
                elif exc.code in (401,403):
                    self.state.pop('oauth',None)
                    self.state.pop('payment',None)
                    self.save()
                raise
        return guarded
