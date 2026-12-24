#!/usr/bin/env python3
"""Update ONLY the Product Fulfillment admission decision UI and actions in MushroomProcess.json.

Preserves every other page (including shipping, print queue, pickup, delivery, and catalog mapping),
all datasource definitions, and all unrelated actions/collections byte-for-byte.
"""
import argparse
import copy
import hashlib
import json
from pathlib import Path
import re
import subprocess
import uuid

from render_shipment_operations import anchor_bands, bind, named, place

ROOT = Path(__file__).resolve().parents[1]
DECISION_WIDGET_NAMES = (
    "txtWooDecisionDetail",
    "selWooDecision",
    "inpWooDecisionReason",
    "inpWooDecisionRef",
    "btnWooDecisionSubmit",
    "txtWooDecisionHint",
)
SHIFT_ROWS = 24
# The operator's own database records the receipt. RootedOps posts it to ERPNext and WooCommerce.
CASH_QUERIES = {
    "qWooCash": """SELECT public.mp_commerce_cash_state('danks.store',
    {{ String(this.params?.external_order_id ?? '') }}::text) AS result;""",
    "qWooCashReceive": """SELECT public.mp_commerce_receive_cash(jsonb_build_object(
    'provider','woocommerce','site_key','danks.store','currency','USD','cash_received',true,
    'external_order_id',{{ String(this.params?.external_order_id ?? '') }}::text,
    'amount',{{ String(this.params?.amount ?? '') }}::text,
    'operator',{{ String(this.params?.operator ?? '') }}::text)) AS result;""",
}


def git_sync_id(kind, identity):
    namespace = uuid.uuid5(uuid.NAMESPACE_URL, "https://github.com/RayzorDuff/MushroomProcess")
    key = f"{kind}/{identity}"
    return f"{hashlib.sha256(key.encode()).hexdigest()[:24]}_{uuid.uuid5(namespace, key)}"


def _widget_id(name):
    return hashlib.sha256(("Fulfillment:" + name).encode()).hexdigest()[:14]


def _extract_js_methods(js_path):
    raw = subprocess.check_output(
        [
            "node",
            "-e",
            r"""const fs=require('fs');const o=Function('return ('+fs.readFileSync(process.argv[1],'utf8').replace('export default','').replace(/;\s*$/,'')+')')();console.log(JSON.stringify(Object.fromEntries(Object.entries(o).map(([k,v])=>[k,v.toString().replace(/^(async )?[A-Za-z0-9_]+\(/,(_,a)=>(a||'')+'function (')]))));""",
            str(js_path),
        ],
        text=True,
    )
    return json.loads(raw)


def _js_arguments(body):
    match = re.match(r"(?:async )?function\s*\(\s*([^)]*)\)", body)
    if not match or not match.group(1).strip():
        return []
    return [
        {"name": part.split("=", 1)[0].strip()}
        for part in match.group(1).split(",")
        if part.strip()
    ]


def _build_dynamic_lists(widget, template):
    bindings = []
    triggers = []
    trigger_keys = {
        "onClick",
        "onRowSelected",
        "onSubmit",
        "onChange",
        "onOptionChange",
        "onCheckChange",
        "onTextChanged",
    }
    for key, value in widget.items():
        if isinstance(value, str) and "{{" in value:
            if key in trigger_keys:
                triggers.append({"key": key})
            else:
                bindings.append({"key": key})
    dynamic_keys = {item["key"] for item in bindings + triggers}
    props = [
        item
        for item in template.get("dynamicPropertyPathList", [])
        if item["key"] in dynamic_keys
    ]
    for extra in ("isVisible", "isDisabled"):
        if extra in dynamic_keys and not any(p["key"] == extra for p in props):
            props.append({"key": extra})
    widget["dynamicBindingPathList"] = bindings
    widget["dynamicTriggerPathList"] = triggers
    widget["dynamicPropertyPathList"] = props


