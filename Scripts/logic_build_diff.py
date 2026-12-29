"""Compare two same-language AX snapshots without starting Logic or the server."""
import argparse
from collections import Counter, defaultdict
import json
from pathlib import Path

import locale_labels
from locale_release import declared_logic
from locale_compare import SITES, candidates, flatten, matches
from livekit.probe_1921 import crawl, ui
from livekit.recipe_runner import LEDGER


class Replay:
    """Run the qualification crawler on paths instead of AXUIElements."""
    def __init__(self, dump):
        self.ax = self
        self.nodes = flatten(dump)

    def app(self):
        return {'AXMenuBar': 'menus', 'AXWindows': [p for p in self.nodes if '/' not in p and p != 'menus']}

    def get(self, element, attribute):
        if isinstance(element, dict):
            return element[attribute]
        return self.nodes[element].get(attribute[2:])

    def children(self, path):
        return [f'{path}/{i}' for i in range(len(self.nodes[path]['c']))]

    def note(self, census_error, parent):
        raise ValueError(f'cannot replay {parent}: {census_error}')


def selectors(dump, scopes, hits):
    _, found = crawl(Replay(dump), dump['lang'], lambda _, path: dict(path=path))
    paths = {key: sorted({item['path'] for item in items}) for key, items in found.items()}
    atlas = ui.registry()['atlas']['en-US']
    for key, texts in hits.items():
        spec = atlas.get(key, {})
        roles, reads = spec.get('roles'), spec.get('reads')
        paths[key] = sorted({p for (surface, _, role, field), items in scopes.items()
                             if (SITES[key] == (surface, role, field) if key in SITES else
                                 (not roles or role in roles) and (not reads or field.lower() in reads))
                             for p, text in items.items() if text in texts})
    return paths


def control_report(old, new, rows):
    labels = json.loads(LEDGER.read_text())['labels']
    scopes = {key: candidates(flatten(d)) for key, d in [('before', old), ('after', new)]}
    # One batch through the same compiled matcher and per-site modes as locale_compare.
    result = matches(labels, scopes, False)
    hits = {key: result[key] for key in labels}
    prior = selectors(old, scopes['before'], hits)
    current = selectors(new, scopes['after'], hits)
    evidence = {r['path']: r for r in rows if r['status'] != 'added'}
    result = {}
    for key, paths in prior.items():
        now = current[key]
        if not paths:
            status = 'added' if now else 'unobserved'
        elif paths == now and all(evidence[p]['status'] == 'same' for p in paths):
            status = 'same'
        elif now or any(evidence[p]['status'] != 'gone' for p in paths):
            status = 'changed'
        else:
            status = 'gone'
        result[key] = dict(status=status, before=paths, after=now)
    return result


def redact(dump):
    project = (dump['window'].get('Title') or '').rpartition(' - ')[0].removesuffix('.logicx')
    for node in flatten(dump).values():
        if node.get('Identifier') in ('_openRecentDocument:', '_recentItemRequested:'):
            node['Title'] = '<project>'
        if project:
            for field in ('Title', 'Description', 'Value', 'ValueDescription', 'Help'):
                if isinstance(node.get(field), str):
                    node[field] = node[field].replace(project, '<project>')


def name(n):
    value = n.get('Value') if n['Role'] in ('AXStaticText', 'AXCell') else None
    return n.get('Title') or n.get('Description') or (value if isinstance(value, str) else '')


def pair(old, new):
    # A dispatcher like globalMenuItemCall: is not an identity. Only follow
    # unique keys across paths. Reserve repeated controls at their own places.
    left, right = dict(old), dict(new)
    pairs = {}
    def bind(a, b):
        pairs[a] = b
        left.pop(a)
        right.pop(b)
    def unique(key):
        def index(nodes):
            groups = defaultdict(list)
            for p,n in nodes.items():
                value = key(n)
                if value:
                    groups[p.split('/')[0], n['Role'], value].append(p)
            return groups
        a, b = index(left), index(right)
        for k in a.keys() & b.keys():
            if len(a[k]) == len(b[k]) == 1:
                bind(a[k][0], b[k][0])
    unique(lambda n: n.get('Identifier'))
    unique(lambda n: (name(n), n.get('Identifier')) if name(n) else None)
    for p in left.keys() & right.keys():
        a, b = left[p], right[p]
        if a['Role'] == b['Role'] and a.get('Identifier') == b.get('Identifier'):
            bind(p, p)
    return pairs, right


