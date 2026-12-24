"""Appsmith does not start a page whose bindings depend on themselves (seen in #145 and #170).

Builds the dependency graph of the operator pages from the export: widget property -> page function -> widget property,
plus the values a widget derives from its own properties.
"""
import json
from pathlib import Path
import re
import unittest

APP = Path(__file__).resolve().parents[2] / 'appsmith/MushroomProcess.json'
PAGES = ('Inventory - Commerce Mapping', 'Fulfillment', 'Shipment Preparation', 'Carrier Pickup', 'Delivery and Completion')
# What the operator changes starts from these properties.
DERIVED = {
    'text': ('defaultText',), 'isChecked': ('defaultCheckedState',), 'formattedDate': ('defaultDate',),
    'selectedDate': ('defaultDate',),
    **dict.fromkeys(('selectedOptionValue', 'selectedOptionValues', 'selectedOptionLabel'), ('defaultOptionValue', 'sourceData')),
    **dict.fromkeys(('selectedRow', 'selectedRowIndex', 'selectedRows', 'selectedRowIndices', 'triggeredRow'),
                    ('tableData', 'primaryColumns', 'defaultSelectedRowIndex', 'defaultSelectedRowIndices')),
}


def methods(body):
    """Function name -> source, from the two-space indented members of `export default {`."""
    starts = list(re.finditer(r'^  (?:async )?(\w+)\s*(?:\(|:)', body, re.M))
    return {m.group(1): body[m.start():starts[i + 1].start() if i + 1 < len(starts) else len(body)]
            for i, m in enumerate(starts)}


def walk(widget):
    yield widget
    for child in widget.get('children') or []:
        yield from walk(child)


def value(widget, path):
    for key in path.split('.'):
        widget = widget.get(key) if isinstance(widget, dict) else None
    return widget if isinstance(widget, str) else ''


def graph(app, page):
    dsl = next(p for p in app['pageList'] if p['unpublishedPage']['name'] == page)['unpublishedPage']['layouts'][0]['dsl']
    widgets = {w['widgetName']: w for w in walk(dsl) if 'widgetName' in w}
    functions = {}
    for collection in app['actionCollectionList']:
        c = collection['unpublishedCollection']
        if c.get('pageId') == page:
            functions.update({f"{c['name']}.{name}": (c['name'], source) for name, source in methods(c.get('body') or '').items()})

    def references(source, own=None):
        source = re.sub(r'//[^\n]*', '', source)
        if own:
            source = source.replace('this.', own + '.')
        for name, prop in re.findall(r'\b(\w+)\??\.(\w+)', source):
            if f'{name}.{prop}' in functions or name in widgets:
                yield f'{name}.{prop}'
    edges = {name: set(references(source, own)) for name, (own, source) in functions.items()}
    for name, widget in widgets.items():
        for entry in widget.get('dynamicBindingPathList') or []:
            edges.setdefault(f"{name}.{entry['key'].split('.')[0]}", set()).update(references(value(widget, entry['key'])))
        for derived, sources in DERIVED.items():
            edges.setdefault(f'{name}.{derived}', set()).update(f'{name}.{s}' for s in sources)
    return edges, functions


def cycles(edges, functions):
    """Widget properties that reach themselves. Functions may call each other."""
    found = set()
    for start in edges:
        if start in functions:
            continue
        seen, todo = set(), list(edges[start])
        while todo:
            node = todo.pop()
            if node not in seen:
                seen.add(node)
                todo += edges.get(node, ())
        if start in seen:
            found.add(start)
    return found


class BindingCycleTests(unittest.TestCase):
    def test_no_widget_depends_on_itself(self):
        app = json.loads(APP.read_text())
        for page in PAGES:
            with self.subTest(page):
                self.assertEqual(set(), cycles(*graph(app, page)))

    def test_a_cycle_is_found(self):
        edges = {'sel.tooltip': {'Page.tip'}, 'Page.tip': {'sel.selectedOptionValue'},
                 'sel.selectedOptionValue': {'sel.sourceData'}, 'sel.sourceData': {'Page.tip'}}
        self.assertEqual({'sel.selectedOptionValue', 'sel.sourceData'}, cycles(edges, {'Page.tip'}))


if __name__ == '__main__':
    unittest.main()
