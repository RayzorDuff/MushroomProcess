"""Static model of Appsmith's evaluation dependency graph for one page.

Appsmith evaluates every non-trigger widget property, every JSObject function
body and every action binding as a node in one dependency graph, and refuses
to initialise a page whose graph has a cycle ("Cyclic dependency, node was
...").  CI cannot run Appsmith, so these helpers rebuild a conservative copy of
that graph from the canonical export:

* a bound widget property depends on everything its ``{{ }}`` expression names;
* a JSObject function depends on the functions it calls through ``this.`` and
  on every widget/action property its body reads;
* reading a derived widget value (``tbl.selectedRow``, ``inp.text``,
  ``sel.selectedOptionValue``) depends on that widget's bound default and data
  properties (``default*``, ``tableData``, ``sourceData`` ...), from which
  Appsmith derives selection, text and checked state.

Event handlers (``dynamicTriggerPathList``) run only on user events, so they
are not evaluation nodes.  The last rule is deliberately conservative: a
function reachable from a widget's default or data property must not read
that widget's derived state at all.
"""
import re

TRIGGER_KEYS = ('onClick', 'onRowSelected', 'onCheckChange', 'onTextChanged',
                'onOptionChange', 'onSubmit', 'onPageChange', 'onSearchTextChanged',
                'onSort', 'onFilterUpdate', 'onDateSelected', 'onChange', 'onTabSelected',
                'onClose', 'onFocus', 'onBlur', 'onDropdownOpen', 'onDropdownClose')
# Properties Appsmith treats as configuration inputs rather than derived state
# (the JS-mode wrapper of a select passes its own options/serverSideFiltering).
INPUT_PROPS = {'options', 'serverSideFiltering', 'sourceData', 'tableData', 'primaryColumns'}
JS_WORD = re.compile(r'[A-Za-z_$][\w$]*')
REGEX_PRECEDERS = set('(,=:[!&|?{};+-*%<>~^') | {''}
REGEX_KEYWORDS = {'return', 'typeof', 'case', 'in', 'of', 'delete', 'void', 'throw', 'new'}


def walk(widget):
    yield widget
    for child in widget.get('children', []) or []:
        yield from walk(child)


def page(app, name, state='unpublishedPage'):
    found = next(p for p in app['pageList'] if p['unpublishedPage']['name'] == name)
    return found[state]['layouts'][0]['dsl']


def strip_js(source):
    """Blank out comments, strings, template text and regex literals.

    Template ``${...}`` expressions are kept, because they are code.  The result
    has the same length as the input so offsets stay meaningful.
    """
    out = list(source)
    i, n = 0, len(source)
    stack = []  # brace depths at which a template expression resumes text
    depth = 0
    last = ''

    def blank(a, b):
        for k in range(a, b):
            if out[k] != '\n':
                out[k] = ' '

    def template_text(start):
        k = start
        while k < n:
            if source[k] == '\\':
                k += 2
                continue
            if source[k] == '`':
                blank(start, k)
                return k + 1, False
            if source.startswith('${', k):
                blank(start, k)
                return k + 2, True
            k += 1
        raise ValueError('unterminated template literal')

    while i < n:
        ch = source[i]
        if source.startswith('//', i):
            end = source.find('\n', i)
            end = n if end < 0 else end
            blank(i, end)
            i = end
            continue
        if source.startswith('/*', i):
            end = source.index('*/', i) + 2
            blank(i, end)
            i = end
            continue
        if ch in '\'"':
            k = i + 1
            while source[k] != ch:
                k += 2 if source[k] == '\\' else 1
            blank(i + 1, k)
            i = k + 1
            last = 'value'
            continue
        if ch == '`':
            i, opened = template_text(i + 1)
            if opened:
                stack.append(depth)
                depth += 1
            last = 'value' if not opened else '{'
            continue
        if ch == '}' and stack and depth - 1 == stack[-1]:
            stack.pop()
            depth -= 1
            i, opened = template_text(i + 1)
            if opened:
                stack.append(depth)
                depth += 1
            last = 'value' if not opened else '{'
            continue
        if ch == '/' and (last in REGEX_PRECEDERS or last in REGEX_KEYWORDS):
            k, in_class = i + 1, False
            while True:
                c = source[k]
                if c == '\\':
                    k += 2
                    continue
                if c == '[':
                    in_class = True
                elif c == ']':
                    in_class = False
                elif c == '/' and not in_class:
                    break
                k += 1
            blank(i + 1, k)
            k += 1
            while k < n and source[k].isalpha():
                k += 1
            i = k
            last = 'value'
            continue
        if ch == '{':
            depth += 1
        elif ch == '}':
            depth -= 1
        if ch.isspace():
            i += 1
            continue
        m = JS_WORD.match(source, i)
        if m:
            last = m.group(0) if m.group(0) in REGEX_KEYWORDS else 'value'
            i = m.end()
            continue
        last = 'value' if ch in ')]' or ch.isdigit() else ch
        i += 1
    return ''.join(out)


def js_methods(body):
    """Return {name: body_text} for the top-level methods of ``export default {}``."""
    code = strip_js(body)
    start = code.index('{', code.index('export default'))
    methods, depth, i = {}, 0, start
    header = re.compile(r'\s*(?:async\s+)?([A-Za-z_$][\w$]*)\s*\(')
    while i < len(code):
        ch = code[i]
        if ch in '{([':
            depth += 1
            if depth == 2 and ch == '{':
                pass
        elif ch in '})]':
            depth -= 1
        if depth == 1 and ch in '{,':
            m = header.match(code, i + 1)
            if m:
                # find the method body brace and its end
                j = code.index('{', code.index(')', m.end()))
                level, k = 0, j
                while True:
                    if code[k] in '{([':
                        level += 1
                    elif code[k] in '})]':
                        level -= 1
                        if level == 0:
                            break
                    k += 1
                methods[m.group(1)] = code[j:k + 1]
                i = k + 1
                continue
        i += 1
    return methods


