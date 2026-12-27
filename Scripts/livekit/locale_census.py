#!/usr/bin/env python3
"""Capture the frontmost disposable Logic fixture, already open in the requested language.
Use the same project with a populated audio insert and a send in each run. For the
width probe narrow it before invocation. Never start a server, insert a plug-in or save.
"""
import argparse
from contextlib import contextmanager, nullcontext
import json
from pathlib import Path
import sys
import tempfile
import time

from recipe_runner import Live, LOCALES, REPO, wait_for
from probe_1921 import view_kind
sys.path.insert(0, str(REPO / 'Scripts'))
from logic_build_diff import compare_files
from release_pipeline import driving_logic, prepare_logic, close_fixture


def require(value, message):
    if not value:
        raise RuntimeError(message)
    return value


class Census(Live):
    def snapshot(self, root, depth=0):
        require(depth < 40, 'AX depth exceeded')
        data = {}
        for key in ('Role', 'Subrole', 'Identifier', 'Title', 'Description', 'Help', 'Value',
                    'ValueDescription', 'RoleDescription', 'Enabled', 'Selected'):
            value = self.get(root, 'AX'+key)
            if isinstance(value, (str, int, float)):
                data[key] = value
        require(data.get('Role'), 'unreadable AX node')
        for field in ('Title', 'Description', 'Value', 'ValueDescription', 'Help'):
            if isinstance(data.get(field), str):
                data[field] = data[field].replace(self.project, '<project>')
        if data.get('Identifier') in ('_openRecentDocument:', '_recentItemRequested:'):
            data['Title'] = '<project>'
        frame = self.ax.frame(root)
        data['w'] = round(frame[2]) if frame else None
        data['c'] = [self.snapshot(c, depth+1) for c in self.ax.children(root)]
        return data

    def press(self, element, action='AXPress'):
        require(self.front() == self.L.LOGIC_BUNDLE and self.app() == self.owner, 'lost Logic')
        self.ax.perform(element, action)

    def matching(self, element, attr, key):
        text = (self.get(element, 'AX'+attr) or '').replace('\xa0', ' ').casefold()
        row = self.labels[key]
        names = [s.replace('\xa0',' ').casefold() for s in [row['canonical'], *row['variants']]]
        if row['match'] == 'prefix':
            return text.startswith(tuple(names))
        return text.strip() in names

    def control(self, root, role, key, attr='Description'):
        result, = [e for e, _ in self.ax.walk(root, 16)
                   if self.get(e, 'AXRole') == role and self.matching(e, attr, key)]
        return result

    @contextmanager
    def visible(self, button):
        require(button is not None, 'missing toggle')
        def state():
            return self.get(button, 'AXValue')
        before = state()
        require(before in (0, 1), 'unknown toggle state')
        try:
            if not before:
                self.press(button)
                require(wait_for(state, bool, 2), 'pane did not open')
                time.sleep(.25)
            yield
        finally:
            if not before and state() == 1:
                self.press(button)
                require(wait_for(state, lambda v: v == 0, 2) == 0, 'pane did not close')

    def windows(self):
        result = list(require(self.get(self.owner, 'AXWindows'), 'no windows'))
        for w in list(result):
            for e in list(self.get(w, 'AXSheets') or []) + self.ax.children(w):
                if self.get(e, 'AXRole') == 'AXSheet' and e not in result:
                    result.append(e)
        return result

    @contextmanager
    def opened(self, action):
        before = self.windows()
        def added():
            return [w for w in self.windows() if w not in before]
        action()
        window, = wait_for(added, bool, 4)
        try:
            time.sleep(.35)
            yield window
        finally:
            if window in added():
                close = self.get(window, 'AXCloseButton')
                if close is not None and not self.get(window, 'AXModal'):
                    self.press(close)
                else:
                    self.dismiss(window)
                require(not wait_for(added, lambda v: not v, 3), 'window not restored')

    @contextmanager
    def popup(self, button, parent):
        def menus():
            return [e for root in (button, parent, self.owner) for e in self.ax.children(root)
                    if self.get(e, 'AXRole') == 'AXMenu']
        require(not menus() and not self.popup_windows(), 'popup already open')
        self.press(button)
        roots = wait_for(menus, bool, 2)
        if not roots:
            self.press(button, 'AXCancel')
            raise RuntimeError('popup not exposed to AX')
        menu, = roots
        try:
            yield menu
        finally:
            if menu in menus():
                self.press(menu, 'AXCancel')
            require(not wait_for(menus, lambda v: not v, 2), 'menu remained open')

    def menu(self, key, under=None):
        def matches(e):
            if key == 'newTracksMenuItem':
                return self.get(e, 'AXTitle') == self.plan['menu_titles'][key][self.lang]
            return self.matching(e, 'Title', key)
        bar = self.get(self.owner, 'AXMenuBar')
        found = []
        for e, _ in self.ax.walk(bar, 8):
            if self.get(e, 'AXRole') != 'AXMenuItem' or not matches(e):
                continue
            if key == 'colorsWindowMenuItem' and self.get(e, 'AXIdentifier') != 'globalMenuItemCall:':
                continue
            parents = under if isinstance(under, tuple) else (under,)
            if under and not any(self.matching(self.get(self.get(e, 'AXParent'), 'AXParent'), 'Title', k)
                                 for k in parents):
                continue
            found.append(e)
        item, = found
        require(not self.ax.children(item), key)
        self.press(item)

    def plugin(self, output, window):
        def view():
            switch = self.control(window, 'AXMenuButton', 'pluginWindowViewSwitcher')
            nodes = [e for e, _ in self.ax.walk(window, 12)]
            tables = [e for e in nodes if self.get(e, 'AXRole') == 'AXTable']
            rows = sum(len(self.get(t, 'AXRows') or []) for t in tables)
            sliders = sum(bool(self.get(e, 'AXDescription')) for e in nodes if self.get(e, 'AXRole') == 'AXSlider')
            return switch, view_kind(self.L, self.get(switch, 'AXValue'), self.get(switch, 'AXTitle'),
                                     len(tables), rows, sliders)
        def change(kind):
            with self.popup(view()[0], window) as menu:
                self.press(self.control(menu, 'AXMenuItem', 'pluginWindow'+kind+'ViewMenuItem', 'Title'))
                time.sleep(.6)
            require(view()[1] == kind, 'plug-in view did not change')
        before = view()[1]
        output['plugin_'+before] = self.snapshot(window)
        try:
            other = 'Controls' if before == 'Editor' else 'Editor'
            change(other)
            output['plugin_'+other] = self.snapshot(window)
        finally:
            if view()[1] != before:
                change(before)

    def mixer(self, output):
        area, = self.project_mixers(self.window())
        strips = [s for s in self.ax.children(area) if self.get(s, 'AXRole') == 'AXLayoutItem']
        for strip in strips:
            children = self.ax.children(strip)
            slots = dict(zip(self.slot_kinds(children), children))
            if all(k in slots for k in ('input', 'output', 'send')):
                break
        else:
            raise RuntimeError('need audio strip with input, output and send')
        output['strip'] = self.snapshot(strip)
        for kind in ('input', 'output', 'send'):
            with self.popup(slots[kind], area) as menu:
                output['strip_'+kind] = self.snapshot(menu)
        # An assigned send exposes mode and removal items in its list button.
        for strip in strips:
            for group in self.ax.children(strip):
                kids = self.ax.children(group)
                if (self.get(group, 'AXRole') == 'AXGroup' and len(kids) == 2
                        and [self.get(k, 'AXRole') for k in kids] == ['AXCheckBox', 'AXButton']
                        and self.L.matches(self.get(kids[0], 'AXDescription'), 'pluginBypassControl')):
                    with self.popup(kids[1], area) as menu:
                        output['strip_send_mode'] = self.snapshot(menu)
                    break
            if 'strip_send_mode' in output:
                break
        for strip in strips:
            for group in self.ax.children(strip):
                buttons = [b for b in self.ax.children(group) if self.get(b, 'AXRole') == 'AXButton']
                opens = [b for b in buttons if self.matching(b, 'Description', 'pluginSlotOpenControl')]
                lists = [b for b in buttons if self.matching(b, 'Description', 'pluginSlotListControl')]
                if len(opens) == len(lists) == 1:
                    with self.popup(lists[0], area) as menu:
                        output['strip_plugins'] = self.snapshot(menu)
                    with self.opened(lambda: self.press(opens[0])) as window:
                        self.plugin(output, window)
                    return
        raise RuntimeError('need an existing audio insert')

    def panels(self, output):
        import Quartz
        def assignments():
            require(self.front() == self.L.LOGIC_BUNDLE, 'lost focus')
            for down in (True, False):
                event = Quartz.CGEventCreateKeyboardEvent(None, 40, down)
                Quartz.CGEventSetFlags(event, Quartz.kCGEventFlagMaskAlternate)
                Quartz.CGEventPostToPid(self.L.logic_pid(), event)
        with self.opened(assignments) as window:
            output['key_commands'] = self.snapshot(window)
        for step in self.plan['steps']:
            if step['id'] in ('new_tracks', 'bounce', 'export_all_tracks_as_audio_files'):
                spec, = step['open']
                with self.opened(lambda: self.menu(spec['label'], spec.get('under'))) as window:
                    output[step['id']] = self.snapshot(window)
        colors = [w for w in self.windows() if self.matching(w, 'Title', 'trackColorWindow')]
        with (nullcontext(colors[0]) if colors else self.opened(lambda: self.menu('colorsWindowMenuItem', ('viewMenuBar', 'windowMenuBar')))) as window:
            output['color'] = self.snapshot(window)

    def host_release(self):
        app = self.AppKit.NSRunningApplication.runningApplicationWithProcessIdentifier_(self.L.logic_pid())
        self.bundle = Path(app.bundleURL().path())
        info = self.AppKit.NSBundle.bundleWithURL_(app.bundleURL()).infoDictionary()
        return dict(app='Logic Pro', version=info['CFBundleShortVersionString'], build=info['CFBundleVersion'])

    def collect(self, lang, passive=False):
        self.owner = self.app()
        require(passive or self.front() == self.L.LOGIC_BUNDLE, 'Logic must be frontmost')
        self.lang = self.locale()
        require(self.lang == lang and not self.overlays(), 'wrong locale or blocking UI')
        self.plan = json.loads((REPO/'Scripts/observations/nav-plan.json').read_text())
        logic = self.host_release()
        window = self.window()
        title = require(self.get(window, 'AXTitle'), 'missing project title')
        project = require(title.rpartition(' - ')[0], 'unknown project title format')
        self.project = require(project.removesuffix('.logicx'), 'empty project name')
        output = dict(lang=lang, logic=logic, menus=self.snapshot(self.get(self.owner, 'AXMenuBar')))
        if passive:
            output['window'] = self.snapshot(window)
            return json.dumps(output, ensure_ascii=False)
        with self.visible(self.pane('inspector')), self.visible(self.pane('mixer')):
            output['window'] = self.snapshot(window)
            self.mixer(output)
        with self.visible(self.control(window, 'AXCheckBox', 'browserMenuItem')):
            output['browser'] = self.snapshot(window)
        for pane in ('browsers', 'library'):
            with self.visible(self.pane(pane)):
                output[pane] = self.snapshot(window)
        with self.visible(self.control(window, 'AXCheckBox', 'tracksAutomationButtonHelp', 'Help')):
            output['automation'] = self.snapshot(window)
        with self.visible(self.pane('listEditors')):
            event, active = self.event_tabs()
            require(active is not None, 'no selected list')
            tabs = [e for e in self.ax.children(self.get(event, 'AXParent')) if self.get(e, 'AXRole') == 'AXRadioButton']
            try:
                for i, tab in enumerate(tabs):
                    if not self.get(tab, 'AXValue'):
                        self.press(tab)
                        time.sleep(.35)
                    require(self.get(tab, 'AXValue'), 'tab did not open')
                    output['events' if tab == event else f'list_{i}'] = self.snapshot(window)
            finally:
                if not self.get(active, 'AXValue'):
                    self.press(active)
        with self.popup(self.control(window, 'AXPopUpButton', 'displayModePopupLabel'), window) as menu:
            output['display'] = self.snapshot(menu)
        markers = [w for w in self.windows() if (self.get(w, 'AXTitle') or '').endswith(
            tuple(self.L.label('markerListWindowTitle')[1]))]
        with (nullcontext(markers[0]) if markers else self.opened(lambda: self.menu('openMarkerListMenuItem'))) as marker:
            output['marker'] = self.snapshot(marker)
            with self.popup(self.control(marker, 'AXMenuButton', 'markerListEditMenuButton'), marker) as menu:
                output['marker_edit'] = self.snapshot(menu)
        self.panels(output)
        return json.dumps(output, ensure_ascii=False)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--binary', required=True)
    parser.add_argument('--out', type=Path, required=True)
    parser.add_argument('--locale', choices=LOCALES, required=True)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--prepare', action='store_true', help='Open and close an owned release fixture copy')
    parser.add_argument('--compare-build', type=Path, help='Compare with this earlier JSON after capture')
    mode.add_argument('--passive', action='store_true', help='Only read the existing window and menus')
    args = parser.parse_args()
    dest = args.out / (args.locale+'.json')
    if args.compare_build and (not args.compare_build.is_file() or args.compare_build.resolve() == dest.resolve()):
        parser.error('provide a separate existing baseline')
    with driving_logic('locale census'), tempfile.TemporaryDirectory() as scratch:
        start = time.monotonic()
        it = Census(args.binary, Path(scratch), False)
        with it.record:
            if args.prepare:
                prepare_logic()
            try:
                data = it.collect(args.locale, args.passive)
            finally:
                if args.prepare:
                    close_fixture()
        args.out.mkdir(parents=True, exist_ok=True)
        dest.write_text(data+'\n')
        print(args.locale, round(time.monotonic()-start, 1), 'seconds')
    if args.compare_build:
        compare_files(args.compare_build, dest, it.bundle)


if __name__ == '__main__':
    main()
