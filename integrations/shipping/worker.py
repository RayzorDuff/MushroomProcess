"""One durable carrier job per invocation; run on a private host with DB access.

No HTTP listener or new printing service. Production requires explicit local and database authorization.
"""
import argparse
from pathlib import Path
from carriers import USPS
from pickup import Pickup, run_pickup
from tracking import run_tracking_poll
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
    parser.add_argument('--track', action='store_true',
                        help='Poll USPS tracking for eligible shipments without requiring postage purchase authority')
    parser.add_argument('--tracking-limit', type=int, default=25,
                        help='Maximum shipments to poll per tracking invocation (1..35)')
    parser.add_argument('--tracking-site-key', help='Optional site_key filter for tracking polling')
    parser.add_argument('--tracking-orders',
                        help='Comma-separated external_order_ids for explicitly scoped tracking reconciliation')
    parser.add_argument('--historical-reconciliation', action='store_true',
                        help='Explicitly reconcile historical shipments without overwriting existing manual evidence')
    parser.add_argument('--suppress-woo-sync', action='store_true',
                        help='Do not enqueue Woo dispatch rows during explicit historical custody reconciliation')
    parser.add_argument('--reconcile-id',help='Retrieve an uncertain original purchase; never repurchase')
    args = parser.parse_args()
    modes = sum(bool(flag) for flag in (args.pickup, args.check_pickup_eligibility, args.track, args.reconcile_id))
    if modes > 1:
        parser.error('Choose only one of --pickup, --check-pickup-eligibility, --track, or --reconcile-id')
    if (args.tracking_orders or args.historical_reconciliation or args.suppress_woo_sync) and not args.track:
        parser.error('--tracking-orders, --historical-reconciliation, and --suppress-woo-sync require --track')
    if args.historical_reconciliation and not args.tracking_orders:
        parser.error('--historical-reconciliation requires explicit --tracking-orders scope')
    if args.check_pickup_eligibility:
        import json
        from urllib.error import HTTPError
        config = config_from_file(
            args.env_file,
            worker=False,
            allow_systemd_credential=True,
            require_enabled=False,
            environment=args.environment,
            pickup=False,
            pickup_probe=True,
            require_payment_account=False,
        )
        try:
            with RuntimeState(config) as state:
                carrier = USPS(config, state=state)
                pickup_client = Pickup(carrier, read_only=True)
                eligible = pickup_client.eligible_address()
                print(json.dumps({'ok': True, 'environment': args.environment, 'eligible': bool(eligible)}))
            raise SystemExit(0)
        except HTTPError as exc:
            print(json.dumps({
                'ok': False,
                'environment': args.environment,
                'eligible': False,
                'status': exc.code,
                'error': 'USPS pickup eligibility HTTP ' + str(exc.code),
            }))
            raise SystemExit(1)
        except Exception as exc:
            print(json.dumps({
                'ok': False,
                'environment': args.environment,
                'eligible': False,
                'error': type(exc).__name__,
            }))
            raise SystemExit(1)
    if args.track:
        import json
        config = config_from_file(
            args.env_file,
            worker=False,
            allow_systemd_credential=True,
            require_enabled=False,
            environment=args.environment,
            pickup=False,
            require_payment_account=False,
        )
        if not config.get('tracking_enabled') and not args.historical_reconciliation:
            raise ValueError('USPS tracking disabled; set MP_SHIPPING_USPS_TRACKING_ENABLED=true')
        if not config['database_url']:
            parser.error('Private MP_SHIPPING_DATABASE_URL required')
        import psycopg
        from psycopg.types.json import Jsonb
        order_ids = [o.strip() for o in (args.tracking_orders or '').split(',') if o.strip()] or None
        with RuntimeState(config) as state, psycopg.connect(config['database_url'], autocommit=True) as db:
            def tracking_call(packet):
                return db.execute('SELECT public.mp_shipping_tracking_worker(%s)', (Jsonb(packet),)).fetchone()[0]
            carrier = USPS(config, state=state)
            summary = run_tracking_poll(
                tracking_call,
                carrier,
                environment=args.environment,
                limit=args.tracking_limit,
                site_key=args.tracking_site_key,
                order_ids=order_ids,
                historical_reconciliation=args.historical_reconciliation,
                suppress_woo_sync=args.suppress_woo_sync,
            )
            print(json.dumps({
                'ok': True,
                'environment': args.environment,
                'polled': summary['polled'],
                'updated': summary['updated'],
                'errors': summary['errors'],
            }))
        raise SystemExit(0)
    config = config_from_file(args.env_file, worker=True, environment=args.environment, pickup=args.pickup)
    pickup_settings = config.pop('pickup', None)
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
