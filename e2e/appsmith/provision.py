#!/usr/bin/env python3
"""Set up a disposable Appsmith CE with an application export (synthetic CI only).

Uses Appsmith's own REST API: first administrator, workspace, application import, datasource rebinding,
publish, one invited operator and one uninvited outsider. Writes the identities to a private state file.
"""
import argparse
import http.cookiejar
import json
import os
from pathlib import Path
import secrets
import sys
import time
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode
from urllib.request import HTTPCookieProcessor, Request, build_opener

ROOT = Path(__file__).resolve().parents[2]
EXPORT = ROOT / 'appsmith/MushroomProcess.json'
# Defaults are this repository's application; another application sets the variables. Datasources not named
# here keep their unresolvable placeholder configuration.
POSTGRES = tuple(os.environ.get('E2E_DATASOURCES',
                 'mushroomprocess-postgres mushroomprocess-shipping mushroomprocess-catalog').split())
# datasource=database_role entries rebound with E2E_CATALOG_PASSWORD; the others use the database owner.
RESTRICTED = dict(item.split('=', 1) for item in os.environ.get(
    'E2E_RESTRICTED_DATASOURCES', 'mushroomprocess-catalog=mp_e2e_catalog').split())
# name[=email] of the users to create after the administrator, and which of them may open the application.
USERS = dict((item.split('=', 1) + [f'e2e-{item}@example.com'])[:2]
             for item in os.environ.get('E2E_USERS', 'operator manager outsider').split())
INVITED = os.environ.get('E2E_INVITED', 'operator manager').split()


class Client:
    def __init__(self, origin):
        self.origin = origin
        self.open = build_opener(HTTPCookieProcessor(http.cookiejar.CookieJar())).open

    def call(self, method, path, *, body=None, form=None, data=None, content_type=None, raw=False):
        headers = {'Origin': self.origin, 'X-Requested-By': 'Appsmith'}
        if body is not None:
            data, content_type = json.dumps(body).encode(), 'application/json'
        if form is not None:
            data, content_type = urlencode(form).encode(), 'application/x-www-form-urlencoded'
        if content_type:
            headers['Content-Type'] = content_type
        try:
            with self.open(Request(self.origin + path, data=data, method=method, headers=headers), timeout=180) as reply:
                payload = reply.read()
        except HTTPError as error:
            # Appsmith errors carry no secret of ours; keep them short.
            raise SystemExit(f'{method} {path} -> {error.code}: {error.read()[:600]!r}') from None
        if raw or not payload:
            return None
        return json.loads(payload)['data']


def wait(origin, seconds=420):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        try:
            # Health answers before the API can; also wait for an ordinary request to be served.
            for path in ('/api/v1/health', '/api/v1/users/me'):
                with build_opener().open(origin + path, timeout=5) as reply:
                    if reply.status != 200:
                        break
            else:
                return
        except (URLError, OSError):
            pass
        time.sleep(3)
    raise SystemExit('Appsmith did not become healthy in time')


def signup(origin, path, email, password, name):
    client = Client(origin)
    client.call('POST', path, form={'email': email, 'password': password, 'name': name}, raw=True)
    me = client.call('GET', '/api/v1/users/me')
    if me.get('email') != email:
        raise SystemExit(f'Sign-up of the synthetic user {email} did not produce a session')
    return client


def storage(datasource, workspace, configuration):
    storages = datasource.get('datasourceStorages') or {}
    environment = next(iter(storages), 'unused_env')
    return {'id': (storages.get(environment) or {}).get('id'), 'datasourceId': datasource['id'],
            'environmentId': environment, 'pluginId': datasource['pluginId'], 'workspaceId': workspace,
            'isConfigured': True, 'datasourceConfiguration': configuration}


def postgres(args, user, password):
    return {'connection': {'mode': 'READ_WRITE', 'ssl': {'authType': 'DISABLE'}},
            'endpoints': [{'host': args.db_host, 'port': args.db_port}], 'properties': [],
            'authentication': {'authenticationType': 'dbAuth', 'authType': 'USERNAME_PASSWORD',
                               'username': user, 'password': password, 'databaseName': args.database}}


