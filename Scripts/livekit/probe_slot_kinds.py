#!/usr/bin/env python3
"""Offline: --check [--captures DIR]. Live: --binary PATH, or --dump-only [--fixture PROJECT].

Start with no open projects. Live runs leave the disposable copy open for inspection.
The Swift Anchor table and fromHelp rules supply the policy keys and ordering.
The state machine below mirrors byPosition. Both suites replay the same compact
fixtures, including every non-slot, so edits to the grammar need tests in both.
"""
import argparse
import json
import re
import shutil
import sys
import subprocess
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SWIFT = (ROOT / "Sources/LogicProMCP/Accessibility/AXLogicProElements+StripSlots.swift").read_text()
LABELS = json.loads((ROOT / "docs/locale/ui-labels.json").read_text())["labels"]


def norm(text):
    return (text or "").replace("\xa0", " ").strip().casefold()


def words(key):
    label = LABELS[key]
    return {norm(x) for x in [label["canonical"], *label["variants"]]}


ANCHORS = {name: words(key) for name, key in re.findall(
    r"static let (\w+) = AXLocalePolicy\.(\w+)", SWIFT.split("enum Anchor {")[1].split("}")[0])}
HELP = [(words(key), kind) for key, kind in re.findall(
    r"AXLocalePolicy\.(\w+)\.containsAny\(in: text\) \{ return \.(\w+)", SWIFT)]
if len(HELP) != 6 or len(ANCHORS) != 14:
    raise RuntimeError("review the Swift classifier before probing")


# StripSlot cases are classifier results, independent of localized UI words.
OTHER, OUTPUT = "other", "output"
BUTTONS = re.findall(r"Anchor\.(\w+)", SWIFT.split("static let buttons = [")[1].split("]")[0])


def truth(row):
    text = norm(row.get("Help"))
    return next((kind for labels, kind in HELP if any(t in text for t in labels)), OTHER)


INDICATORS = words("mixerLibraryIndicator")
METERS = words("mixerGainReductionMeterControl")


def positional(rows):
    """Ignore Help completely. A rejected strip yields no candidate at any position."""
    offsets = [i for i, row in enumerate(rows) if not (
        row.get("Role") == "AXButton" and norm(row.get("Description")).split(",", 1)[0].strip() in INDICATORS)]
    ordered = ordered_slots([rows[i] for i in offsets])
    if ordered is None:
        return None
    result = [OTHER] * len(rows)
    for i, kind in zip(offsets, ordered):
        result[i] = kind
    return result