def _configure_widget(template, name, top, bottom, left, right, **overrides):
    w = copy.deepcopy(template)
    uid = _widget_id(name)
    w.update(
        widgetName=name,
        widgetId=uid,
        key=uid,
        parentId="0",
        topRow=top,
        bottomRow=bottom,
        mobileTopRow=top,
        mobileBottomRow=bottom,
        originalTopRow=top,
        originalBottomRow=bottom,
        leftColumn=left,
        rightColumn=right,
        mobileLeftColumn=left,
        mobileRightColumn=right,
        **overrides,
    )
    _build_dynamic_lists(w, template)
    return w


def render(original):
    app = copy.deepcopy(original)

    # 1. Synchronize WooFulfillment JS collection & method actions from appsmith/woo_fulfillment_ui.js
    js_path = ROOT / "appsmith/woo_fulfillment_ui.js"
    js_source = js_path.read_text()
    methods = _extract_js_methods(js_path)

    collection = next(c for c in app["actionCollectionList"] if c["id"] == "Fulfillment_WooFulfillment")
    for side in ("publishedCollection", "unpublishedCollection"):
        collection[side]["body"] = js_source

    existing_js_actions = {
        a["id"]: a for a in app["actionList"] if a["id"].startswith("Fulfillment_WooFulfillment.")
    }
    js_template = copy.deepcopy(existing_js_actions["Fulfillment_WooFulfillment.admission"])

    # Remove stale JS method actions if any were renamed, preserve order for existing ones
    keep_method_ids = {"Fulfillment_WooFulfillment." + name for name in methods}
    app["actionList"] = [
        a
        for a in app["actionList"]
        if not a["id"].startswith("Fulfillment_WooFulfillment.") or a["id"] in keep_method_ids
    ]
    existing_js_actions = {
        a["id"]: a for a in app["actionList"] if a["id"].startswith("Fulfillment_WooFulfillment.")
    }

    for name, body in methods.items():
        action_id = "Fulfillment_WooFulfillment." + name
        if action_id in existing_js_actions:
            action = existing_js_actions[action_id]
        else:
            action = copy.deepcopy(js_template)
            action["id"] = action_id
            action["gitSyncId"] = git_sync_id("action", action_id)
            app["actionList"].append(action)
        js_args = _js_arguments(body)
        for side in ("publishedAction", "unpublishedAction"):
            d = action[side]
            d["name"] = name
            d["fullyQualifiedName"] = "WooFulfillment." + name
            d["pageId"] = "Fulfillment"
            d["collectionId"] = "Fulfillment_WooFulfillment"
            d["actionConfiguration"]["body"] = body
            d["actionConfiguration"]["jsArguments"] = js_args
            d["jsonPathKeys"] = [body]
            d.pop("createdAt", None)

    # 2. Keep Fulfillment_apiWooAdmission free of untrusted browser actor headers;
    # the operator API derives identity strictly from server-side datasource credentials.
    api_admission = next(a for a in app["actionList"] if a["id"] == "Fulfillment_apiWooAdmission")
    for side in ("publishedAction", "unpublishedAction"):
        d = api_admission[side]
        d["actionConfiguration"]["headers"] = []
        d["dynamicBindingPathList"] = [
            b for b in d.get("dynamicBindingPathList", []) if not b.get("key", "").startswith("headers[")
        ]
        path_key = ' "/operator/admission/" + encodeURIComponent(this.params.orderId) '
        d["jsonPathKeys"] = [path_key]

    # 3. Add/update Fulfillment_apiWooAdmissionDecision on the existing mushroomprocess-commerce-admission datasource
    decision_action_id = "Fulfillment_apiWooAdmissionDecision"
    decision_action = next((a for a in app["actionList"] if a["id"] == decision_action_id), None)
    if decision_action is None:
        decision_action = copy.deepcopy(api_admission)
        decision_action["id"] = decision_action_id
        decision_action["gitSyncId"] = git_sync_id("action", decision_action_id)
        app["actionList"].append(decision_action)

    dec_path_key = ' "/operator/admission/" + encodeURIComponent(this.params.orderId) + "/decision" '
    dec_body_key = " JSON.stringify(this.params.payload || {}) "
    for side in ("publishedAction", "unpublishedAction"):
        d = decision_action[side]
        d["name"] = "apiWooAdmissionDecision"
        d["fullyQualifiedName"] = "apiWooAdmissionDecision"
        d["pageId"] = "Fulfillment"
        d["runBehaviour"] = "MANUAL"
        d["userSetOnLoad"] = False
        d["confirmBeforeExecute"] = True
        d["actionConfiguration"].update(
            httpMethod="POST",
            path="{{" + dec_path_key + "}}",
            body="{{" + dec_body_key + "}}",
            encodeParamsToggle=True,
            pluginSpecifiedTemplates=[{"value": False}],
            autoGeneratedHeaders=[{"key": "content-type", "value": "application/json"}],
            headers=[],
            timeoutInMillisecond=15000,
        )
        d["dynamicBindingPathList"] = [
            {"key": "path"},
            {"key": "body"},
        ]
        d["jsonPathKeys"] = [dec_path_key, dec_body_key]
        d.pop("createdAt", None)

    assign = next(a for a in app["actionList"] if a["id"] == "Fulfillment_qWooAssign")
    for name, body in CASH_QUERIES.items():
        action_id = "Fulfillment_" + name
        action = next((a for a in app["actionList"] if a["id"] == action_id), None)
        if action is None:
            action = copy.deepcopy(assign)
            action.update(id=action_id, gitSyncId=git_sync_id("action", action_id))
            app["actionList"].append(action)
        for side in ("publishedAction", "unpublishedAction"):
            d = action[side]
            d.update(name=name, fullyQualifiedName=name, jsonPathKeys=re.findall(r"\{\{(.*?)\}\}", body))
            d["actionConfiguration"]["body"] = body
            d.pop("createdAt", None)

    # 4. Update Fulfillment page layout with contextual Guided Decision panel and helpful tooltips
    page = next(p for p in app["pageList"] if p["unpublishedPage"]["name"] == "Fulfillment")
    for side in ("publishedPage", "unpublishedPage"):
        dsl = page[side]["layouts"][0]["dsl"]
        children = dsl["children"]
        already_installed = any(w["widgetName"] == "txtWooDecisionDetail" for w in children)

        if not already_installed:
            for w in children:
                if w.get("topRow", 0) >= 74:
                    for field in ("topRow", "bottomRow", "mobileTopRow", "mobileBottomRow", "originalTopRow", "originalBottomRow"):
                        if field in w and isinstance(w[field], int):
                            w[field] += SHIFT_ROWS
            if isinstance(dsl.get("bottomRow"), int):
                dsl["bottomRow"] += SHIFT_ROWS * 10
        else:
            children = [w for w in children if w["widgetName"] not in DECISION_WIDGET_NAMES]
            dsl["children"] = children

        by_name = {w["widgetName"]: w for w in children}

        # Add accessible tooltips to admission controls
        tooltips = {
            "btnWooAdmissionRefresh": "Fetch the latest server-side admission status, order reservation eligibility, amounts, and any required operational decision.",
            "btnWooAdmissionRetry": "Safely requeue a paused receipt after a temporary error without duplicating ERP documents or stock holds.",
            "btnWooAdmissionSalesOrder": "Open the linked ERPNext Sales Order in a new tab.",
            "btnWooAdmissionSalesInvoice": "Open the linked ERPNext Sales Invoice in a new tab.",
            "btnWooAdmissionPaymentEntry": "Open the linked ERPNext Payment Entry in a new tab (not applicable for $0.00 orders).",
        }
        for wname, tip in tooltips.items():
            if wname in by_name:
                by_name[wname]["tooltip"] = tip

        txt_tpl = by_name["txtWooAdmission"]
        sel_tpl = by_name["selWooMethod"]
        inp_tpl = by_name["inpWooScan"]
        btn_tpl = by_name["btnWooAdmissionRefresh"]

        new_widgets = [
            _configure_widget(
                txt_tpl,
                "txtWooDecisionDetail",
                75, 85, 0, 64,
                text="{{ WooFulfillment.decisionDetails() }}",
                isVisible="{{ WooFulfillment.showDecisionPanel() }}",
            ),
            _configure_widget(
                sel_tpl,
                "selWooDecision",
                85, 92, 0, 24,
                label="Operational decision",
                labelText="Operational decision",
                sourceData="{{ WooFulfillment.decisionOptions() }}",
                optionLabel="label",
                optionValue="value",
                defaultOptionValue="{{ WooFulfillment.defaultDecisionValue() }}",
                isVisible="{{ WooFulfillment.hasActionableDecision() }}",
                isDisabled="{{ !WooFulfillment.hasActionableDecision() || !!appsmith.store.woo_decision_busy }}",
                tooltip="Choose an eligible operational decision. Selection details and accounting effects appear in the guidance panel and submit button below.",
                onOptionChange="",
            ),
            _configure_widget(
                inp_tpl,
                "inpWooDecisionReason",
                85, 92, 25, 46,
                label="Reason / supporting note",
                labelText="Reason / supporting note",
                placeholderText="e.g. Personal owner gift for family",
                defaultText="",
                isRequired=False,
                isVisible="{{ WooFulfillment.hasActionableDecision() }}",
                isDisabled="{{ !WooFulfillment.hasActionableDecision() || !!appsmith.store.woo_decision_busy }}",
                onTextChanged="",
                onSubmit="",
            ),
            _configure_widget(
                inp_tpl,
                "inpWooDecisionRef",
                85, 92, 47, 64,
                label="Reference (optional)",
                labelText="Reference (optional)",
                placeholderText="e.g. memo or approval ref",
                defaultText="",
                isRequired=False,
                isVisible="{{ WooFulfillment.hasActionableDecision() }}",
                isDisabled="{{ !WooFulfillment.hasActionableDecision() || !!appsmith.store.woo_decision_busy }}",
                onTextChanged="",
                onSubmit="",
            ),
            _configure_widget(
                btn_tpl,
                "btnWooDecisionSubmit",
                93, 98, 0, 28,
                text="{{ WooFulfillment.decisionSubmitLabel() }}",
                onClick="{{ WooFulfillment.submitDecision() }}",
                isVisible="{{ WooFulfillment.hasActionableDecision() }}",
                isDisabled="{{ !WooFulfillment.canSubmitDecision() }}",
                tooltip="{{ WooFulfillment.selectedDecisionTooltip() }}",
            ),
            _configure_widget(
                txt_tpl,
                "txtWooDecisionHint",
                93, 98, 29, 64,
                text="{{ WooFulfillment.decisionActionHint() }}",
                isVisible="{{ WooFulfillment.showDecisionPanel() }}",
            ),
        ]
        children.extend(new_widgets)

        arrange_page(app, dsl, side)

        # Confirm #144/#170 table projection and static-tooltip invariants on Fulfillment
        lines_tbl = by_name["tblWooLines"]
        erp_col = lines_tbl["primaryColumns"]["erp_item_code"]
        assert erp_col.get("isVisible") is False and erp_col.get("isCellVisible") is False, (
            "tblWooLines.erp_item_code must stay hidden by default while keeping backing identity"
        )
        assert "erp_item_code" in lines_tbl["tableData"], "tblWooLines must retain backing erp_item_code identity"
        orders_tbl = by_name["tblWooOrders"]
        for raw_field in ("lines", "assigned_units", "shipping_address"):
            assert raw_field not in orders_tbl["primaryColumns"], f"tblWooOrders must hide raw {raw_field}"
            assert f"{raw_field}:" not in orders_tbl["tableData"], f"tblWooOrders tableData must exclude raw {raw_field}"
        sel_dec = next(w for w in children if w["widgetName"] == "selWooDecision")
        assert "{{" not in str(sel_dec.get("tooltip", "")), "selWooDecision.tooltip must remain static"

    # 5. Strict isolation checks: unrelated pages, actions, collections, datasources must be untouched.
    for before, after in zip(original["pageList"], app["pageList"]):
        if before["unpublishedPage"]["name"] != "Fulfillment":
            assert before == after, f"Unrelated page modified: {before['unpublishedPage']['name']}"
    for key in ("actionList", "actionCollectionList"):
        def unrelated(entries):
            return [e for e in entries if not e.get("id", "").startswith("Fulfillment_")]
        assert unrelated(app[key]) == unrelated(original[key]), f"Unrelated {key} modified"
    assert app["datasourceList"] == original["datasourceList"], "Datasource list modified"
    return app


