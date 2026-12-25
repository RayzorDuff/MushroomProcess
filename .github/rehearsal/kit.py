"""Import twice, bind, publish, and compare what the running Appsmith holds with the committed export."""
import hashlib, http.cookiejar, json, os, sys, time, urllib.error, urllib.parse, urllib.request, uuid
BASE, PW, OUT = os.environ['RO320_BASE'], os.environ['RO320_PASSWORD'], os.environ['RO320_OUT']
EMAIL = 'ro320-admin@example.com'; RAW = open(os.environ['RO320_EXPORT'], 'rb').read(); SOURCE = json.loads(RAW)
class Stay(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a): return None
opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()), Stay)
def call(method, path, body=None, form=None, upload=None):
    headers = {'X-Requested-By': 'Appsmith', 'Origin': BASE, 'Referer': BASE + '/'}; data = None
    if upload:
        b = uuid.uuid4().hex; headers['Content-Type'] = f'multipart/form-data; boundary={b}'
        data = f'--{b}\r\nContent-Disposition: form-data; name="file"; filename="MushroomProcess.json"\r\nContent-Type: application/json\r\n\r\n'.encode() + upload + f'\r\n--{b}--\r\n'.encode()
    elif form: data = urllib.parse.urlencode(form).encode(); headers['Content-Type'] = 'application/x-www-form-urlencoded'
    elif body is not None: data = json.dumps(body).encode(); headers['Content-Type'] = 'application/json'
    try:
        with opener.open(urllib.request.Request(BASE + path, data=data, method=method, headers=headers), timeout=300) as r: status, text = r.status, r.read()
    except urllib.error.HTTPError as e: status, text = e.code, e.read()
    try: return status, json.loads(text)
    except ValueError: return status, {}
def need(ok, what):
    print(('ok   ' if ok else 'FAIL ') + what, flush=True)
    if not ok: sys.exit(1)
def get(path): s, d = call('GET', path); need(s == 200, 'GET ' + path.split('?')[0]) if s != 200 else None; return d['data']
call('POST', '/api/v1/users/super', form=dict(name='RO320 Operator', email=EMAIL, password=PW, allowCollectingAnonymousData='false', signupForNewsletter='false', role='engineer', useCase='other'))
call('POST', '/api/v1/login', form=dict(username=EMAIL, password=PW))
need(get('/api/v1/users/me')['email'] == EMAIL, 'signed in to the isolated Appsmith')
ws = get('/api/v1/workspaces/home'); ws = (ws[0] if isinstance(ws, list) else ws)['id']
def imported(target=''):
    s, d = call('POST', f'/api/v1/applications/import/{ws}{target}', upload=RAW)
    need(s in (200, 201) and d.get('data', {}).get('application'), f'import accepted (HTTP {s}) {(d.get("responseMeta", {}).get("error") or {}).get("message", "")}')
    return d['data']['application']['id']
print('export sha256', hashlib.sha256(RAW).hexdigest())
app = imported()
stores = lambda: {d['name']: d for d in get(f'/api/v1/datasources?workspaceId={ws}')}
wanted = {d['name'] for d in SOURCE['datasourceList']}
need(set(stores()) == wanted, f'{len(wanted)} datasources created')
# Appsmith 2.4.2 sometimes leaves a newly imported datasource without its stored settings; saving to it then answers 200 and keeps nothing.
def incomplete(): return sorted(n for n, d in stores().items() if not d.get('datasourceStorages'))
missing = incomplete(); print(f'     first import: datasources without stored settings: {missing or "none"}', flush=True)
for attempt in range(1, 4):
    if not missing: break
    need(imported(f'?applicationId={app}') == app, f'repair import {attempt} into the same application')
    missing = incomplete(); print(f'     after repair import {attempt}: {missing or "none"}', flush=True)
for attempt in range(1, 6):
    if not missing: break
    s, d = call('DELETE', f'/api/v1/applications/{app}'); need(s == 200, 'removed the incomplete application from the isolated Appsmith')
    for ds in stores().values(): call('DELETE', f'/api/v1/datasources/{ds["id"]}')
    need(not stores(), 'removed its datasources'); app = imported(); need(set(stores()) == wanted, 'fresh import')
    missing = incomplete(); print(f'     after fresh import {attempt}: {missing or "none"}', flush=True)
