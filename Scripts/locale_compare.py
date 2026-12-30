#!/usr/bin/env python3
"""Offline after swift test --filter LocaleReplayTests. Pass en-US.json and peers.
--narrow FILE is a second capture of one of those peers. --history replays old labels.
"""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unicodedata
from collections import defaultdict

import locale_labels
from locale_release import declared_logic

ROOT = Path(locale_labels.REPO)
FIELDS = ('Title', 'Description', 'Value', 'ValueDescription', 'Help')
# Restrict common words to their actual lookup. Other labels are discovered from
# English witnesses, retaining the surface, parent, role and attribute of each.
SITES = {
    'newTrackSheetDescription': ('new_tracks', 'AXSheet', 'Description'),
    'createButton': ('new_tracks', 'AXButton', 'Title'),
    'playheadPositionGroupLabel': ('window', 'AXGroup', 'Description'),
    'barSliderLabel': ('window', 'AXSlider', 'Description'),
    'markerListWindowTitle': ('marker', 'AXWindow', 'Title'),
    'markerListDeleteMenuItem': ('marker_edit', 'AXMenuItem', 'Title'),
    'beatsDisplayModeItem': ('display', 'AXMenuItem', 'Title'),
    'trackColorWindow': ('color', 'AXWindow', 'Title'),
    'colorsWindowMenuItem': ('menus', 'AXMenuItem', 'Title'),
    'assignTrackColor': ('menus', 'AXMenuItem', 'Title'),
    'allMIDITracksAsMIDIFileMenuItem': ('menus', 'AXMenuItem', 'Title'),
}
SEND = ('noSendMenuItem', 'postPanMenuItem', 'preFaderMenuItem', 'postFaderMenuItem', 'independentPanMenuItem')
SITES.update({k: ('strip_send_mode', 'AXMenuItem', 'Title') for k in SEND})
MODES = dict(cancelButton='exact', playheadPositionGroupLabel='exact_strict', barSliderLabel='exact_strict',
             markerListDeleteMenuItem='exact_strict', markerListWindowTitle='suffix')
MODES.update(dict.fromkeys(SEND, 'member'))
OLD = {
    'newTrackSheetDescription': ('de-DE', ['새로운 트랙', '新規トラック']),
    'createButton': ('de-DE', ['생성', '作成']),
    'cancelButton': ('de-DE', ['취소', 'キャンセル']),
    'playheadPositionGroupLabel': ('ja-JP', ['재생헤드 위치', '再生ヘッド位置']),
    'sliderVolumeHint': ('de-DE', ['fader', '볼륨', 'ボリューム', 'Volumen', '音量']),
    'sliderPanHint': ('de-DE', ['panning', '패닝', '밸런스', 'パン', '声像', '相位', '聲像']),
    'mixerEQButton': ('fr-FR', []),
    'beatsDisplayModeItem': ('ja-JP', ['비트', '拍', 'Schläge', 'tiempos', 'temps', 'battiti', 'batidas', '个节拍', '節拍']),
    'markerListWindowTitle': ('de-DE', ['마커 목록', 'マーカーリスト', 'マーカー一覧', 'Liste des marqueurs',
                                             'Markerliste', 'Lista de marcadores', 'Elenco marker',
                                             '标记列表', '標記列表', 'Список меток', 'Lijst met markers']),
    'markerListDeleteMenuItem': ('zh-CN', ['削除', '삭제', 'Löschen', 'Suprimir', 'Supprimer', 'Elimina', '刪除']),
    'noSendMenuItem': ('de-DE', ['센드 없음']),
    'postPanMenuItem': ('de-DE', ['포스트 패닝']),
    'preFaderMenuItem': ('de-DE', ['프리 페이더']),
    'postFaderMenuItem': ('de-DE', ['포스트 페이더']),
    'independentPanMenuItem': ('de-DE', ['독립 패닝']),
}


def flatten(dump):
    nodes = {}
    def visit(path, node):
        if not node['Role']:
            raise ValueError(f'unreadable role at {path}')
        nodes[path] = node
        for i, child in enumerate(node['c']):
            visit(f'{path}/{i}', child)
    for surface, root in dump.items():
        if surface not in ('lang', 'logic'):
            visit(surface, root)
    if not {'window', 'menus'} <= nodes.keys():
        raise ValueError('missing window or menus')
    return nodes


def shape(node):
    return node['Role'], node.get('Identifier'), len(node['c'])


def children(node):
    return tuple(shape(c) for c in node['c'])


