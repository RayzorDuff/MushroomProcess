"""One durable carrier job per invocation; run on a private host with DB access.

No HTTP listener or new printing service. Production requires explicit local and database authorization.
"""
import argparse
from pathlib import Path
from carriers import USPS
from pickup import Pickup, run_pickup
from env_runtime import config_from_file, RuntimeState


def run_one(call, carrier):
    box = call({'action': 'next'})  # call MUST commit before returning.
    if not box:
        return False
    receipt = {'id': str(box['id']), 'purchase_id': str(box['purchase_id'])}
    if box.get('quote_claim_id'):
        receipt['quote_claim_id'] = box['quote_claim_id']
    try:
        if box['postage'] == 'approved':
            result = carrier.purchase(box)
            call(receipt | result | {'action': 'purchased'})
        elif box['postage'] == 'cancel_requested':
            result = carrier.cancel(box['purchase_id'])
            call(receipt | result | {'action': 'cancelled'})
        else:
            call(receipt | {'action': 'quote', 'version': box['version'], 'quote': carrier.quote(box)})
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
    parser.add_argument('--environment', required=True, choices=('tem','production'))
    parser.add_argument('--pickup', action='store_true', help='Process carrier pickup jobs for the selected environment')
    parser.add_argument('--check-pickup-eligibility', action='store_true',
                        help='Read-only probe of USPS Carrier Pickup v3 address eligibility without DB writes')
    parser.add_argument('--reconcile-id',help='Retrieve an uncertain original purchase; never repurchase')
    args = parser.parse_args()
    if (args.pickup or args.check_pickup_eligibility) and args.reconcile_id:
        parser.error("Pickup mode cannot be combined with label recovery")
    config = config_from_file(args.env_file, worker=not args.check_pickup_eligibility,
                              environment=args.environment, pickup=args.pickup or args.check_pickup_eligibility)
    pickup_settings = config.pop('pickup', None)
    if args.check_pickup_eligibility:
        import json
        with RuntimeState(config) as state:
            carrier = USPS(config, state=state)
            pickup_client = Pickup(carrier, pickup_settings)
            eligible = pickup_client.eligible_address()
            print(json.dumps({'ok': True, 'environment': args.environment, 'eligible': bool(eligible)}))
        raise SystemExit(0)
    import psycopg
    from psycopg.types.json import Jsonb
    if not config['database_url']:
        parser.error('Private MP_SHIPPING_DATABASE_URL required')
    with RuntimeState(config) as state, psycopg.connect(config['database_url'], autocommit=True) as db:
        def call(packet):
            return db.execute('SELECT public.mp_shipping_worker(%s)', (Jsonb(packet | {'environment': args.environment}),)).fetchone()[0]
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
            call({'action': 'heartbeat'})
            run_one(call,carrier)