def expressions(value):
    return re.findall(r'\{\{(.*?)\}\}', value, re.S) if isinstance(value, str) else []


def build_graph(app, page_name, collection_name, state='unpublishedPage'):
    """Return (graph, widgets, methods) for one page.

    Nodes: ``widget.prop`` for bound properties, ``widget.*`` for "any value of
    this widget", ``JS.fn`` for JSObject functions and ``query`` for actions.
    """
    root = page(app, page_name, state)
    widgets = {w['widgetName']: w for w in walk(root)}
    collection = next(c for c in app['actionCollectionList']
                      if c['unpublishedCollection']['name'] == collection_name
                      and c['unpublishedCollection']['pageId'] == page_name)
    body = collection['unpublishedCollection']['body']
    methods = js_methods(body)
    actions = {a['unpublishedAction']['name']: a for a in app['actionList']
               if a['unpublishedAction'].get('pageId') == page_name
               and not a['unpublishedAction'].get('collectionId')}
    graph = {}

    def refs(code):
        code = strip_js(code)
        found = set()
        for m in re.finditer(r'(?<![\w$.])([A-Za-z_$][\w$]*)\s*\??\.\s*([A-Za-z_$][\w$]*)', code):
            obj, prop = m.groups()
            if obj == collection_name and prop in methods:
                found.add(f'{collection_name}.{prop}')
            elif obj in widgets:
                # Configured inputs are their own nodes; anything else (selectedRow,
                # selectedOptionValue, text, isChecked, ...) is derived from them.
                bound = prop in widgets[obj] and expressions(widgets[obj][prop])
                if prop in INPUT_PROPS or (prop in widgets[obj] and not bound):
                    if bound:
                        found.add(f'{obj}.{prop}')
                else:
                    found.add(f'{obj}.{prop}' if bound else f'{obj}.*')
            elif obj in actions:
                found.add(obj)
        return found

    for name, w in widgets.items():
        triggers = {e['key'] for e in w.get('dynamicTriggerPathList', [])} | set(TRIGGER_KEYS)
        any_node = graph.setdefault(f'{name}.*', set())
        for key, value in w.items():
            if key in triggers or key == 'children' or not expressions(value):
                continue
            node = f'{name}.{key}'
            graph[node] = set().union(*(refs(e) for e in expressions(value)))
            if key.startswith('default') or key in INPUT_PROPS:
                any_node.add(node)
    for fn, text in methods.items():
        deps = refs(text)
        deps |= {f'{collection_name}.{m}' for m in re.findall(r'\bthis\s*\.\s*([A-Za-z_$][\w$]*)', text)
                 if m in methods}
        graph[f'{collection_name}.{fn}'] = deps
    for name, a in actions.items():
        keys = a['unpublishedAction'].get('jsonPathKeys') or []
        graph[name] = set().union(set(), *(refs(k) for k in keys))
    return graph, widgets, methods


def find_cycle(graph):
    """Return one cycle as a list of nodes, or None."""
    WHITE, GREY, BLACK = 0, 1, 2
    color = {n: WHITE for n in graph}
    path = []

    def visit(node):
        color[node] = GREY
        path.append(node)
        for nxt in sorted(graph.get(node, ())):
            if color.get(nxt, BLACK) == GREY:
                return path[path.index(nxt):] + [nxt]
            if color.get(nxt) == WHITE:
                found = visit(nxt)
                if found:
                    return found
        path.pop()
        color[node] = BLACK
        return None

    for node in sorted(graph):
        if color[node] == WHITE:
            found = visit(node)
            if found:
                return found
    return None


def async_methods(body):
    code = strip_js(body)
    names = set(re.findall(r'(?:^|[{,\s])async\s+([A-Za-z_$][\w$]*)\s*\(', code))
    methods = js_methods(body)
    # A method that awaits, runs a query or stores/resets values returns or
    # starts a Promise too. (showAlert is synchronous and may be guarded.)
    for name, text in methods.items():
        if re.search(r'\bawait\b|\.run\s*\(|\bstoreValue\s*\(|\bremoveValue\s*\(|\bresetWidget\s*\(', text):
            names.add(name)
    return names


# JSHint W018 ("Confusing use of '!'"), which Appsmith's linter reports, fires
# when '!' negates an expression whose root operator is one of these.
CONFUSING_BANG = ('===', '!==', '==', '!=', '<=', '>=', '<', '>', '+', '-', '*', '/', '%')


def confusing_negations(source):
    """Return snippets of ``!( a > b )``-style negations in a JS source."""
    code = strip_js(source)
    found = []
    for m in re.finditer(r'(?<![!=])!\s*\(', code):
        start = m.end()
        depth, k = 1, start
        while depth:
            depth += {'(': 1, '[': 1, '{': 1, ')': -1, ']': -1, '}': -1}.get(code[k], 0)
            k += 1
        inner, flat, level = code[start:k - 1], [], 0
        for ch in inner:
            level += {'(': 1, '[': 1, '{': 1, ')': -1, ']': -1, '}': -1}.get(ch, 0)
            flat.append(ch if level == 0 and ch not in '()[]{}' else ' ')
        top = ''.join(flat)
        if re.search(r'&&|\|\||\?|,|=>|(?<![=!<>])=(?!=)', top):
            continue  # a lower-precedence operator is the root
        top = re.sub(r'(?<![\w$)\]])[-+]', ' ', top)  # unary sign is not a root operator
        if any(op in top for op in CONFUSING_BANG):
            found.append(source[m.start():k].strip())
    return found