def ordered_slots(rows):
    n = len(rows)
    kinds = [OTHER] * n

    def at(i, key=None, role="AXButton"):
        return (i < n and rows[i].get("Role") == role
                and (key is None or norm(rows[i].get("Description")) in ANCHORS[key]))

    def anchor(i):
        return (at(i, "knob", "AXSlider") or at(i, "assign", "AXSlider")
                or any(at(i, k) for k in BUTTONS))

    def endpoint(i):
        return at(i) and norm(rows[i].get("Description")) and not anchor(i)

    def empty_instrument(i):
        return at(i, "instrument") or at(i, "instrumentShort")

    starts = [j for j in range(n) if at(j, "group", "AXPopUpButton")]
    if len(starts) != 1:
        return None
    start, = starts
    bounce = [j for j in range(n) if at(j, "bounce")]
    dim = [j for j in range(n) if at(j, "dim")]
    if any(anchor(j) and j not in bounce + dim for j in range(start)):
        return None
    i = start + 1
    if i == n:
        return kinds if not bounce and len(dim) == 1 and sum(r.get("Role") == "AXSlider" for r in rows) == 1 else None
    if dim:
        return None
    if at(i, "assign"):
        return kinds if (not bounce and i+4 == n and at(i+1, "assign", "AXSlider")
                         and at(i+2, "assign") and at(i+3, "assign", "AXSlider")) else None
    eq = [j for j in range(n) if at(j, "eq")]
    if len(eq) != 1 or eq[0] <= i or any(anchor(j) for j in range(eq[0]+1, n)):
        return None
    tail = eq[0] + 1
    if at(tail) and norm(rows[tail].get("Description")) in METERS:
        tail += 1
    if tail != n and not (tail + 1 == n and at(tail)):
        return None
    routed = not at(i, "audio")
    if len(bounce) != int(not routed) or any(j >= start for j in bounce):
        return None
    if routed:
        if not endpoint(i) or not at(i+1, "send"):
            return None
        kinds[i] = OUTPUT
        i += 1
        while at(i, "send"):
            kinds[i] = "send"
            i += 1
        first = i
        while at(i, role="AXGroup"):
            if [c.get("Role") for c in rows[i].get("children", [])] != ["AXCheckBox", "AXButton"]:
                return None
            i += 1
        for _ in range(first, i):
            if not at(i, "knob", "AXSlider"):
                return None
            kinds[i] = "sendLevel"
            i += 1
    if not at(i, "audio"):
        return None
    while at(i, "audio"):
        kinds[i] = "audioEffect"
        i += 1

    while at(i, "bar"):
        if not at(i+1, role="AXGroup"):
            return None
        i += 2
    if at(i, "mode"):
        if not (endpoint(i+1) if routed else at(i+1, "mastering")):
            return None
        if routed:
            kinds[i+1] = "input"
        i += 2
    else:
        # A software instrument's strip: see byPosition.
        if not routed:
            return None
        if at(i, role="AXGroup") and empty_instrument(i+1):
            i += 1
        drawn = at(i, role="AXGroup") or empty_instrument(i)
        if drawn:
            i += 1
        if at(i, "midi"):
            kinds[i] = "midiEffect"
            i += 1
        elif not drawn:
            return None
    return kinds if i == eq[0] else None


def compare(view, strips, reference=None, dump=False):
    equal = refused = wrong = rejected = slots = 0
    if not strips or (reference is not None and len(strips) != len(reference)):
        raise ValueError("empty or unaligned strip capture")
    for k, rows in enumerate(strips):
        actual = positional(rows)
        rejected += actual is None
        if dump:
            print(view, k, "refused" if actual is None else
                  {i: v for i, v in enumerate(actual) if v != OTHER})
            continue
        source = reference[k] if reference is not None else rows
        if len(source) != len(rows) or not any(r.get("Help") for r in source):
            raise ValueError(f"strip {k} lacks aligned English truth")
        for i, row in enumerate(source):
            expected = truth(row)
            slots += expected != OTHER
            if actual is None:
                refused += expected != OTHER
            elif actual[i] != expected:
                wrong += 1
                print(view, "WRONG strip", k, "child", i, expected, "got", actual[i])
            elif expected != OTHER:
                equal += 1
    if not dump:
        print(f"{view}: strips={len(strips)} slots={slots} equal={equal} refused={refused} "
              f"WRONG={wrong} refused_strips={rejected}")
    return wrong, rejected


def capture(path):
    data = json.loads(path.read_text())
    if isinstance(data[0], list):
        return [[dict(zip(("Role", "Description", "Help"), r)) for r in s] for s in data]
    return [s["children"] for s in data if norm(s.get("in")) in words("mixerNamedElement") and s["item"]["Role"] == "AXLayoutItem"]


def unchanged_stack_refusal(reply, before, after):
    return (reply.get("state") == "C" and reply.get("write_attempted") is False
            and reply.get("safe_to_retry") is True and before == after and bool(before)
            and all(h["selected"] is not None and h["children"] and all(c[0] for c in h["children"])
                    for h in before))


def residual_folder(reply, names, visible):
    stack = reply.get("stack") or {}
    return (reply.get("reason") == "created_stack_mismatch" and reply.get("state") == "C"
            and reply.get("write_attempted") is True and stack.get("kind") == "folder"
            and stack.get("collapsed") is True and stack.get("header_index") == 2
            and stack.get("members") == names[2:4] and bool(stack.get("header"))
            and stack["header"] not in names and visible == names[:2]+[stack["header"]]+names[4:])


