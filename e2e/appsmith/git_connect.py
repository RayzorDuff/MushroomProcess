#!/usr/bin/env python3
"""Qualify connecting the *existing* application to Appsmith native Git (#219). Disposable CI only.

Run by run.sh through E2E_AFTER, against the application it imported and published. A local SSH server
stands in for the future repository. The script records identities, URLs, datasource bindings and access,
connects Git, commits, pulls a change made in the repository, publishes it, and records them again.
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
from urllib.parse import parse_qsl, urlencode, urlsplit, urlunsplit

sys.path.insert(0, str(Path(__file__).resolve().parent))
from provision import Client  # noqa: E402

ORIGIN, OUT = os.environ['E2E_ORIGIN'], Path(os.environ['E2E_OUT'])
STATE = json.loads(Path(os.environ['E2E_STATE']).read_text())
SERVER = 'appsmith-git-qualification'
REPOSITORY = '/home/git/application.git'
REMOTE = f'ssh://git@host.docker.internal:2222{REPOSITORY}'
MARKER = '// qualification-marker'
report = {'checks': {}}


def check(name, passed, detail=None):
    report['checks'][name] = {'passed': bool(passed), 'detail': detail}
    print(f'{"PASS" if passed else "FAIL"}: {name}' + ('' if passed else f' {json.dumps(detail)[:1500]}'), flush=True)


def docker(*arguments, data=None):
    return subprocess.run(['docker', *arguments], check=True, capture_output=True, text=True, input=data).stdout


def git_server():
    docker('run', '-d', '--name', SERVER, '-p', '2222:22', 'alpine:3.20', 'sh', '-c',
           'apk add --no-cache openssh git >/dev/null && adduser -D git && echo git:unused-password | chpasswd '
           f'&& ssh-keygen -A && su git -c "git init -q --bare -b main {REPOSITORY}" && exec /usr/sbin/sshd -D -e')
    for _ in range(60):
        if 'listening' in subprocess.run(['docker', 'logs', SERVER], capture_output=True, text=True).stderr:
            return
        time.sleep(2)
    raise SystemExit('The disposable Git server did not start')


def login(role):
    client = Client(ORIGIN)
    client.call('POST', '/api/v1/login', form={'username': STATE[role]['email'], 'password': STATE[role]['password']},
                raw=True)
    return client


def allowed(role, application):
    try:
        login(role).call('GET', f'/api/v1/pages?applicationId={application}&mode=PUBLISHED')
        return True
    except SystemExit:
        return False


def opened_paths(application):
    """What a saved or printed link resolves to for an invited operator."""
    from playwright.sync_api import sync_playwright

    report_paths = {}
    with sync_playwright() as driver:
        browser = driver.chromium.launch()
        page = browser.new_page()
        page.goto(ORIGIN + '/user/login')
        page.locator('input[name="username"]').fill(STATE['operator']['email'])
        page.locator('input[name="password"]').fill(STATE['operator']['password'])
        page.locator('button[type="submit"]').click()
        page.wait_for_url(lambda url: '/user/login' not in url, timeout=120000)
        for name, link in application['links'].items():
            page.goto(ORIGIN + link)
            page.wait_for_load_state('networkidle', timeout=180000)
            time.sleep(5)
            report_paths[name] = {'requested': link, 'resolved': page.url.replace(ORIGIN, ''),
                                  'renders_widgets': page.locator('.t--widget-textwidget, .t--widget-tablewidgetv2').count() > 0}
        browser.close()
    return report_paths


def without_branch(link):
    parts = urlsplit(link['resolved'])
    query = urlencode([(k, v) for k, v in parse_qsl(parts.query) if k != 'branch'])
    return dict(link, resolved=urlunsplit(parts._replace(query=query)))


def snapshot(admin, application, workspace):
    published = admin.call('GET', f'/api/v1/pages?applicationId={application}&mode=PUBLISHED')
    edit = admin.call('GET', f'/api/v1/pages?applicationId={application}&mode=EDIT')
    actions = admin.call('GET', f'/api/v1/actions?applicationId={application}')
    collections = admin.call('GET', f'/api/v1/collections/actions?applicationId={application}')
    record = published['application']
    pages = {p['name']: {'id': p['id'], 'slug': p.get('slug')} for p in published['pages']}
    lots = next((p for p in pages.values() if p['slug'] == 'lots'), None)
    return {
        'application': {'id': record['id'], 'name': record['name'], 'slug': record.get('slug')},
        'published_pages': pages,
        'edit_pages': {p['name']: p['id'] for p in edit['pages']},
        'actions': {f'{a.get("pageId")}/{a["name"]}/{a.get("fullyQualifiedName")}': {
            'id': a['id'], 'datasource': (a.get('datasource') or {}).get('id')} for a in actions},
        'collections': {f'{c.get("pageId")}/{c["name"]}': c['id'] for c in collections},
        'datasources': {d['name']: {'id': d['id'], 'plugin': d['pluginId'], 'configuration': {
            environment: (storage.get('datasourceConfiguration') or {})
            for environment, storage in (d.get('datasourceStorages') or {}).items()}}
            for d in admin.call('GET', f'/api/v1/datasources?workspaceId={workspace}')},
        'access': {role: allowed(role, record['id']) for role in ('operator', 'manager', 'outsider')},
        'permissions': sorted(record.get('userPermissions') or []),
        # The two link forms in use: the editor-independent ID form, and the slug form the QR resolver is
        # configured with (MP_APP_LOTS_URL).
        'links': {'by_id': f'/applications/{record["id"]}/pages/{lots["id"]}?lot=SYNTHETIC-LOT',
                  'by_slug': f'/app/{record.get("slug")}/lots?lot=SYNTHETIC-LOT',
                  'by_slug_and_id': f'/app/{record.get("slug")}/lots-{lots["id"]}?lot=SYNTHETIC-LOT'},
    }


def compare(label, before, after):
    for key in before:
        if before[key] == after[key]:
            check(f'{label}: {key} preserved', True)
        elif isinstance(before[key], dict):
            names = sorted(set(before[key]) | set(after[key]))
            changed = {n: [before[key].get(n), after[key].get(n)] for n in names if before[key].get(n) != after[key].get(n)}
            check(f'{label}: {key} preserved', False, {'count': len(changed), 'first': dict(list(changed.items())[:3])})
        else:
            check(f'{label}: {key} preserved', False, [before[key], after[key]])


def published_bodies(admin, application):
    return json.dumps(admin.call('GET', f'/api/v1/collections/actions/view?applicationId={application}'))


def edit_bodies(admin, application):
    return json.dumps(admin.call('GET', f'/api/v1/collections/actions?applicationId={application}'))


def main():
    if os.environ.get('GITHUB_ACTIONS') != 'true' or not ORIGIN.startswith('http://127.0.0.1:'):
        raise SystemExit('Disposable CI only')
    admin, application, workspace = login('admin'), STATE['application'], STATE['workspace']
    before = snapshot(admin, application, workspace)
    before_paths = opened_paths(before)
    report['before'] = {'counts': {k: len(before[k]) for k in ('published_pages', 'actions', 'collections', 'datasources')},
                        'application': before['application'], 'links': before_paths}

    git_server()
    base = f'/api/v1/git/applications/{application}'
    admin.call('POST', f'{base}/ssh-keypair?keyType=ED25519', body={})
    key = admin.call('GET', f'{base}/ssh-keypair')['publicKey']
    docker('exec', '-i', SERVER, 'sh', '-c', 'mkdir -p /home/git/.ssh && cat > /home/git/.ssh/authorized_keys '
           '&& chown -R git:git /home/git/.ssh && chmod 700 /home/git/.ssh && chmod 600 /home/git/.ssh/authorized_keys',
           data=key + '\n')
    connected = admin.call('POST', f'{base}/connect', body={
        'remoteUrl': REMOTE, 'gitProfile': {'authorName': 'Synthetic', 'authorEmail': 'synthetic@example.com',
                                            'useGlobalProfile': False}})
    check('connect keeps the application ID', connected['id'] == application, [connected['id'], application])
    compare('after connect', before, snapshot(admin, application, workspace))

    work = Path(tempfile.mkdtemp())
    clone = work / 'clone'

    def git(*arguments):
        return docker('exec', SERVER, 'su', 'git', '-c', ' '.join(['git', *arguments]))

    refs = lambda: git(f'--git-dir={REPOSITORY} for-each-ref "--format=%(refname:short)"').split()
    report['refs_after_connect'] = refs()
    try:
        admin.call('POST', f'{base}/commit', body={'message': 'Initial application source'})
        report['explicit_commit'] = 'accepted'
    except SystemExit as error:  # nothing left to commit when connect already pushed
        report['explicit_commit'] = str(error)[:300]
    branches = refs()
    check('the application source is pushed to a branch', branches, report['explicit_commit'])
    print(f'BRANCHES={branches} COMMIT={report["explicit_commit"]}', flush=True)
    git(f'clone -q --branch {branches[0]} {REPOSITORY} /tmp/clone')
    docker('cp', f'{SERVER}:/tmp/clone', str(clone))
    files = [p for p in clone.rglob('*') if p.is_file() and '.git' not in p.parts]
    content = b''.join(p.read_bytes() for p in files)
    secrets_present = [name for name in ('PGPASSWORD', 'E2E_CATALOG_PASSWORD') if os.environ[name].encode() in content]
    check('the repository holds no datasource password', not secrets_present, secrets_present)
    scripts = sorted(p for p in files if p.suffix == '.js' and 'jsobjects' in p.parts)
    report['repository'] = {'files': len(files), 'js_objects': len(scripts),
                            'top_level': sorted(p.name for p in clone.iterdir() if p.name != '.git')}
    check('the repository holds the application source', len(scripts) >= 1, report['repository'])

    target = str(scripts[0].relative_to(clone))
    changed = scripts[0].read_text().replace('export default {', f'export default {{\n\t{MARKER}', 1)
    docker('exec', '-i', SERVER, 'sh', '-c', f'cat > "/tmp/clone/{target}"', data=changed)
    git('-C /tmp/clone config user.name Synthetic')
    git('-C /tmp/clone config user.email synthetic@example.com')
    git('-C /tmp/clone commit -qam qualification')
    git('-C /tmp/clone push -q origin HEAD')
    admin.call('GET', f'{base}/pull')
    check('pull brings the repository change into the editor', MARKER in edit_bodies(admin, application), target)
    # Appsmith CE 2.4.2 publishes as part of Pull: there is no separate review step before users see it.
    check('pull also publishes (no separate Deploy)', MARKER in published_bodies(admin, application))
    admin.call('POST', f'/api/v1/applications/publish/{application}', body={})
    check('publish afterwards still serves the change', MARKER in published_bodies(admin, application))

    after = snapshot(admin, application, workspace)
    compare('after pull and publish', before, after)
    after_paths = opened_paths(after)
    report['after'] = {'links': after_paths}
    # A Git-connected application adds its branch to the address; everything else must be unchanged.
    check('saved and printed link forms resolve as before (apart from the added branch parameter)',
          {k: without_branch(v) for k, v in after_paths.items()} == {k: without_branch(v) for k, v in before_paths.items()},
          [before_paths, after_paths])


if __name__ == '__main__':
    try:
        main()
    finally:
        OUT.mkdir(parents=True, exist_ok=True)
        (OUT / 'git-qualification.json').write_text(json.dumps(report, indent=2, sort_keys=True))
        subprocess.run(['docker', 'rm', '-f', '-v', SERVER], capture_output=True)
    failed = [name for name, result in report['checks'].items() if not result['passed']]
    print(f'LINKS={json.dumps(report.get("before", {}).get("links"))}')
    print(f'APPSMITH_GIT_QUALIFICATION={"failed: " + str(len(failed)) if failed else "ok"}')
    sys.exit(1 if failed else 0)