def arrange_page(app, dsl, side):
    """Order the page as the work is done: order, what is next, assignment, then packing (#144).

    Details that a routine order does not need are behind one checkbox, and controls that do not apply are hidden.
    """
    children = dsl['children']
    children[:] = [w for w in children if w['widgetName'] not in ('txtFulfillmentHint', 'txtWooShippingHint', 'txtWooShipTitle')]
    text = named(children, 'txtWooAdmission')
    prep = next(p for p in app['pageList'] if p['unpublishedPage']['name'] == 'Shipment Preparation')
    toggle = named(prep[side]['layouts'][0]['dsl']['children'], 'chkShipDetails')
    added = [_configure_widget(text, 'txtWooCustomerUpdates', 0, 5, 0, 64, text='{{ WooFulfillment.customerUpdates() }}',
                               isVisible='{{ !!WooFulfillment.customerUpdates() }}'),
             _configure_widget(text, 'txtWooScanResult', 0, 4, 0, 64, text='{{ WooFulfillment.scanStatus() }}',
                               isVisible='{{ !!WooFulfillment.scanStatus() }}'),
             _configure_widget(text, 'txtWooAdmissionDetail', 0, 8, 0, 64, text='{{ WooFulfillment.admissionSummary() }}',
                               isVisible='{{ chkWooDetails.isChecked }}'),
             _configure_widget(toggle, 'chkWooDetails', 0, 5, 0, 16, label='Show order details', defaultCheckedState=False,
                               isVisible=True),
             _configure_widget(text, 'txtWooCash', 0, 5, 0, 64, text='{{ WooFulfillment.cashSummary() }}',
                               isVisible='{{ !!WooFulfillment.cashSummary() }}'),
             _configure_widget(named(children, 'inpWooScan'), 'inpWooCashAmount', 0, 7, 0, 20,
                               label='Cash received (USD)', labelText='Cash received (USD)', defaultText='', isRequired=False,
                               placeholderText='Full amount due', onTextChanged='', onSubmit='',
                               isVisible='{{ WooFulfillment.cashDue() }}', isDisabled='{{ !!appsmith.store.woo_busy }}'),
             _configure_widget(toggle, 'chkWooCashReceived', 0, 7, 20, 42, label='I received the full amount in cash',
                               defaultCheckedState=False, isVisible='{{ WooFulfillment.cashDue() }}'),
             _configure_widget(named(children, 'btnWooAdmissionRefresh'), 'btnWooCashReceived', 0, 7, 42, 64,
                               text='Record cash received', onClick='{{ WooFulfillment.recordCash() }}',
                               isVisible='{{ WooFulfillment.cashDue() }}', isDisabled='{{ !WooFulfillment.canRecordCash() }}',
                               tooltip='Records your name, the time and the amount. It does not charge a card.')]
    children[:] = [w for w in children if w['widgetName'] not in {a['widgetName'] for a in added}] + added
    bind(text, 'text', 'WooFulfillment.admissionHeadline()')
    bind(named(children, 'txtWooAssignTitle'), 'text', 'WooFulfillment.assignTitle()')
    named(children, 'txtWooAssignedTitle')['text'] = 'Assigned units'
    named(children, 'btnWooRefresh')['text'] = 'Refresh orders'
    named(children, 'btnWooPick')['text'] = 'Assign selected unit'
    loaded = '!!WooFulfillment.order().order_id'
    bind(named(children, 'btnWooAdmissionRefresh'), 'isVisible', loaded)
    bind(named(children, 'btnWooAdmissionRetry'), 'isVisible', '!!WooFulfillment.admission().status?.safe_retry_event_id')
    for name, key in (('SalesOrder', 'sales_order'), ('SalesInvoice', 'sales_invoice'), ('PaymentEntry', 'payment_entry')):
        bind(named(children, 'btnWooAdmission' + name), 'isVisible', f'!!WooFulfillment.admission().status?.erp_documents?.{key}')
    label = named(children, 'btnWooLabel')
    label['text'] = 'Next: pack this order'
    bind(label, 'isDisabled', '!WooFulfillment.order().assigned_units?.length || !!appsmith.store.woo_busy')
    label['tooltip'] = 'Available when at least one unit is assigned.'
    rows = [
        (5, ['navMainNavigation']), (4, ['txtTitle']),
        (5, [('txtWooFulfillment', 0, 48), ('btnWooRefresh', 48, 64)]), (24, ['tblWooOrders']),
        (5, ['txtWooProgress']), (4, ['txtWooAdmission']), (5, ['txtWooCustomerUpdates']),
        (5, ['txtWooCash']), (7, [('inpWooCashAmount', 0, 20), ('chkWooCashReceived', 20, 42), ('btnWooCashReceived', 42, 64)]),
        (10, ['txtWooDecisionDetail']), (7, ['selWooDecision', 'inpWooDecisionReason', 'inpWooDecisionRef']),
        (5, [('btnWooDecisionSubmit', 0, 28), ('txtWooDecisionHint', 29, 64)]),
        (5, [('chkWooDetails', 0, 14), ('btnWooAdmissionRefresh', 14, 24), ('btnWooAdmissionSalesOrder', 24, 34),
             ('btnWooAdmissionSalesInvoice', 34, 44), ('btnWooAdmissionPaymentEntry', 44, 54), ('btnWooAdmissionRetry', 54, 64)]),
        (8, ['txtWooAdmissionDetail']),
        (4, ['txtWooItemsTitle']), (16, ['tblWooLines']), (4, ['txtWooAssignTitle']),
        (7, [('selWooMethod', 0, 14), ('inpWooScan', 14, 46), ('btnWooSearch', 46, 64)]),
        (5, [('scnWooInventory', 0, 26)]), (4, ['txtWooScanResult']),
        (18, ['tblWooCandidates']), (5, [('btnWooPick', 0, 30)]),
        (4, ['txtWooAssignedTitle']), (16, ['tblWooAssigned']), (6, [('btnWooLabel', 0, 30)]),
    ]
    top = 0
    for height, names in rows:
        for index, entry in enumerate(names):
            name, left, right = entry if isinstance(entry, tuple) else (
                entry, index * 64 // len(names), (index + 1) * 64 // len(names))
            place(named(children, name), top, height, left, right)
        top += height + 1
    unplaced = {w['widgetName'] for w in children} - {e[0] if isinstance(e, tuple) else e for _, names in rows for e in names}
    assert all(name.startswith('spcWooBand') for name in unplaced), f'Widgets without a place: {sorted(unplaced)}'
    dsl['bottomRow'] = (anchor_bands(children, 'Fulfillment', text, 'spcWooBand') + 2) * 10


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, default=ROOT / "appsmith/MushroomProcess.json")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    original = json.loads(args.source.read_text())
    updated = render(original)
    args.output.write_text(json.dumps(updated, indent=2, ensure_ascii=False) + "\n")


if __name__ == "__main__":
    main()