def stack_routes(it, stage):
    rows = [{key: strip[key] for key in ("name", "input", "output", "sends")} for strip in it.strips()]
    it.note(stack_routes=stage, rows=rows)
    return rows


def check(directory):
    names = list("abcdef")
    mismatch = dict(reason="created_stack_mismatch", state="C", write_attempted=True,
                    stack=dict(kind="folder", collapsed=True, header_index=2, header="X", members=list("cd")))
    assert residual_folder(mismatch, names, list("abXef"))
    assert not residual_folder(mismatch, names, list("abXfe"))
    assert not residual_folder(dict(mismatch, write_attempted=False), names, list("abXef"))
    assert not residual_folder(dict(mismatch, stack=dict(mismatch["stack"], members=list("dc"))), names, list("abXef"))
    rail = [dict(selected=True, children=[["AXTextField", "Probe track 1", None]])]
    refusal = dict(state="C", write_attempted=False, safe_to_retry=True)
    assert unchanged_stack_refusal(refusal, rail, rail)
    assert not unchanged_stack_refusal(dict(refusal, write_attempted=True), rail, rail)
    assert not unchanged_stack_refusal(dict(refusal, safe_to_retry=False), rail, rail)
    assert not unchanged_stack_refusal(refusal, rail, [])
    assert not unchanged_stack_refusal(refusal, [], [])
    baseline = None
    for locale in ("en-US", "it-IT"):
        compact = capture(ROOT / f"Tests/Fixtures/AX/logic-13-strip-{locale}.json")
        path = directory / f"{locale}.json"
        rows = capture(path) if path.exists() else compact
        if len(rows) != 9 or sum(map(len, rows)) != 174:
            raise ValueError("unexpected project shape")
        if baseline is None:
            baseline = rows
        else:
            require(not any(r.get("Help") for strip in rows for r in strip), "unexpected Italian Help")
            require([[r["Role"] for r in s] for s in rows] == [[r["Role"] for r in s] for s in baseline],
                    "misaligned capture roles")
        for title, sample in [(str(path.name), rows), (locale + " fixture", compact)]:
            if compare(title, sample, baseline) != (0, 0):
                return 1
            if locale == "en-US" and [[truth(r) for r in s] for s in sample] != [[truth(r) for r in s] for s in baseline]:
                raise ValueError("fixture dropped evidence")
    audio = baseline[0]
    i = next(i for i, row in enumerate(audio) if truth(row) == OUTPUT)
    for j in range(i-1, i+6):
        if positional(audio[:j] + audio[j+1:]) is not None:
            raise ValueError(f"accepted hidden anchor {j}")
    group = dict(Role="AXGroup", children=[dict(Role="AXCheckBox"), dict(Role="AXButton")])
    knob = dict(Role="AXSlider", Description=LABELS["mixerSendKnob"]["canonical"],
                Help=LABELS["sendLevelKnobHelpKeyword"]["canonical"])
    occupied = [audio[:i+2] + [group]*n + [knob]*n + audio[i+2:] for n in (1, 2)]
    knobless = occupied[1][:i+5] + occupied[1][i+6:]
    require(positional(knobless) is None, "unpaired send")
    require(positional(audio[:i] + audio[i+2:]) is None, "hidden output and sends")
    require(positional(audio[:i] + [audio[i+1], audio[i]] + audio[i+2:]) is None, "wrong order")
    for k, anchor in [(7, "bounce"), (8, "dim"), (4, "eq")]:
        require(positional([r for r in baseline[k] if norm(r.get("Description")) not in ANCHORS[anchor]]) is None,
                f"missing {anchor}")
    # recinsp.log (bin24), 17.28, 21.61 and 23.43 seconds.
    snapshots = capture(ROOT / "Tests/Fixtures/AX/logic-13-inspector-it-IT.json")
    require(len(snapshots) == 3, "missing Inspector order")
    for snapshot in snapshots:
        expected = {"Uscita stereo": OUTPUT, "pulsante invia": "send", "plugin audio": "audioEffect",
                    "Plugin MIDI": "midiEffect"}
        require(positional(snapshot) == [expected.get(r["Description"], OTHER) for r in snapshot], "Inspector order")
        for j, row in enumerate(snapshot):
            if row["Description"].startswith("indicatore libreria,"):
                changed = snapshot.copy()
                changed[j] = dict(row, Description="indicatore libreria extra, Piano")
                require(positional(changed) is None, f"unknown button at {j}")
    # probe_2048_strips.py, 13.0.1: a software instrument's strip, its instrument loaded or empty, the MIDI
    # Effects or Instrument row hidden, without and with a Compressor.
    english, italian = (json.loads((ROOT / f"Tests/Fixtures/AX/logic-13-instrument-{locale}.json").read_text())
                        for locale in ("en-US", "it-IT"))
    strips = {case: [dict(zip(("Role", "Description", "Help"), r)) for r in rows] for case, rows in english.items()}
    require(len(strips) == 10 and len(italian) == 5, "missing instrument strips")
    if compare("instrument strips", list(strips.values())) != (0, 0):
        return 1
    unnamed = [dict(r, Description="Input 1") if r["Description"] == "Instrument" else r
               for r in strips["empty-hidden before"]]
    require(positional(unnamed) is None, "input without a channel mode")
    hidden = [r for r in strips["loaded-norow before"] if r["Description"] != "MIDI plug-in"]
    require(positional(hidden) is None, "neither instrument nor MIDI Effects row")
    for case, rows in italian.items():
        require(positional([dict(zip(("Role", "Description"), r)) for r in rows])
                == [truth(r) for r in strips[case]], f"Italian {case}")
    return int(compare("occupied (synthetic)", occupied) != (0, 0))


