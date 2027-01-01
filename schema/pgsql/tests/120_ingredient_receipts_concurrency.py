#!/usr/bin/env python3
"""Concurrent and interrupted receipt refreshes on an isolated synthetic database (#84).

Two refreshes of the same receipts, two users of one request key, two splits of one
container and two links to one ERP Item must each leave one result. Removes its rows.
"""
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import threading

import psycopg

FIXTURE = json.loads((Path(__file__).parent / 'fixtures/purchase_receipt_lines.json').read_text())
OPERATOR, COMPANY = 'conc120@example.test', 'Synthetic Concurrency Farm'
CODES = ('SYN-SOY', 'SYN-MALT', 'SYN-TWEEN')
body = json.loads(json.dumps(FIXTURE).replace('Synthetic Farm', COMPANY))
body['lines'] = [line for line in body['lines'] if line['item_code'] in CODES]


def call(sql, *args, barrier=None, rollback=False):
    """One call in its own connection. Returns the result or the refusal text."""
    with psycopg.connect('') as connection:
        if barrier:
            barrier.wait(10)
        try:
            row = connection.execute(sql, args).fetchone()
        except psycopg.Error as error:
            return error.diag.message_primary
        if rollback:
            connection.rollback()
        return row[0]


def together(*calls):
    barrier = threading.Barrier(len(calls))
    with ThreadPoolExecutor(len(calls)) as pool:
        return [job.result(30) for job in [pool.submit(call, *c, barrier=barrier) for c in calls]]


def begin(key):
    return ('SELECT public.mp_ingredient_receipt_run_begin(%s::jsonb)', json.dumps(dict(
        request_key=key, erp_company=COMPANY, posted_from='2026-11-01', posted_to='2026-11-20', operator=OPERATOR)))


def project(run, seen='2026-11-20T18:00:00Z'):
    return ('SELECT public.mp_ingredient_receipts_project(%s, %s, %s::jsonb)', run['run_id'], run['attempt'],
            json.dumps(dict(body, query=run['request'], observed_at=seen)))


def link(ingredient, code):
    return ('SELECT public.mp_ingredient_link_item(%s::jsonb)', json.dumps(dict(
        action='link', ingredient_id=ingredient, erp_item_code=code, canonical_uom='mL' if code == 'SYN-TWEEN' else 'g',
        operator=OPERATOR, reason='test')))


def count(table, where='true'):
    return call(f'SELECT count(*) FROM public.{table} WHERE {where}')


def cleanup():
    with psycopg.connect('') as c:
        c.execute('ALTER TABLE public.mp_ingredient_receipt_events DISABLE TRIGGER trg_mp_ingredient_receipt_events_append_only')
        for table in ('mp_ingredient_receipt_events', 'mp_ingredient_inventory', 'mp_ingredient_receipts',
                      'mp_ingredient_receipt_runs', 'mp_ingredient_erp_items'):
            c.execute(f'DELETE FROM public.{table}')
        c.execute('ALTER TABLE public.mp_ingredient_receipt_events ENABLE TRIGGER trg_mp_ingredient_receipt_events_append_only')
        c.execute("DELETE FROM public.ingredients WHERE ingredient_id LIKE 'ING-CONC120-%'")
        c.execute('DELETE FROM public.mp_setting_administrators WHERE operator = %s', (OPERATOR,))


def main():
    assert count('mp_ingredient_receipts') == 0 and count('mp_ingredient_erp_items') == 0, 'needs an empty synthetic database'
    try:
        call("SELECT public.mp_setting_grant_admin(%s, 'test', 'synthetic')::text", OPERATOR)
        ids = [call('INSERT INTO public.ingredients (ingredient_id, name) VALUES (%s, %s) RETURNING nocopk', f'ING-CONC120-{n}', f'Synthetic {n}')
               for n in range(4)]
        results = together(link(ids[0], 'SYN-SOY'), link(ids[3], 'SYN-SOY'))
        assert sum(isinstance(r, dict) for r in results) == 1, results
        for ingredient, code in zip(ids[1:], CODES[1:]):
            assert call(*link(ingredient, code))['changed']

        # Two runs with the same answer: every line and container exists once.
        first, second = call(*begin('conc-a')), call(*begin('conc-b'))
        results = together(project(first), project(second))
        assert sorted(r['new'] for r in results) == [0, 3], results
        assert (count('mp_ingredient_receipts'), count('mp_ingredient_inventory')) == (3, 4)

        # One request key used twice at once: one run, and only the newest attempt may finish it.
        runs = sorted(together(begin('conc-key'), begin('conc-key')), key=lambda r: r['attempt'])
        assert runs[0]['run_id'] == runs[1]['run_id'] and [r['attempt'] for r in runs] == [1, 2], runs
        refused, finished = call(*project(runs[0])), call(*project(runs[1]))
        assert 'replaced' in refused and finished['status'] == 'succeeded', (refused, finished)

        # The connection is lost before the commit: nothing of the projection remains, and the retry completes it.
        before = count('mp_ingredient_receipt_events')
        lost = call(*begin('conc-lost'))
        cancelled = project(lost, '2026-11-20T19:00:00Z')
        cancelled = (*cancelled[:3], cancelled[3].replace('"docstatus": 1', '"docstatus": 2'))
        assert call(*cancelled, rollback=True)['status'] == 'attention'
        assert count('mp_ingredient_receipts', "state = 'held'") == 0 and count('mp_ingredient_receipt_events') == before
        retry = call(*begin('conc-lost'))
        assert retry['run_id'] == lost['run_id'] and retry['attempt'] == 2
        assert call(*project(retry, '2026-11-20T19:00:00Z'))['status'] == 'succeeded'

        container = call("SELECT min(inventory_id) FROM public.v_mp_ingredient_inventory WHERE erp_item_code = 'SYN-SOY'")
        total = call('SELECT quantity FROM public.mp_ingredient_inventory WHERE inventory_id = %s', container)
        splits = [('SELECT public.mp_ingredient_receipt_split(%s::jsonb)', json.dumps(dict(
            operator=OPERATOR, inventory_id=container, parts=[dict(quantity=str(part)), dict(quantity=str(total - part))])))
            for part in (1000, 2000)]
        results = together(*splits)
        assert sum(isinstance(r, dict) for r in results) == 1 and any('split differently' in r for r in results if isinstance(r, str)), results
        assert call("SELECT sum(quantity) FROM public.v_mp_ingredient_inventory WHERE erp_item_code = 'SYN-SOY'") == total
    finally:
        cleanup()
    print('120 ingredient receipt concurrency: OK')


if __name__ == '__main__':
    main()
