#!/usr/bin/env python3
"""Explicit write probe. Use a disposable stereo audio fixture with all full insert
rows occupied, one short empty row and no ChromaVerb. Never called by the census.
"""
from datetime import datetime, timezone
import json
from pathlib import Path
import tempfile

from locale_census import Census, require, wait_for
from release_pipeline import (driving_logic, prepare_logic, close_fixture, fixture_record,
                              created_by_pipeline, front_document_path)
from recipe_runner import uses_logic13_behavior, checkbox
from probe_slot_kinds import positional, norm, ANCHORS


def measure(it):
    it.owner = it.app()
    host = it.host_release()
    require(uses_logic13_behavior(host['version']), 'requires Logic 13 or newer')
    record = json.loads(fixture_record().read_text())
    it.copy = Path(record['path']).resolve()

    def owned():
        require(created_by_pipeline(record) and it.read_document_count() == 1
                and Path(front_document_path()).resolve() == it.copy
                and it.host_release() == host and it.app() == it.owner, 'lost disposable project')

    owned()
    area = it.mixer_area()
    entries = list(it.named_strips(area))
    names = [name for name, _ in entries]
    target, strip = entries[0]
    require(target and names.count(target) == 1, 'ambiguous target strip')

    def chain():
        owned()
        # Logic can rebuild the strip after insertion.
        current = list(it.named_strips(it.mixer_area()))
        require([name for name, _ in current] == names, 'strip order changed')
        children = it.ax.children(current[0][1])
        rows = [dict(Role=it.get(c, 'AXRole'), Description=it.get(c, 'AXDescription'),
                     children=[dict(Role=it.get(b, 'AXRole')) for b in it.ax.children(c)]) for c in children]
        kinds = require(positional(rows), 'incomplete strip classification')
        # The classifier accounts for every occupied audio slot as an insert bar
        # followed by its group. Never infer occupancy from the Open child alone.
        slots = []
        for i, row in enumerate(rows):
            if row['Role'] != 'AXButton' or norm(row['Description']) not in ANCHORS['bar']:
                continue
            group = children[i+1]
            buttons = it.ax.children(group)
            def controls(role, key):
                return [b for b in buttons if it.get(b, 'AXRole') == role
                        and it.L.matches(it.get(b, 'AXDescription'), key)]
            bypass, = controls('AXCheckBox', 'pluginBypassControl')
            require(len(controls('AXButton', 'pluginSlotOpenControl')) == 1, 'unreadable insert')
            frame = require(it.ax.frame(group), 'missing insert position')
            name = require(rows[i+1]['Description'], 'unnamed insert')
            slots.append(dict(name=name, x=frame[0], y=frame[1], width=frame[2], height=frame[3],
                              bypassValue=checkbox(it.get(bypass, 'AXValue'))))
        slots.sort(key=lambda row: row['y'])
        require(len({row['y'] for row in slots}) == len(slots), 'ambiguous insert positions')
        stubs = [child for child, kind in zip(children, kinds) if kind == 'audioEffect']
        return slots, stubs

    before, stubs = chain()
    require(before and all(row['name'] != 'ChromaVerb' for row in before), 'need occupied inserts')
    x, y, w, h = (before[-1][k] for k in ('x', 'y', 'width', 'height'))
    stub, = stubs
    left, top, width, height = it.ax.frame(stub)
    require(10 <= height < 12 and abs(top-y-h) <= 1 and abs(left-x) <= 2 and abs(width-w) <= 2,
            'no unique clipped append row')
    with it.popup(stub, area) as menu:
        # A plug-in used lately is listed twice: under Recent and in its category.
        plugin = [e for e, _ in it.ax.walk(menu, 8) if it.get(e, 'AXRole') == 'AXMenuItem'
                  and it.get(e, 'AXTitle') == 'ChromaVerb' and it.ax.children(e)][-1]
        leaf = it.control(plugin, 'AXMenuItem', 'pluginFormatStereo', 'Title')
        require(chain() == (before, stubs) and stub in it.ax.children(strip) and it.get(leaf, 'AXEnabled') and not it.ax.children(leaf), 'target changed')
        it.press(leaf)
    def appended(rows):
        # A strip that grows by a row can move all its rows up together (13.0.1).
        if not rows or len(rows) != len(before) + 1 or rows[-1]['name'] != 'ChromaVerb':
            return False
        shift = before[0]['y'] - rows[0]['y']
        return [dict(row, y=row['y'] + shift) for row in rows[:-1]] == before
    after = wait_for(lambda: chain()[0], appended, 5)
    require(appended(after), 'append or prior chain unverified')
    return dict(host, measurement='trailing-row-append', before=before, after=after,
                measuredAt=datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'))


if __name__ == '__main__':
    with driving_logic('measure trailing row'), tempfile.TemporaryDirectory() as scratch:
        it = Census(None, Path(scratch), False)
        with it.record:
            prepare_logic()
            try:
                receipt = measure(it)
            finally:
                close_fixture()
            require(front_document_path() is None, 'fixture still open')
            dest = Path.home()/'Library/Application Support/LogicProMCP/trailing-row.json'
            dest.parent.mkdir(parents=True, exist_ok=True)
            with tempfile.NamedTemporaryFile('w', dir=dest.parent, delete=False) as f:
                json.dump(receipt, f)
            Path(f.name).replace(dest)
            print(dest)