need(not missing, 'every datasource has stored settings')
def bind(ds):
    env = list(ds.get('datasourceStorages') or {'unused_env': 0})[0]
    if ds['name'] == 'mushroomprocess-commerce-n8n' or ds['name'] == 'mushroomprocess-commerce-admission':
        conf = dict(url=os.environ['RO320_STUB'] + ('/webhook' if 'n8n' in ds['name'] else ''), headers=[], queryParameters=[])
    else:
        conf = dict(url='', connection=dict(mode='READ_WRITE', ssl=dict(authType='DISABLE')), endpoints=[dict(host=os.environ['RO320_PG'], port=5432)],
                    authentication=dict(authenticationType='dbAuth', databaseName='commerce_test', username='ro320_app', password=PW))
    body = dict(datasourceId=ds['id'], environmentId=env, workspaceId=ws, pluginId=ds['pluginId'], datasourceConfiguration=conf, isConfigured=True)
    s, d = call('PUT', '/api/v1/datasources/datasource-storages', body=body); kept = ((stores()[ds['name']].get('datasourceStorages') or {}).get(env) or {}); need(s == 200 and kept.get('isConfigured') is True and (kept.get('datasourceConfiguration') or {}).get('url') == conf['url'], f'bound {ds["name"]} {(d.get("responseMeta", {}).get("error") or {}).get("message", "")}')
    if 'commerce' not in ds['name']:
        for attempt in range(1, 4):
            s, d = call('POST', f'/api/v1/datasources/test?environmentId={env}', body=dict(body, id=ds['id'], name=ds['name'], datasourceStorages={env: body}))
            passed = (d.get('data') or {}).get('success') is True
            if passed: break
            print(f'     connection test {ds["name"]}, attempt {attempt}: HTTP {s} {json.dumps(d)[:600].replace(PW, "***")}', flush=True); time.sleep(3)
        need(passed, f'connection test {ds["name"]} (attempt {attempt})')
for ds in stores().values(): bind(ds)
view = lambda: {n: (d['id'], [(s.get('isConfigured'), (s.get('datasourceConfiguration') or {}).get('url'), (s.get('datasourceConfiguration') or {}).get('endpoints')) for s in d['datasourceStorages'].values()]) for n, d in stores().items()}
before = view()
need(imported(f'?applicationId={app}') == app, 'second import updated the same application')
need(view() == before, 'second import kept every datasource, its ID and its binding; no duplicates')
s, d = call('POST', f'/api/v1/applications/publish/{app}'); need(s == 200, 'published')
pages = get(f'/api/v1/pages?applicationId={app}&mode=PUBLISHED')['pages']
need([p['name'] for p in pages] == [p['name'] for p in pages] and {p['name'] for p in pages} == {p['publishedPage']['name'] for p in SOURCE['pageList']}, f'{len(pages)} published pages')
s, live = call('GET', f'/api/v1/applications/export/{app}'); live = live.get('data', live)
need('actionList' in live, 'server export read back')
def bodies(app_json, side):
    out = {}
    for key, kind in (('actionList', 'Action'), ('actionCollectionList', 'Collection')):
        for x in app_json[key]:
            u = x.get(side + kind)
            if not u: continue
            name = (kind, u.get('pageId'), u.get('fullyQualifiedName') or u.get('name'))
            c = u.get('actionConfiguration') or {}
            out[name] = (u.get('body') if kind == 'Collection' else (c.get('body'), c.get('path'), c.get('httpMethod')), (u.get('datasource') or {}).get('name') if kind == 'Action' and u.get('pluginType') != 'JS' else None)
    return out
for side in ('unpublished', 'published'):
    a, b = bodies(SOURCE, side), bodies(live, side); diff = sorted(str(k) for k in set(a) | set(b) if a.get(k) != b.get(k))
    json.dump(diff, open(f'{OUT}/{side}-differences.json', 'w'), indent=1)
    need(not diff, f'{side}: {len(a)} queries and scripts equal the committed export' + (f'; {len(diff)} differ, e.g. {diff[:3]}' if diff else ''))
json.dump(dict(app=app, email=EMAIL, pages=[dict(id=p['id'], slug=p['slug'], name=p['name']) for p in pages]), open(f'{OUT}/app.json', 'w'))
