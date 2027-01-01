#!/usr/bin/env python3
"""Import an export repeatedly into the *existing* application and compare it (#159). Disposable CI only.

Run by run.sh after the journeys, against the last application provision.py imported. In order: the same
export twice, a control edit that must stay in the editor, a candidate with one changed query and JS object,
publish, then the original export again (rollback). After each import the application, page, query, JS object and
datasource identities, definitions, bindings, stored datasource settings, access and a read-only query are
compared with the first import. Functions inside a JS object are covered by its body, not one by one. Writes names, IDs and hashes only.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
from provision import Client, import_export  # noqa: E402

MARKER = '// repeat-import-marker'
# A read-only probe: one plain SELECT without bindings, subqueries with side effects or function calls.
PLAIN_SELECT = re.compile(r'\s*select\b(?![^;]*;\s*\S)', re.I)
CALL = re.compile(r'\b(?!(?:in|and|or|as|on|from|exists|values|count|coalesce|lower|max|min|sum)\b)\w+\s*\(', re.I)


def fingerprint(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()[:16]


def login(origin, user):
    client = Client(origin)
    client.call('POST', '/api/v1/login', form={'username': user['email'], 'password': user['password']}, raw=True)
    return client


def allowed(origin, user, application):
    try:
        login(origin, user).call('GET', f'/api/v1/pages?applicationId={application}&mode=PUBLISHED')
        return True
    except SystemExit:
        return False


def snapshot(admin, origin, state):
    application, workspace = state['application'], state['workspace']
    pages = {mode: admin.call('GET', f'/api/v1/pages?applicationId={application}&mode={mode}')
             for mode in ('EDIT', 'PUBLISHED')}
    record = pages['EDIT']['application']
    names = {p['id']: p['name'] for p in pages['EDIT']['pages']}
    actions = admin.call('GET', f'/api/v1/actions?applicationId={application}')
    collections = admin.call('GET', f'/api/v1/collections/actions?applicationId={application}')
    datasources = admin.call('GET', f'/api/v1/datasources?workspaceId={workspace}')

    def key(item):
        return f'{names.get(item.get("pageId"), item.get("pageId"))}/{item.get("fullyQualifiedName") or item["name"]}'

    return {
        'application': {'id': record['id'], 'slug': record.get('slug'), 'public': record.get('isPublic')},
        'pages': {f'{mode}/{p["name"]}': [p['id'], p.get('slug')] for mode in pages for p in pages[mode]['pages']},
        'actions': {key(a): a['id'] for a in actions},
        'action bindings': {key(a): (a.get('datasource') or {}).get('id') for a in actions},
        'JS objects': {key(c): c['id'] for c in collections},
        # Objects that share a gitSyncId could keep their names and IDs and still exchange content.
        'definitions': {**{f'query {key(a)}': fingerprint([(a.get('actionConfiguration') or {}).get(part) for part in
                                                         ('body', 'path', 'httpMethod', 'pluginSpecifiedTemplates')])
                           for a in actions},
                        **{f'JS {key(c)}': fingerprint(c.get('body')) for c in collections}},
        'datasources': {d['name']: [d['id'], d['pluginId']] for d in datasources},
        # Appsmith never returns the password; the probe below shows that it is still stored.
        'datasource settings': {d['name']: fingerprint([
            [environment, s.get('id'), s.get('isConfigured'), s.get('datasourceConfiguration')]
            for environment, s in sorted((d.get('datasourceStorages') or {}).items())]) for d in datasources},
        'access': {role: allowed(origin, user, application) for role, user in state.items()
                   if isinstance(user, dict) and 'email' in user},
        'permissions': {'application': sorted(record.get('userPermissions') or [])},
    }


def find_probe(admin, state):
    datasources = {d['id']: d['name'] for d in admin.call('GET', f'/api/v1/datasources?workspaceId={state["workspace"]}')}
    for action in sorted(admin.call('GET', f'/api/v1/actions?applicationId={state["application"]}'),
                         key=lambda a: (a['name'], a['id'])):
        body = (action.get('actionConfiguration') or {}).get('body') or ''
        if (datasources.get((action.get('datasource') or {}).get('id')) in state['rebound'] and '{{' not in body
                and PLAIN_SELECT.match(body) and not CALL.search(body)):
            return action
    raise SystemExit('The export has no plain read-only query to probe with')


def execute(admin, action, view):
    """(succeeded, rows or error) of a stored query, as the editor or as users run it."""
    boundary = 'e2e' + secrets.token_hex(16)
    request = json.dumps({'actionId': action, 'viewMode': view, 'paramProperties': {}})
    data = (f'--{boundary}\r\nContent-Disposition: form-data; name="executeActionDTO"\r\n\r\n{request}\r\n'
            f'--{boundary}--\r\n').encode()
    try:
        result = admin.call('POST', '/api/v1/actions/execute', data=data,
                            content_type=f'multipart/form-data; boundary={boundary}')
    except SystemExit as error:
        return False, str(error)[:300]
    return result.get('isExecutionSuccess') is True, result.get('body')


def served(admin, application, view):
    path = '/api/v1/collections/actions' + ('/view' if view else '')
    return MARKER in json.dumps(admin.call('GET', f'{path}?applicationId={application}'))


def marked(name):
    return f"SELECT '{name}' AS marker"


def returns(admin, action, view, name):
    """Whether running the probe, as the editor or as users, gives the marked row."""
    return execute(admin, action, view) == (True, [{'marker': name}])


def changed_copy(export, directory, page, query):
    """The export with a changed probe query and a comment in the first JS object, editor and published alike."""
    data = json.loads(export.read_text())
    collection = data['actionCollectionList'][0]
    found = [a for a in data['actionList']
             if (a['unpublishedAction']['pageId'], a['unpublishedAction']['name']) == (page, query)]
    if len(found) != 1:
        raise SystemExit(f'The export has {len(found)} queries named {page}/{query}')
    for side in ('unpublished', 'published'):
        code = collection[f'{side}Collection']
        body = code['body']
        code['body'] = body.replace('export default {', f'export default {{\n\t{MARKER}', 1)
        if code['body'] == body:
            raise SystemExit('The first JS object has no default export to mark')
        found[0][f'{side}Action']['actionConfiguration']['body'] = marked('candidate')
    path = Path(directory) / export.name
    path.write_text(json.dumps(data))
    code = collection['unpublishedCollection']
    return path, {f'query {page}/{query}', f'JS {code["pageId"]}/{code["name"]}'}


def compare(before, after):
    """{aspect: {name: [before, after]}} of everything that is not identical."""
    return {aspect: {name: [before[aspect].get(name), after[aspect].get(name)]
                     for name in sorted(set(before[aspect]) | set(after[aspect]))
                     if before[aspect].get(name) != after[aspect].get(name)} for aspect in before}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--origin', required=True)
    parser.add_argument('--state', type=Path, required=True)
    parser.add_argument('--export', type=Path, required=True)
    parser.add_argument('--out', type=Path, required=True)
    args = parser.parse_args()
    if os.environ.get('GITHUB_ACTIONS') != 'true' or not args.origin.startswith('http://127.0.0.1:'):
        raise SystemExit('Disposable CI only')
    state = json.loads(args.state.read_text())
    admin, application = login(args.origin, state['admin']), state['application']
    report = {'checks': {}, 'observations': {}}

    def check(name, passed, detail=None):
        report['checks'][name] = {'passed': bool(passed), 'detail': None if passed else detail}
        print(f'{"PASS" if passed else "FAIL"}: {name}' + ('' if passed else f' {json.dumps(detail)[:1500]}'), flush=True)

    def verify(label, intended=frozenset()):
        for aspect, changed in compare(first, snapshot(admin, args.origin, state)).items():
            expected = intended if aspect == 'definitions' else frozenset()
            check(f'{label}: {aspect} ' + ('changed only as intended' if expected else 'unchanged'),
                  set(changed) == expected,
                  {'count': len(changed), 'first': dict(list(changed.items())[:8])})
        for view in (False, True):
            passed, result = execute(admin, probe['id'], view)
            check(f'{label}: stored credentials still run a read-only query ({"published" if view else "editor"})',
                  passed, str(result)[:300])

    def reimport(label, export):
        answer = import_export(admin, state['workspace'], export, application)
        check(f'{label}: the import answers with the same application', answer['application']['id'] == application,
              answer['application']['id'])

    try:
        first = snapshot(admin, args.origin, state)
        probe = find_probe(admin, state)
        report['observations']['counts'] = {aspect: len(first[aspect]) for aspect in first}
        report['observations']['probe'] = probe['name']
        page = next(p['name'] for p in admin.call(
            'GET', f'/api/v1/pages?applicationId={application}&mode=EDIT')['pages'] if p['id'] == probe['pageId'])
        check('before: the read-only query runs', execute(admin, probe['id'], True)[0])
        for label in ('first repeat', 'second repeat'):
            reimport(label, args.export)
            verify(label)

        # Control: without it, "users see the import" could only mean that both views read the same definition.
        edited = json.loads(json.dumps(probe))
        edited['actionConfiguration']['body'] = marked('editor only')
        admin.call('PUT', f'/api/v1/actions/{probe["id"]}', body=edited)
        check('control: the editor runs an unpublished edit', returns(admin, probe['id'], False, 'editor only'),
              str(execute(admin, probe['id'], False))[:300])
        check('control: users do not get an unpublished edit', not returns(admin, probe['id'], True, 'editor only'))
        reimport('after an unpublished edit', args.export)
        verify('after an unpublished edit')

        with tempfile.TemporaryDirectory() as directory:
            candidate, intended = changed_copy(args.export, directory, page, probe['name'])
            reimport('changed candidate', candidate)
        check('changed candidate: the editor has the change',
              served(admin, application, False) and returns(admin, probe['id'], False, 'candidate'))
        # Recorded, not required: whether users get an import before Deploy decides when it may be run.
        report['observations']['import_publishes_immediately'] = returns(admin, probe['id'], True, 'candidate')
        report['observations']['import_publishes_js_immediately'] = served(admin, application, True)
        verify('changed candidate', intended)
        admin.call('POST', f'/api/v1/applications/publish/{application}', body={})
        check('publish: users get the change',
              served(admin, application, True) and returns(admin, probe['id'], True, 'candidate'))
        reimport('rollback', args.export)
        admin.call('POST', f'/api/v1/applications/publish/{application}', body={})
        check('rollback: the change is gone', not any(
            served(admin, application, view) or returns(admin, probe['id'], view, 'candidate') for view in (False, True)))
        verify('rollback')
    finally:
        args.out.mkdir(parents=True, exist_ok=True)
        (args.out / 'repeat-import.json').write_text(json.dumps(report, indent=2, sort_keys=True) + '\n')
    failed = [name for name, result in report['checks'].items() if not result['passed']]
    print(f'OBSERVED={json.dumps(report["observations"], sort_keys=True)}')
    print(f'APPSMITH_REPEAT_IMPORT={"failed: " + str(len(failed)) if failed else "ok"}')
    return 1 if failed else 0


if __name__ == '__main__':
    sys.exit(main())
