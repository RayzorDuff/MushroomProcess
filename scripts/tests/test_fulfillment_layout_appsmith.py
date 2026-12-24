"""The fulfillment pages: nothing overlaps, hidden controls leave no gaps, and routine work needs no identifiers (#144)."""
import json
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
import appsmith_graph

APP = json.loads((Path(__file__).resolve().parents[2] / 'appsmith/MushroomProcess.json').read_text())
PAGES = {'Fulfillment': 'spcWooBand', 'Shipment Preparation': 'spcShipBand', 'Carrier Pickup': 'spcShipBand',
         'Delivery and Completion': 'spcShipBand'}


class FulfillmentLayoutTests(unittest.TestCase):
    def pages(self):
        for page in APP['pageList']:
            for state in ('unpublishedPage', 'publishedPage'):
                if page[state]['name'] in PAGES:
                    yield page[state]['name'], page[state]['layouts'][0]['dsl']

    def test_widgets_do_not_overlap(self):
        for name, dsl in self.pages():
            for i, a in enumerate(dsl['children']):
                self.assertLessEqual(a['bottomRow'] * 10, dsl['bottomRow'], (name, a['widgetName']))
                for b in dsl['children'][i + 1:]:
                    apart = (a['bottomRow'] <= b['topRow'] or b['bottomRow'] <= a['topRow']
                             or a['rightColumn'] <= b['leftColumn'] or b['rightColumn'] <= a['leftColumn'])
                    self.assertTrue(apart, (name, a['widgetName'], b['widgetName']))

    def test_widget_names_and_ids_are_unique(self):
        for name, dsl in self.pages():
            for key in ('widgetName', 'widgetId'):
                values = [w[key] for w in dsl['children']]
                self.assertEqual(len(values), len(set(values)), (name, key))

    def test_rows_with_hidden_controls_close_up(self):
        for name, dsl in self.pages():
            self.assertTrue(any(w['widgetName'].startswith(PAGES[name]) for w in dsl['children']), name)

    def test_bindings_have_no_cycle(self):
        for collection in APP['actionCollectionList']:
            body = collection['unpublishedCollection']
            if body.get('pageId') in PAGES:
                for state in ('unpublishedPage', 'publishedPage'):
                    graph = appsmith_graph.build_graph(APP, body['pageId'], body['name'], state)[0]
                    self.assertIsNone(appsmith_graph.find_cycle(graph), (body['pageId'], body['name']))

    def test_product_fulfillment_is_in_working_order(self):
        order = ['tblWooOrders', 'txtWooProgress', 'txtWooCustomerUpdates', 'tblWooLines', 'inpWooScan', 'txtWooScanResult',
                 'tblWooCandidates', 'btnWooPick', 'tblWooAssigned', 'btnWooLabel']
        for name, dsl in self.pages():
            if name != 'Fulfillment':
                continue
            w = {x['widgetName']: x for x in dsl['children']}
            tops = [w[n]['topRow'] for n in order]
            self.assertEqual(tops, sorted(tops))
            self.assertIs(w['tblWooLines']['primaryColumns']['line_id']['isVisible'], False)
            self.assertIn('chkWooDetails.isChecked', w['txtWooAdmissionDetail']['isVisible'])


if __name__ == '__main__':
    unittest.main()