def folding(wide, narrow):
    if not 0 < narrow['window']['w'] < wide['window']['w']:
        raise ValueError('width probe needs a narrower window')
    result = {}
    toolbar = next(n.get('RoleDescription') for n in wide['window']['c'] if n['Role'] == 'AXToolbar')
    for path in wide.keys() & narrow.keys():
        a, b = wide[path], narrow[path]
        if (shape(a)[:2] == shape(b)[:2] and a['Role'] in ('AXToolbar', 'AXGroup')
                and (a['Role'] == 'AXToolbar' or toolbar and a.get('RoleDescription') == toolbar)
                and a.get('Description') and a['Description'] == b.get('Description')
                and a.get('w') and b.get('w') and a['w'] > b['w']
                and children(a) != children(b)):
            result[path] = (shape(a)[:2], a['Description'], children(a), children(b))
    return result


def structure(base, other, folds):
    ignored = set()
    issues = []
    for path in sorted(base.keys() | other.keys()):
        if any(path.startswith(p + '/') for p in ignored):
            continue
        a, b = base.get(path), other.get(path)
        left, right = a and shape(a), b and shape(b)
        if (path in folds and a and b and left[:2] == right[:2] == folds[path][0]
                and {children(a), children(b)} == set(folds[path][2:])):
            ignored.add(path)
        elif left != right:
            issues.append(f'{path} structure {left} -> {right}')
            if not a or not b:
                ignored.add(path)
    return issues, ignored


def candidates(nodes):
    scopes = defaultdict(dict)
    for path, node in nodes.items():
        surface = path.split('/')[0]
        for field in FIELDS:
            text = node.get(field)
            if surface == 'new_tracks' and node['Role'] == 'AXButton':
                if field != 'Title':
                    continue
                text = node.get('Title', node.get('Description'))
            if isinstance(text, str) and text.strip():
                parent = path.rpartition('/')[0]
                if surface == 'new_tracks' and node['Role'] == 'AXButton':
                    if path.count('/') > 6:
                        continue
                    parent = surface
                if surface == 'window' and node['Role'] == 'AXGroup' and path.count('/') <= 9:
                    ancestor = '/'.join(path.split('/')[:2])
                    if nodes[ancestor]['Role'] == 'AXToolbar':
                        parent = ancestor
                scopes[surface, parent, node['Role'], field][path] = text
    return scopes


def oracle(queries):
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / 'queries'
        path.write_text(json.dumps(queries, ensure_ascii=False))
        subprocess.run(['swift', 'test', '--skip-build', '--filter', 'localeComparisonBatch'],
                       cwd=ROOT, env=dict(os.environ, LOCALE_BATCH=str(path)), check=True)
        result = json.loads(Path(str(path)+'.out').read_text())
        return {k: set(v) for k, v in result['labels'].items()} | result['numbers']


def matches(labels, scopes, history):
    # Broad index only. Swift decides matches, including exactStrict, prefix and templates.
    words = {s for groups in scopes.values() for values in groups.values() for s in values.values()}
    def index_key(text):
        return unicodedata.normalize('NFC', text.replace('\xa0', ' ').strip().casefold())
    index = defaultdict(list)
    for text in words:
        index[index_key(text)].append(text)
    queries = {}
    for name, row in labels.items():
        mode = MODES.get(name, row['match'])
        names = [row['canonical'], *row['variants']]
        if history and name in OLD:
            names.extend(OLD[name][1])
        if mode in ('exact', 'exact_strict', 'member'):
            texts = [t for s in names for t in index.get(index_key(s), [])]
        elif mode in ('contains', 'prefix'):
            fragments = {index_key(s) for s in names}
            texts = [t for k, group in index.items() if any(s in k for s in fragments) for t in group]
        else:
            texts = list(words)
        queries[name] = dict(canonical=row['canonical'], variants=row['variants'], mode=mode, texts=list(set(texts)))
        if history and name in OLD:
            queries['old.'+name] = dict(queries[name], variants=OLD[name][1])
    queries['duration'] = dict(canonical='', variants=[], mode='duration',
                               texts=[s for s in words if re.search(r'\d', s)])
    for mode in ('level', 'rate', 'display'):
        queries[mode] = dict(canonical='', variants=[], mode=mode,
                             texts=[s for s in words if re.match(r'^\s*[-+−]?\d', s)])
    return oracle(queries)