def require(ok, why):
    if not ok:
        raise RuntimeError(why)


def owned(it):
    require(it.read_document_count() == 1 and Path(it.osa("get path of front document")).resolve() == it.copy,
            "lost disposable project")
    return it.window()


def mixer_evidence(it):
    mixer = area(it)
    items = [e for e in it.ax.children(mixer) if it.get(e, "AXRole") == "AXLayoutItem"]
    selected = it.get(mixer, "AXSelectedChildren")

    # Preserve the AX error. The ordinary children() helper maps both an
    # empty group and a failed AXChildren read to [].
    def describe(e, depth):
        role = it.get(e, "AXRole")
        row = dict(role=role)
        if depth == 0:
            row.update(description=it.get(e, "AXDescription"), value=it.get(e, "AXValue"))
        elif role in ("AXGroup", "AXRadioGroup"):
            status, children = it.ax.f["AXUIElementCopyAttributeValue"](e, "AXChildren", None)
            row.update(status=status, children=[describe(c, depth-1) for c in children or []])
        return row

    siblings = it.ax.children(it.get(mixer, "AXParent"))
    toolbar = [describe(e, 2) for e in siblings if e != mixer]
    return dict(toolbar=toolbar, owner_verified=mixer in siblings,
                headers=it.read_tracks_selected(), strips=it.read_strip_names(),
                selected=None if selected is None else [items.index(e) if e in items else -1 for e in selected])


def select_fixture_track(it, index):
    from probe_2012_all_view import selection_reader
    select_mode(it, "mixerPresentationTracks")
    tracks = it.read_tracks()
    names = it.read_strip_names()
    require(names[:len(tracks)] == tracks and tracks[index],
            f"ambiguous setup selection {index}: {tracks} / {names}")
    choose = selection_reader(it, "Tracks", names, tracks)
    require(choose(index) == [index], f"setup selection failed {index}")


