"""One durable carrier job per invocation; run on a private host with DB access.

No HTTP listener or new printing service. Schedule on isolated staging only.
"""
import argparse
import os
from pathlib import Path
from carriers import USPS
from pickup import Pickup, run_pickup
from env_runtime import config_from_file, RuntimeState


def run_one(call, carrier):
    box = call({'action': 'next'})  # call MUST commit before returning.
    if not box:
        return False
    receipt = {'id': str(box['id']), 'purchase_id': str(box['purchase_id'])}
    try:
        if box['postage'] == 'approved':
            result = carrier.purchase(box)
            call(receipt | result | {'action': 'purchased'})
        elif box['postage'] == 'cancel_requested':
            result = carrier.cancel(box['purchase_id'])
            call(receipt | result | {'action': 'cancelled'})
        else:
            quote = carrier.quote(box)
            if isinstance(carrier, USPS) and carrier.base == 'https://apis-tem.usps.com':
                quote['pickup_label_environment'] = 'tem'
            call(receipt | {'action': 'quote', 'version': box['version'], 'quote': quote})
    except Exception as error:
        # No raw request/response or tokens in logs. A DB failure can leave purchasing;
        # that state is equally non-retryable and must be reconciled explicitly.
        call(receipt | {'action': 'error', 'error': 'Carrier operation failed: ' + type(error).__name__ + '; inspect/reconcile before retry'})
        raise
    return True


def reconcile(call, carrier, box):
    """Reprint retrieval only. NEVER POST /label during uncertain recovery."""
    result = carrier.retrieve(box['purchase_id'])
    return call(result | {'action': 'purchased', 'id': str(box['id']), 'purchase_id': str(box['purchase_id'])})


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--env-file', type=Path, default=Path.home()/'RootedOps/.env')
    parser.add_argument('--enabled-tem', action='store_true')
    parser.add_argument('--pickup', action='store_true', help='Process only isolated TEM pickup jobs')
    parser.add_argument('--reconcile-id',help='Retrieve an uncertain original purchase; never repurchase')
    args = parser.parse_args()
    if not args.enabled_tem:
        parser.error('Explicit --enabled-tem required; no production adapter enabled')
    if args.pickup and args.reconcile_id:
        parser.error('Choose pickup processing or label recovery')
    import psycopg
    from psycopg.types.json import Jsonb
    config = config_from_file(args.env_file, worker=True, pickup=args.pickup)
    pickup_settings = config.pop('pickup', None)
    with RuntimeState(config) as state, psycopg.connect(os.environ['MP_SHIPPING_DATABASE_URL'], autocommit=True) as db:
        def call(packet):
            return db.execute('SELECT public.mp_shipping_worker(%s)', (Jsonb(packet),)).fetchone()[0]
        carrier=USPS(config, state=state)
        if args.pickup:
            def pickup_call(packet):
                return db.execute('SELECT public.mp_pickup_worker(%s)', (Jsonb(packet),)).fetchone()[0]
            run_pickup(pickup_call, Pickup(carrier, pickup_settings))
        elif args.reconcile_id:
            box=call({'action':'inspect','id':args.reconcile_id})
            if box['postage'] not in ('purchasing','uncertain'):
                raise ValueError('Only uncertain/purchasing receipts need carrier retrieval')
            reconcile(call,carrier,box)
        else:
            run_one(call,carrier)
