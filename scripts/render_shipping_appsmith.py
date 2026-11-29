"""Add shipping stages to the actual HEAD application export, preserving other pages.

Creates an importable private staging export; no Appsmith API/deployment calls.
"""
import argparse
import copy
import hashlib
import json
from pathlib import Path
import re
import subprocess

ROOT=Path(__file__).resolve().parents[1]
PAGES=['Shipment Preparation','Carrier Pickup','Delivery and Completion']


def render(original):
    app=copy.deepcopy(original)
    if any(p['unpublishedPage']['name'] in PAGES for p in app['pageList']):
        raise ValueError('Shipping stages already present; start with the original main export')
    fulfillment=next(p for p in app['pageList'] if p['unpublishedPage']['name']=='Fulfillment')
    templates={w['type']:w for w in fulfillment['unpublishedPage']['layouts'][0]['dsl']['children']}
    db=next(a for a in app['actionList'] if a['pluginType']=='DB' and a['unpublishedAction']['datasource']['name']=='mushroomprocess-postgres')
    collection=next(c for c in app['actionCollectionList'] if c['id']=='Fulfillment_WooFulfillment')
    js_action=next(a for a in app['actionList'] if a['id']=='Fulfillment_WooFulfillment.openOrder')
    source=(ROOT/'appsmith/shipping_ops.js').read_text()
    # Use Appsmith's actual JS collection/action representation, not a parallel UI.
    methods=json.loads(subprocess.check_output(['node','-e',r"""
const fs=require('fs');const o=Function('return ('+fs.readFileSync(process.argv[1],'utf8').replace('export default','').replace(/;\s*$/,'')+')')();
console.log(JSON.stringify(Object.fromEntries(Object.entries(o).map(([k,v])=>[k,v.toString().replace(/^(async )?[A-Za-z]+\(/,(_,a)=>(a||'')+'function (')]))));
""",str(ROOT/'appsmith/shipping_ops.js')],text=True))
    queries={
        'qShippingList': """SELECT public.mp_shipping_list(jsonb_build_object('site_key',{{ String(appsmith.store.shipping_context?.site_key || '') }}::text,
        'external_order_id',{{ String(appsmith.store.shipping_context?.order_id || '') }}::text)) AS result;""",
        'qShippingAction': """SELECT public.mp_shipping_action({{ this.params.payload }}::jsonb || jsonb_build_object(
        'operator',{{ String(appsmith.user.email || appsmith.user.name || '') }}::text)) AS result;"""}
    for index,page_name in enumerate(PAGES):
        slug=page_name.lower().replace(' ','-')
        page=copy.deepcopy(fulfillment)
        widgets=[]; row=0
        def widget(kind,name,**props):
            nonlocal row
            w=copy.deepcopy(templates[kind])
            uid=hashlib.sha256((page_name+name).encode()).hexdigest()[:14]
            h=props.pop('height',7)
            w.update(widgetName=name,widgetId=uid,key=uid,parentId='0',topRow=row,bottomRow=row+h,
                     mobileTopRow=row,mobileBottomRow=row+h,originalTopRow=row,originalBottomRow=row+h,
                     leftColumn=0,rightColumn=64,mobileLeftColumn=0,mobileRightColumn=64,
                     dynamicBindingPathList=[],dynamicTriggerPathList=[],dynamicPropertyPathList=[],**props)
            for k,v in w.items():
                if isinstance(v,str) and '{{' in v:
                    target='dynamicTriggerPathList' if k in ('onClick','onRowSelected','onSubmit','onChange') else 'dynamicBindingPathList'
                    w[target].append({'key':k})
            widgets.append(w);row+=h+1
            return w
        def button(name,label,action):
            return widget('BUTTON_WIDGET',name,text=label,onClick='{{ '+action+' }}',isDisabled=False)
        def text(name,label): return widget('TEXT_WIDGET',name,text=label,height=9)
        def inp(name,label,default=''):
            return widget('INPUT_WIDGET_V2',name,label=label,labelText=label,defaultText=default,isDisabled=False,onTextChanged='',onSubmit='',isRequired=False,placeholderText='')
        def table(name,binding,columns,multi=False):
            w=widget('TABLE_WIDGET_V2',name,tableData=binding,height=24,onRowSelected='',defaultSelectedRowIndex=-1,
                     multiRowSelection=multi,defaultSelectedRowIndices=[],serverSidePaginationEnabled=False)
            base=next(iter(w['primaryColumns'].values()))
            w['primaryColumns']={}
            for i,col in enumerate(columns):
                c=copy.deepcopy(base);c.update(id=col,originalId=col,alias=col,label=col,index=i,columnType='text',
                    computedValue='{{ currentRow.'+col+' ?? "" }}')
                w['primaryColumns'][col]=c
                w['dynamicBindingPathList'].append({'key':'primaryColumns.'+col+'.computedValue'})
            w.update(columnOrder=columns,columnWidthMap={})
            return w
        text('txtShippingTitle',page_name)
        button('btnShippingRefresh','Refresh package states','ShippingOps.refresh()')
        navrow=row
        for n,target in enumerate(['Fulfillment']+PAGES):
            row=navrow
            w=button('btnStage'+str(n),'Product Fulfillment' if target=='Fulfillment' else target,'ShippingOps.stage('+json.dumps(target)+')')
            w.update(leftColumn=n*16,rightColumn=(n+1)*16,mobileLeftColumn=n*16,mobileRightColumn=(n+1)*16)
        box_table=table('tblShippingBoxes','{{ ShippingOps.boxes('+json.dumps(['preparation','carrier','delivery'][index])+') }}',['id','reference','external_order_id','method','preparation','postage','print_state','tracking','postage_amount','handover_at','delivered_at','last_error'])
        if index==0:
            box_table['onRowSelected']='{{ ShippingOps.selectBox() }}'
            box_table['dynamicTriggerPathList']=[{'key':'onRowSelected'}]
        text('txtShipQuote','{{ ShippingOps.quoteText() }}')
        button('btnShipFacility','Show facility queue for all orders','ShippingOps.facility()')
        if index==0:
            button('btnShipCreate','Create physical box','ShippingOps.create()')
            table('tblShippingUnits','{{ ShippingOps.assignments() }}',['reference','product_code','line_id','delivery_method','box_id'],True)
            button('btnShipUnits','Put selected assigned units in box','ShippingOps.units()')
            button('btnShipReopen','Reopen unpurchased box for corrections','ShippingOps.action("reopen")')
            fieldrow=row
            for fieldindex,(name,label,key) in enumerate([('First','Recipient first name','first_name'),('Last','Recipient last name','last_name'),('Street','Street address','address_1'),('Apt','Apartment / suite','address_2'),('City','City','city'),('State','State','state'),('Zip','ZIP code','postcode')]):
                row=fieldrow+(fieldindex//3)*9
                w=inp('inpShip'+name,label,'{{ ShippingOps.orderData().shipping_address?.'+key+' || "" }}')
                w.update(leftColumn=(fieldindex%3)*21,rightColumn=min(64,(fieldindex%3+1)*21))
            row=fieldrow+27
            fieldrow=row
            for fieldindex,(name,label,default) in enumerate([('Pounds','Measured pounds','0'),('Ounces','Additional ounces','0'),('Length','External length (in)',''),('Width','External width (in)',''),('Height','External height (in)',''),('Date','Mailing date (YYYY-MM-DD)','')]):
                row=fieldrow+(fieldindex//3)*9
                w=inp('inpShip'+name,label,default)
                w.update(leftColumn=(fieldindex%3)*21,rightColumn=min(64,(fieldindex%3+1)*21))
            row=fieldrow+18
            widget('SELECT_WIDGET','selShipService',labelText='USPS service',label='USPS service',isDisabled=False,
                sourceData=json.dumps([{'label':n,'value':n} for n in ['USPS_GROUND_ADVANTAGE','PRIORITY_MAIL','PRIORITY_MAIL_EXPRESS','MANUAL']]),
                optionLabel='label',optionValue='value',defaultOptionValue='')
            button('btnShipPrepare','Save measured package and address','ShippingOps.prepare()')
            button('btnShipQuote','Request USPS quote','ShippingOps.action("quote")')
            # Checkbox template from any existing page; fallback is never invented.
            checkbox=next(w for p in original['pageList'] for w in walk(p['unpublishedPage']['layouts'][0]['dsl']) if w.get('type')=='CHECKBOX_WIDGET')
            templates['CHECKBOX_WIDGET']=checkbox
            widget('CHECKBOX_WIDGET','chkShipApproval',label='I approve actual postage, destination, service and rate difference',defaultCheckedState=False,isDisabled=False)
            button('btnShipApprove','Approve displayed USPS charge','ShippingOps.approve()')
            text('txtManual','Manual purchase fallback — enter the existing website receipt; this does not call USPS or charge postage.')
            for name,label in [('Carrier','Carrier'),('Service','Manual service'),('Tracking','Tracking number'),('Amount','Actual postage (USD)'),('Receipt','Website purchase receipt / transaction')]: inp('inpManual'+name,label)
            button('btnShipManual','Record manual shipment purchase','ShippingOps.manual()')
            button('btnShipPrint','Queue saved 4 × 6 label','ShippingOps.action("print")')
            button('btnShipConfirm','Confirm physical label and barcode checked','ShippingOps.action("confirm_print")')
        inp('inpShipNote','Handover / delivery evidence, pickup confirmation, exception or reprint reason')
        checkbox=next(w for p in original['pageList'] for w in walk(p['unpublishedPage']['layouts'][0]['dsl']) if w.get('type')=='CHECKBOX_WIDGET')
        templates['CHECKBOX_WIDGET']=checkbox
        widget('CHECKBOX_WIDGET','chkShipIdle',label='Printer is idle; I checked actual output before recovery',defaultCheckedState=False,isDisabled=False)
        if index==0:
            for name,label,act in [('Reprint','Reprint saved artifact (no postage charge)','reprint'),('Recover','Recover interrupted print after inspection','recover_print'),('Cancel','Cancel unused label / request refund','cancel'),('Variance','Accept recorded carrier charge variance','accept_variance'),('Release','Release unused box for deliberate replacement/repack','release_box')]:
                button('btnShip'+name,label,'ShippingOps.note('+json.dumps(act)+')')
        elif index==1:
            text('txtPickupManual','Record pickup confirmation or manual post-office drop-off here. Scheduling does not mean handover. Automatic grouped USPS pickup scheduling follows eligibility/API acceptance.')
            button('btnShipNote','Save pickup / drop-off note','ShippingOps.note("note")')
            button('btnShipHandover','Confirm actual carrier handover','ShippingOps.note("handover")')
        else:
            button('btnShipLocal','Confirm actual local delivery / customer collection handover','ShippingOps.note("handover")')
            button('btnShipDelivered','Confirm delivery / collection','ShippingOps.note("delivered")')
            button('btnShipException','Record delivery exception','ShippingOps.note("note")')
        table('tblShippingCosts','{{ ShippingOps.box().costs || [] }}',['reference','kind','amount','acknowledged_at','attempts','last_error'])
        table('tblShippingAudit','{{ ShippingOps.box().audit || [] }}',['created_at','action','operator','detail'])
        table('tblShippingSync','{{ ShippingOps.box().sync || [] }}',['movement_reference','target','delivered_at','attempts','last_error'])
        for side in ('publishedPage','unpublishedPage'):
            d=page[side]; d.update(name=page_name,slug=slug,uniqueSlug=slug)
            layout=d['layouts'][0];layout['id']=hashlib.sha256(('shipping-layout-'+slug).encode()).hexdigest()[:24];layout['dsl']['children']=copy.deepcopy(widgets);layout['dsl']['bottomRow']=row+4
            layout['layoutOnLoadActions']=[];layout['layoutOnLoadActionErrors']=[];layout['validOnPageLoadActions']=[]
        page['gitSyncId']='shipping-'+slug;app['pageList'].append(page)
        for key in ('pages','publishedPages'):
            app['exportedApplication'][key].append({'id':page_name,'isDefault':False})
        c=copy.deepcopy(collection);c['id']=page_name+'_ShippingOps';c['gitSyncId']='shipping-'+slug
        for side in ('publishedCollection','unpublishedCollection'):
            c[side].update(name='ShippingOps',pageId=page_name,body=source,actions=[],archivedActions=[])
        app['actionCollectionList'].append(c)
        for name,body in methods.items():
            a=copy.deepcopy(js_action);a['id']=page_name+'_ShippingOps.'+name;a['gitSyncId']='shipping-'+slug+'-'+name
            for side in ('publishedAction','unpublishedAction'):
                d=a[side];d.update(name=name,pageId=page_name,fullyQualifiedName='ShippingOps.'+name,collectionId=c['id'])
                d['actionConfiguration']['body']=body;d['jsonPathKeys']=[body]
            app['actionList'].append(a)
        for name,body in queries.items():
            a=copy.deepcopy(db);a['id']=page_name+'_'+name;a['gitSyncId']='shipping-'+slug+'-'+name
            for side in ('publishedAction','unpublishedAction'):
                d=a[side];d.update(name=name,fullyQualifiedName=name,pageId=page_name,runBehaviour='MANUAL',userSetOnLoad=False,confirmBeforeExecute=False,
                    actionConfiguration={'body':body,'pluginSpecifiedTemplates':[{'value':True}],'timeoutInMillisecond':20000,'paginationType':'NONE','encodeParamsToggle':False},
                    dynamicBindingPathList=[{'key':'body'}],jsonPathKeys=re.findall(r'\{\{(.*?)\}\}',body))
                d.pop('collectionId',None)
            app['actionList'].append(a)
    # New direct database query for context-aware next-stage navigation.
    a=copy.deepcopy(db);a['id']='Fulfillment_qFulfillmentStage';a['gitSyncId']='shipping-fulfillment-stage'
    body=queries['qShippingList']
    for side in ('publishedAction','unpublishedAction'):
        d=a[side];d.update(name='qFulfillmentStage',fullyQualifiedName='qFulfillmentStage',pageId='Fulfillment',runBehaviour='MANUAL',userSetOnLoad=False,
            actionConfiguration={'body':body,'pluginSpecifiedTemplates':[{'value':True}],'timeoutInMillisecond':20000},dynamicBindingPathList=[{'key':'body'}],jsonPathKeys=re.findall(r'\{\{(.*?)\}\}',body));d.pop('collectionId',None)
    app['actionList'].append(a)
    new_open='''async function () {
      const o=this.order();
      if (!o.order_id || !o.assigned_units?.length) return showAlert('Assign at least one product first.','warning');
      await storeValue('shipping_context',{site_key:o.site_key,order_id:String(o.order_id),method:o.delivery_method || 'shipping',order:o});
      const rows=await qFulfillmentStage.run();const r=typeof rows?.[0]?.result==='string'?JSON.parse(rows[0].result):rows?.[0]?.result;
      const boxes=r?.boxes || [];
      const pending=boxes.filter(b=>!b.handover_at);
      const unboxed=(r?.assignments || []).some(u=>!u.box_id);
      const page=unboxed?'Shipment Preparation':boxes.length && !pending.length?'Delivery and Completion':pending.some(b=>b.method==='shipping' && (b.postage==='manual' || (b.postage==='purchased' && b.print_state==='confirmed')))?'Carrier Pickup':pending.some(b=>b.method!=='shipping' && b.preparation==='ready')?'Delivery and Completion':'Shipment Preparation';
      return navigateTo(page,{},'SAME_WINDOW');
    }'''
    for side in ('publishedAction','unpublishedAction'):
        target=next(a for a in app['actionList'] if a['id']=='Fulfillment_WooFulfillment.openOrder')[side]
        target['actionConfiguration']['body']=new_open;target['jsonPathKeys']=[new_open]
    for side in ('publishedCollection','unpublishedCollection'):
        body=collection[side]['body'];start=body.index('  async openOrder()');end=body.rindex('\n};')
        new_body=body[:start]+'  openOrder: '+new_open+'\n'+body[end:]
        next(c for c in app['actionCollectionList'] if c['id']==collection['id'])[side]['body']=new_body
    for side in ('publishedPage','unpublishedPage'):
        for w in fulfillment[side]['layouts'][0]['dsl']['children']:
            if w['widgetName']=='btnWooLabel': w['text']='Continue fulfillment'
            elif w['widgetName']=='txtTitle': w['text']='Product Fulfillment'
            elif w['widgetName']=='txtFulfillmentHint': w['text']='Assign physical inventory, then continue to shipment preparation, carrier handover or local delivery.'
            elif w['widgetName']=='txtWooShipTitle': w['text']='4. Continue to the next fulfillment stage'
            elif w['widgetName']=='txtWooShippingHint': w['text']='Prepare physical boxes and review postage in MushroomProcess. Actual handover remains a separate confirmation.'
    # Preserve every unrelated source page, datasource and application property.
    for before,after in zip(original['pageList'],app['pageList']):
        if before['unpublishedPage']['name']!='Fulfillment': assert before==after
    assert original['datasourceList']==app['datasourceList']
    return app


def walk(w):
    yield w
    for child in w.get('children',[]): yield from walk(child)


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source',type=Path,default=ROOT/'appsmith/MushroomProcess.json')
    parser.add_argument('--output',type=Path,required=True)
    args=parser.parse_args()
    args.output.write_text(json.dumps(render(json.loads(args.source.read_text())),indent=2,ensure_ascii=False)+'\n')