def setup(it, *, add_tracks=("audio", "instrument")):
    def call(op, **params):
        owned(it)
        if op == "tracks.rename":
            select_fixture_track(it, params["index"])
            it.note(rename_target=params, rail=it.read_tracks(), mixer=mixer_evidence(it))
        reply, failed = it.call(op, params)
        if failed or reply.get("success") is False:
            it.note(failed_setup=op, rail=it.read_tracks(), selected=it.read_tracks_selected())
            if op == "tracks.rename":
                it.note(rename_refusal=mixer_evidence(it))
            raise RuntimeError(f"{op} {params} failed: {reply}")
        return reply

    for kind in add_tracks:
        count = len(it.read_tracks())
        call("tracks.create_" + kind)
        require(len(it.read_tracks()) == count + 1, "missing new track")
    # A new instrument can inherit an existing label. Require the physical
    # strip and its header to land together before asking Logic to rename.
    with it.mixer_for_read():
        it.note(before_renames=mixer_evidence(it))
        for n in range(len(it.read_tracks())):
            call("tracks.rename", index=n, name=f"Probe track {n+1}")
    names = it.read_tracks()
    require(len(names) >= 4 and all(names) and len(set(names)) == len(names), f"need unique track names: {names}")
    for n, track in enumerate((0, 0, 1)):
        params = dict(track=track, via="send", name=f"Probe return {n+1}")
        op = "mixer.ensure_aux_bus_verified"
        plan = call(op, **params)
        require(plan.get("outcome") == "preview" and plan.get("will_create_aux") is True
                and plan.get("write_attempted") is False and plan.get("menu_closed") is True,
                "need a fresh allocation preview")
        call(op, **params, confirmed=True, allow_create_aux=True, idempotency_key=plan["idempotency_key"],
             confirmed_plan_hash=plan["confirmed_plan_hash"])
    def rail(stage):
        owned(it)
        headers = [dict(selected=it.get(h, "AXSelected"),
                        children=[[it.get(c, key) for key in ("AXRole", "AXDescription", "AXValue")]
                                  for c in it.ax.children(h)]) for h in it.headers()]
        it.note(stack_rail=stage, headers=headers)
        return headers

    with it.mixer_for_read():
        select_mode(it, "mixerPresentationTracks")
        prior_routes = stack_routes(it, "before")
    before = rail("before")
    stack, failed = it.call("tracks.stack", dict(action="create", kind="folder", indices=[2, 3]))
    after = rail("after")
    stack_ok = not failed and stack.get("success") is not False
    if stack_ok:
        require(len(it.read_tracks()) in (len(names)-1, len(names)+1), "no stack membership change")
    elif residual_folder(stack, names, it.read_tracks()) and not it.overlays():
        # Never repeat the creation or accept its receipt. Prove the
        # disposable fixture independently before any further setup write.
        from probe_2012_all_view import verify_folder
        with it.mixer_for_read():
            verify_folder(it, prior_routes)
        it.stack_mismatch = stack
        print("Stack command failed, verified residual folder", stack, file=sys.stderr, flush=True)
    else:
        require(unchanged_stack_refusal(stack, before, after) and it.read_tracks() == names
                and not it.overlays(), f"unsafe stack refusal: {stack}")
        print("Stack refusal", stack, file=sys.stderr, flush=True)
    count = len(it.read_tracks())
    call("tracks.create_external_midi")
    require(len(it.read_tracks()) == count + 1, "missing external MIDI track")
    return stack_ok


def area(it):
    mixer, = it.project_mixers(owned(it))
    return mixer


def named(it, element, key):
    return any(norm(it.get(element, attr)) in words(key) for attr in ("AXTitle", "AXDescription"))


def modes(it):
    parent = it.get(area(it), "AXParent")
    controls = [e for e, _ in it.ax.walk(parent, 6) if it.get(e, "AXRole") == "AXRadioButton"]
    keys = ["mixerPresentationSingle", "mixerPresentationTracks", "mixerPresentationAll"]
    result = {}
    for key in keys:
        result[key], = [e for e in controls if named(it, e, key)]
    active, = [key for key, radio in result.items() if it.get(radio, "AXValue") == 1]
    return active, result