def compare(dumps, narrow=None, history=False):
    labels = locale_labels.load_json()['labels']
    evidence = {key: {(r.get('role'), r.get('attribute')) for r in row.get('provenance', {}).values()
                      if r.get('role') and r.get('attribute')} for key, row in labels.items()}
    trees = {d['lang']: flatten(d) for d in dumps}
    if len(trees) != len(dumps) or 'en-US' not in trees or len(trees) < 2:
        raise ValueError('need English and distinct peers')
    reference = declared_logic(locale_labels.SWIFT)
    version = dumps[0].get('logic', reference)
    for d in dumps + ([narrow] if narrow else []):
        if d.get('logic', reference) != version:
            raise ValueError(f"{d['lang']} release differs from {version}")
    # Compare measured control widths only at places shared by all languages.
    common = set.intersection(*(set(tree) for tree in trees.values()))
    controls = [p for p in common if p.startswith('window/') and all(
        n.get('w') and not n['c'] and (n.get('Title') or n.get('Description'))
        and shape(n) == shape(trees['en-US'][p]) for n in (tree[p] for tree in trees.values()))]
    if controls:
        widths = {lang: sum(tree[p]['w'] for p in controls) for lang, tree in trees.items()}
        print('common control widths', widths, 'narrow probe candidate', max(widths, key=widths.get))
    folds = folding(trees[narrow['lang']], flatten(narrow)) if narrow else {}
    print('width folds', {p: f[1] for p,f in folds.items()})
    base = trees['en-US']
    scopes = {k: candidates(v) for k, v in trees.items()}
    hits = matches(labels, scopes, history)
    seen, caught, issues = set(), set(), []
    if narrow:
        errors, _ = structure(trees[narrow['lang']], flatten(narrow), folds)
        issues.extend(f"narrow {narrow['lang']} {e}" for e in errors)
    english = scopes['en-US']
    lookup = defaultdict(list)
    for name in labels:
        for text in hits[name]:
            lookup[text].append(name)
    for locale, tree in trees.items():
        if locale == 'en-US':
            continue
        errors, ignored = structure(base, tree, folds)
        for scope, values in english.items():
            surface, parent, role, field = scope
            if any(parent == p or parent.startswith(p + '/') for p in ignored):
                continue
            peer = scopes[locale].get(scope, {})
            for name in {n for t in values.values() for n in lookup[t]}:
                if name in SITES and SITES[name] != (surface, role, field):
                    continue
                if name not in SITES and evidence[name] and (role, field.lower()) not in evidence[name]:
                    continue
                if name.startswith(('sliderVolume','sliderPan')) and (role, field) != ('AXSlider', 'Description'):
                    continue
                if name == 'mixerEQButton' and (role, field) != ('AXButton', 'Description'):
                    continue
                if name.endswith(('MenuItem','MenuBar')) and role not in ('AXMenuItem','AXMenuBarItem'):
                    continue
                if field == 'Help' and 'help' not in name.lower():
                    continue
                seen.add(name)
                expected = {p for p,t in values.items() if t in hits[name]}
                found = {p for p,t in peer.items() if t in hits[name]}
                if expected != found or len(expected) != 1:
                    errors.append(f'{name} {field} {sorted(expected)} -> {sorted(found)} '
                                  f'{[peer.get(p) for p in sorted(expected | found)]}')
                elif (history and name in OLD and OLD[name][0] == locale
                      and (name != 'cancelButton' or surface == 'new_tracks')):
                    if {p for p,t in peer.items() if t in hits['old.'+name]} != expected:
                        if name not in caught:
                            print('old label failed', locale, name, field, sorted(expected),
                                  [peer[p] for p in sorted(expected)])
                        caught.add(name)
            for path, text in values.items():
                actual = peer.get(path)
                if surface == 'bounce' and text in hits['duration']:
                    mode = 'duration'
                elif field in ('Value', 'ValueDescription', 'Title') and re.fullmatch(
                        r'\s*[-+−]?\d+(?:[.,]\d+)?\s*[%°A-Za-z]*\s*', text):
                    if surface == 'bounce' and 'khz' in text.lower():
                        mode = 'rate'
                    elif 'db' in text.lower() or role == 'AXSlider' and surface == 'strip':
                        mode = 'level'
                    else:
                        mode = 'display'
                else:
                    continue
                if text == actual:
                    continue
                ok = text in hits[mode] and hits[mode].get(actual) == hits[mode][text]
                print(locale, path, field, repr(text), '->', repr(actual), mode, ok)
                if not ok:
                    errors.append(f'{path} {mode} changed or rejected {text!r} -> {actual!r}')
        issues.extend(f'{locale} {e}' for e in errors)
    if 'strip_send' in base and 'strip_send_mode' not in base:
        issues.append('stay live: fixture lacks an assigned send menu')
    for name, (surface, _, _) in SITES.items():
        if surface in base and name not in seen:
            issues.append(f'en-US {surface}: missing {name}')
    print('English witnesses', len(seen), 'of', len(labels), 'unwitnessed:', ' '.join(sorted(labels.keys()-seen)))
    if history:
        print('old labels caught:', ' '.join(sorted(caught)))
        issues.extend('stay live: '+name for name in sorted(OLD.keys()-caught))
    return issues


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('files', nargs='+', type=Path)
    parser.add_argument('--narrow', type=Path)
    parser.add_argument('--history', action='store_true')
    args = parser.parse_args()
    issues = compare([json.loads(p.read_text()) for p in args.files],
                     args.narrow and json.loads(args.narrow.read_text()), args.history)
    for error in issues:
        print(error)
    return int(bool(issues))


if __name__ == '__main__':
    raise SystemExit(main())
