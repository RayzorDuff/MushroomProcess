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

if __name__=='__main__':unittest.main()
