#!/usr/bin/env python3
"""Concurrent packing slip requests, deliveries and claims (#181) on a disposable synthetic database.

Needs 126_packing_slips.sql installed. Creates one synthetic order and removes everything again.
"""
from concurrent.futures import ThreadPoolExecutor
import json
import os

import psycopg

DATABASE = os.environ['PGDATABASE']
if 'test' not in DATABASE:
    raise SystemExit('Use a disposable test database')
KEY = {'provider': 'woocommerce', 'site_key': 'danks.store', 'external_order_id': '992599'}
FACTS = {'order_number': '992599', 'ordered_at': '2026-12-20T18:00:00Z', 'paid_at': None, 'currency': 'USD', 'method': 'pickup',
         'method_title': 'Pickup', 'recipient': 'Synthetic', 'address': [], 'discounts': [], 'fees': [], 'subtotal': '5.00',
         'shipping': '0.00', 'tax': '0.00', 'total': '5.00',
         'lines': [{'line_id': '1', 'name': 'Synthetic', 'sku': '', 'quantity': 1, 'subtotal': '5.00'}]}


def run(statement, *values):
    with psycopg.connect(dbname=DATABASE) as connection:
        cursor = connection.execute(statement, values)
        return cursor.fetchone()[0] if cursor.description else None


def call(function, packet):
    return run(f'SELECT public.{function}(%s::jsonb)', json.dumps(packet))


def many(function, packets):
    with ThreadPoolExecutor(8) as pool:
        return list(pool.map(lambda packet: call(function, packet), packets))


def clean():
    for statement in ('DELETE FROM mp_packing_slip_jobs WHERE slip_id IN (SELECT id FROM mp_packing_slips WHERE external_order_id = %s)',
                      'DELETE FROM mp_packing_slips WHERE external_order_id = %s', 'DELETE FROM mp_packing_slip_requests WHERE external_order_id = %s',
                      'DELETE FROM mp_commerce_orders WHERE external_order_id = %s'):
        run(statement, '992599')
    run('DELETE FROM mp_packing_slip_settings')


clean()
try:
    call('mp_packing_slip_configure', {'merchant': 'Synthetic', 'automatic': True})
    snapshot = {'currency': 'USD', 'total': '5', 'refunds': [], 'lines': [{'line_id': '1', 'quantity': 1}]}
    run("INSERT INTO mp_commerce_orders(provider, site_key, external_order_id, revision, status, snapshot) VALUES ('woocommerce', 'danks.store', '992599', 1, 'processing', %s)", json.dumps(snapshot))
    run("UPDATE mp_commerce_orders SET reservation_confirmed = true WHERE external_order_id = '992599'")
    stored = many('mp_packing_slip_worker', [{**KEY, 'action': 'store', 'facts': FACTS}] * 8)
    assert sum('slip_id' in r for r in stored) == 1, stored
    claims = many('mp_packing_slip_print', [{'action': 'claim', 'daemon': f'd{i}'} for i in range(8)])
    assert sum('job_id' in r for r in claims) == 1, 'one daemon prints the automatic copy'
    slip = next(r['slip_id'] for r in stored if 'slip_id' in r)
    job = next(r for r in claims if 'job_id' in r)
    daemon = f'd{claims.index(job)}'
    answers = many('mp_packing_slip_print', [{'action': 'result', 'daemon': daemon, 'job_id': job['job_id'], 'token': job['token'], 'result': 'submitted'}] * 8)
    assert sum(not r.get('duplicate') for r in answers) == 1, answers
    prints = many('mp_packing_slip', [{**KEY, 'operator': 'op@test', 'action': 'print', 'slip_id': slip, 'reference': 'same-click'}] * 8)
    assert len({r['job_id'] for r in prints}) == 1, prints
finally:
    clean()
print('packing slip concurrency: ok')
