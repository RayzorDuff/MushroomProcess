"""Two employees record the same cash at the same moment: one receipt, one answer 'duplicate'. Synthetic database only."""
import json
import subprocess
import sys

SETUP = """
INSERT INTO public.mp_commerce_orders(provider, site_key, external_order_id, status, revision, snapshot, reservation_confirmed)
VALUES ('woocommerce', 'race.test', '114900', 'processing', 1, '{"payment_processor":"cash","total":"19.97","currency":"USD","refunds":[],"lines":[]}', true);
"""


def psql(*args, **kwargs):
    return subprocess.run(['psql', '-X', '-q', '-At', '-v', 'ON_ERROR_STOP=1', *args], check=True, text=True, capture_output=True, **kwargs).stdout


def main():
    psql('-c', SETUP)
    request = json.dumps(dict(site_key='race.test', external_order_id='114900', operator='op@example.invalid', cash_received=True,
                              expected_due='19.97', tendered='20.00', change_returned=True))
    call = f"BEGIN; SELECT public.mp_commerce_collect_cash($x${request}$x$)->>'status'; SELECT pg_sleep(1); COMMIT;"
    running = [subprocess.Popen(['psql', '-X', '-q', '-At', '-v', 'ON_ERROR_STOP=1'], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
               for _ in range(4)]
    for process in running:
        process.stdin.write(call)
        process.stdin.close()
    answers = sorted(process.stdout.read().split()[0] for process in running)
    if any(process.wait() for process in running) or answers != ['cash_received', 'duplicate', 'duplicate', 'duplicate']:
        sys.exit(f'Unexpected answers: {answers}')
    receipt = psql('-c', "SELECT count(*), min(amount), min(tendered), min(change_given) FROM public.mp_commerce_cash_receipts WHERE site_key = 'race.test'").strip()
    if receipt != '1|19.97|20.00|0.03':
        sys.exit(f'Unexpected receipt: {receipt}')
    psql('-c', "DELETE FROM public.mp_commerce_cash_events WHERE receipt_id IN (SELECT receipt_id FROM public.mp_commerce_cash_receipts WHERE site_key = 'race.test');"
               "DELETE FROM public.mp_commerce_cash_receipts WHERE site_key = 'race.test'; DELETE FROM public.mp_commerce_orders WHERE site_key = 'race.test';")
    print('concurrent cash collection verified')


if __name__ == '__main__':
    main()
