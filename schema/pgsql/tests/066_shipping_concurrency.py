"""Native PostgreSQL: simultaneous approvals/claims and least-privilege callbacks."""
import concurrent.futures
import os
import uuid
import psycopg
from psycopg.types.json import Jsonb

if os.environ.get('PGDATABASE') not in ('commerce_test','shipping_test'):
    raise SystemExit('Disposable commerce_test/shipping_test database required')

site='synthetic-066-concurrency'
box=str(uuid.uuid4())
packet={'site_key':site,'id':box,'operator':'synthetic','action':'approve','quote_id':'synthetic-quote',
        'amount':'7.50','service':'USPS_GROUND_ADVANTAGE','reviewed_rate_difference':True}
with psycopg.connect(autocommit=True) as db:
    try:
        db.execute("INSERT INTO mp_commerce_orders(provider,site_key,external_order_id,revision,status,snapshot,reservation_confirmed) VALUES('woocommerce',%s,'990',1,'processing','{\"refunds\":[]}',true)",(site,))
        db.execute("""INSERT INTO mp_shipping_boxes(id,provider,site_key,external_order_id,reference,method,preparation,service,quote,created_by)
          VALUES(%s,'woocommerce',%s,'990','concurrent','shipping','ready','USPS_GROUND_ADVANTAGE',
          jsonb_build_object('id','synthetic-quote','amount','7.50','version',1,'expires_at',now()+interval '10 minutes'),'synthetic')""",(box,site))
        def approve(_):
            with psycopg.connect(autocommit=True) as c:
                return c.execute('SELECT mp_shipping_action(%s)',(Jsonb(packet),)).fetchone()[0]
        with concurrent.futures.ThreadPoolExecutor(2) as pool:
            approvals=list(pool.map(approve,range(2)))
        assert sum(bool(x.get('duplicate')) for x in approvals)==1
        def claim(_):
            with psycopg.connect(autocommit=True) as c:
                return c.execute("SELECT mp_shipping_worker('{\"action\":\"next\"}')").fetchone()[0]
        with concurrent.futures.ThreadPoolExecutor(2) as pool:
            claims=list(pool.map(claim,range(2)))
        assert sum(bool(x) for x in claims)==1,claims
        assert db.execute('SELECT postage FROM mp_shipping_boxes WHERE id=%s',(box,)).fetchone()[0]=='purchasing'
        # A killed worker leaves purchasing; it must never be claimed for purchase again.
        assert claim(0)=={}
        for function in ['mp_shipping_action','mp_shipping_worker','mp_shipping_print']:
            assert not db.execute("SELECT has_function_privilege('public',%s,'EXECUTE')",(function+'(jsonb)',)).fetchone()[0]
        print('Concurrent approval, durable at-most-once purchase claim and PUBLIC privilege tests passed.')
    finally:
        db.execute('DELETE FROM mp_shipping_audit WHERE box_id=%s',(box,))
        db.execute('DELETE FROM mp_shipping_boxes WHERE id=%s',(box,))
        db.execute('DELETE FROM mp_commerce_orders WHERE site_key=%s',(site,))
