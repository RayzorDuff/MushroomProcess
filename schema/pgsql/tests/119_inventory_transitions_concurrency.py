#!/usr/bin/env python3
"""Two sessions at once against 119_inventory_transitions.sql (#82, #210). Isolated synthetic database only.

The first session holds its transaction open while the second starts, so the
second must wait and then refuse instead of repeating or overwriting the work.
Removes its own synthetic rows on exit.
"""
import json
import threading
import time

import psycopg  # libpq PG* variables select the isolated database

ADMINS = ('conc119.a@example.test', 'conc119.b@example.test')


def race(statement, payloads):
    """Run the same call in two overlapping transactions; return one result or error text for each."""
    outcomes = [None, None]
    with psycopg.connect() as first, psycopg.connect() as second:
        first.execute(statement, (json.dumps(payloads[0]),))

        def follow():
            try:
                second.execute(statement, (json.dumps(payloads[1]),))
                second.commit()
                outcomes[1] = 'ok'
            except psycopg.Error as error:
                second.rollback()
                outcomes[1] = str(error)
        thread = threading.Thread(target=follow)
        thread.start()
        time.sleep(0.5)
        assert thread.is_alive(), f'the second session did not wait: {outcomes[1]}'
        first.commit()
        outcomes[0] = 'ok'
        thread.join(20)
        assert not thread.is_alive(), 'the second session never finished'
    return outcomes


def main():
    with psycopg.connect(autocommit=True) as db:
        store, compost = (db.execute("INSERT INTO public.locations(name,active,type) VALUES (%s,true,%s) RETURNING nocopk",
                                     row).fetchone()[0] for row in (('Conc 119 Storage', 'Storage'), ('Compost', 'Terminal')))
        product = db.execute("INSERT INTO public.products(product_id,name_mat,item_category_mat,storage_location_id) "
                             "VALUES ('PROD-CONC119','Synthetic pack','freeze_dried_mushrooms',%s) RETURNING nocopk",
                             (store,)).fetchone()[0]
        try:
            for admin in ADMINS:
                db.execute("SELECT public.mp_setting_grant_admin(%s,'conc-119','synthetic')", (admin,))
            result = race('SELECT public.mp_products_retire(%s::jsonb)', [
                {'product_ids': [product], 'reason': 'contaminated', 'operator': admin} for admin in ADMINS])
            assert result[0] == 'ok' and 'already in Compost' in result[1], result
            events = db.execute("SELECT count(*) FROM public.events WHERE type='ProductContaminated' "
                                "AND operator = ANY(%s)", (list(ADMINS),)).fetchone()[0]
            assert events == 1, f'{events} retirement events'
            print('ok - a product is retired once')

            result = race('SELECT public.mp_reconciliation_location_state_admin_action(%s::jsonb)', [
                {'action': 'upsert', 'location_id': store, 'expected_status': state, 'expected_version': 0, 'operator': admin}
                for admin, state in zip(ADMINS, ('Fridge', 'Fruiting'))])
            assert result[0] == 'ok' and 'created concurrently' in result[1], result
            saved = db.execute('SELECT expected_status, version FROM public.mp_reconciliation_location_state_policies '
                               'WHERE location_id=%s', (store,)).fetchone()
            assert saved == ('Fridge', 1), saved
            print('ok - a mapping is created once')
        finally:
            # Append-only history and link tables: remove synthetic rows only, without triggers.
            db.execute('SET session_replication_role = replica')
            db.execute('DELETE FROM public.mp_reconciliation_location_state_policy_history WHERE location_id=%s', (store,))
            db.execute('DELETE FROM public.mp_reconciliation_location_state_policies WHERE location_id=%s', (store,))
            for table in ('_m2m_products_events_events', '_m2m_products_locations_storage_location',
                          '_m2m_locations_products_products'):
                db.execute(f'DELETE FROM public.{table} WHERE products_id=%s', (product,))
            db.execute('DELETE FROM public.events WHERE operator = ANY(%s)', (list(ADMINS),))
            db.execute('DELETE FROM public.products WHERE nocopk=%s', (product,))
            db.execute('DELETE FROM public.locations WHERE nocopk = ANY(%s)', ([store, compost],))
    print('CONCURRENCY_119=ok')


if __name__ == '__main__':
    main()
