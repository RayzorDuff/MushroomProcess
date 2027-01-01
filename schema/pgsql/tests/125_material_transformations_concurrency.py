#!/usr/bin/env python3
"""Concurrent material transformations (#98). Disposable synthetic database only.

1. Two draws that together exceed one Lot: one commits, the other is refused.
2. One request sent twice at the same time: one transformation, one replay.
3. Reversing a step while its output is being used: one of the two is refused.
Append-only rows cannot be removed, so this runs in a database that is thrown away.
"""
import json
import os
import threading
import uuid

import psycopg

RUN = uuid.uuid4().hex[:8]


def connect():
    return psycopg.connect(host=os.environ.get('PGHOST', '/tmp'), port=os.environ.get('PGPORT', '5432'),
                           dbname=os.environ['PGDATABASE'], user=os.environ['PGUSER'],
                           password=os.environ.get('PGPASSWORD', ''), autocommit=True)


def transfer(lot, quantity, key):
    return 'mp_material_transform', {'type': 'transfer', 'idempotency_key': f'{RUN}-{key}', 'operator': 'concurrency-125',
                                     'inputs': [{'lot_nocopk': lot, 'quantity': quantity}],
                                     'outputs': [{'class': 'mushroom_powder', 'quantity': quantity}]}


def race(first, second):
    """The first call holds its transaction open until the second is waiting on a lock."""
    results = {}
    with connect() as holder, connect() as watcher, connect() as other:
        pid = other.info.backend_pid

        def late():
            try:
                results['second'] = other.execute(f'SELECT public.{second[0]}(%s::jsonb)', (json.dumps(second[1]),)).fetchone()[0]
            except psycopg.Error as error:
                results['second'] = str(error)

        with holder.transaction():
            results['first'] = holder.execute(f'SELECT public.{first[0]}(%s::jsonb)', (json.dumps(first[1]),)).fetchone()[0]
            thread = threading.Thread(target=late)
            thread.start()
            for _ in range(200):
                if watcher.execute('SELECT cardinality(pg_blocking_pids(%s)) > 0', (pid,)).fetchone()[0]:
                    break
                thread.join(0.05)
            else:
                raise AssertionError('the second call never waited; the race was not exercised')
        thread.join(20)
    return results['first'], results['second']


def main():
    with connect() as db:
        name = db.execute('SELECT current_database()').fetchone()[0]
        assert name.endswith('_test') or name.startswith('mp_'), f'refusing to write to {name}'

        def powder(quantity):
            return db.execute("""INSERT INTO public.lots(lot_id, item_id, item_category_mat, status, location_id, qty, material_weight_g)
                SELECT %s, c.item_id, c.class_key, 'Stored', (SELECT min(nocopk) FROM public.locations WHERE name = 'Products Storage'), 1, %s
                FROM public.mp_material_classes c WHERE c.class_key = 'mushroom_powder' RETURNING nocopk""",
                              (f'T125-{uuid.uuid4().hex[:10]}', quantity)).fetchone()[0]

        def left(lot):
            return db.execute('SELECT remaining_quantity, balanced FROM public.v_material_lots WHERE lot_nocopk = %s', (lot,)).fetchone()

        lot = powder(100)
        first, second = race(transfer(lot, 70, 'a'), transfer(lot, 70, 'b'))
        assert first['outputs'] and 'has 30 g left' in second, second
        assert left(lot) == (30, True)

        lot = powder(100)
        call = transfer(lot, 40, 'same')
        first, second = race(call, call)
        assert second['replayed'] and second['transformation_id'] == first['transformation_id'], second
        assert left(lot) == (60, True)

        child = first['outputs'][0]['lot_nocopk']
        undo = 'mp_material_reverse', {'transformation_id': first['transformation_id'], 'operator': 'concurrency-125',
                                       'reason': 'race', 'idempotency_key': f'{RUN}-undo'}
        _, second = race(transfer(child, 5, 'use'), undo)
        assert 'reverse the later steps first' in second, second
        assert left(lot) == (60, True) and left(child) == (35, True)

        assert db.execute('SELECT count(*) FROM public.v_material_lots WHERE NOT balanced').fetchone()[0] == 0
    print('125_material_transformations_concurrency.py passed')


if __name__ == '__main__':
    main()
