#!/usr/bin/env python3
"""Two connections competing for one flask (migration 116). Disposable synthetic database only.

1. Two orders that together exceed the capacity: intake serialises and only one is admitted.
2. An internal draw racing an order cannot take the volume the order is being given.
3. The same preparation request submitted twice at once draws once.
Removes its own rows.
"""
import json
import threading
import uuid

import psycopg

SITE = 'danks.store'


def connect(**kw):
    return psycopg.connect('', **kw)  # libpq environment


def order(ec, erp, number, quantity):
    return json.dumps({'schema_version': '1', 'provider': 'woocommerce', 'site_key': SITE,
                       'external_order_id': number, 'event_id': number + '-1', 'revision': 1, 'status': 'processing',
                       'currency': 'USD', 'total': '1.00', 'refunds': [],
                       'lines': [{'line_id': '1', 'quantity': quantity, 'ecommerce_id': ec, 'erp_item_code': erp}]})


def race(*actions):
    """Run each action in its own transaction, all started while the inventory lock is held elsewhere."""
    results = [None] * len(actions)

    def run(i, action):
        try:
            with connect() as db:
                results[i] = ('ok', action(db))
        except psycopg.Error as exc:
            results[i] = ('refused', str(exc).splitlines()[0])

    with connect() as gate:
        gate.execute('SELECT pg_advisory_xact_lock(520052)')
        threads = [threading.Thread(target=run, args=(i, a)) for i, a in enumerate(actions)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join(1)
    for thread in threads:
        thread.join(60)
        assert not thread.is_alive(), 'a competing transaction did not finish'
    return results


def main():
    tag = uuid.uuid4().hex[:8]
    with connect(autocommit=True) as db:
        one = lambda q, *p: db.execute(q, p).fetchone()[0]
        location = one("INSERT INTO public.locations(name,active,type) VALUES (%s,true,'Storage') RETURNING nocopk",
                       'CONC113-' + tag)
        strain = one("INSERT INTO public.strains(strain_id,species_strain,active) VALUES (%s,%s,true) RETURNING nocopk",
                     'CONC113-' + tag, 'Synthetic Oyster ' + tag)
        syringe = one("SELECT nocopk FROM public.items WHERE item_id='LC-SYRINGE'")
        flask = one("""INSERT INTO public.lots(lot_id,item_id,strain_id,item_category_mat,status,location_id,
              remaining_volume_ml,total_volume_ml,use_by,qty,created_at)
            SELECT %s, nocopk, %s, 'lc_flask', 'Fridge', %s, 33, 33, CURRENT_DATE+40, 1, now()
            FROM public.items WHERE item_id='LC-FLASK' RETURNING nocopk""", 'CONC113-' + tag, strain, location)
        sku = 'CONC113-' + tag
        one("SELECT public.mp_setting_grant_admin('conc', 'synthetic-test')")
        created = one("SELECT public.mp_catalog_operator(%s::jsonb)", json.dumps({
            'action': 'create_draft', 'operator': 'conc', 'reason': 'Synthetic', 'name': sku, 'item_id': syringe,
            'strain_id': strain, 'status': '', 'provider': 'woocommerce', 'site_key': SITE, 'external_sku': sku,
            'external_product_id': '77' + str(int(tag[:6], 16)), 'erp_item_code': sku, 'source_key': sku}))
        ec = created['ecommerce_id']
        db.execute('UPDATE public.ecommerce SET sync_enabled=true WHERE nocopk=%s', (ec,))
        # 33 ml, no dead volume or reserve, 11 ml per syringe: exactly three syringes.
        one("SELECT public.mp_lc_admin(%s::jsonb)", json.dumps({
            'action': 'save', 'operator': 'conc', 'ecommerce_id': str(ec), 'syringe_ml': '10', 'loss_ml': '1',
            'residual_ml': '0', 'reserve_ml': '0', 'shelf_life_days': '30', 'flask_stages': ['Fridge'],
            'eligibility_category': 'gourmet', 'eligibility_note': 'Synthetic', 'eligibility_confirmed': 'true'}))
        numbers = [f'{tag}-a', f'{tag}-b']
        try:
            intake = lambda number: lambda c: c.execute(
                'SELECT public.mp_commerce_ingest(%s::jsonb)', (order(ec, sku, number, 2),)).fetchone()[0]
            results = race(*(intake(n) for n in numbers))
            assert sorted(r[0] for r in results) == ['ok', 'refused'], results
            held = one('SELECT coalesce(sum(syringes),0) FROM public.mp_lc_allocations WHERE lot_id=%s', flask)
            assert held == 2, held
            winner = numbers[[r[0] for r in results].index('ok')]

            # 33 ml holds 22 for the order. An order for the last syringe races a draw of the same volume.
            third = f'{tag}-c'
            numbers.append(third)
            results = race(
                lambda c: c.execute('SELECT public.mp_commerce_ingest(%s::jsonb)', (order(ec, sku, third, 1),)).fetchone()[0],
                lambda c: (c.execute('SELECT pg_advisory_xact_lock(520052)'),
                           c.execute('UPDATE public.lots SET remaining_volume_ml = remaining_volume_ml - 11 WHERE nocopk=%s',
                                     (flask,)).rowcount)[1])
            assert sorted(r[0] for r in results) == ['ok', 'refused'], results
            remaining = one('SELECT remaining_volume_ml FROM public.lots WHERE nocopk=%s', flask)
            held = one('SELECT coalesce(sum(syringes),0) FROM public.mp_lc_allocations WHERE lot_id=%s', flask)
            assert remaining >= held * 11, (remaining, held)

            db.execute('UPDATE public.mp_commerce_orders SET reservation_confirmed=true WHERE external_order_id=%s',
                       (winner,))
            packet = json.dumps({'action': 'prepare', 'operator': 'conc', 'site_key': SITE,
                                 'request_id': str(uuid.uuid4()), 'external_order_id': winner, 'line_id': '1',
                                 'lot_code': 'CONC113-' + tag, 'count': '2', 'location_id': location})
            prepare = lambda c: c.execute('SELECT public.mp_lc_fulfillment(%s::jsonb)', (packet,)).fetchone()[0]['status']
            results = race(prepare, prepare)
            assert sorted(r[1] for r in results) == ['duplicate', 'prepared'], results
            assert one('SELECT count(*) FROM public.mp_lc_preparations WHERE lot_id=%s', flask) == 2
            assert one('SELECT remaining_volume_ml FROM public.lots WHERE nocopk=%s', flask) == remaining - 22
        finally:
            for number in numbers:
                db.execute('DELETE FROM public.mp_commerce_reservations WHERE external_order_id=%s', (number,))
            db.execute('DELETE FROM public.mp_lc_allocations WHERE ecommerce_id=%s', (ec,))
            db.execute('UPDATE public.mp_lc_specs SET enabled=false WHERE ecommerce_id=%s', (ec,))
            db.execute('UPDATE public.ecommerce SET sync_enabled=false WHERE nocopk=%s', (ec,))
    print('116 concurrency: ok')


if __name__ == '__main__':
    main()
