"""Refresh the committed Woo Fulfillment export, without changing other pages."""
import argparse
import copy
import json
import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
QUERIES = {
    "qWooInventorySearch": """SELECT public.mp_commerce_assignment_search(jsonb_build_object(
    'provider','woocommerce','site_key','danks.store',
    'external_order_id',{{ String(this.params?.external_order_id ?? '') }}::text,
    'line_id',{{ String(this.params?.line_id ?? '') }}::text,
    'query',{{ String(this.params?.query ?? '') }}::text)) AS result;""",
    "qWooAssign": """SELECT public.mp_commerce_assign_inventory(jsonb_build_object(
    'provider','woocommerce','site_key','danks.store',
    'external_order_id',{{ String(this.params?.external_order_id ?? '') }}::text,
    'line_id',{{ String(this.params?.line_id ?? '') }}::text,
    'product_code',{{ String(this.params?.product_code ?? '') }}::text,
    'method',{{ String(this.params?.method ?? '') }}::text,
    'operator',{{ String(this.params?.operator ?? '') }}::text)) AS result;""",
}
HTTP = {"Fulfillment_apiWooOrders", "Fulfillment_apiWooOpenOrder"}


def render(app):
    original = app
    app = copy.deepcopy(app)
    if any(a.get("id") == "Fulfillment_qFulfillmentStage" for a in app["actionList"]):
        # The native shipping export supersedes the legacy Woo-only renderer.
        # Preserve its restricted query, action identities and stage navigation.
        return app
    source = (ROOT / "appsmith/woo_fulfillment_ui.js").read_text()
    methods = json.loads(subprocess.check_output([
        "node", "-e",
        r"""const fs=require('fs');const o=Function('return ('+fs.readFileSync(process.argv[1],'utf8').replace('export default','').replace(/;\s*$/,'')+')')();console.log(JSON.stringify(Object.fromEntries(Object.entries(o).map(([k,v])=>[k,v.toString().replace(/^(async )?[A-Za-z]+\(/,(_,a)=>(a||'')+'function (')]))));""",
        str(ROOT / "appsmith/woo_fulfillment_ui.js"),
    ], text=True))
    template = next(a for a in app["actionList"] if a["pluginType"] == "DB"
                    and a["unpublishedAction"]["datasource"]["name"] == "mushroomprocess-postgres"
                    and a["unpublishedAction"]["actionConfiguration"].get("pluginSpecifiedTemplates", [{}])[0].get("value") is True)
    app["actionList"] = [a for a in app["actionList"] if not a["id"].startswith("Fulfillment_")
                         or a["id"].startswith("Fulfillment_WooFulfillment.") or a["id"] in HTTP]
    app["actionCollectionList"] = [c for c in app["actionCollectionList"] if c["id"] != "Fulfillment_FulfillmentUI"]
    for name, body in QUERIES.items():
        action = copy.deepcopy(template)
        action.update(id="Fulfillment_" + name, gitSyncId="woo-direct-" + name)
        for side in ("publishedAction", "unpublishedAction"):
            d = action[side]
            d.update(name=name, fullyQualifiedName=name, pageId="Fulfillment",
                     actionConfiguration=dict(timeoutInMillisecond=20000, paginationType="NONE",
                         encodeParamsToggle=False, body=body, selfReferencingDataPaths=[],
                         pluginSpecifiedTemplates=[{"value": True}]),
                     dynamicBindingPathList=[{"key":"body"}],
                     jsonPathKeys=re.findall(r"\{\{(.*?)\}\}", body),
                     runBehaviour="MANUAL", userSetOnLoad=False, confirmBeforeExecute=False)
            d.pop("collectionId", None)
        app["actionList"].append(action)
    open_order = next(a for a in app["actionList"] if a["id"] == "Fulfillment_apiWooOpenOrder")
    for side in ("publishedAction", "unpublishedAction"):
        action = open_order[side]
        binding = " JSON.stringify({external_order_id:String(this.params.external_order_id)}) "
        action["actionConfiguration"]["body"] = "{{" + binding + "}}"
        action["actionConfiguration"]["pluginSpecifiedTemplates"] = [{"value": False}]
        action["jsonPathKeys"] = [binding]
    collection = next(c for c in app["actionCollectionList"] if c["id"] == "Fulfillment_WooFulfillment")
    for side in ("publishedCollection", "unpublishedCollection"):
        collection[side].update(body=source, actions=[], archivedActions=[])
    for name, body in methods.items():
        action = next(a for a in app["actionList"] if a["id"] == "Fulfillment_WooFulfillment." + name)
        for side in ("publishedAction", "unpublishedAction"):
            action[side]["actionConfiguration"]["body"] = body
            action[side]["jsonPathKeys"] = [body]
    page = next(p for p in app["pageList"] if p["unpublishedPage"]["name"] == "Fulfillment")
    for side in ("publishedPage", "unpublishedPage"):
        layout = page[side]["layouts"][0]
        layout["layoutOnLoadActions"] = []
        layout["layoutOnLoadActionErrors"] = []
        widgets = layout["dsl"]["children"]
        for w in widgets:
            name = w["widgetName"]
            if name == "inpWooScan":
                w.update(isRequired=False, onTextChanged="")
                w["dynamicTriggerPathList"] = [x for x in w.get("dynamicTriggerPathList", []) if x["key"] != "onTextChanged"]
            elif name == "selWooMethod":
                w.update(labelText="Delivery method", label="Delivery method")
            elif name == "btnWooPick":
                w["isDisabled"] = "{{ !WooFulfillment.canAssign() || !tblWooCandidates.selectedRow?.product_code }}"
            elif name == "tblWooCandidates":
                w.update(onPageChange="", onRowSelected="", totalRecordsCount=0,
                         serverSidePaginationEnabled=False, serverSidePagination=False,
                         dynamicTriggerPathList=[])
                w["dynamicBindingPathList"] = [x for x in w["dynamicBindingPathList"] if x["key"] != "totalRecordsCount"]
        assert not any("FulfillmentUI." in json.dumps(w) for w in widgets), "Retired widget binding"
    for key in ("pageList", "actionList", "actionCollectionList"):
        def unrelated(entries):
            return [e for e in entries if not e.get("id","").startswith("Fulfillment_")
                    and e.get("unpublishedPage", {}).get("name") != "Fulfillment"]
        assert unrelated(app[key]) == unrelated(original[key]), key + ": unrelated changes"
    assert app["datasourceList"] == original["datasourceList"]
    return app


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, default=ROOT/"appsmith/MushroomProcess.json")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    result = render(json.loads(args.source.read_text()))
    args.output.write_text(json.dumps(result, indent=2, ensure_ascii=False) + "\n")
