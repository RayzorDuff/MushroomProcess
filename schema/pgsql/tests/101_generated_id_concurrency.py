"""Force one short ID suffix in concurrent disposable inserts, including opposite table orders."""
import os
import subprocess
import time
from concurrent.futures import ThreadPoolExecutor

if os.environ.get('PGDATABASE') != 'commerce_test':
    raise SystemExit('Disposable commerce_test only')
TABLES = {'lots': 'lot_id', 'events': 'event_id', 'item_recipe_components': 'component_id', 'print_queue': 'print_id'}


def insert(index):
    order = list(TABLES) if index % 2 else list(reversed(TABLES))
    ident = f'{index:08x}-0000-4000-8000-00000000c1c1'
    sql = 'BEGIN; ' + ' SELECT pg_sleep(0.3); '.join(
        f"INSERT INTO {t}(nocouuid,nc_created_at) VALUES('{ident}','2099-02-04T12:00:00') RETURNING 'ID:{t}:'||{TABLES[t]};"
        for t in order) + ' COMMIT;'
    done = subprocess.run(['psql', '-XAt', '-v', 'ON_ERROR_STOP=1', '-c', sql], text=True, capture_output=True)
    assert done.returncode == 0, done.stderr
    return [line for line in done.stdout.splitlines() if line.startswith('ID:')]


started = time.monotonic()
try:
    with ThreadPoolExecutor(6) as pool:
        ids = [value for rows in pool.map(insert, range(1, 7)) for value in rows]
    assert len(ids) == len(set(ids)) == 6 * len(TABLES), ids
finally:
    subprocess.run(['psql', '-Xq', '-v', 'ON_ERROR_STOP=1', '-c', ' '.join(
        f"DELETE FROM {t} WHERE nocouuid::text LIKE '%-00000000c1c1';" for t in TABLES)], check=True)
# Six transactions of about 0.9 s: writers that waited for each other would take over 5 s.
assert time.monotonic() - started < 4, 'generated IDs made concurrent writers wait'
print('101 concurrent forced suffix collision: unique identities, no failed insert, no waiting or deadlock')
