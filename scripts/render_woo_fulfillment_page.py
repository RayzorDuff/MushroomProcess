"""Replace only the Fulfillment presentation; preserve private datasource bindings."""
import argparse, copy, json, subprocess
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]

def render(app):
    app=copy.deepcopy(app)
    page=next(p for p in app['pageList'] if p['unpublishedPage']['name']=='Fulfillment')
    base=next(p for p in app['pageList'] if p['unpublishedPage']['name']=='Inventory - Reconcile')
    source=(ROOT/'appsmith/woo_fulfillment_ui.js').read_text()
    methods=json.loads(subprocess.check_output(['node','-e',"const fs=require('fs');const o=Function('return ('+fs.readFileSync(process.argv[1],'utf8').replace('export default','').replace(/;\\s*$/,'')+')')();console.log(JSON.stringify(Object.fromEntries(Object.entries(o).map(([k,v])=>[k,v.toString().replace(/^(async )?[A-Za-z]+\\(/,(_,a)=>(a||'')+'function (')]))));",str(ROOT/'appsmith/woo_fulfillment_ui.js')],text=True))
    old=next(c for c in app['actionCollectionList'] if c['id']=='Fulfillment_FulfillmentUI')
    collection=copy.deepcopy(old);collection['id']='Fulfillment_WooFulfillment';collection['gitSyncId']='woo-fulfillment-page-065'
    for side in ['publishedCollection','unpublishedCollection']:
        collection[side].update(name='WooFulfillment',body=source,actions=[],variables=[])
    app['actionCollectionList']=[c for c in app['actionCollectionList'] if c['id']!=collection['id']]+[collection]
    app['actionList']=[a for a in app['actionList'] if not a['id'].startswith('Fulfillment_WooFulfillment.')]
    template=next(a for a in app['actionList'] if a['id']=='Fulfillment_FulfillmentUI.loadOrders')
    for name,body in methods.items():
        action=copy.deepcopy(template);action['id']='Fulfillment_WooFulfillment.'+name;action['gitSyncId']='woo-ui-'+name
        for side in ['publishedAction','unpublishedAction']:
            d=action[side];d.update(name=name,fullyQualifiedName='WooFulfillment.'+name,collectionId=collection['id'],jsonPathKeys=[body])
            d['actionConfiguration'].update(body=body,jsArguments=[{'name':arg.strip()} for arg in body.split('(',1)[1].split(')',1)[0].split(',') if arg.strip()])
        app['actionList'].append(action)
    api_template=next(a for a in app['actionList'] if a['id']=='Fulfillment_apiWooPick')
    for name,path,body in [
      ('apiWooInventorySearch','search','{{ JSON.stringify(this.params) }}'),
      ('apiWooAssign','assign','{{ JSON.stringify(this.params) }}')]:
        action=copy.deepcopy(api_template);action['id']='Fulfillment_'+name;action['gitSyncId']='woo-'+name
        for side in ['publishedAction','unpublishedAction']:
            d=action[side];d['name']=name;d['actionConfiguration'].update(body=body,path='/mushroomprocess/fulfillment/woo/'+path)
            d.update(jsonPathKeys=[' JSON.stringify(this.params) '],dynamicBindingPathList=[{'key':'body'}])
        app['actionList']=[a for a in app['actionList'] if a['id']!=action['id']]+[action]
    for action in app['actionList']:
        if action['id']=='Fulfillment_apiWooOpenOrder':
            for side in ['publishedAction','unpublishedAction']:
                action[side]['actionConfiguration']['body']='{{ JSON.stringify({external_order_id:WooFulfillment.order().order_id}) }}'
                action[side]['jsonPathKeys']=[' JSON.stringify({external_order_id:WooFulfillment.order().order_id}) ']
        if action.get('unpublishedAction',{}).get('pageId')=='Fulfillment':
            for side in ['publishedAction','unpublishedAction']:
                action[side]['userSetOnLoad']=False
                if action[side].get('runBehaviour')=='ON_PAGE_LOAD': action[side]['runBehaviour']='MANUAL'
    def columns(w,fields):
        proto=copy.deepcopy(next(iter(w['primaryColumns'].values())))
        w['primaryColumns']={};w['columnOrder']=[]
        for i,(key,label) in enumerate(fields):
            col=copy.deepcopy(proto);col.update(id=key,originalId=key,alias=key,label=label,index=i,computedValue='{{ typeof currentRow === "undefined" ? "" : (currentRow["'+key+'"] ?? "") }}',isVisible=True,isDerived=False)
            w['primaryColumns'][key]=col;w['columnOrder'].append(key)
        w['dynamicBindingPathList']=[{'key':'tableData'}]+[{'key':'primaryColumns.'+key+'.computedValue'} for key,_ in fields]
        w['defaultSelectedRowIndex']=-1
    for side in ['publishedPage','unpublishedPage']:
        layout=page[side]['layouts'][0];layout['layoutOnLoadActions']=[];layout['layoutOnLoadActionErrors']=[]
        dsl=layout['dsl'];dsl['children']=[w for w in dsl['children'] if not str(w.get('widgetId','')).startswith('woo-page-') and w['widgetName']!='scnWooInventory'];widgets=dsl['children'];by={w['widgetName']:w for w in widgets}
        for w in widgets:
            if w['widgetName'] not in ['navMainNavigation','txtTitle','txtFulfillmentHint']:
                w.update(isVisible=False,topRow=0,bottomRow=1,mobileTopRow=0,mobileBottomRow=1)
        def use(name,top,bottom,left=0,right=64,**updates):
            w=by[name];w.update(isVisible=True,topRow=top,bottomRow=bottom,leftColumn=left,rightColumn=right,mobileTopRow=top,mobileBottomRow=bottom,mobileLeftColumn=left,mobileRightColumn=right,**updates)
            for key,value in [('originalTopRow',top),('originalBottomRow',bottom)]:
                if key in w:w[key]=value
            return w
        def clone(original,name,top,bottom,left=0,right=64,**updates):
            w=copy.deepcopy(by[original]);w.update(widgetName=name,widgetId='woo-page-'+name,key='woo-page-'+name);widgets.append(w);by[name]=w
            return use(name,top,bottom,left,right,**updates)
        use('txtTitle',5,9,text='Fulfillment · Woo orders')
        use('txtFulfillmentHint',9,15,text='Select an order → select a purchased item → scan or search matching inventory. Assignment removes the unit from MP stock. Handle labels and delivery in WordPress.')
        use('btnWooRefresh',15,20,0,20,text='Load Woo orders',onClick='{{ WooFulfillment.loadOrders() }}',isDisabled='{{ !!appsmith.store.woo_busy }}')
        use('txtWooFulfillment',20,24,text='1. Select a Woo order')
        orders=use('tblWooOrders',24,55,tableData='{{ WooFulfillment.orders() }}',onRowSelected='{{ WooFulfillment.selectOrder(tblWooOrders.selectedRow) }}',isDisabled='{{ !!appsmith.store.woo_busy }}')
        columns(orders,[('order_number','Order'),('customer_name','Customer'),('order_date','Order date'),('status','Woo status'),('assignment_status','MP assignment'),('total','Total'),('currency','Currency')])
        orders['defaultSelectedRowIndex']='{{ WooFulfillment.orders().findIndex(r => String(r.order_id) === String(WooFulfillment.order().order_id)) }}'
        orders['dynamicBindingPathList'].append({'key':'defaultSelectedRowIndex'})
        clone('txtWooFulfillment','txtWooProgress',55,61,text='{{ WooFulfillment.progress() }}')
        clone('txtWooFulfillment','txtWooItemsTitle',61,65,text='2. Select a purchased item')
        lines=clone('tblFulfillmentOrderItems','tblWooLines',65,85,tableData='{{ WooFulfillment.lines() }}',onRowSelected='{{ WooFulfillment.selectLine(tblWooLines.selectedRow) }}',isDisabled='{{ !!appsmith.store.woo_busy }}')
        columns(lines,[('name','Purchased item'),('quantity','Ordered'),('assigned','Assigned'),('remaining','Remaining'),('erp_item_code','SKU')])
        lines['defaultSelectedRowIndex']='{{ WooFulfillment.lines().findIndex(r => String(r.line_id) === String(appsmith.store.woo_line_id)) }}'
        lines['dynamicBindingPathList'].append({'key':'defaultSelectedRowIndex'})
        clone('txtWooFulfillment','txtWooAssignTitle',85,89,text='3. Assign matching physical inventory')
        use('selWooMethod',89,96,0,25,label='Delivery method',defaultOptionValue='{{ WooFulfillment.order().delivery_method || "shipping" }}',isDisabled='{{ !!appsmith.store.woo_busy }}')
        use('inpWooScan',96,103,0,40,label='Search product number or name',isDisabled='{{ !WooFulfillment.canAssign() }}',onTextChanged='{{ WooFulfillment.search(inpWooScan.text) }}')
        clone('btnSearchProducts','btnWooSearch',98,103,42,64,text='Search matching stock',onClick='{{ WooFulfillment.search(inpWooScan.text) }}',isDisabled='{{ !WooFulfillment.canAssign() }}')
        scanner=copy.deepcopy(next(w for w in base[side]['layouts'][0]['dsl']['children'] if w['widgetName']=='scnReconInventory'))
        scanner.update(mobileTopRow=104,mobileBottomRow=109,mobileLeftColumn=0,mobileRightColumn=26,widgetName='scnWooInventory',widgetId='woo-scanner',key='woo-scanner',topRow=104,bottomRow=109,leftColumn=0,rightColumn=26,isVisible=True,label='Scan QR and assign',onCodeDetected='{{ WooFulfillment.scan(scnWooInventory.value) }}',isDisabled='{{ !WooFulfillment.canAssign() }}');widgets.append(scanner)
        candidates=clone('tblFulfillmentProducts','tblWooCandidates',110,135,tableData='{{ appsmith.store.woo_candidates || [] }}',onRowSelected='{{}}')
        columns(candidates,[('product_code','Product / Lot number'),('name','Item'),('species_strain','Strain'),('size','Size'),('storage_location','Location')])
        use('btnWooPick',135,140,0,30,text='Assign selected product',onClick='{{ WooFulfillment.assign() }}',isDisabled='{{ !WooFulfillment.canAssign() || !tblWooCandidates.selectedRow.product_code }}')
        clone('txtWooFulfillment','txtWooAssignedTitle',141,145,text='Assigned units · removed from available MP inventory')
        assigned=clone('tblFulfillmentLinkedProducts','tblWooAssigned',145,166,tableData='{{ WooFulfillment.assigned() }}',onRowSelected='{{}}')
        columns(assigned,[('code','Product / Lot number'),('name','Purchased item'),('line_id','Order line'),('assigned_at','Assigned at'),('delivery_state','Delivery')])
        clone('txtWooFulfillment','txtWooShipTitle',167,171,text='4. Handle shipping, delivery or pickup in WordPress')
        use('btnWooLabel',171,177,0,30,text='Open order in WordPress',onClick='{{ WooFulfillment.openOrder() }}',isDisabled='{{ !WooFulfillment.order().order_id }}')
        clone('txtWooFulfillment','txtWooShippingHint',177,184,text='Create a USPS label separately if needed, then record shipment details in Woo. Product assignment does not send a delivery notification or complete the Woo order. Substitutions and returns require separate review.')
        for w in widgets:
            for key,value in list(w.items()):
                if isinstance(value,str) and '{{' in value:
                    kind='dynamicTriggerPathList' if key.startswith('on') else 'dynamicBindingPathList'
                    entries=w.setdefault(kind,[])
                    if not any(e['key']==key for e in entries):entries.append({'key':key})
        # Hidden legacy widgets still evaluate bindings and can trigger editor errors.
        # Keep the new Woo page plus its navigation and visible controls only.
        dsl['children']=[w for w in widgets if w.get('isVisible') is not False]
        dsl['bottomRow']=186
    return app

if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__);parser.add_argument('--source',type=Path,default=ROOT/'appsmith/MushroomProcess.json');parser.add_argument('--output',type=Path,required=True);args=parser.parse_args()
    args.output.write_text(json.dumps(render(json.loads(args.source.read_text())),indent=2,ensure_ascii=False)+'\n')