def report(old, new):
    if old['lang'] != new['lang']:
        raise ValueError('compare builds in the same language')
    a, b = flatten(old), flatten(new)
    pairs, added = pair(a, b)
    rows = []
    for p, node in a.items():
        q = pairs.get(p)
        row = dict(path=p, role=node['Role'], identifier=node.get('Identifier'), label=name(node))
        if q is None:
            row.update(status='gone', changes=['removed'])
        else:
            target = b[q]
            changes = []
            if p != q:
                changes.append('moved')
            if name(node) != name(target):
                changes.append('renamed')
            for k in ('Title', 'Description', 'Subrole', 'Help', 'RoleDescription', 'w',
                      'Enabled', 'Selected', 'Value', 'ValueDescription'):
                if node.get(k) != target.get(k):
                    changes.append(k)
            if len(node['c']) != len(target['c']):
                changes.append('children')
            row.update(status='changed' if changes else 'same', changes=changes, now=q, current=name(target))
        rows.append(row)
    for p, n in sorted(added.items()):
        rows.append(dict(path=p, role=n['Role'], identifier=n.get('Identifier'), label=name(n),
                         status='added', changes=['added']))
    return rows


def tables(bundle, lang):
    """The older canon retains digests for cited keys, not all table contents."""
    import logic_canon as canon
    from observations.census_areas import CODES
    code = CODES[lang]
    pinned = defaultdict(dict)
    for source in ('strings', 'nibstrings', 'quickhelp'):
        for (unit, locale, key, field), digest in canon.load_index(source).items():
            if locale == code and '#' not in field:
                pinned[unit][key if field == 'value' else key + '#' + field] = digest
    installed = {}
    for unit in pinned:
        path = bundle / unit
        file = path.parent / (code + '.lproj') / path.name
        nib = path.parent / 'Base.lproj' / (path.stem + '.nib')
        if not unit.endswith('.strings'):
            plist, _ = canon.quickhelp_resource(str(bundle), code, unit)
            values = {}
            for key, row in canon.load_plist(plist).items():
                if not isinstance(row, dict):
                    continue
                local = row.get('_LOCALIZABLE_') or {}
                title, text = local.get('Title') or '', local.get('Text') or ''
                for field, value in [('Title', title), ('Text', text), ('composed', canon.compose_quickhelp(title, text))]:
                    if value:
                        values[key + '#' + field] = value
        elif file.exists():
            values = canon.parse_strings(file.read_bytes(), path=str(file))
        elif code == 'en' and nib.exists():
            import nibarchive
            values = dict(canon._nib_localizable_pairs(nibarchive.parse(nib.read_bytes()), unit))
        else:
            values = {}
        installed[unit] = {k: canon.short_digest(v) for k, v in values.items()}
    return dict(pinned), installed


def table_changes(old, new, complete):
    for unit in sorted(old.keys() | new.keys()):
        a, b = old.get(unit, {}), new.get(unit, {})
        for key in sorted(a.keys() | b.keys() if complete else a):
            if a.get(key) != b.get(key):
                yield dict(table=unit, key=key, status='removed' if key not in b else
                           'added' if key not in a else 'changed')


def compare_files(before, after, bundle=None):
    old, new = [json.loads(p.read_text()) for p in (before, after)]
    if 'logic' not in old:
        # The original i18n dump.py stopped at these depths.
        for path, node in flatten(new).items():
            if path.count('/') == {'menus': 5, 'window': 14}.get(path.split('/')[0]):
                node['c'] = []
    redact(old)
    redact(new)
    baseline = old.get('logic') or declared_logic(locale_labels.SWIFT)
    print(old['lang'], baseline, '->', new['logic'])
    rows = report(old, new)
    for row in rows:
        print(row['status'], row['path'], row['role'], row['identifier'] or '-', repr(row['label']),
              ','.join(row['changes']), row.get('now',''), repr(row.get('current','')))
    product = control_report(old, new, rows)
    for key, record in product.items():
        print(record['status'], key, record['before'], '->', record['after'])
    changes = None
    previous, current = (p.parent / 'comparisons' / (p.stem + '.tables.json') for p in (before, after))
    current.parent.mkdir(exist_ok=True)
    if bundle:
        pinned, installed = tables(bundle, new['lang'])
        current.write_text(json.dumps(installed, ensure_ascii=False))
    if current.exists() and (previous.exists() or bundle and baseline == declared_logic(locale_labels.SWIFT)):
        prior = json.loads(previous.read_text()) if previous.exists() else pinned
        changes = list(table_changes(prior, json.loads(current.read_text()), previous.exists()))
        print('tables:', sum(map(len, prior.values())), 'keys compared,', len(changes), 'differences')
        for change in changes:
            print(change['status'], change['table'], repr(change['key']))
    else:
        print('tables: unobserved')
    dest = current.parent / (after.stem + '.diff.json')
    dest.write_text(json.dumps(dict(before=baseline, after=new['logic'], controls=rows, product=product, tables=changes), ensure_ascii=False, indent=2))
    print(dict(Counter(r['status'] for r in rows)), dest)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('before', type=Path)
    parser.add_argument('after', type=Path)
    args = parser.parse_args()
    compare_files(args.before, args.after)