def select_mode(it, key):
    current, controls = modes(it)
    if current != key:
        it.ax.perform(controls[key], "AXPress")
        time.sleep(.6)
        require(modes(it)[0] == key, "Mixer presentation did not settle")


def components(it, toggle=None, expected=None):
    """Only marked leaf rows of View's own Components submenu nominate toggles."""
    parent = it.get(area(it), "AXParent")
    view, = [e for e, _ in it.ax.walk(parent, 8)
             if it.get(e, "AXRole") == "AXMenuButton" and named(it, e, "viewMenuBar")]

    def menus(e):
        return [c for c in it.ax.children(e) if it.get(c, "AXRole") == "AXMenu"]

    require(not menus(view), "Mixer menu already open")
    it.ax.perform(view, "AXPress")
    for _ in range(40):
        if menus(view):
            break
        time.sleep(.05)
    root, = menus(view)
    try:
        owner, = [c for c in it.ax.children(root) if it.get(c, "AXRole") == "AXMenuItem"
                  and named(it, c, "mixerComponentsMenu")]
        sub, = menus(owner)
        items, state = {}, {}
        for item in it.ax.children(sub):
            title = it.get(item, "AXTitle")
            if not title or menus(item) or title.endswith(("…", "...")):
                continue
            require(it.get(item, "AXRole") == "AXMenuItem" and title not in items, "ambiguous component")
            status, mark = it.ax.f["AXUIElementCopyAttributeValue"](item, "AXMenuItemMarkChar", None)
            require(status in (0, -25212) and mark in (None, "", "✓"), f"unreadable mark on {title}")
            items[title], state[title] = item, bool(mark)
        require(state, "empty Components menu")
        if toggle is not None:
            require(state == expected and it.get(items[toggle], "AXEnabled") == 1
                    and menus(view) == [root] and menus(owner) == [sub], "component state changed")
            # No ownership question here: Logic answers no Apple event while a menu is open. area() asked it above.
            it.ax.perform(items[toggle], "AXPress")
            time.sleep(.35)
        return state
    finally:
        if menus(view) == [root]:
            it.ax.perform(root, "AXCancel")
            time.sleep(.15)
        require(not menus(view), "Mixer View menu did not close")


def snapshot(it, element, depth=0):
    require(depth < 32, "cyclic strip hierarchy")
    status, names = it.ax.f["AXUIElementCopyAttributeNames"](element, None)
    require(not status, "cannot enumerate attributes")
    row = {}
    for key in sorted(set(names) | {"AXRole", "AXDescription", "AXHelp", "AXChildren"}):
        status, value = it.ax.f["AXUIElementCopyAttributeValue"](element, key, None)
        if status:
            row.setdefault("errors", {})[key] = status
            continue
        if key == "AXChildren":
            row["children"] = [snapshot(it, c, depth+1) for c in value or []]
        else:
            row[key.removeprefix("AX")] = value if isinstance(value, (int, float, str)) else str(value)
    return row


def measure(it, view, number, dump):
    mixer = area(it)
    elements = [e for e in it.ax.children(mixer) if it.get(e, "AXRole") == "AXLayoutItem"]
    trees = [snapshot(it, e) for e in elements]
    (it.out / f"{str(number).zfill(2)}.json").write_text(json.dumps(dict(view=view, strips=trees), ensure_ascii=False, indent=2))
    require(mixer == area(it) and elements == [e for e in it.ax.children(mixer)
                                             if it.get(e, "AXRole") == "AXLayoutItem"], "strips changed")
    rows = [t["children"] for t in trees]
    for strip in rows:
        for r in strip:
            require(r.get("Role") and all(status in (-25205, -25212) for key, status in r.get("errors", {}).items()
                                          if key in ("AXHelp", "AXRole", "AXDescription")), "failed AX read")
    wrong, _ = compare(view, rows, dump=dump)
    if not dump and number == 0:
        counts = [sum(truth(r) == "sendLevel" for r in s) for s in rows]
        require({0, 1, 2} <= set(counts), f"missing send populations {counts}")
    return wrong


