#!/usr/bin/env python3
"""The read-only catalog review (#179, #80) on a catalog from before lifecycle rows. Synthetic; rolled back.

Needs the synthetic CI seed and the libpq environment of the disposable test database.
"""
import json
from pathlib import Path

import psycopg

SQL = (Path(__file__).resolve().parents[1] / 'operations/catalog_review.sql').read_text()
assert 'BEGIN READ ONLY;' in SQL and SQL.rstrip().endswith('ROLLBACK;')
# The query alone, so that it sees this test's uncommitted rows.
QUERY = SQL[SQL.index('WITH listing'):SQL.rindex('ROLLBACK;')]


def check_digit(body):
    return body + str(-sum(int(d) * (3 if i % 2 == 0 else 1) for i, d in enumerate(reversed(body))) % 10)


with psycopg.connect('') as db:
    assert db.info.dbname == 'commerce_test', 'Use the disposable test database'

    def review():
        report = json.loads(db.execute(QUERY).fetchone()[0])
        return report, {r['ecommerce_id']: r for r in report['listings']}

    def listing(item, status='', *, provider='woocommerce', site='danks.store', sync=True, **columns):
        item_id = db.execute('SELECT nocopk FROM items WHERE item_id = %s', (item,)).fetchone()[0]
        columns = dict(columns, item_id=item_id, status=status, provider=provider, site_key=site, sync_enabled=sync)
        names = ', '.join(columns)
        return db.execute(f"INSERT INTO ecommerce ({names}) VALUES ({', '.join(['%s'] * len(columns))}) RETURNING nocopk",
                          list(columns.values())).fetchone()[0]

    before, _ = review()
    pooled = db.execute('SELECT upc FROM ecommerce_upc_pool ORDER BY ordinal LIMIT 1').fetchone()[0]
    free = check_digit('999900000001')
    legacy = listing('FB-GENERIC', 'Sterilized', external_sku='REV-1', external_product_id='9001', erp_item_code='REV-ERP-1', upc=pooled)
    ecwid = listing('FB-GENERIC', 'Sterilized', provider='ecwid', site='old_shop', external_sku='REV-1', external_product_id='77', upc=pooled)
    other = listing('GRAIN-BAG', external_sku='REV-2', external_product_id='9002', upc=pooled)
    incomplete = listing('FB-COCO-LG')
    same_sku = listing('FB-COCO-SM', external_sku='rev-2', external_product_id='9003', upc=free)
    scientific = listing('FB-MM75-LG', external_sku='REV-4', external_product_id='9004', erp_item_code='REV-ERP-4', upc='6.865787502055E12')
    planned = listing('FB-MM75-SM', sync=False)
    stopped = listing('LC-FLASK', sync=False, external_sku='REV-5', external_product_id='9005')
    enrolled = listing('LC-SYRINGE', external_sku='REV-6', external_product_id='9006', erp_item_code='REV-ERP-6')
    db.execute("INSERT INTO mp_catalog_mappings (ecommerce_id, lifecycle_state, source_key, updated_by) VALUES (%s, 'active', 'rev:6', 'test')", (enrolled,))

    fixtures = [legacy, ecwid, other, incomplete, same_sku, scientific, planned, stopped, enrolled]
    report, rows = review()
    steps = {i: rows[i]['next_step'] for i in fixtures}
    assert steps == {legacy: 'review_enrollment', ecwid: 'confirm_channel', other: 'resolve_identity', incomplete: 'resolve_identity',
                     same_sku: 'resolve_identity', scientific: 'review_enrollment', planned: 'classify_unlisted',
                     stopped: 'confirm_disabled', enrolled: 'none'}, steps
    # One product on two channels shares stock and may share a code; another product may not.
    assert rows[legacy]['pool_aliases'] == [ecwid] and rows[legacy]['pool_owner'] != rows[ecwid]['pool_owner']
    assert rows[legacy]['upc_conflicts'] == [other] and rows[other]['upc_conflicts'] == [legacy, ecwid]
    assert rows[other]['identity_conflicts'] == [same_sku] and rows[same_sku]['identity_conflicts'] == [other]
    assert {'sku_missing', 'product_id_missing', 'erp_item_missing', 'upc_missing'} <= set(rows[incomplete]['findings'])
    assert rows[incomplete]['identity_conflicts'] == [], 'missing identities never match each other'
    assert {'upc_not_plain_text'} <= set(rows[scientific]['findings']) and rows[scientific]['upc'] == '6865787502055'
    assert 'upc_not_in_pool' in rows[same_sku]['findings'] and 'upc_malformed' not in rows[same_sku]['findings']
    assert report['summary']['selling_without_lifecycle_row'] - before['summary']['selling_without_lifecycle_row'] == 6

    # Codes: a wrong check digit, a wrong length and letters.
    for bad in (free[:-1] + str((int(free[-1]) + 1) % 10), free[:-2], 'ABC'):
        db.execute('UPDATE ecommerce SET upc = %s WHERE nocopk = %s', (bad, same_sku))
        assert 'upc_malformed' in review()[1][same_sku]['findings'], bad
    db.execute('UPDATE ecommerce SET upc = %s WHERE nocopk = %s', (free, same_sku))

    # Holds and historical orders are counted for the listing and its stock pool.
    for order, fulfilled in (('REV-OPEN', False), ('REV-DONE', True)):
        db.execute("""INSERT INTO mp_commerce_orders (provider, site_key, external_order_id, revision, status, fulfilled, snapshot)
          VALUES ('woocommerce', 'danks.store', %s, 1, 'processing', %s, %s)""",
                   (order, fulfilled, json.dumps({'lines': [{'ecommerce_id': legacy, 'quantity': 2}]})))
    db.execute("""INSERT INTO mp_commerce_reservations (provider, site_key, external_order_id, line_id, ecommerce_id, item_id, quantity)
      SELECT 'woocommerce', 'danks.store', 'REV-OPEN', '1', nocopk, item_id, 2 FROM ecommerce WHERE nocopk = %s""", (legacy,))
    changed, rows = review()
    row = rows[legacy]
    assert (row['pool_reserved'], row['open_orders'], row['order_references']) == (2, 1, 2), row
    assert rows[ecwid]['pool_reserved'] == 2 and rows[ecwid]['order_references'] == 0

    # The digest changes with the facts and only with them.
    assert changed['evidence_sha256'] != report['evidence_sha256'] and review()[0]['evidence_sha256'] == changed['evidence_sha256']
    db.rollback()
print('Catalog review checks passed')