def import_export(client, workspace, export, application=None):
    """Import into the workspace as a new application, or over the existing `application`."""
    boundary = 'e2e' + secrets.token_hex(16)
    content = (f'--{boundary}\r\nContent-Disposition: form-data; name="file"; filename="{export.name}"\r\n'
               'Content-Type: application/json\r\n\r\n').encode() + export.read_bytes() + f'\r\n--{boundary}--\r\n'.encode()
    target = f'?applicationId={application}' if application else ''
    return client.call('POST', f'/api/v1/applications/import/{workspace}{target}', data=content,
                       content_type=f'multipart/form-data; boundary={boundary}')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--origin', required=True)
    parser.add_argument('--database', required=True)
    parser.add_argument('--db-host', default='host.docker.internal', help='as seen from the Appsmith container')
    parser.add_argument('--db-port', type=int, default=5432)
    parser.add_argument('--state', type=Path, required=True)
    parser.add_argument('--export', type=Path, default=EXPORT)
    args = parser.parse_args()
    if os.environ.get('GITHUB_ACTIONS') != 'true' or not args.origin.startswith('http://127.0.0.1:'):
        raise SystemExit('Disposable CI only')
    wait(args.origin)
    previous = json.loads(args.state.read_text()) if args.state.exists() else None
    if previous:
        admin = Client(args.origin)
        admin.call('POST', '/api/v1/login', form={'username': previous['admin']['email'],
                                                  'password': previous['admin']['password']}, raw=True)
        state = previous
    else:
        state = {role: {'email': email, 'password': secrets.token_urlsafe(18)}
                 for role, email in {'admin': 'e2e-admin@example.com', **USERS}.items()}
        admin = signup(args.origin, '/api/v1/users/super', state['admin']['email'], state['admin']['password'],
                       'E2E Admin')
    workspace = admin.call('POST', '/api/v1/workspaces', body={'name': f'e2e-{args.database}'})['id']

    application = import_export(admin, workspace, args.export)['application']['id']

    found = {d['name']: d for d in admin.call('GET', f'/api/v1/datasources?workspaceId={workspace}')}
    owner = (os.environ['PGUSER'], os.environ['PGPASSWORD'])
    for name in POSTGRES:
        credentials = (RESTRICTED[name], os.environ['E2E_CATALOG_PASSWORD']) if name in RESTRICTED else owner
        draft = storage(found[name], workspace, postgres(args, *credentials))
        # Save first: an imported datasource has a record without a configuration, which the test refuses.
        # Appsmith now and then answers a save just after an import with an empty 200; ask again.
        for attempt in range(40):
            saved = admin.call('PUT', '/api/v1/datasources/datasource-storages', body=draft)
            if saved is not None:
                break
            time.sleep(3)
        if saved is None:
            raise SystemExit(f'Datasource {name} was not saved: Appsmith returned no record')
        if saved.get('invalids'):
            raise SystemExit(f'Datasource {name} is invalid: {saved["invalids"]}')
        result = admin.call('POST', '/api/v1/datasources/test', body=draft)
        if result.get('success') is not True or result.get('invalids'):
            raise SystemExit(f'Datasource test failed for {name}: {result.get("invalids")}')
    admin.call('POST', f'/api/v1/applications/publish/{application}', body={})
    pages = admin.call('GET', f'/api/v1/pages?applicationId={application}&mode=PUBLISHED')['pages']

    if not previous:
        groups = admin.call('GET', f'/api/v1/workspaces/{workspace}/permissionGroups')
    else:
        groups = admin.call('GET', f'/api/v1/workspaces/{workspace}/permissionGroups')
    viewer = next(g['id'] for g in groups if g['name'].startswith('App Viewer'))
    admin.call('POST', '/api/v1/users/invite', body={'usernames': [state[role]['email'] for role in INVITED],
                                                     'permissionGroupId': viewer})
    if not previous:
        for role in USERS:
            signup(args.origin, '/api/v1/users', state[role]['email'], state[role]['password'], f'E2E {role}')
    state.update(application=application, workspace=workspace, database=args.database,
                 pages={p['name']: p['id'] for p in pages}, rebound=sorted(POSTGRES))
    args.state.write_text(json.dumps(state))
    args.state.chmod(0o600)
    print(f'Imported application with {len(pages)} pages; rebound {len(POSTGRES)} datasources')


if __name__ == '__main__':
    sys.exit(main())