def sweep(it, dump):
    original = modes(it)[0]
    try:
        wrong = measure(it, "default", "default", dump)
        select_mode(it, "mixerPresentationAll")
        baseline = components(it)
        (it.out / "components.json").write_text(json.dumps(baseline, ensure_ascii=False, indent=2))
        wrong += measure(it, "all", 0, dump)
        for n, (title, shown) in enumerate(baseline.items(), 1):
            if not shown:
                print("already hidden or unchecked", title)
                continue
            hidden = dict(baseline)
            hidden[title] = False
            try:
                components(it, title, baseline)
                require(components(it) == hidden, f"did not hide only {title}")
                wrong += measure(it, title, n, dump)
            finally:
                current = components(it)
                if current == hidden:
                    components(it, title, hidden)
                require(components(it) == baseline, f"restore failed for {title}")
        return int(wrong != 0)
    finally:
        select_mode(it, original)


def live(args):
    import objc
    from Foundation import NSBundle
    from recipe_runner import Live, FIXTURE
    out = Path(tempfile.mkdtemp(prefix="slot-kinds-", dir=args.out or Path.home() / "Music")).resolve()
    print(out, flush=True)
    it = Live(str(args.binary), out, False)
    objc.loadBundleFunctions(NSBundle.bundleWithPath_(it.L.HISERVICES), it.ax.f,
                             [("AXUIElementCopyAttributeNames", b"i@o^@")])
    it.copy = out / "Probe.logicx"
    subprocess_result = subprocess.run(["osascript", "-e", 'if application "Logic Pro" is running then tell '
                                        'application "Logic Pro" to get count of documents'],
                                       check=True, capture_output=True, text=True, timeout=20)
    require(subprocess_result.stdout.strip() in ("", "0"), "close open projects first")
    shutil.copytree(args.fixture or FIXTURE, it.copy)
    subprocess.run(["open", "-b", "com.apple.logic10", str(it.copy)], check=True, timeout=30)
    it.bring("com.apple.logic10")
    it.pinned_document = str(it.copy)
    it.ready()
    owned(it)
    locale = it.locale()
    print(locale)
    lists = it.pane("listEditors")
    restore_lists = lists is not None and it.get(lists, "AXValue") == 1
    try:
        if restore_lists:
            it.ax.perform(lists, "AXPress")
            time.sleep(.6)
            require(it.get(it.pane("listEditors"), "AXValue") == 0, "cannot hide Lists for strip association")
        if not args.dump_only:
            require(locale == "en-US", "use --dump-only outside en-US")
            it.start()
            stack_ok = setup(it)
        with it.mixer_for_read():
            result = sweep(it, args.dump_only)
            return result or int(not args.dump_only and not stack_ok)
    except Exception as exc:
        from probe_menu_interruptions import failure, window_reading
        it.apart = False
        print(failure(exc), json.dumps(window_reading(it), default=str), file=sys.stderr)
        raise
    finally:
        if it.server:
            it.server.stdin.close()
            it.server.wait(15)
        it.record.close()
        if restore_lists:
            owned(it)
            lists = it.pane("listEditors")
            if it.get(lists, "AXValue") == 0:
                it.ax.perform(lists, "AXPress")
                time.sleep(.6)
            require(it.get(it.pane("listEditors"), "AXValue") == 1, "Lists not restored")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--check", action="store_true")
    mode.add_argument("--dump-only", action="store_true", help="use the supplied project as-is on a copy")
    mode.add_argument("--binary", type=Path, help="built server for en-US fixture setup")
    parser.add_argument("--fixture", type=Path)
    parser.add_argument("--out", type=Path, help="existing parent directory for a new run")
    parser.add_argument("--captures", type=Path, default=Path.home() / ".hermes/cache/logic-cto/astra/nohelp")
    args = parser.parse_args()
    raise SystemExit(check(args.captures) if args.check else live(args))
