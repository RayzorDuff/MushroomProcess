import json
from pathlib import Path
import subprocess
import sys
import unittest
ROOT=Path(__file__).resolve().parents[2]
sys.path.insert(0,str(ROOT/'scripts'))
from render_shipping_appsmith import render, PAGES, SHIPPING_DATASOURCE, walk


class AppsmithShipping(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.original=json.loads((ROOT/'appsmith/MushroomProcess.json').read_text())
        if set(PAGES).issubset({p['unpublishedPage']['name'] for p in cls.original['pageList']}):
            raise unittest.SkipTest('Legacy pre-shipping generation tests; native export contracts run below')
        cls.app=render(cls.original)

    def test_preserves_all_unrelated_source(self):
        self.assertEqual(self.original['datasourceList'],self.app['datasourceList'][:-1])
        datasource = self.app['datasourceList'][-1]
        self.assertEqual(datasource['name'], SHIPPING_DATASOURCE)
        self.assertNotIn('datasourceConfiguration', datasource)
        for before,after in zip(self.original['pageList'],self.app['pageList']):
            if before['unpublishedPage']['name']!='Fulfillment':self.assertEqual(before,after)
        for old in self.original['actionList']:
            if old['id']!='Fulfillment_WooFulfillment.openOrder':
                self.assertIn(old,self.app['actionList'])

    def test_four_operational_stages_and_queries(self):
        self.assertTrue(set(PAGES).issubset({p['unpublishedPage']['name'] for p in self.app['pageList']}))
        for key in ['pages','publishedPages']:
            self.assertEqual(self.app['exportedApplication'][key][:-3],self.original['exportedApplication'][key])
            self.assertEqual([p['id'] for p in self.app['exportedApplication'][key][-3:]],PAGES)
        for name in PAGES:
            for query in ['qShippingList','qShippingAction']:
                a=next(a for a in self.app['actionList'] if a['id']==name+'_'+query)
                self.assertTrue(a['unpublishedAction']['actionConfiguration']['pluginSpecifiedTemplates'][0]['value'])
            page=next(p for p in self.app['pageList'] if p['unpublishedPage']['name']==name)
            self.assertEqual(page['publishedPage']['layouts'][0]['dsl']['children'],page['unpublishedPage']['layouts'][0]['dsl']['children'])

    def test_native_page_layout_and_git_identities(self):
        for key in ('pageList', 'actionList', 'actionCollectionList', 'datasourceList'):
            new = self.app[key][len(self.original[key]):]
            ids = [entry['gitSyncId'] for entry in new]
            self.assertEqual(len(ids), len(set(ids)))
            for identity in ids:
                self.assertRegex(identity, r'^[0-9a-f]{24}_[0-9a-f-]{36}$')
        all_new_ids = [
            entry['gitSyncId'] for key in ('pageList', 'actionList', 'actionCollectionList', 'datasourceList')
            for entry in self.app[key][len(self.original[key]):]
        ]
        self.assertEqual(len(all_new_ids), len(set(all_new_ids)))
        for page in self.app['pageList'][-3:]:
            for state in ('publishedPage', 'unpublishedPage'):
                layout, = page[state]['layouts']
                self.assertEqual(layout['id'], page[state]['name'])
                self.assertIs(layout['validOnPageLoadActions'], True)
                root = layout['dsl']
                self.assertEqual(root['widgetId'], '0')
                for widget in list(walk(root))[1:]:
                    self.assertEqual(widget['parentId'], root['widgetId'])
                    self.assertEqual(widget['key'], widget['widgetId'])

    def test_shipping_queries_and_js_relationships_in_both_states(self):
        collections = {c['id']: c for c in self.app['actionCollectionList']}
        for action in self.app['actionList'][len(self.original['actionList']):]:
            self.assertEqual(action['publishedAction'], action['unpublishedAction'])
            definition = action['unpublishedAction']
            config = definition['actionConfiguration']
            if action['pluginType'] == 'DB':
                self.assertEqual(definition['datasource']['id'], SHIPPING_DATASOURCE)
                self.assertEqual(definition['datasource']['name'], SHIPPING_DATASOURCE)
                self.assertEqual(definition['dynamicBindingPathList'], [{'key': 'body'}])
                self.assertTrue(config['pluginSpecifiedTemplates'][0]['value'])
                self.assertEqual(config['selfReferencingDataPaths'], [])
                self.assertEqual(len(definition['jsonPathKeys']), config['body'].count('{{'))
            else:
                collection = collections[definition['collectionId']]
                self.assertEqual(collection['publishedCollection'], collection['unpublishedCollection'])
                native = collection['unpublishedCollection']
                self.assertEqual(native['pageId'], definition['pageId'])
                self.assertEqual(definition['fullyQualifiedName'], f"ShippingOps.{definition['name']}")
                self.assertIn(definition['name'] + '(', native['body'])
                self.assertEqual(definition['jsonPathKeys'], [config['body']])
                if definition['name'] == 'action':
                    self.assertEqual(config['jsArguments'], [{'name': 'action'}, {'name': 'extra'}])

    def test_shipping_tables_bind_only_current_columns_and_theme(self):
        for page in self.app['pageList'][-3:]:
            table = next(widget for widget in page['unpublishedPage']['layouts'][0]['dsl']['children']
                         if widget['widgetName'] == 'tblShippingBoxes')
            bindings = {path['key'] for path in table['dynamicBindingPathList']}
            self.assertIn('tableData', bindings)
            self.assertIn('accentColor', bindings)
            self.assertEqual(
                {key for key in bindings if key.startswith('primaryColumns.')},
                {f'primaryColumns.{column}.computedValue' for column in table['columnOrder']},
            )
            self.assertNotIn('tblWoo', json.dumps(table))

    def test_next_stage_does_not_open_wordpress(self):
        action=next(a for a in self.app['actionList'] if a['id']=='Fulfillment_WooFulfillment.openOrder')
        body=action['unpublishedAction']['actionConfiguration']['body']
        self.assertNotIn('apiWooOpenOrder',body)
        for page in PAGES:self.assertIn(page,body)

    def test_no_carrier_secrets_in_client(self):
        text=(ROOT/'appsmith/shipping_ops.js').read_text()
        for field in ['client_secret','paymentAuthorizationToken','X-Payment-Authorization-Token']:
            self.assertNotIn(field,text)
        self.assertIn('chkShipApproval.isChecked',text)

    def test_no_duplicate_widget_ids(self):
        for page in self.app['pageList'][-3:]:
            widgets=page['unpublishedPage']['layouts'][0]['dsl']['children']
            self.assertEqual(len(widgets),len({w['widgetId'] for w in widgets}))
            self.assertEqual(len(widgets),len({w['widgetName'] for w in widgets}))

    def test_stage_navigation_executes_actual_collection(self):
        source=next(c for c in self.app['actionCollectionList'] if c['id']=='Fulfillment_WooFulfillment')['unpublishedCollection']['body']
        script=r"""
const assert=require('assert');const obj=Function('return ('+process.argv[1].replace('export default','').replace(/;\s*$/,'')+')')();
global.appsmith={store:{}};global.storeValue=async(k,v)=>appsmith.store[k]=v;global.showAlert=()=>{};
let boxes=[],page;global.qFulfillmentStage={run:async()=>[{result:{boxes}}]};global.navigateTo=async p=>page=p;
obj.order=()=>({order_id:'660',site_key:'synthetic-shipping',assigned_units:[{}],delivery_method:'shipping'});
(async()=>{await obj.openOrder();assert.equal(page,'Shipment Preparation');
boxes=[{postage:'purchased',method:'shipping',print_state:'confirmed'}];await obj.openOrder();assert.equal(page,'Carrier Pickup');
boxes=[{handover_at:'synthetic'}];await obj.openOrder();assert.equal(page,'Delivery and Completion');
boxes=[{postage:'purchased',method:'shipping',print_state:'unqueued'}];await obj.openOrder();assert.equal(page,'Shipment Preparation');
boxes=[{method:'pickup',preparation:'ready'}];await obj.openOrder();assert.equal(page,'Delivery and Completion');
assert.equal(appsmith.store.shipping_context.site_key,'synthetic-shipping');})();
"""
        subprocess.run(['node','-e',script,source],check=True)

class NativeShippingExport(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app=json.loads((ROOT/'appsmith/MushroomProcess.json').read_text())
        if not set(PAGES).issubset({p['unpublishedPage']['name'] for p in cls.app['pageList']}):
            raise unittest.SkipTest('Native shipping export not yet committed')

    def test_renderer_preserves_native_export(self):
        self.assertEqual(render(self.app), self.app)
        incomplete=json.loads(json.dumps(self.app))
        incomplete['pageList']=[p for p in incomplete['pageList'] if p['unpublishedPage']['name']!=PAGES[0]]
        with self.assertRaises(ValueError): render(incomplete)

    def test_shipping_page_navigation_and_widgets(self):
        for name in PAGES:
            page=next(p for p in self.app['pageList'] if p['unpublishedPage']['name']==name)
            for state in ('publishedPage','unpublishedPage'):
                self.assertEqual(page[state]['name'],name)
                layout,=page[state]['layouts']
                self.assertIs(layout['validOnPageLoadActions'],True)
                widgets=list(walk(layout['dsl']))[1:]
                ids=[w['widgetId'] for w in widgets]
                names=[w['widgetName'] for w in widgets]
                self.assertEqual(len(ids),len(set(ids)))
                self.assertEqual(len(names),len(set(names)))
                by_name={w['widgetName']:w for w in widgets}
                for i,target in enumerate(['Fulfillment']+PAGES):
                    self.assertEqual(by_name[f'btnStage{i}']['onClick'],
                                     '{{ ShippingOps.stage('+json.dumps(target)+') }}')
                for name2 in ('tblShippingBoxes','navMainNavigation','btnShipQueue'):
                    self.assertIn(name2,by_name)
                if name==PAGES[0]:
                    for name2 in ('tblShippingUnits','chkShipApproval','btnShipApprove','btnShipPrint','btnShipLocalLabel','btnShipTestLabel'):
                        self.assertIn(name2,by_name)
        for key in ('pages','publishedPages'):
            ids=[p['id'] for p in self.app['exportedApplication'][key]]
            for name in PAGES: self.assertEqual(ids.count(name),1)

    def test_grouped_pickup_preserves_manual_handover_and_uses_prepared_query(self):
        page = next(p for p in self.app['pageList'] if p['unpublishedPage']['name'] == 'Carrier Pickup')
        query = next(a for a in self.app['actionList'] if a['id'] == 'Carrier Pickup_qCarrierPickup')
        collection = next(c for c in self.app['actionCollectionList'] if c['id'] == 'Carrier Pickup_CarrierPickup')
        source = (ROOT / 'appsmith/carrier_pickup.js').read_text()
        for side in ('published', 'unpublished'):
            definition = query[side + 'Action']
            self.assertEqual(definition['datasource']['name'], SHIPPING_DATASOURCE)
            self.assertTrue(definition['actionConfiguration']['pluginSpecifiedTemplates'][0]['value'])
            self.assertIn('public.mp_pickup_operator', definition['actionConfiguration']['body'])
            self.assertEqual(collection[side + 'Collection']['body'], source)
            widgets = {w['widgetName']: w for w in walk(page[side + 'Page']['layouts'][0]['dsl'])}
            self.assertTrue(widgets['tblPickupBoxes']['multiRowSelection'])
            self.assertEqual(widgets['selPickupDate']['type'], 'SELECT_WIDGET')
            self.assertEqual(widgets['inpManualPickupDate']['type'], 'DATE_PICKER_WIDGET2')
            self.assertEqual(widgets['inpManualPickupDate']['dateFormat'], 'YYYY-MM-DD')
            self.assertIn('Actual carrier handover evidence (text)', widgets['inpShipNote']['label'])
            self.assertIn('["tem", "production"].includes(ShippingOps.readiness().environment)', widgets['btnPickupSchedule']['isVisible'])
            self.assertIn('CarrierPickup.run("schedule")', widgets['btnPickupSchedule']['onClick'])
            self.assertIn('ShippingOps.run("handover"', widgets['btnShipHandover']['onClick'])
            self.assertIn('ShippingOps.run("manual_pickup"', widgets['btnShipNote']['onClick'])
            self.assertIn('https://tools.usps.com/schedule-pickup-steps.htm', widgets['btnManualPickupLink']['onClick'])

    def test_attempts_match_jdbc_bindings_on_load_and_refresh(self):
        import re
        query = next(a for a in self.app['actionList'] if a['id'] == 'Print Queue_qShippingAttempts')
        page = next(p for p in self.app['pageList'] if p['unpublishedPage']['name'] == 'Print Queue')
        for side in ('published', 'unpublished'):
            action = query[side + 'Action']
            configuration = action['actionConfiguration']
            body = configuration['body']
            self.assertTrue(configuration['pluginSpecifiedTemplates'][0]['value'])
            self.assertEqual(re.findall(r'\{\{(.*?)\}\}', body), action['jsonPathKeys'])
            self.assertEqual(len(action['jsonPathKeys']), 2)
            self.assertNotIn('?', re.sub(r'\{\{.*?\}\}', '', body))
            layout = page[side + 'Page']['layouts'][0]
            load, = [entry for group in layout['layoutOnLoadActions'] for entry in group
                     if entry['name'] == 'ShippingPrintQueue.openCurrentBox']
            self.assertEqual(load['pluginType'], 'JS')
            self.assertIn('appsmith.URL.queryParams?.box_id', body)
            self.assertEqual(action['runBehaviour'], 'MANUAL')
            widgets = {widget['widgetName']: widget for widget in walk(layout['dsl'])}
            canvas = widgets['modalShippingAttempts']['children'][0]
            self.assertEqual(widgets['tblShippingAttempts']['parentId'], canvas['widgetId'])
            self.assertIn('defaultAttemptIndex', widgets['tblShippingAttempts']['defaultSelectedRowIndex'])

    def test_operations_renderer_repeats_without_drift(self):
        from render_shipment_operations import render_operations
        self.assertEqual(render_operations(self.app), self.app)

    def test_correction_fields_keep_the_entry_while_the_operator_confirms(self):
        # A bound default is applied again on every re-evaluation and would discard the typed values.
        pages={p['unpublishedPage']['name']:p for p in self.app['pageList']}
        for page in ('Shipment Preparation','Delivery and Completion'):
            for state in ('unpublishedPage','publishedPage'):
                widgets={w['widgetName']:w for w in walk(pages[page][state]['layouts'][0]['dsl'])}
                for name,key in (('selManualCarrier','defaultOptionValue'),('inpManualTracking','defaultText'),('inpShipNote','defaultText')):
                    self.assertEqual(widgets[name][key],'',(page,name))
                    self.assertNotIn({'key':key},widgets[name]['dynamicBindingPathList'])

    def test_restricted_queries_and_collection_source(self):
        actions={a['id']:a for a in self.app['actionList']}
        collections={c['id']:c for c in self.app['actionCollectionList']}
        self.assertEqual(sum(d['name']==SHIPPING_DATASOURCE for d in self.app['datasourceList']),1)
        pairs=[('Fulfillment','qFulfillmentStage','list')]+[
            (p,q,fn) for p in PAGES for q,fn in [('qShippingList','list'),('qShippingAction','action')]]+[
            (p,'qShippingCorrect','correct_manual') for p in PAGES if p!='Carrier Pickup']+[
            ('Shipment Preparation','qShippingCarton','carton')]
        for page,query,fn in pairs:
            a=actions[f'{page}_{query}']
            self.assertEqual(a['pluginType'],'DB')
            for side in ('publishedAction','unpublishedAction'):
                d=a[side]
                self.assertEqual(d['pageId'],page)
                self.assertEqual(d['datasource']['name'],SHIPPING_DATASOURCE)
                self.assertTrue(d['actionConfiguration']['pluginSpecifiedTemplates'][0]['value'])
                self.assertIn(f'public.mp_shipping_{fn}(',d['actionConfiguration']['body'])
                if fn in ('action','correct_manual','carton') or query=='qFulfillmentStage':
                    self.assertEqual(d['runBehaviour'],'MANUAL')
        completion=actions['Delivery and Completion_qOrderCompletion']['unpublishedAction']
        self.assertEqual((completion['datasource']['name'],completion['runBehaviour']),(SHIPPING_DATASOURCE,'MANUAL'))
        self.assertIn('public.mp_commerce_completion_status(',completion['actionConfiguration']['body'])
        stage_sources = {
            'Shipment Preparation': 'shipping_ops.js',
            'Carrier Pickup': 'shipping_carrier_ops.js',
            'Delivery and Completion': 'shipping_delivery_ops.js',
        }
        for page in PAGES:
            c=collections[page+'_ShippingOps']
            for side in ('publishedCollection','unpublishedCollection'):
                self.assertEqual(c[side]['body'],(ROOT/'appsmith'/stage_sources[page]).read_text())
                self.assertEqual(c[side]['pageId'],page)
        for side in ('publishedCollection','unpublishedCollection'):
            self.assertEqual(collections['Shipment Preparation_Cartons'][side]['body'],
                             (ROOT/'appsmith/shipping_cartons.js').read_text())
            self.assertEqual(collections['Fulfillment_WooFulfillment'][side]['body'],
                             (ROOT/'appsmith/woo_fulfillment_ui.js').read_text())
            self.assertEqual(collections['Print Queue_ShippingPrintQueue'][side]['body'],
                             (ROOT/'appsmith/shipping_print_queue.js').read_text())
        for side in ('publishedAction','unpublishedAction'):
            body=actions['Fulfillment_WooFulfillment.openOrder'][side]['actionConfiguration']['body']
            self.assertNotIn('apiWooOpenOrder',body)
            for page in PAGES: self.assertIn(page,body)

    def test_no_reactive_dependency_misuse_and_ui_layout_alignment(self):
        import re
        checked_collections = {
            ('Shipment Preparation', 'ShippingOps'),
            ('Shipment Preparation', 'Cartons'),
            ('Carrier Pickup', 'ShippingOps'),
            ('Carrier Pickup', 'CarrierPickup'),
            ('Delivery and Completion', 'ShippingOps'),
            ('Print Queue', 'ShippingPrintQueue'),
            ('Fulfillment', 'WooFulfillment'),
        }
        queries_by_page = {}
        for action in self.app['actionList']:
            pa = action['publishedAction']
            if not pa.get('collectionId'):
                queries_by_page.setdefault(pa.get('pageId'), {})[pa.get('name')] = pa.get('runBehaviour')
        for page in PAGES:
            self.assertEqual(queries_by_page[page]['qShippingList'], 'MANUAL')
        self.assertEqual(queries_by_page['Print Queue']['qShippingAttempts'], 'MANUAL')
        for collection in self.app['actionCollectionList']:
            pc = collection['publishedCollection']
            key = (pc.get('pageId'), pc.get('name'))
            if key not in checked_collections:
                continue
            body = pc.get('body', '')
            for qname in queries_by_page.get(key[0], {}):
                has_run = bool(re.search(rf'\b{re.escape(qname)}\.run\b', body))
                has_data = bool(re.search(rf'\b{re.escape(qname)}\.data\b', body))
                has_loading = bool(re.search(rf'\b{re.escape(qname)}\.isLoading\b', body))
                self.assertFalse(has_run and (has_data or has_loading),
                                 f'Reactive dependency misuse on {key} for {qname}')
        # Verify Print Queue modal alignment & compact column widths
        pq = next(p for p in self.app['pageList'] if p['publishedPage']['name'] == 'Print Queue')['publishedPage']
        pq_widgets = {w['widgetName']: w for w in walk(pq['layouts'][0]['dsl'])}
        self.assertEqual(pq_widgets['chkShippingInspected']['dynamicHeight'], 'FIXED')
        self.assertEqual(pq_widgets['inpShippingReason']['dynamicHeight'], 'FIXED')
        self.assertEqual(pq_widgets['txtShippingAttemptsStatus']['dynamicHeight'], 'FIXED')
        action_rows = {(pq_widgets[n]['topRow'], pq_widgets[n]['bottomRow'])
                       for n in ('btnShippingReload', 'btnShippingReprint', 'btnShippingRecover', 'btnShippingConfirm')}
        self.assertEqual(len(action_rows), 1)
        nav_rows = {(pq_widgets[n]['topRow'], pq_widgets[n]['bottomRow'])
                    for n in ('btnShippingPreparation', 'btnShippingCarrierPickup')}
        self.assertEqual(len(nav_rows), 1)
        self.assertTrue(pq_widgets['tblShippingAttempts']['columnWidthMap'])
        self.assertLess(pq_widgets['tblShippingAttempts']['columnOrder'].index('confirmed'),
                        pq_widgets['tblShippingAttempts']['columnOrder'].index('claimed_by'))
        # Verify Fulfillment local time and distinct billing/recipient labels
        ful = next(p for p in self.app['pageList'] if p['publishedPage']['name'] == 'Fulfillment')['publishedPage']
        orders_tbl = next(w for w in walk(ful['layouts'][0]['dsl']) if w['widgetName'] == 'tblWooOrders')
        self.assertEqual(orders_tbl['primaryColumns']['customer_name']['label'], 'Billing customer')
        self.assertEqual(orders_tbl['primaryColumns']['recipient_name']['label'], 'Shipping recipient')
        self.assertIn('order_date_display', orders_tbl['primaryColumns']['order_date']['computedValue'])

    def test_shipping_workflow_is_inactive_and_private(self):
        workflow=json.loads((ROOT/'n8n/workflows/MushroomProcess - Shipping Print - PGSQL.json').read_text())
        self.assertIs(workflow['active'],False)
        self.assertFalse(workflow.get('pinData'))
        for key in ('saveDataSuccessExecution','saveDataErrorExecution'):
            self.assertEqual(workflow['settings'][key],'none')
        self.assertIs(workflow['settings']['saveManualExecutions'],False)
        nodes={n['name']:n for n in workflow['nodes']}
        self.assertEqual(nodes['Shipping print']['parameters']['authentication'],'headerAuth')
        self.assertTrue(nodes['Atomic print claim or receipt'].get('credentials'))

if __name__=='__main__':unittest.main()
