#!/usr/bin/env python3
"""Concurrent carton stock entries (#196) on an isolated synthetic database.

Two sessions send the same receipt, and then several sessions receive at once.
Stock must equal the sum of the history. Refuses any database without "test" in
its name. Carton history is append-only, so the synthetic rows stay there.
"""
from concurrent.futures import ThreadPoolExecutor
import json
import os
import uuid

import psycopg

DATABASE = os.environ['PGDATABASE']
if 'test' not in DATABASE:
    raise SystemExit('Use a disposable test database')


def call(**packet):
    with psycopg.connect(dbname=DATABASE) as connection:
        return connection.execute('SELECT public.mp_shipping_carton(%s::jsonb)',
                                  (json.dumps({'operator': 'op@test', **packet}),)).fetchone()[0]


tag = uuid.uuid4().hex[:8].upper()
sides = {f'{side}_{axis}': '10' for side in ('inner', 'outer') for axis in ('length', 'width', 'height')}
carton = call(action='save', stock_code=f'CONC-{tag}', empty_weight_oz='8', **sides)['carton_id']
with ThreadPoolExecutor(8) as pool:
    same = list(pool.map(lambda _: call(action='receive', carton_id=carton, quantity='5', reference=f'same-{tag}'), range(8)))
    list(pool.map(lambda i: call(action='receive', carton_id=carton, quantity='2', reference=f'{i}-{tag}'), range(8)))
assert sum(not r.get('duplicate') for r in same) == 1, same


def count(number):
    try:
        return call(action='count', carton_id=carton, quantity=str(number), expected_on_hand='21', reason='Count', reference=f'c{number}-{tag}')
    except psycopg.errors.RaiseException as error:
        assert 'stock changed' in str(error), error


with ThreadPoolExecutor(2) as pool:
    assert sum(r is not None for r in pool.map(count, (19, 20))) == 1, 'Two counts from the same screen'
with psycopg.connect(dbname=DATABASE) as connection:
    on_hand, history = connection.execute(
        'SELECT c.on_hand, (SELECT sum(quantity) FROM public.mp_shipping_carton_events e WHERE e.carton_id = c.id)'
        ' FROM public.mp_shipping_cartons c WHERE id = %s', (carton,)).fetchone()
assert on_hand == history and on_hand in (19, 20), (on_hand, history)
print('carton concurrency: ok')
