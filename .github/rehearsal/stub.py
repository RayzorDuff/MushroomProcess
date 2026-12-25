"""Synthetic WooCommerce list and admission answers. Statuses only: every cash fact comes from the database."""
import json
from http.server import BaseHTTPRequestHandler, HTTPServer
def order(n, name, method, title):
    return dict(order_id=str(n), order_number=str(n), customer_name=name, order_date='2026-12-25T12:00:00', status='processing',
                assignment_status='Unassigned', total='20.00', currency='USD', confirmed=True, delivery_method=method, payment_method_title=title,
                review_required=False, review_reasons=[], assigned_units=[], shipping_address={},
                lines=[dict(line_id='1', name='Cash item', sku='SKU-320', quantity=1, assigned=0, remaining=1)])
ORDERS = [order(320001, 'Synthetic Pickup', 'pickup', 'Cash on delivery'), order(320002, 'Synthetic Prepaid Cash', 'shipping', 'Cash on delivery'),
          order(320003, 'Synthetic Card', 'pickup', 'Card')]
class Handler(BaseHTTPRequestHandler):
    def answer(self):
        self.rfile.read(int(self.headers.get('Content-Length') or 0))
        if self.path.endswith('/fulfillment/woo/list'): code, body = 200, dict(orders=ORDERS, truncated=False)
        elif self.command == 'GET' and self.path.startswith('/operator/admission/'):
            code, body = 200, dict(found=True, admission_stage='admitted', operational_state='ready_for_fulfillment', fulfillment_prerequisites_verified=True)
        else: code, body = 404, dict(error='not_found')
        data = json.dumps(body).encode(); self.send_response(code); self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(data))); self.end_headers(); self.wfile.write(data)
    do_GET = do_POST = answer
HTTPServer(('0.0.0.0', 8080), Handler).serve_forever()
