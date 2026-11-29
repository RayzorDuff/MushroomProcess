"""Native PostgreSQL: simultaneous approvals/claims and least-privilege callbacks."""
import concurrent.futures
import os
from pathlib import Path
import subprocess
import tempfile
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
        bought=next(x for x in claims if x)
        db.execute('SELECT mp_shipping_worker(%s)',(Jsonb(dict(action='purchased',id=box,purchase_id=str(bought['purchase_id']),
            tracking='SYNTHETIC-CONCURRENCY',carrier_reference='SYNTHETIC-RECEIPT',amount='7.50',pdf_base64='JVBERi1zeW50aGV0aWM=')),))
        db.execute('SELECT mp_shipping_action(%s)',(Jsonb(dict(action='print',id=box,site_key=site,operator='synthetic')),))
        def print_claim(_):
            with psycopg.connect(autocommit=True) as c:
                return c.execute('SELECT mp_shipping_print(%s)',(Jsonb(dict(action='claim',daemon='synthetic')),)).fetchone()[0]
        with concurrent.futures.ThreadPoolExecutor(2) as pool:
            print_claims=list(pool.map(print_claim,range(2)))
        assert sum(bool(x) for x in print_claims)==1,print_claims
        # Real pg_dump/pg_restore in isolated CI: retain purchase/claim identities
        # and label checksum. No worker runs on the restored database.
        restored='shipping_restore_066'
        created=False
        roles=[]
        try:
            with tempfile.TemporaryDirectory() as work:
                dump=Path(work)/'synthetic.dump'
                container=os.environ.get('MP_TEST_POSTGRES_CONTAINER')
                if container:
                    prefix=['docker','exec','-i',container]
                    result=subprocess.run(prefix+['pg_dump','-U',os.environ['PGUSER'],'-d',os.environ['PGDATABASE'],'-Fc','--no-owner','--no-privileges'],capture_output=True,check=True)
                    dump.write_bytes(result.stdout)
                else:
                    subprocess.run(['pg_dump','-Fc','--no-owner','--no-privileges','-f',str(dump)],check=True,capture_output=True)
                subprocess.run(['createdb',restored],check=True,capture_output=True);created=True
                try:
                    if container:
                        subprocess.run(prefix+['pg_restore','-U',os.environ['PGUSER'],'--exit-on-error','--no-owner','--no-privileges','-d',restored],input=dump.read_bytes(),check=True,capture_output=True)
                    else:
                        subprocess.run(['pg_restore','--exit-on-error','--no-owner','--no-privileges','-d',restored,str(dump)],check=True,capture_output=True)
                except subprocess.CalledProcessError as error:
                    print(error.stderr.decode(errors='replace')[-4000:])
                    raise
                query="SELECT b.id,b.purchase_id,b.postage,b.print_state,b.label_sha256,encode(digest(b.label_pdf,'sha256'),'hex'),j.token,c.amount FROM mp_shipping_boxes b JOIN mp_shipping_print_jobs j ON j.box_id=b.id JOIN mp_shipping_cost_events c ON c.box_id=b.id WHERE b.id=%s"
                original=db.execute(query,(box,)).fetchone()
                with psycopg.connect(dbname=restored,autocommit=True) as copy:
                    assert copy.execute(query,(box,)).fetchone()==original
                    for name in ['shipping_operator_066','shipping_worker_066','shipping_daemon_066']:
                        db.execute('CREATE ROLE '+name+' NOLOGIN');roles.append(name)
                    grants=Path(__file__).resolve().parents[1]/'operations/066_shipping_grants.sql'
                    subprocess.run(['psql','-X','-v','ON_ERROR_STOP=1','-d',restored,
                        '-v','operator_role='+roles[0],'-v','worker_role='+roles[1],'-v','daemon_role='+roles[2],'-f',str(grants)],check=True,capture_output=True)
                    for function in ['mp_shipping_action','mp_shipping_worker','mp_shipping_print']:
                        assert not copy.execute("SELECT has_function_privilege('public',%s,'EXECUTE')",(function+'(jsonb)',)).fetchone()[0]
                    assert copy.execute("SELECT has_function_privilege('shipping_worker_066','mp_shipping_worker(jsonb)','EXECUTE')").fetchone()[0]
                    assert not copy.execute("SELECT has_function_privilege('shipping_operator_066','mp_shipping_worker(jsonb)','EXECUTE')").fetchone()[0]
                    assert copy.execute("SELECT mp_shipping_worker('{\"action\":\"next\"}')").fetchone()[0]=={}
                    assert copy.execute("SELECT mp_shipping_print('{\"action\":\"claim\",\"daemon\":\"restored\"}')").fetchone()[0]=={}
        finally:
            if created:subprocess.run(['dropdb',restored],check=True,capture_output=True)
            for role in roles:db.execute('DROP ROLE '+role)
        for function in ['mp_shipping_action','mp_shipping_worker','mp_shipping_print']:
            assert not db.execute("SELECT has_function_privilege('public',%s,'EXECUTE')",(function+'(jsonb)',)).fetchone()[0]
        print('Concurrent approval/purchase/print claims, native backup/restore identities/checksum and PUBLIC privilege tests passed.')
    finally:
        queues=[r[0] for r in db.execute('SELECT queue_id FROM mp_shipping_print_jobs WHERE box_id=%s',(box,)).fetchall()]
        db.execute('DELETE FROM mp_shipping_print_jobs WHERE box_id=%s',(box,))
        db.execute('DELETE FROM print_queue WHERE nocopk=ANY(%s::bigint[])',(queues,))
        db.execute('DELETE FROM mp_shipping_cost_events WHERE box_id=%s',(box,))
        db.execute('DELETE FROM mp_shipping_audit WHERE box_id=%s',(box,))
        db.execute('DELETE FROM mp_shipping_boxes WHERE id=%s',(box,))
        db.execute('DELETE FROM mp_commerce_orders WHERE site_key=%s',(site,))
