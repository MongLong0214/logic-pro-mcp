"""Shared Logic UI flows. Regenerate with python3 -m Scripts.ui_flows.

Selectors and routes are plans. Only probe_1921's independent observations
can qualify a path; AXEnabled and a successful dispatch are not evidence.
"""
import ast
from datetime import datetime
import json
import re
import sys
import unicodedata
from functools import lru_cache
from operator import eq
from pathlib import Path

if __name__ == "__main__" and not __package__:
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from Scripts.locale_release import declared_logic

ROOT = Path(__file__).resolve().parents[1]
FILE = ROOT / "docs/ui-flows.json"
SWIFT = ROOT / "Sources/LogicProMCP"
LOCALES = ("ko-KR", "en-US")
DECLARED = declared_logic(SWIFT / "Accessibility/AXLocalePolicy.swift")
# A release update changes the corpus. The retained AX census keeps its measured host.
with (ROOT / "docs/observations/evidence/2026-12-12-en-US-navigation-free.census.jsonl").open() as stream:
    _host = json.loads(next(stream))["host"]
    LOGIC = {key: _host[key] for key in ("app", "version", "build")}
GUARDS = ("frontmost", "raised", "full_frame_in_window", "full_frame_in_scroll_areas",
          "logic_hit_is_target", "system_hit_is_target")


def census_host(host):
    return {"measured_host": "{app} {version} ({build})".format(**host)}


def packed(data):
    """The map as its file holds it: the measured host once, as a record, and not again in every piece of evidence."""
    data = json.loads(json.dumps(data))
    if "evidence_host" in data:
        for sample in recorded(data):
            if sample.pop("logic") != data["evidence_host"]:
                raise ValueError("mixed Logic builds in evidence")
        data["evidence_host"] = census_host(data["evidence_host"])
    return data


def load(file=None):
    data = json.loads((file or FILE).read_text())
    if "evidence_host" in data:
        app, version, build = re.fullmatch(r"(.+) (\S+) \((\S+)\)", data["evidence_host"]["measured_host"]).groups()
        data["evidence_host"] = dict(app=app, version=version, build=build)
        for sample in recorded(data):
            sample["logic"] = data["evidence_host"]
    return data


def recorded(data):
    return [p["evidence"] for rows in data["locales"].values() for row in rows.values() for p in plans(row) if p["evidence"]]


def changed(previous, current):
    return sorted(k for k in previous.keys() | current.keys()
                  if k not in previous or k not in current or previous[k] != current[k])


def inside(rect, clip):
    return bool(rect and clip and clip[0] <= rect[0] < rect[2] <= clip[2]
                and clip[1] <= rect[1] < rect[3] <= clip[3])


def target_hit(status, hit, target, same=eq):
    return status == 0 and hit is not None and target is not None and same(hit, target)


def needs_focus_click(value):
    if value not in (0, 1):
        raise RuntimeError("track focus unreadable")
    return value == 0


def plans(row):
    return row["preferred"] + ([row["fallback"]] if row["fallback"] else [])


def apply_evidence(data, samples, host=None):
    """A failed trial outweighs a success. An unavailable route remains pending."""
    host = host or data.get("evidence_host", LOGIC)
    grouped = {}
    for sample in samples:
        if sample.get("logic") != host:
            raise ValueError("mixed Logic builds in evidence")
        key = sample["locale"], sample["control"], sample["path"]
        if type(sample.get("verified")) is not bool or (sample.get("attempted") is False and sample["verified"]):
            raise ValueError("inconsistent trial")
        grouped.setdefault(key, []).append(sample)
    if host != data.get("evidence_host", LOGIC):
        for rows in data["locales"].values():
            for row in rows.values():
                for plan in plans(row):
                    plan.update(state="unmeasured", evidence=None, reason="No trial on this build")
    data["evidence_host"] = host
    for (locale, name, path), attempts in grouped.items():
        row = data["locales"][locale][name]
        plan, = [p for p in plans(row) if p["path"] == path]
        failed = [a for a in attempts if not a["verified"] and a.get("attempted", True)]
        skipped = [a for a in attempts if a.get("attempted") is False]
        sample = (failed or skipped or attempts)[-1]
        plan.pop("reason", None)
        if failed:
            plan.update(state="failed", evidence=sample)
        elif skipped:
            plan.update(state="unmeasured", evidence=sample, reason=sample.get("reason"))
        else:
            plan.update(state="measured", evidence=sample)

    # Both consumers share one order. Never promote a guarded click or a path
    # that failed in the other language.
    for name, action in data["actions"].items():
        rows = [data["locales"][locale][name] for locale in LOCALES]
        action["lastMeasuredBuild"] = host["build"] if any(
            p["state"] != "unmeasured" for row in rows for p in plans(row)) else None
        first = rows[0]["preferred"][0]["path"]
        by_path = {p["path"]: [next(q["state"] for q in row["preferred"] if q["path"] == p["path"])
                               for row in rows] for p in rows[0]["preferred"]}
        for path, states in by_path.items():
            if "failed" in states or not any(a == "failed" and b == "measured"
                                             for a, b in zip(by_path[first], states)):
                continue
            for row in rows:
                row["preferred"].sort(key=lambda p: p["path"] != path)
            action["routes"] = [p["path"] for p in plans(rows[0])]
            if data["server"]["channels"].get(name):
                data["server"]["channels"][name] = [p["path"] for p in rows[0]["preferred"]]
            break
    validate(data)


def publish(data, snapshots):
    """Combine the parts of an English and a Korean run, including paths with no safe trial. A later part replaces
    what an earlier one said about the same path."""
    if {s["locale"] for s in snapshots} != set(LOCALES):
        raise ValueError("need English and Korean parts")
    host = snapshots[0]["logic"]
    samples = []
    for locale in LOCALES:
        latest = {}
        for snapshot in (s for s in snapshots if s["locale"] == locale):
            if snapshot["logic"] != host or any(a["locale"] != locale for a in snapshot["evidence"]):
                raise ValueError(f"mixed atlas for {locale}")
            part = {}
            for sample in snapshot["evidence"]:
                part.setdefault((sample["control"], sample["path"]), []).append(sample)
            latest.update(part)
        expected = {(k, p["path"]) for k, row in data["locales"][locale].items() for p in plans(row)}
        if latest.keys() != expected:
            raise ValueError(f"incomplete atlas for {locale}: {sorted(latest.keys() ^ expected)[:5]}")
        samples.extend(sample for part in latest.values() for sample in part)
    apply_evidence(data, samples, host)


def validate(data):
    from Scripts.livekit.recipe_runner import uses_logic13_behavior
    host = data.get("evidence_host", LOGIC)
    if not host or host.get("app") != "Logic Pro" or not host.get("build") or not uses_logic13_behavior(host.get("version")):
        raise ValueError("unsupported evidence host")
    if not LOGIC or data["schema"] != 2 or data["logic"] != census_host(LOGIC) or set(data["locales"]) != set(LOCALES):
        raise ValueError("unsupported Logic UI registry")
    for row in data["controls"].values():
        resource_keys(row)
    for name, channels in data["server"]["channels"].items():
        if channels and data["actions"].get(name, {}).get("routes") != channels:
            raise ValueError(f"server routing drift for {name}")
    if set(data["actions"]) != set(data["locales"]["en-US"]):
        raise ValueError("action inventory drift")
    for name, action in data["actions"].items():
        if not set(action["controls"]) <= data["controls"].keys():
            raise ValueError(f"unknown control in {name}")
        for locale in LOCALES:
            row = data["locales"][locale].get(name)
            if not row or action["routes"] != [step["path"] for step in row["preferred"] + (
                    [row["fallback"]] if row["fallback"] else [])]:
                raise ValueError(f"route drift in {name}")
    for locale, rows in data["locales"].items():
        if rows.keys() != data["locales"][LOCALES[0]].keys():
            raise ValueError("locale coverage differs")
        for file, sites in data["sites"].items():
            for site in sites:
                actions = data["bindings"][file].get(site)
                if not actions or not set(actions) <= rows.keys():
                    raise ValueError(f"no action for {file} {site}")
        for name, row in rows.items():
            spec = row["find"]
            if any(p["path"] == "Accessibility" for p in row["preferred"]) and not (
                    spec.keys() & {"controls", "selectors", "policy", "menu"}):
                raise ValueError(f"unbound AX route {name}")
            if not all(row.get(k) for k in ("find", "preferred", "readback", "preconditions")):
                raise ValueError(name)
            fallback = row["fallback"]
            if fallback is not None and (fallback["path"] != "coordinate_click"
                                         or fallback["requires"] != list(GUARDS)):
                raise ValueError(f"unsafe fallback {name}")
            for path in row["preferred"] + ([fallback] if fallback else []):
                evidence = path["evidence"]
                if path["state"] == "unmeasured":
                    if not isinstance(path.get("reason"), str) or not path["reason"].strip():
                        raise ValueError(f"missing reason for {name}")
                    if evidence is None:
                        continue
                if (not evidence or evidence.get("locale") != locale or evidence.get("logic") != host
                        or not evidence.get("date") or datetime.fromisoformat(evidence["date"]).tzinfo is None
                        or evidence.get("path") != path["path"] or evidence.get("control") != name):
                    raise ValueError(f"unsupported evidence {name}")
                if (path["state"] == "unmeasured" and evidence.get("attempted") is False
                        and evidence.get("verified") is False and evidence.get("reason") == path["reason"]):
                    continue
                if (path["state"] == "failed" and evidence.get("verified") is False
                        and evidence.get("attempted", True) is True
                        and (evidence.get("reason") or evidence.get("observed") is not None)):
                    continue
                if (path["state"] != "measured" or evidence.get("attempted") is False
                        or evidence.get("verified") is not True or evidence.get("before") is None
                        or evidence.get("observed") is None or evidence["before"] == evidence["observed"]
                        or ("read" not in evidence and evidence["observed"] != evidence.get("expected"))):
                    raise ValueError(f"unsupported evidence {name}")


@lru_cache(maxsize=1)
def registry():
    data = load()
    validate(data)
    return data


def flows(locale="ko-KR"):
    if locale not in LOCALES:
        raise ValueError(f"unsupported Logic locale {locale}")
    return registry()["locales"][locale]


def score_flow(control, locale):
    """Only the score pipeline has additional measured selectors outside the full registry."""
    rows = flows(locale) if locale in LOCALES else _score_flows(locale)
    if control not in rows:
        raise ValueError(f"unsupported score control {locale} {control}")
    return rows[control]


def find(control, locale="ko-KR"):
    return score_flow(control, locale)["find"]


def menu(control, locale="ko-KR"):
    return tuple(find(control, locale)["menu"])


def flow(selector, paths, readback, *, click=False, document=True, state=None):
    def plan(path):
        return dict(path=path, state="unmeasured", evidence=None, reason="Awaiting fixture trial on Logic 13.0.1")

    pre = dict(document=document, window="owned project" if document else "application",
               frontmost="required for keys and clicks", unique=True)
    if state:
        pre["recipe_state"] = state
    return dict(find=selector, preferred=[plan(p) for p in paths],
                fallback=dict(plan("coordinate_click"), requires=list(GUARDS)) if click else None,
                preconditions=pre, readback=readback)


def swift_tables():
    channels = (SWIFT / "Channels/Channel.swift").read_text().split("enum ChannelID:")[1].split("}")[0]
    cases = dict(re.findall(r'case (\w+) = "([^"]+)"', channels))
    routes = {}
    for name, paths in re.findall(r'^\s*"([^"]+)":\s*\[([^\]]+)\]',
                                  (SWIFT / "Channels/RoutingTable.swift").read_text(), re.M):
        routes[name] = [cases[key] for key in re.findall(r'\.(\w+)', paths)]
    operations = (SWIFT / "Server/OperationRegistry.swift").read_text().split("}")[0]
    ids = dict(re.findall(r'case (\w+) = "([^"]+)"', operations))
    drift = (SWIFT / "SelectorAtlas/UIDriftReport.swift").read_text()
    selectors = {key: [ids[k] for k in re.findall(r'\.(\w+)', values)]
                 for key, values in re.findall(r'^\s*\.(\w+): \[([^\]]*)\]', drift, re.M)}
    return routes, selectors, ids


def source_selectors(labels):
    """Collect used policy keys, including those outside the adopted drift set."""
    used = set()
    identifiers = set()
    for path in SWIFT.rglob("*.swift"):
        if path == NATIVE or path.name == "AXLocalePolicy.swift" or "Qualification" in path.parts:
            continue
        source = re.sub(r"//[^\n]*|/\*.*?\*/", " ", path.read_text(), flags=re.S)
        used.update(re.findall(r"\bAXLocalePolicy\s*\.\s*(\w+)", source))
        identifiers.update(re.findall(r'"(controlBar/\w+)"', source))
        identifiers.update(re.findall(
            r'(?:\bidentifier:\s*"([^"]+)"(?=,\s*(?:role|inMenuBar|runtime|outsideContentTables):))', source))
        identifiers.update(re.findall(
            r'(?:\b(?:getIdentifier|identifier)\([^)]*\)|\bidentifier|'
            r'\bstring\((?:"AXIdentifier"|kAXIdentifierAttribute)[^)]*\))\s*==\s*"([^"]+)"', source))
        identifiers.update(re.findall(r'static let \w+Identifier\s*=\s*"([^"]+)"', source))
        for block in re.findall(r'enum Identifier \{([^}]+)\}', source):
            identifiers.update(re.findall(r'static let \w+ = "([^"]+)"', block))
    policy = (SWIFT / "Accessibility/AXLocalePolicy.swift").read_text()
    for name, args in re.findall(r"static let (\w+) = MenuPath\(([^)]+)\)", policy):
        if name in used:
            used.update(re.findall(r"(?:bar|item): (\w+)", args))
    # A list of policies is looked up entry by entry.
    for name, entries in re.findall(r"static let (\w+)(?:: \[LabelSet\])? = \[([\w,\s]+)\]", policy):
        if name in used:
            used.update(re.findall(r"\w+", entries))
    return sorted(used & labels.keys()), sorted(identifiers)


def localized(row, locale, observed):
    names = [row["canonical"], *row["variants"]]
    measured = [s for s, info in row.get("provenance", {}).items() if info["locale"] == locale]
    derived = row.get("coverage_derived", {}).get(locale)
    if derived:
        measured.extend(s for s in names if derived.casefold().endswith(":" + s.casefold()))
    # Do not treat every Latin-script variant as English. Include the policy's
    # English headword, plus aliases actually present on this language's surfaces.
    if locale == "en-US":
        measured.extend([next(s for s in names if not re.search("[가-힣]", s))])
    else:
        measured.extend(s for s in names if re.search("[가-힣]", s))
    measured.extend(s for s in names if s.casefold() in observed)
    return list(dict.fromkeys(measured))


def menu_path(root, keys, labels):
    from Scripts.livekit.recipe_runner import label_matches, everything_below
    path = []
    for key in keys:
        if key.startswith("id:"):
            candidates = [item for item in everything_below(root) if item.identifier == key[3:]]
        else:
            candidates = [item for item in root.kids if label_matches(item.title, labels[key])]
        if len(candidates) != 1:
            raise ValueError(f"{key} below {path}: {len(candidates)}")
        root, = candidates
        path.append(root.title)
    return path


def slider_id(plugin, name):
    return (plugin + " " + name).lower().replace(" ", "_")


def slider(plugin, name, tolerance, locale="ko-KR"):
    row = score_flow(slider_id(plugin, name), locale)
    spec = row["find"]
    if (spec["scope"], spec["description"], row["readback"]["tolerance"]) != (plugin, name, tolerance):
        raise ValueError(f"stale slider contract {plugin} {name}")
    return spec["description"]


def release_keys(names, locale="ko-KR"):
    spec = find("sampler_release", locale)
    matches = [name for name in names if spec["contains"] in name.casefold()]
    preferred = [name for name in matches if re.search(spec["description_regex"], name, re.I)]
    # Preserve ambiguous names for the caller's diagnostic. A lone unrelated
    # release (for example Filter Release) must never become the amp target.
    return preferred or (matches if len(matches) > 1 else [])


def fx_controls():
    """Follow insert()'s parameter functions and inline lambdas without running the driver."""
    tree = ast.parse((ROOT / "Scripts/song_rebuild/live_fx.py").read_text())
    functions = {node.name: node for node in ast.walk(tree) if isinstance(node, ast.FunctionDef)}
    room, = [ast.literal_eval(node.value) for node in tree.body if isinstance(node, ast.Assign)
             and isinstance(node.targets[0], ast.Name) and node.targets[0].id == "ROOM"]
    yield "chromaverb_room_type", room, dict(attribute="AXValue", expected=room["option"])
    sliders = {}
    for node in ast.walk(tree):
        if not isinstance(node, ast.Call):
            continue
        if isinstance(node.func, ast.Name) and node.func.id == "insert":
            _, plugin, params = node.args[:3]
            if isinstance(params, ast.Call):
                params = functions[params.func.id]
            for item in ast.walk(params):
                if isinstance(item, ast.Tuple) and len(item.elts) == 3:
                    label, _, tolerance = item.elts
                    sliders[plugin.value, label.value] = ast.literal_eval(tolerance)
        if isinstance(node.func, ast.Attribute) and node.func.attr == "slider" and isinstance(node.args[0], ast.Constant):
            plugin, name, tolerance = map(ast.literal_eval, node.args[:3])
            sliders[plugin, name] = tolerance
    for (plugin, name), tolerance in sorted(sliders.items()):
        yield slider_id(plugin, name), dict(scope=plugin, role="AXSlider", description=name), dict(
            attribute="AXValueDescription", expected="requested", tolerance=tolerance)
    if "sampler_release" in functions:
        yield "sampler_release", dict(scope="Sampler", role="AXSlider", description_regex=r"amp|env ?1|^release$",
                                      contains="release"), "AXValueDescription in ms within 25% + 5 ms"


def pipeline(rows, census, menus, labels):
    def unique(role, predicate):
        result, = {r["description"] for r in census if r["role"] == role and r.get("description") and predicate(r)}
        return result

    def matches(key, row):
        return row["description"].casefold() in {s.casefold() for s in
                                                  [labels[key]["canonical"], *labels[key]["variants"]]}

    def header(r):
        return "/AXLayoutItem[" in r["path"] and "/AXLayoutArea[" not in r["path"]

    focus = unique("AXRadioButton", header)
    mute = unique("AXCheckBox", lambda r: header(r) and matches("trackMuteButton", r))
    bypass = unique("AXCheckBox", lambda r: matches("pluginBypassControl" if menus is None else "pluginEditorBypassControl", r))
    fader = unique("AXSlider", lambda r: "/AXLayoutArea[" in r["path"] and any(
        part.casefold() in r["description"].casefold() for part in labels["sliderVolumeHint"]["variants"] + ["volume"]))
    rows["track_focus"] = flow(dict(role="RadioButton", title=focus, scope="track header row"),
                               ["AXPress"], "AXValue == 1 on the requested row", click=True)
    rows["track_mute"] = flow(dict(role="CheckBox", title=mute, scope="track header row"),
                              ["AXPress"], "AXValue and muted region description agree with request", click=True)
    rows["eq_bypass"] = flow(dict(role="CheckBox", title=bypass, scope="Channel EQ"),
                             ["AXPress"], "AXValue == 1 when bypassed", click=True)
    rows["mixer_mute"] = flow(dict(role="AXButton", description=unique("AXButton", lambda r: matches("trackMuteButton", r)),
                                   scope="mixer strip"), ["AXPress"], "AXValue matches requested mute state")
    rows["mixer_fader"] = flow(dict(role="AXSlider", description=fader, scope="mixer strip"),
                               ["AXValue"], "displayed dB matches requested fader step")
    cycle, = {r["identifier"] for r in census if r["role"] == "AXCheckBox" and r.get("description")
              and matches("transportCycleControl", r) and r.get("identifier")}
    rows["cycle"] = flow(dict(role="CheckBox", identifier=cycle, scope="control bar"),
                         ["AXPress", "AXValue"], "AXValue equals requested state (0 before bounce)", click=True)
    rows["sampler_choose_path"] = flow(dict(scope="GoToWindow", role="AXTextField", identifier="PathTextField",
                                            click_target="last path component of the selected AXRow"),
                                       ["AXValue"], "sheet closed and folder equals requested path", click=True)
    for name, selector, readback in fx_controls():
        rows[name] = flow(selector, ["AXPress" if selector["role"] == "AXPopUpButton" else "AXValue"], readback)
    if menus is None:
        return
    for name, keys, expected in [
        ("new_project", ["fileMenuBar", "newProjectMenuItem"], "new document window exists"),
        ("import_midi", ["fileMenuBar", "importMenuItem", "midiFileMenuItem"], "panel closes and imported regions exist"),
        ("bounce_project", ["fileMenuBar", "bounceMenuItem", "projectOrSectionMenuItem"], "panel closes and output exists"),
    ]:
        path = menu_path(menus, keys, labels)
        selector = dict(menu=path)
        if len(path) > 2:
            selector["panel_caption"] = path[1]
        rows[name] = flow(selector, ["AXPress"], expected, document=name != "new_project")
    app, = [k for k in menus.kids if k.title.replace("\xa0", " ") == labels["applicationMenuBarItem"]["canonical"]]
    settings, = [k for k in app.kids if k.title in [s.rstrip("…") for s in [
        labels["controlSurfaceSettingsMenuItem"]["canonical"], *labels["controlSurfaceSettingsMenuItem"]["variants"]]]]
    general, = [k.title for k in settings.kids if k.title in ("General…", "일반…")]
    rows["settings_general"] = flow(dict(menu=[app.title.replace("\xa0", " "), settings.title, general],
                                         window_title=settings.title), ["AXPress"],
                                    "new front window title equals window_title", document=False)


def public_name(route):
    family, action = route.split(".", 1)
    family = {"track": "tracks", "plugin": "plugins", "nav": "navigate"}.get(family, family)
    if family == "tracks" and action in ("set_mute", "set_solo", "set_arm"):
        action = action[4:]
    return {"library.list": "tracks.list_library", "library.resolve_path": "tracks.resolve_path",
            "plugin.scan_presets": "tracks.scan_plugin_presets",
            "region.rename": "edit.rename_region", "region.create": "edit.create_region",
            "region.move_to_playhead": "edit.move_to_playhead", "nav.set_zoom_level": "navigate.set_zoom",
            "chord.write": "edit.write_chord", "chord.read": "edit.read_chords",
            "plugin.remove": "mixer.remove_plugin", "plugin.insert": "mixer.insert_plugin"}.get(
                route, family + "." + action)


def transport_controls(ids):
    source = (SWIFT / "SelectorAtlas/UIFlow.swift").read_text()
    buttons = re.findall(r"Button\(\.(\w+), [^,]+, AXLocalePolicy\.(\w+), (nil|true)", source)
    if len(buttons) != source.count("Button(."):
        raise ValueError("cannot project control bar buttons")
    return [(ids[op], key, target) for op, key, target in buttons]


PIPELINE = [*(ROOT / "Scripts/score_rebuild" / name for name in ("logic.py", "locales.py", "exchange.py")),
            ROOT / "Scripts/song_rebuild/live_fx.py"]


def _ax_text(value):
    # UI.v reads AX text with these same two normalizations.
    return unicodedata.normalize("NFC", value).replace("\xa0", " ")


@lru_cache(None)
def _census(locale, kind):
    from Scripts.locale_labels import SUPPORTED_LOCALES
    if locale not in SUPPORTED_LOCALES:
        raise ValueError(f"unsupported Logic locale {locale}")
    path = ROOT/f"docs/observations/evidence/2026-12-12-{locale}-{kind}.census.jsonl"
    with path.open() as stream:
        header = json.loads(next(stream))
        if header["host"]["locale"] != locale or any(header["host"][k] != v for k,v in LOGIC.items()):
            raise ValueError("wrong census")
        return header, list(map(json.loads, stream))


@lru_cache(None)
def track_sheet(locale):
    _, census = _census(locale, "navigation")
    rows = [r for r in census if r["surface"] == "arrange.track_creation"]
    sheet, = [r["description"] for r in rows if r["role"] == "AXSheet"]
    toggle, = [r["identifier"] for r in rows if r["role"] == "AXDisclosureTriangle"]
    details, = [r["value"] for r in rows if r.get("identifier") == "_NS:46"]
    count, = [r["identifier"] for r in rows if r["role"] == "AXTextField"]
    create, cancel = [r["title"] for r in rows if r["role"] == "AXButton" and r.get("title")]
    midi, pattern, _, selected = [r["description"] for r in rows if r["role"] == "AXGroup" and r.get("description")]
    instrument, = {r["description"] for r in rows if r["role"] == "AXRadioButton"
                   and pattern.endswith(", " + r["description"]) and f"AXGroup[{midi}]" in r["path"]}
    # Use the measured selection suffix, including its locale-specific punctuation.
    suffix, = [selected.split(r["description"], 1)[1] for r in rows if r["role"] == "AXRadioButton"
               and r["description"] in selected]
    return dict(toggle=toggle, details=details, count=count, output=_OUTPUTS[locale],
                labels={"New Track": sheet, "Create": create, "Cancel": cancel,
                        "Software Instrument": instrument,
                        "MIDI, Software Instrument, selected": "MIDI, " + instrument + suffix})


# Logic.framework Localizable.strings, Stereo Output (13.0 build 7801).
_OUTPUTS = {"en-US": "Stereo Output", "ko-KR": "Stereo Output", "ja-JP": "Stereo Output",
            "de-DE": "Stereo-Ausgabe", "es-ES": "Salida estéreo", "fr-FR": "Sortie stéréo",
            "it-IT": "Uscita stereo", "pt-BR": "Saída Estéreo", "zh-CN": "立体声输出", "zh-TW": "立體聲輸出"}


@lru_cache(None)
def _strings(locale, table="Localizable", framework="Logic"):
    """Read the installed host's keyed values. A missing translation never falls back to English."""
    import plistlib
    import subprocess
    app = Path("/Applications/Logic Pro.app/Contents")
    with (app/"Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    from Scripts.livekit.recipe_runner import uses_logic13_behavior
    if not uses_logic13_behavior(info["CFBundleShortVersionString"]):
        raise ValueError("expected Logic 13 or newer")
    lang = locale.replace("-", "_") if locale.startswith("zh-") else locale[:2]
    path = app/f"Frameworks/{framework}.framework/Resources/{lang}.lproj/{table}.strings"
    return json.loads(subprocess.check_output(["plutil", "-convert", "json", "-o", "-", path], timeout=3))


@lru_cache(None)
def _score_flows(locale):
    from Scripts.livekit.recipe_runner import LEDGER, census_menus
    _, census = _census(locale, "navigation-free")
    rows = {}
    pipeline(rows, census, None, json.loads(LEDGER.read_text())["labels"])
    korean, target = census_menus("ko-KR"), census_menus(locale)
    for name, row in flows().items():
        if not name.startswith("menu.") and name not in ("settings_general","new_project","import_midi","bounce_project"):
            continue
        path = list(row["find"]["menu"])
        if name == "settings_general":
            path[0], = [r.title for r in korean.kids if r.title.replace("\xa0"," ") == path[0]]
        menu = [_ax_text(title) for title in paired_menu(korean, target, path)]
        spec = dict(menu=menu)
        if name == "settings_general":
            prefs = _strings(locale, "PrefsGlobal")
            spec.update(tab=_ax_text(prefs["27.label"]), keep=_ax_text(prefs["FAh-CO-ZL6.title"]),
                        popup=row["find"]["popup"], window_title=menu[1])
        elif "panel_caption" in row["find"]:
            spec.update(panel_caption=menu[1])
        rows[name] = dict(row, find=spec)
    # A region says it with other words than a strip's button (German: "stummgeschaltet", not "Ton aus").
    template, = registry()["controls"]["region.muted"]["labels"][locale]
    rows["track_mute"]["find"]["region"] = template.replace("%@", "").strip(" ,、，").casefold()
    return rows


@lru_cache(None)
def _score_label(english, locale):
    sheet = track_sheet(locale)["labels"]
    if english in sheet:
        return sheet[english]
    header, census = _census(locale, "navigation-free")
    if english in ("File", "Edit", "View"):
        return header["menu_bar"][{"File": 2, "Edit": 3, "View": 8}[english]]
    if english in ("Tracks header", "Tracks contents"):
        child = "AXLayoutItem" if english == "Tracks header" else "AXLayoutArea"
        name, = {m[1] for r in census if (m := re.search(
            rf"/AXScrollArea/AXGroup\[([^]]+)\]/{child}\[", r["path"]))}
        return name
    if english in ("Show Browser", "Hide Browser", "Package"):
        from Scripts.livekit.recipe_runner import LEDGER
        key = {"Show Browser":"showBrowserMenuItem", "Hide Browser":"hideBrowserMenuItem",
               "Package":"savePanelPackageRadio"}[english]
        entry = json.loads(LEDGER.read_text())["labels"][key]
        if "coverage_derived" in entry:
            derived = entry["coverage_derived"][locale]
            name, = [v for v in entry["variants"] if derived.casefold().endswith(":" + v.casefold())]
        else:
            name, = [v for v, row in entry["provenance"].items() if row["locale"] == locale]
        return name
    for table, keys in (
            ("Bounce", {"8-bit":"424.title", "16-bit":"443.title", "24-bit":"408.title", "44.1 kHz":"446.title",
                        "32-bit float":"300763.title", "Interleaved":"461.title", "None":"425.title",
                        "Offline":"bvc-ZG-Qju.title", "Off":"300631.title", "Uncompressed":"300667.label",
                        "Burn to CD / DVD":"300673.label"}),
            ("PathSelect", {"Multiple matches found for file:":"100050.title", "File Path Select":"6.title"}),
            ("SaveAsOptionsView", {"Sampler audio data":"12.title"}),
            ("NewTrackStack", {"New Track Stack":"7.title", "Summing":"300311.label"})):
        if english in keys:
            return _strings(locale, table)[keys[english]]
    browser = {"Browser":"ContentBrowser_Title", "Link to selection":"AX_ContentBrowser_Link_Toggle",
               "Replace on selection":"AX_ContentBrowser_AutoReplace_Toggle",
               "Remove All Active Filters":"ContentBrowser_ActiveFilters_RemoveAll"}
    if english in browser:
        return _strings(locale, framework="MAContentBrowserUI")[browser[english]]
    if english in ("pan", "audio plug-in", "solo", "open", "off", "on"):
        return _strings(locale, framework="MAGUI" if english == "open" else "MAMixer")[english]
    values = _strings(locale)
    if english.startswith("Untitled("):
        return re.escape(values["Untitled"]) + r"(?: \d+)? - " + re.escape(values["Tracks"])
    if english == "Also import tempo information?":
        text, = [v for k,v in values.items() if k.startswith(english + "\n")]
        return text.splitlines()[0]
    return values[english]


def label(value, english, locale):
    if locale not in LOCALES:
        return _ax_text(_score_label(english, locale))
    return registry()["values"][locale][value + "|" + english]


def detect_locale(titles):
    titles = set(titles)
    from Scripts.locale_labels import SUPPORTED_LOCALES
    matches = [locale for locale in SUPPORTED_LOCALES
               if set(_census(locale, "navigation-free")[0]["menu_bar"][2:6]) <= titles]
    if len(matches) != 1:
        raise RuntimeError("unknown or ambiguous Logic locale")
    return matches[0]


def pipeline_menu(path, locale="ko-KR"):
    """Resolve a Korean pipeline menu path only through a unique census pairing."""
    names = [key for key, row in flows().items() if key.startswith("menu.")
             and tuple(row["find"]["menu"]) == tuple(path)]
    if len(names) != 1:
        raise ValueError(f"no unique menu path {path}")
    return menu(names[0], locale)


def paired_menu(korean, other, path):
    """Use the same menu coordinates as recipe_runner.follow, never a live ordinal."""
    result = []
    for title in path:
        if [x.identifier for x in korean.kids] != [x.identifier for x in other.kids]:
            raise ValueError(f"menu hierarchy differs for {path}")
        i, = [i for i, child in enumerate(korean.kids) if child.title == title]
        if sum(k.title == other.kids[i].title for k in other.kids) != 1:
            raise ValueError(f"ambiguous localized menu for {path}")
        korean, other = korean.kids[i], other.kids[i]
        if not other.title:
            raise ValueError(f"missing localized menu for {path}")
        result.append(other.title)
    return result


def pipeline_sites(rows, atlases, menus):
    for path in (("보기", "브라우저"), ("탐색", "기타", "리전/마키의 선택 범위에 대한 마커 생성")):
        english = paired_menu(menus["ko-KR"], menus["en-US"], path)
        for loc in LOCALES:
            rows[loc]["menu." + english[-1].lower().replace(" ", "_")] = flow(
                dict(menu=list(path) if loc == "ko-KR" else english), ["AXPress"], "verify pane or marker list")
    for path in PIPELINE:
        tree = ast.parse(path.read_text())
        constants = {node.targets[0].id: node.value for node in tree.body
                     if isinstance(node, ast.Assign) and isinstance(node.targets[0], ast.Name)}
        for call in ast.walk(tree):
            if (isinstance(call, ast.Compare) and len(call.ops) == 1 and isinstance(call.ops[0], ast.Eq)
                    and isinstance(call.left, ast.Call) and isinstance(call.left.func, ast.Attribute)
                    and call.left.func.attr == "v" and len(call.left.args) == 2
                    and isinstance(call.left.args[1], ast.Constant) and call.left.args[1].value == "Identifier"
                    and isinstance(call.comparators[0], ast.Constant) and isinstance(call.comparators[0].value, str)):
                ident = call.comparators[0].value
                for atlas in atlases.values():
                    atlas.setdefault(ident, dict(identifier=ident))
            if not isinstance(call, ast.Call) or not isinstance(call.func, ast.Attribute):
                continue
            if call.func.attr in ("get", "find") and len(call.args) >= 2 and isinstance(call.args[1], ast.Constant):
                for kw in call.keywords:
                    if kw.arg == "ident" and isinstance(kw.value, ast.Constant):
                        ident = kw.value.value
                        for atlas in atlases.values():
                            atlas[ident] = dict(identifier=ident, roles=["AX" + call.args[1].value])
            if call.func.attr not in ("menu", "pipeline_menu") or not call.args:
                continue
            if call.func.attr == "pipeline_menu":
                value = call.args[0]
                if isinstance(value, ast.Name):
                    if value.id == "path" and path.name == "logic.py":
                        continue
                    value = constants[value.id]
                titles = ast.literal_eval(value)
            elif len(call.args) >= 2 and all(isinstance(a, ast.Constant) for a in call.args):
                titles = tuple(a.value for a in call.args)
            else:
                continue
            english = paired_menu(menus["ko-KR"], menus["en-US"], titles)
            name = "menu." + ".".join(re.sub("[^a-z0-9]+", "_", step.lower()).strip("_") for step in english)
            for locale in LOCALES:
                selector = dict(menu=list(titles) if locale == "ko-KR" else english)
                rows[locale][name] = flow(selector, ["AXPress"], "menu closes and caller verifies resulting state")
        if path.name == "logic.py":
            configure, = [node for node in ast.walk(tree) if isinstance(node, ast.FunctionDef) and node.name == "configure"]
            required, = [node.value for node in configure.body if isinstance(node, ast.Assign)
                         and isinstance(node.targets[0], ast.Name) and node.targets[0].id == "required"]
            for item in required.keys:
                key = item.value
                for locale in LOCALES:
                    rows[locale]["bounce." + key] = flow(
                        dict(scope="bounce", role="AXPopUpButton", identifier="_NS:" + key),
                        ["AXPress"], "AXValue equals the requested or journaled option")


# A call to a generic primitive has no operation ID. Resolve its receiver in the
# enclosing implementation. The targets are closed sets: regeneration cannot
# silently admit a new target in a known channel.
SWIFT_DRIVES = """
ClientDialog system.dialog_respond button.element
InputAssignment mixer.set_input_bus_verified heldInput.control root item
InsertBypass plugin.set_bypass_verified element
MarkerNaming nav.rename_marker control
Markers nav.open_marker_list retained
Markers nav.create_marker,nav.rename_marker $0
ModalReconcile track.create_drummer choice
ModalReconcile system.dialog_respond createButton deleteButton classifiedButton.element cancel
OutputAssignment mixer.set_output_verified native.root
OutputRead mixer.set_send_bypass_verified before.control.bypass
OutputRead mixer.set_send_output_verified,mixer.set_send_mode_verified slot root item
Project project.save_as element
DisplayMode transport.get_state beats[0].element originals[0].element checkedItem
DisplayMode transport.get_state,project.tempo_mode popup menu
Markers nav.open_marker_list bar close main focusedWindow focusedElement original.control item window
Tracks track.select target railNow header child mixer originalFocus saved.scrollbar scroll.scrollbar rail headers[index] trackHeaders tracksGroup window
Tracks track.rename field editor
Tracks track.set_arm record
Tracks track.set_mute,track.set_solo,track.set_arm control
Tracks track.sort_verified item leaf undo
Transport transport.play,transport.record,transport.toggle_cycle,transport.toggle_metronome,transport.toggle_count_in,transport.toggle_autopunch element
Transport transport.set_tempo slider digit
Transport transport.goto_position now.sliders[i]
TempoMapAX project.set_tempo_event boundControl
ProjectTempoModeAX project.tempo_mode item button
DisplayMode project.tempo_mode item.element
VerifiedPlugins plugin.set_param_verified slider opened
MCUChannel plugin.set_param_verified current.mixer controls[0].element close
Transport transport.set_cycle_range s e
AXValueExtractors transport.get_state element
ArmKeyCommandSetup system.setup_arm_key searchField learn cur el closeButton decline
ControlSurfaceSetup system.setup_control_surface item newMenu install row add popup connect button
LibraryAccessor library.list at:_point parent targetEl scrollBar
MIDIKeyCommandCheckSession system.setup_midi_key_commands search button
MIDIKeyCommandLearnSession system.setup_midi_key_commands target.learn target.outline
PluginInspector plugin.get_inventory node chosen
AutomationMode automation.set_mode owned
AuxBus mixer.ensure_aux_bus_verified item leaf active.mixer
ExactTrackNameAdapter track.rename pair.strip.mixer
SavedTrackColor track.set_color region close at:_point
AuxBusRemoval mixer.remove_aux_bus_verified item deletes[0] whole.mixer
ChordTrack chord.write owner.element own at:_point menu
EditCommands edit.normalize,edit.toggle_step_input entry.item group title menu mainWindow item cancels[0]
Editing edit.split,edit.join,edit.delete menuItem
InputMonitoring track.set_input_monitoring checkbox
Library library.list target.popup menu
MarkerDelete nav.delete_marker inventory.table targetRow control entry menu
MarkerListRestoration nav.release_marker_list main focusedWindow focusedElement button
MarkerNaming nav.rename_marker editor button bar mainBefore item field
Mixer mixer.get_state arrangeWindow
MixerDraw plugin.set_param_verified leaf
MixerName mixer.get_channel_strip editor
MixerPopup track.select button
MixerPopup mixer.set_send_output_verified,mixer.set_input_bus_verified,mixer.set_send_mode_verified control menu found[0] item current.mixer
ModalReconcile system.dialog_respond menu
OutputAssignment mixer.set_output_verified slotButton item
PatchBrowser track.set_instrument browser.replaceSwitch prior e bar root chips[0] category controls[0] instruments item browser.field filter row
PluginRemove plugin.remove button acquired item
Plugins plugin.insert targetSlot.element acquired leaf edit entry
Project project.new fileItem newItem chooseButton
Project project.open held button fields[0] goToFolder item
Project project.save_as filenameField saveButton
Quantize edit.quantize,edit.region_tempo menu control target.value item button
RegionTempo edit.region_tempo state.button target.group button
RegionCreate region.create held.element menu item
RegionRename region.rename editor focused
RegionRender edit.bounce_in_place child button target menu
RegionSelectionRestore edit.select_all $0 item
Regions region.select_last item element
SelectionAssociation track.select headers[index] actionBoundary.child child selected root view leaf before.control live.control current.control rail mixer control originalFocus
SideChain mixer.set_side_chain_verified target button close first.items[chosen[0]] saved had fields[0] editor
SliderSteps mixer.set_volume,mixer.set_pan,mixer.set_send_level_verified slider
TrackCommands track.create_audio,track.create_instrument,track.duplicate,track.delete window item
VerifiedPlugins plugin.set_param_verified,plugin.insert_verified,plugin.set_bypass_verified item initial.control pair.strip.strip binding.mixer destination focus menu element original slot.element rootMenu pane.window window main leaf cancel close
Views nav.set_zoom_level sliders[index]
Views navigate.toggle_view element
ControlSelection track.select mixer.owner live.owner header rail.rail
MCUChannel track.select live.owner
TrackStacks track.stack mixer.mixer
ControlsViewBooleanParameterWriter plugin.set_param_verified switcher target checkbox
MIDITrackExportPanel midi.export_track_midi popup filename path button cancel element
EventListReadbackCollector midi.transform_region control
EventListReadbackCollector midi.read_track_notes,midi.read_selected_region_events eventTab tab button acquisition.menu
EventListReadbackCollector midi.read_track_notes,midi.read_selected_region_events,midi.read_region_events,midi.transform_region table
OSCEditorWindowWatch view.toggle_plugin_windows button
BouncePanel project.bounce segment bar confirm save popup items[0] menu box
ExportPanel project.export_run create cancel app window menu list control filename field confirm button
StemExport project.export_run window
OwnedAuxLifecycle mixer.remove_aux_bus_verified ownedMenu.menu bindings[0].mixer options edit finalDelete
"""

PIPELINE_DRIVES = {
    "settings": "settings_general", "panel": "project.save_as import_midi bounce_project",
    "import_clock_or_score": "import_midi", "new_track": "new_project", "cancel_new_track": "new_project", "create": "new_project", "close": "project.close", "popup": "settings_general bounce_project",
    "close_aux": "settings_general", "focus": "track_focus", "select_all": "edit.select_all",
    "advance_end": "bounce_project", "bounce": "bounce_project", "restore_output": "bounce_project",
    "select": "edit.select_all", "positions": "nav.open_marker_list", "cut_lead": "track_focus",
    "menu_any": "nav.create_marker", "choose_tracks": "track.select", "create_submix": "track.stack",
    "toggle": "track.stack", "browser": "view.toggle_library", "make": "track.set_instrument",
    "open_slot": "sampler_release", "prepare": "sampler_release", "preset_menu": "plugin.scan_presets", "load_sample": "track.set_instrument",
    "close_loaded": "track.set_instrument", "alternate": "track.set_instrument", "resolve_here": "track.set_instrument",
    "complete_panel": "track.set_instrument", "folder_select": "track.set_instrument", "correct": "track.set_instrument",
    "write_level": "mixer_fader", "band": "eq_bypass", "controls": "plugin.get_parameters_verified",
    "insert": "plugin.insert", "sampler_release": "sampler_release", "readback": "plugin.get_parameters_verified",
}


def python_target(call):
    target = call.args[int(call.func.attr in ("click", "tap"))]
    if isinstance(target, ast.Call):
        if isinstance(target.func, ast.Attribute) and target.func.attr == "get":
            if len(target.args) > 2 and isinstance(target.args[2], ast.Constant):
                raise ValueError("unbound drive label " + str(target.args[2].value))
            return ast.literal_eval(target.args[1])
        return ast.unparse(target.func).split(".")[-1]
    if isinstance(target, ast.Lambda):
        return "mapping" if "self.mapping()" in ast.unparse(target.body) else ""
    return ast.unparse(target)


PIPELINE_TARGETS = {
    "press": "e", "set": "e first", "click": "e", "menu": "root", "popup": "MenuItem e",
    "close_aux": "el", "panel": "Button f field ck", "import_clock_or_score": "Button", "new_track": "Button one control toggle", "cancel_new_track": "one", "create": "Button", "advance_end": "reveal",
    "bounce": "Button", "write": "e", "raise_window": "w", "close": "Button", "fit_window": "w",
    "scroll": "bar", "reveal": "target", "drive_toggle": "element resolve", "settings": "RadioButton",
    "focus": "mapping", "restore_output": "Button", "select_all": "mapping", "cut_lead": "radio region",
    "choose_tracks": "command", "create_submix": "radio field button Button", "positions": "el",
    "select": "region", "toggle": "arrow", "make": "search", "open_slot": "button", "prepare": "Button", "load_sample": "f load",
    "close_loaded": "el", "alternate": "browser_one row", "complete_panel": "Button", "preset_menu": "pop",
    "correct": "row", "folder_select": "row", "resolve_here": "Button", "write_level": "element",
    "band": "el Button", "insert": "one pop focus slot el", "sampler_release": "Button el",
    "drive": "e", "setraw": "e", "controls": "btn items[0]", "readback": "el Button",
}


def site_name(node):
    # Python 3.9 inserts an extra space before a parameterless lambda's colon.
    return ast.unparse(node).replace("lambda :", "lambda:")


def bindings(data):
    rows = data["locales"]["ko-KR"]
    result = {}
    native_targets = {}
    for line in SWIFT_DRIVES.strip().splitlines():
        channel, names, *targets = line.split()
        for target in targets:
            native_targets[channel, target] = names.split(",")
    for file, sites in data["sites"].items():
        bound = result[file] = {}
        channel = Path(file).stem.split("+")[-1]
        if file.startswith("Scripts/"):
            tree = ast.parse((ROOT / file).read_text())
            owners = {site_name(n): f.name for f in ast.walk(tree) if isinstance(f, ast.FunctionDef)
                      for n in ast.walk(f) if isinstance(n, ast.Call)}
        for site in sites:
            if not file.startswith("Scripts/"):
                target = site.split("(", 1)[1].split(",")[0].strip().rstrip(")").replace(" ", "_")
                if channel in ("AXHelpers", "Press"):
                    names = [key for key, row in rows.items() if "Accessibility" in [p["path"] for p in row["preferred"]]]
                else:
                    names = native_targets.get((channel, target))
            else:
                owner = owners[site]
                call = ast.parse(site, mode="eval").body
                if call.func.attr == "CGEventPost" and owner in ("tap", "choose_pathrow", "CGEventPost"):
                    bound[site] = (["sampler_choose_path"] if owner == "choose_pathrow" else
                                   [k for k, row in rows.items() if row["fallback"]])
                    continue
                if (call.func.attr not in ("menu", "drive_toggle")
                        and python_target(call) not in PIPELINE_TARGETS.get(owner, "").split()):
                    raise ValueError(f"unbound drive {owner} {site}")
                if call.func.attr == "drive_toggle":
                    names = [ast.literal_eval(call.args[0])]
                elif call.func.attr == "menu" and all(isinstance(a, ast.Constant) for a in call.args):
                    names = [k for k in rows if k.startswith("menu.") and
                             rows[k]["find"]["menu"] == [a.value for a in call.args]]
                elif call.func.attr == "menu" and isinstance(call.args[0], ast.Starred) and isinstance(call.args[0].value, ast.Call):
                    menu_call = call.args[0].value
                    names = ([ast.literal_eval(menu_call.args[0])] if menu_call.func.attr == "menu"
                             else ["menu.edit.cut_insert_time.cut_section_between_locators"])
                elif owner in ("drive", "setraw"):
                    names = [k for k in rows if rows[k]["find"].get("role") == "AXSlider" and k != "mixer_fader"]
                elif owner == "insert" and ("press(pop," in site or "chromaverb_room_type" in site):
                    names = ["chromaverb_room_type"]
                elif owner == "drive_toggle":
                    names = [k for k, row in rows.items() if row["fallback"] and k != "sampler_choose_path"]
                elif owner in ("write", "press", "set", "click", "menu", "fit_window", "raise_window", "scroll", "reveal"):
                    names = [k for k, row in rows.items() if "operation" not in row["find"]]
                else:
                    names = PIPELINE_DRIVES.get(owner, "").split()
            if not names or not set(names) <= rows.keys():
                raise ValueError(f"unbound drive {file} {site}: {names}")
            bound[site] = names
    return result


def drive_sites():
    """Keep individual writes visible even when two actions use the same label or no label."""
    sites = {}
    for path in sorted(SWIFT.rglob("*.swift")):
        if "Qualification" in path.parts:
            continue
        source = re.sub(r"//[^\n]*", "", path.read_text())
        # Preserve the receiver and attribute: AXFocused on a field and AXValue on its
        # editor are different actions. Line numbers alone drift with unrelated edits.
        for match in re.finditer(
            r"\b(\w+\.(?:performAction|performActionResult|setAttribute|setAttributeValue|press|click)|"
            r"AXUIElement(?:PerformAction|SetAttributeValue))\s*\(([^)\n]*(?:\n\s*[^)\n]*)?)", source
        ):
            method, args = match.groups()
            if method in ("held.press", "Rung.press"):
                continue
            target = re.split(r",\s*(?:runtime|value):", args)[0].split(",")[:2]
            sites.setdefault(str(path.relative_to(SWIFT)), []).append(
                " ".join((method + "(" + ",".join(target) + ")").split()))
    for path in PIPELINE:
        tree = ast.parse(path.read_text())
        for node in ast.walk(tree):
            if not isinstance(node, ast.Call) or not isinstance(node.func, ast.Attribute):
                continue
            if node.func.attr == "CGEventPost":
                sites.setdefault(str(path.relative_to(ROOT)), []).append(site_name(node))
                continue
            if isinstance(node.func.value, ast.Name) and node.func.value.id not in ("self", "s"):
                continue
            if node.func.attr in ("drive_toggle", "press", "click", "menu", "tap", "set", "write", "perform",
                                  "AXUIElementSetAttributeValue", "AXUIElementPerformAction"):
                sites.setdefault(str(path.relative_to(ROOT)), []).append(site_name(node))
    return sites


NATIVE = SWIFT / "SelectorAtlas/GeneratedUIFlows.swift"


def patch_flow(row):
    source = (SWIFT / "Channels/AccessibilityChannel+PatchBrowser.swift").read_text()
    replace, = re.findall(r'static let replaceIdentifier = "([^"]+)"', source)
    field, table = re.findall(r'let (?:field|table) = .*?== k(AX\w+)Role', source)
    (role,) = re.findall(r'getRole\(current\[position\], .*?== k(AX\w+)Role', source)
    ordered = re.search(r'guard browser.replaces == true.*?setAttribute\(browser.field, k(AX\w+)Attribute as String, patch'
                        r'.*?performAction\(browser.field, k(AX\w+)Action.*?hits = browser.exactMatches\(patch, rows: rows'
                        r'.*?hitCount = hits.count.*?guard searching\(\), hitCount <= 1 else.*?if let position = hits.first'
                        r'.*?guard current.count == rows.count, name == patch,.*?last.names == before.names.*?last.refusal'
                        r'.*?getAttribute\(row, kAXSelectedAttribute.*?setAttribute\(row, k(AX\w+)Attribute as String, kCFBooleanTrue',
                        source, re.S)
    if not ordered:
        raise ValueError("unrecognized patch browser workflow")
    write, confirm, select = ordered.groups()
    row["find"]["controls"].append(replace)
    row["preconditions"].update({replace: True, "track": "unchanged exclusive selection", "existing_filter": False})
    row["find"]["steps"] = [
        dict(role=field, scope="parent of " + replace, path=write, value="$patch"),
        dict(role=field, path=confirm, readback="filter equals $patch"),
        dict(role=role, scope=table, name="$patch", unique=True, selected=False, path=select, value=True)]
    row["readback"] = "target name or strip shows patch, neighbors unchanged, filter, text and Browser restored"


def native(data):
    """The standalone CLI carries the same server section when shipped without docs."""
    rows = data["locales"][LOCALES[0]]
    lines = ["// Generated by python3 -m Scripts.ui_flows", "extension UIFlow {"]
    lines.append('    static let censusHost = ' + json.dumps(data["logic"]["measured_host"]))
    for key, row in rows.items():
        if "native" not in row:
            continue
        for locale in LOCALES:
            other = data["locales"][locale][key]
            if (other["native"], other["find"]["controls"]) != (row["native"], row["find"]["controls"]):
                raise ValueError("inconsistent native plan " + key)
        prop = row["native"]["property"]
        policy = row["find"]["controls"][0]
        lines.append(f"    static let {prop} = AXLocalePolicy.{policy}")
        if row["native"]["paths"]:
            lines.append(f'    static let {prop}Paths = rungs("{key}")')
    lines.extend(['    static let embedded = #"""', json.dumps(server_section(data), indent=4),
                  '"""#', '}', ''])
    return "\n".join(lines)


def server_section(data):
    rows = data["locales"]["en-US"]
    table = (SWIFT / "Channels/RoutingTable.swift").read_text()
    channels = {key: [] for key in re.findall(r'^\s*"([^"]+)":\s*\[\]', table, re.M)}
    for key, route in swift_tables()[0].items():
        channels[key] = [p["path"] for p in rows[key]["preferred"]] if route else []
    ladders = {key: row["native"]["paths"] for key, row in rows.items() if "native" in row}
    return dict(channels=channels, ladders=ladders)


def bind_controls(rows, atlas):
    # Relationships only. All spellings, channel orders, menu paths and observers
    # come from the product, live recipes and measured menu censuses.
    def bind(pattern, *keys):
        for route, row in rows.items():
            if re.fullmatch(pattern, route):
                row["find"]["controls"] = list(keys)
                for key in keys:
                    if key not in atlas:
                        raise ValueError(f"{route} has no policy for {key}")

    bind(r"transport\.(rewind|fast_forward|goto_position)", "barSliderLabel", "goToPositionMenuItem")
    bind(r"transport\.(get|set)_tempo", "tempoSliderLabel", "tempoFieldLabel")
    bind(r"transport\.stop", "controlBar/stopButton", "transportPlayControl")
    bind(r"transport\.get_state", "controlBarGroupLabel")
    bind(r"transport\.set_cycle_range", "cycleRangeStart", "cycleRangeEnd")
    bind(r"track\.(get_tracks|get_selected|select|set_color)", "trackHeadersDescription")
    bind(r"track\.set_color", "trackHeadersDescription", "trackColorWindow")
    bind(r"track\.create_drummer", "trackTypeDrummer", "createButton", "cancelButton")
    bind(r"track\.rename", "renameTrackMenuItem")
    bind(r"track\.sort_verified", "sortTracksByMenuItem")
    bind(r"track\.set_mute", "trackMuteButton")
    bind(r"track\.set_solo", "trackSoloButton")
    bind(r"track\.set_arm|tracks\.arm_only", "trackRecordEnableCheckbox")
    bind(r"track\.set_input_monitoring", "trackInputMonitoringButton")
    bind(r"track\.set_automation|automation\.set_mode", "automationModeContext")
    bind(r"track\.set_instrument|library\..*|view\.toggle_library", "controlBar/libraryButton", "browserMenuItem")
    patch_flow(rows["track.set_instrument"])
    for route, prop in [("track.set_mute", "mute"), ("track.set_solo", "solo"), ("track.set_arm", "arm"),
                        ("track.set_input_monitoring", "monitor")]:
        rows[route]["native"] = dict(property=prop, paths=["AXPress", "keyboard"] if prop != "monitor" else [])
    bind(r"mixer\.(get_state|get_channel_strip)|project\.inspect_session", "mixerStripNameField")
    bind(r"mixer\.set_(master_)?volume", "sliderVolumeHint")
    bind(r"mixer\.set_pan", "sliderPanHint")
    bind(r"mixer\..*output_verified", "outputSlotHelpKeyword", "outputPopupBusSubmenuTitle")
    bind(r"mixer\..*input_bus_verified", "inputSlotHelpKeyword")
    bind(r"mixer\..*send.*", "sendSlotHelpKeyword", "mixerSendButton", "mixerSendKnob")
    bind(r"mixer\..*aux_bus_verified", "mixerCreateAuxiliaryChannelStrip", "mixerTypeFilterAux")
    bind(r"mixer\..*side_chain_verified", "sideChainPopupHelp", "sideChainCaption")
    bind(r"plugin\..*", "audioPluginSlotLabel", "pluginSlotOpenControl")
    bind(r"plugin\.remove", "pluginSlotNoPluginMenuItem")
    bind(r"plugin\.set_bypass_verified", "pluginBypassControl", "pluginEditorBypassControl")
    bind(r"nav\..*marker.*", "openMarkerListMenuItem", "markerContainerKeywords")
    bind(r"nav\.rename_marker", "renameMarkerMenuItem")
    bind(r"nav\.delete_marker", "markerListDeleteMenuItem")
    bind(r"nav\..*zoom.*", "verticalZoomSlider", "horizontalZoomSlider")
    bind(r"edit\.move_to_focused_track", "toFocusedTrackMenuItem")
    bind(r"edit\.region_tempo", "regionGeneral", "regionMore", "regionFlex", "regionSmartTempo",
         "regionTempoOff", "regionTempoOn", "regionAlignBars", "regionAlignBeats", "regionExpanded", "regionCollapsed",
         "deleteManualFlexMarkers", "cancelButton", "okButton")
    bind(r"edit\.quantize", "quantizeModePopupValue")
    bind(r"edit\.normalize", "tracksFunctionsControl", "normalizeRegionGainMenuItem")
    bind(r"edit\.toggle_step_input", "showStepInputKeyboardMenuItem")
    bind(r"navigate\.toggle_view", "controlBar/mixerButton", "controlBar/inspectorButton", "controlBar/editorsButton")
    bind(r"system\.dialog_(state|respond)", "okButton", "cancelButton")
    bind(r"tracks\.record_sequence", "transportRecordControl", "transportPlayControl", "regionHelpKeyword")
    bind(r"project\.save(_as)?", "savePanelWindowTitle", "saveConfirmationButton")
    bind(r"project\.(get_info|close|quit|open)", "arrangeWindowTitleSuffix")
    bind(r"project\.tempo_mode", "projectSettingsMenuItem", "smartTempoSettingsMenuItem", "projectTempoModeLabel",
         "keepProjectTempo", "adaptProjectTempo", "automaticProjectTempo")
    bind(r"project\.(get_tempo_map|set_tempo_event)", "tempoListNumberOfItemsLabel")
    bind(r"project\.export_(run|resume)", "exportMenuItem", "allTracksAsAudioFilesMenuItem")
    bind(r"view\..*mixer.*", "controlBar/mixerButton")
    bind(r"view\.toggle_inspector", "controlBar/inspectorButton")
    bind(r"view\.toggle_score_editor", "scoreEditorTab")
    bind(r"view\.toggle_piano_roll", "pianoRollEditorTab")
    bind(r"view\.toggle_step_editor", "openStepEditorMenuItem")
    bind(r"automation\.toggle_view|view\.toggle_automation", "tracksAutomationButtonHelp")
    bind(r"region\..*|project\.get_regions", "regionHelpKeyword")
    bind(r"region\.create", "createMIDIRegionMenuItem")
    bind(r"chord\..*", "chordTrackLane", "chordTrackChordGroupFormat")
    bind(r"midi\.export_track_midi", "allMIDITracksAsMIDIFileMenuItem")
    bind(r"midi\.read_.*", "eventListTab")
    bind(r"midi\.transform_region", "eventListTab", "eventListColumnNumber", "eventListColumnValue")
    for route, key in (("project.new", "new_project"), ("project.bounce", "bounce_project"),
                       ("midi.import_file", "import_midi")):
        rows[route]["find"].update(rows[key]["find"])


def observer(route):
    """Postconditions for routes without a fixture recipe. Never infer success from dispatch."""
    family, action = route.split(".", 1)
    if family == "transport":
        return {
            "stop": "Play and Record AXValue both off",
            "pause": "Play on, two stationary playhead readings",
            "resume": "Play on and playhead advances",
            "stop_wind": "playhead stationary after Stop",
            "set_tempo": "tempo display equals requested BPM, check tempo events separately",
            "get_tempo": "readable numeric tempo",
            "get_state": "readable Play and Record AXValues",
            "goto_position": "playhead bar, beat, division and tick equal requested position",
            "set_cycle_range": "left and right locators equal requested range",
            "capture_recording": "new recorded region on target track",
        }.get(action, "control bar AXValue changes to target")
    if family == "track":
        if action in ("set_mute", "set_solo", "set_arm"):
            return "AXValue on the same named header equals requested flag"
        return {"rename": "header text equals requested name", "get_selected": "AXSelected header indices",
                "get_tracks": "ordered named track headers", "set_color": "target track color equals requested color",
                "create_stack": "new stack header contains selected tracks",
                "set_instrument": "loaded instrument matches requested patch"}[action]
    if family == "mixer":
        return {"set_volume": "fader level display equals requested dB step",
                "set_pan": "pan position equals requested step",
                "set_input_bus_verified": "input slot names requested bus",
                "get_side_chain_verified": "unique marked side chain menu item",
                "set_side_chain_verified": "marked side chain menu item equals request"}.get(
                    action, "named strip controls agree with requested state")
    if family == "view" or route == "automation.toggle_view":
        return "pane visibility and selected tab match requested state or invert prior state"
    if family == "nav":
        return {"open_marker_list": "Marker List table present", "release_marker_list": "owned list closed",
                "get_markers": "ordered marker table rows with readable positions"}[action]
    if family == "region":
        return "requested row alone AXSelected" if action == "select_last" else "region names, positions and lengths"
    if route == "plugin.scan_presets":
        return "settings menu lists the requested plug-in’s presets"
    if family == "plugin":
        return "selected insert identity and parameter display values match requested settings"
    if family == "library":
        return "Browser table rows and selected path match the requested patch"
    if route == "edit.region_tempo":
        return "Flex and Smart Tempo read back on the same selected audio region"
    if route == "project.tempo_mode":
        return "Project Tempo Mode matches after reopening Smart Tempo"
    if route == "project.set_tempo_event":
        return "requested BPM at the exact position and unchanged tempos at every other position"
    if family == "project":
        return "readable tempo events" if action == "get_tempo_map" else "AXDocument matches front project"
    if route == "edit.move_to_focused_track":
        return "region on focused track with unchanged position and length"
    return "unqualified without independent channel feedback"


@lru_cache(maxsize=None)
def pinned_digest(uri):
    from Scripts import logic_canon as canon
    return canon.resolve_offline(canon.CanonRef.parse(uri))


def cite_keys(row):
    from Scripts import logic_canon as canon
    from Scripts.observations.census_areas import CODES
    citations = []
    for uri in row["keys"]:
        if not isinstance(uri, str):
            citations.append(uri)
            continue
        ref = canon.CanonRef.parse(uri)
        matches = [v for locale, values in row["labels"].items() if CODES[locale] == ref.locale
                   for v in values if canon.short_digest(v) == pinned_digest(uri)]
        # With and without a no-break space it is one text to the index.
        if len(set(map(canon.normalize, matches))) != 1:
            raise ValueError(f"expected one pinned label for {uri}")
        value = matches[0]
        # JSON escapes embedded newlines. Preserve the complete row address for
        # multiline alerts and verify the decoded text against the same index.
        address = ({field: getattr(ref, field) for field in ("source", "unit", "locale", "key", "field")}
                   if "\n" in value else uri)
        citations.append(dict(ref=address, value=value))
    return citations


def resource_keys(row):
    from Scripts import logic_canon as canon
    keys = []
    for item in row["keys"]:
        if isinstance(item, list):
            keys.append(item)
            continue
        if not isinstance(item, dict) or not isinstance(item.get("value"), str) or "ref" not in item:
            raise ValueError("missing control citation or value")
        ref = item["ref"]
        uri = str(canon.CanonRef(**ref)) if isinstance(ref, dict) else ref
        if canon.short_digest(item["value"]) != pinned_digest(uri):
            raise ValueError(f"incorrect control citation for {uri}")
        keys.append(uri)
    return keys


def resource_digest(data):
    """Cover only captured table inputs. Sites, routes and selectors must always regenerate."""
    import hashlib
    rows = {key: (resource_keys(r), r["labels"]) for key, r in data["controls"].items() if r["keys"]}
    commands = [(r["keys"], r["labels"]) for r in data["commands"]]
    payload = [data["logic"], data["resources"]["keyCount"], rows, commands]
    return hashlib.sha256(json.dumps(payload, sort_keys=True).encode()).hexdigest()


def replay_resources(data):
    """Reuse the pinned table rows only, never the installed update's strings or any action."""
    from Scripts.observations import census_areas, locale_canon_value
    if data["logic"] != census_host(LOGIC) or data["resources"].get("digest") != resource_digest(data):
        raise ValueError("missing or changed resource snapshot for declared Logic")
    derived = locale_canon_value._load("atlas_derived", ROOT / "Scripts/check-labelsets-are-derived.py")
    source = (SWIFT / "Accessibility/AXLocalePolicy.swift").read_text()
    refs = {name: keys for name, _, keys, _ in derived.derivations(source)}
    policies = json.loads((ROOT / "docs/locale/ui-labels.json").read_text())["labels"]
    vectors, parameters, values, resources = {}, {}, {}, {}
    for row in data["commands"]:
        vectors[tuple(row["labels"][l] for l in census_areas.CODES)] = row["keys"]
    for name, row in data["controls"].items():
        keys, labels = resource_keys(row), row["labels"]
        if name in refs:
            if keys != refs[name]:
                # The policy cites another row by now. Its texts are held against the pinned index, as for a new label.
                labels = pinned_labels(refs[name], policies[name])
                if refs[name] and not labels["en-US"]:
                    raise ValueError("new installed resource capture required for " + name)
            values[name] = labels
        elif keys and isinstance(keys[0], list):
            if not row.get("source"):
                resources[name] = row
            elif keys[0][0] == "MADSP":
                for _, unit, pid in keys:
                    parameters.setdefault((unit, labels["en-US"][0]), []).append(pid)
            else:
                vectors[tuple(labels[l][0] for l in census_areas.CODES)] = keys
    # A label the map has not seen yet: the policy's own texts, each held against the pinned digest of its language.
    for name in refs.keys() - data["controls"].keys():
        if refs[name] and name in policies:
            values[name] = pinned_labels(refs[name], policies[name])
    return refs, values, vectors, parameters, resources, data["resources"]["keyCount"]


def pinned_labels(uris, entry):
    """A policy's own texts, each held against the pinned digest of its language."""
    from Scripts import logic_canon as canon
    from Scripts.observations import census_areas
    names, result = [entry["canonical"], *entry["variants"]], {}
    for locale, code in census_areas.CODES.items():
        digests = set()
        for ref in map(canon.CanonRef.parse, uris):
            # English can stand in the window's own file while the other languages have a table of the same name.
            for source in dict.fromkeys((ref.source, "strings")):
                try:
                    digests.add(pinned_digest(str(canon.CanonRef(source, ref.unit, code, ref.key, ref.field))))
                except canon.CanonError:
                    pass        # this language does not ship the row there
        # A policy matches in any case, so its text can differ from the shipped one in capitals: "trim" for "Trim". The digest knows which.
        cased = {form for v in names for form in (v, v.capitalize(), v.title(), v.upper(), v.lower())}
        derived = entry.get("coverage_derived", {}).get(locale, "")
        result[locale] = (sorted({v for v in names if canon.short_digest(v) in digests})
                          or sorted({v for v in cased if canon.short_digest(v) in digests})
                          or sorted({v for v in names if ":ships_up_to_case:" in derived and derived.endswith(":" + v)}))
    return result


@lru_cache(maxsize=1)
def installed():
    """Use the locale lane's pinned corpus. Only open tables referenced by this product."""
    from Scripts.observations.locale_canon_value import Corpus
    from Scripts import logic_canon
    if logic_canon.load_manifest()["logic"] != DECLARED:
        raise ValueError("atlas and canon build differ")
    if DECLARED != LOGIC or logic_canon.app_build(logic_canon.DEFAULT_APP) != LOGIC:
        return replay_resources(load())
    corpus = Corpus()
    if corpus.manifest["logic"] != LOGIC:
        raise ValueError("atlas and installed resource build differ")
    return read_resources(corpus.canon, corpus.app, corpus.rows_of)


def read_resources(canon, app, rows_of):
    from Scripts.observations import census_areas
    from Scripts import nibarchive
    base = Path(census_areas.LOGIC_STRINGS).parent
    principal = [str(base / ("Localizable" + suffix + ".strings"))
                 for suffix in ("", "-PluginSearch", "-UniversalContentManager")]
    refs = {name: [canon.CanonRef.parse(key) for key in keys] for name, keys in rows_of.items()}
    units = {r.unit for rows in refs.values() for r in rows if r.source in ("strings", "nibstrings")}
    tables = {}
    prefs = str(base / "PrefsGlobal.strings")
    for unit in sorted(units.union(principal, {prefs})):
        path = Path(app) / unit
        for loc, code in census_areas.CODES.items():
            file = path.parent / (code + ".lproj") / path.name
            if file.exists():
                tables[unit, loc] = canon.parse_strings(file.read_bytes(), path=str(file))
            elif code == "en":
                nib = path.parent / "Base.lproj" / (path.stem + ".nib")
                if nib.is_file():
                    tables[unit, loc] = dict(canon._nib_localizable_pairs(nibarchive.parse(nib.read_bytes()), unit))
    help_rows = {(u, l, k, f): v for u, l, k, f, v in canon.extract_quickhelp(app)}
    values = {}
    for name, rows in refs.items():
        values[name] = {}
        for loc, code in census_areas.CODES.items():
            labels = {help_rows.get((r.unit, code, r.key, r.field)) if r.source == "quickhelp"
                      else tables.get((r.unit, loc), {}).get(r.key) for r in rows}
            values[name][loc] = sorted(labels - {None, ""})
    vectors = {}
    for unit in principal:
        keys = tables[unit, "en-US"].keys()
        if any(tables[unit, loc].keys() != keys for loc in census_areas.CODES):
            raise ValueError(f"locale key drift in {unit}")
        for key in sorted(keys):
            vector = tuple(tables[unit, loc][key].replace("\xa0", " ") for loc in census_areas.CODES)
            vectors.setdefault(vector, []).append([Path(unit).name, key])
    parameters = {}
    for plugin, _, pid, field, name in canon.extract_madsp(app):
        if field == "name":
            parameters.setdefault((plugin, name), []).append(pid)
    resources = {}
    for key, unit, name, role in (
        ("settings.27.label", prefs, "27.label", "AXRadioButton"),
        ("settings.FAh-CO-ZL6.title", prefs, "FAh-CO-ZL6.title", "AXMenuItem"),
        ("region.muted", principal[0], "%@, muted", "AXLayoutItem"),
    ):
        resources[key] = dict(keys=[[Path(unit).name, name]], roles=[role],
                              labels={l: [tables[unit, l][name]] for l in census_areas.CODES})
    return rows_of, values, vectors, parameters, resources, sum(map(len, vectors.values()))


def resource_changes(baseline, values, vectors):
    changes = {}
    for name, row in baseline["controls"].items():
        if name in values and row["labels"] != values[name]:
            changes[name] = {"expected": row["labels"], "observed": values[name]}
    for command in baseline["commands"]:
        vector = tuple(command["labels"][l] for l in baseline["resources"]["locales"])
        keys = vectors.get(vector, [])
        if command["keys"] != keys:
            changes[command["id"]] = {"expected": command["keys"], "observed": keys}
    return changes


def compare_bundle(app, baseline):
    """Diagnostic only. Never replace the pinned corpus with another build."""
    from Scripts import logic_canon
    refs = {k: keys for k, v in baseline["controls"].items()
            if (keys := resource_keys(v)) and isinstance(keys[0], str)}
    _, values, vectors, _, resources, count = read_resources(logic_canon, app, refs)
    values.update({key: row["labels"] for key, row in resources.items()})
    return dict(keyCount=count, changes=resource_changes(baseline, values, vectors))


DISPATCHERS = ("globalMenuItemCall:", "localMenuItemAction:")


@lru_cache(maxsize=1)
def locale_tools():
    # locale_compare is also a standalone script with sibling imports.
    sys.path.insert(0, str(ROOT / "Scripts"))
    try:
        from Scripts import locale_compare
    finally:
        sys.path.pop(0)
    return locale_compare


def lookup_roles():
    """Follow typed AX lookups where the policy declares text but no role."""
    roles = {}
    for channel, pattern in (
        ("Transport", r"of: transport,\s*role: k(AX\w+)Role,.*?AXLocalePolicy\.(cycleRangeStart)\."),
        ("SideChain", r"func isPopUp\((?:(?!kAX).)*?\) == k(AX\w+)Role as String.*?isPopUp\(\$0\) && AXLocalePolicy\.(sideChainPopupHelp)"),
        ("SideChain", r"getRole\(caption, runtime: ax\) == k(AX\w+)Role as String\s*&& AXLocalePolicy\.(sideChainCaption)"),
        ("ChordTrack", r"if role == k(AX\w+)Role as String \{(?:(?!kAX\w+Role).){0,400}?AXLocalePolicy\.(chordTrackLane)"),
        ("Views", r"let buttons = AXHelpers.findAllDescendants\(of: window, role: k(AX\w+)Role.*?AXLocalePolicy\.(tracksAutomationButtonHelp)"),
    ):
        source = (SWIFT / f"Channels/AccessibilityChannel+{channel}.swift").read_text()
        for role, key in re.findall(pattern, source, re.S):
            roles[key] = [role]
    views = (SWIFT / "Channels/AccessibilityChannel+Views.swift").read_text()
    role, = re.findall(r"let tabs = AXHelpers.findAllDescendants\(of: window, role: k(AX\w+)Role", views)
    for policy in re.findall(r"toggleEditor\(AXLocalePolicy\.(\w+)", views):
        roles[policy] = [role]
    roles["regionFlex"] = ["AXCheckBox"]
    for policy in ("regionGeneral", "regionMore", "regionSmartTempo"):
        roles[policy] = ["AXButton"]
    roles["cycleRangeEnd"] = roles["cycleRangeStart"]
    return roles


def compile_atlas(data):
    from Scripts.observations import census_areas
    from Scripts.livekit.recipe_runner import CENSUS
    locale_compare = locale_tools()
    refs, values, vectors, parameters, resources, key_count = installed()
    languages = list(census_areas.CODES)
    data["resources"] = dict(locales=languages, keyCount=key_count)
    menus, witnesses, areas, faders = {}, {}, {}, {}
    hints = json.loads((ROOT / "docs/locale/ui-labels.json").read_text())["labels"]["sliderVolumeHint"]
    for locale in languages:
        tree = locale_compare.flatten(json.loads((ROOT / "Fixtures/Locale" / (locale + ".json")).read_text()))
        for path, node in tree.items():
            if node.get("Identifier"):
                witnesses.setdefault(node["Identifier"], {})[locale] = (path, node)
        with open(CENSUS % locale) as stream:
            host = json.loads(next(stream))["host"]
            if host["locale"] != locale or any(host[k] != v for k, v in LOGIC.items()):
                raise ValueError("wrong census " + locale)
            census = list(map(json.loads, stream))
            faders[locale] = sorted({r["description"] for r in census if r.get("role") == "AXSlider"
                                     and "AXLayoutArea" in r["path"] and r.get("description") in hints["variants"]})
            if len(faders[locale]) != 1:
                raise ValueError(f"ambiguous mixer fader in {locale}")
            if locale == "en-US":
                area_names = {v: key for key, names in census_areas.names(locale).items() for v in names}
                for r in census:
                    parts = re.findall(r"\[([^\]]+)\]", r.get("path", ""))
                    area = next((area_names[p] for p in reversed(parts) if p in area_names), r.get("surface"))
                    for field in ("identifier", "description", "title"):
                        if r.get(field):
                            areas.setdefault(r[field], set()).add((area, r.get("role")))
            menus[locale] = [r for r in census if r.get("surface") == "arrange.menus"
                             and r.get("identifier") in DISPATCHERS and r.get("title", "").strip()]
    # The closed 391-command layout omits these submenus as whole groups.
    # Use the menu ancestry, never a translated leaf or a range of offsets.
    optional = {("Edit", "Move", "Set Nudge Value to"), ("Edit", "Time Stretch", "Time Stretching Algorithm"),
                ("Navigate", "Other", "Create Movie Scene Cut Markers"),
                ("Navigate", "Other", "Remove Movie Scene Cut Markers")}
    commands = data["commands"] = []
    if len(set(map(len, menus.values()))) != 1:
        raise ValueError("dispatcher count drift")
    # Resolve on eight languages. Neither Chinese census participates in choosing a vector.
    training = [i for i, locale in enumerate(languages) if locale not in ("zh-CN", "zh-TW")]
    candidates_by_language = {}
    for vector in vectors:
        candidates_by_language.setdefault(tuple(vector[i] for i in training), []).append(vector)
    occurrence = {}
    for ordinal, group in enumerate(zip(*menus.values())):
        paths = [re.findall(r"AXMenu(?:Bar)?Item\[(.*?)\](?=/AXMenu/|$)", r["path"]) for r in group]
        if len({(r["identifier"], r["role"], len(p)) for r, p in zip(group, paths)}) != 1:
            raise ValueError(f"dispatcher structure drift at {ordinal}")
        observed = tuple(r["title"].replace("\xa0", " ") for r in group)
        choices = candidates_by_language.get(tuple(observed[i] for i in training), [])
        if len(choices) != 1 or choices[0] != observed:
            raise ValueError(f"unresolved or inconsistent translation at {ordinal}: {observed}")
        vector = choices[0]
        # Keep all equivalent keys, never guess one from the English title.
        keys = vectors[vector]
        identity = group[0]["identifier"] + "/".join(paths[0])
        occurrence[identity] = occurrence.get(identity, 0) + 1
        commands.append(dict(id=f'{identity}:{occurrence[identity]}', role=group[0]["role"],
                             conditional=tuple(paths[0][:-1]) in optional, ancestry={l: [s.replace("\xa0", " ") for s in p[:-1]] for l, p in zip(languages, paths)},
                             keys=keys, labels=dict(zip(languages, vector))))
    controls = data["controls"] = {}
    lookups = lookup_roles()
    for key, item in data["atlas"]["en-US"].items():
        seen = witnesses.get(key, {})
        labels = values.get(key, {l: [] for l in languages})
        hits = {hit for value in [key, *labels["en-US"], *item.get("labels", [])] for hit in areas.get(value, ())}
        found = {a for a, role in hits
                 if not item.get("roles") or role in item["roles"]}
        roles = item.get("roles") or lookups.get(key) or sorted({n["Role"] for _, n in seen.values()})
        if not roles and key.endswith("MenuItem"):
            roles = ["AXMenuItem"]
        if not roles and key.endswith("WindowTitle"):
            roles = ["AXWindow"]
        if not roles and item.get("identifier"):
            roles = sorted({role for _, role in areas.get(key, ())})
        controls[key] = dict(keys=refs.get(key, []), labels=labels, areas=sorted(found), roles=roles,
                             locations={l: path for l, (path, _) in seen.items()})
    controls.update(resources)
    actions = data["actions"] = {}
    for key, row in data["locales"]["en-US"].items():
        spec, pre = row["find"], row["preconditions"]
        members = list(dict.fromkeys([*spec.get("controls", []), *[spec[k] for k in ("policy", "identifier") if k in spec]]))
        if key == "settings_general":
            members.extend(k for k in resources if k.startswith("settings."))
        if spec.get("menu") and spec.get("steps"):
            step = spec["steps"][-1]
            if isinstance(step, str) and step.removeprefix("id:") in controls:
                members.append(step.removeprefix("id:"))
        if "role" in spec and not members:
            field = next((f for f in ("title", "description") if f in spec), None)
            candidates = [(vector, keys) for vector, keys in vectors.items() if field and all(
                vector[languages.index(l)] == data["locales"][l][key]["find"].get(field) for l in LOCALES)]
            name = spec.get("description", spec.get("label", "")).rstrip(":")
            ids = parameters.get((spec["scope"], name), [])
            source = "table"
            if len(ids) == 1:
                keys = [["MADSP", spec["scope"], ids[0]]]
                labels = {l: [name] for l in languages}
            elif key == "mixer_fader":
                labels, keys, source = faders, [], "census"
            elif key == "track_mute":
                labels, keys = values["trackMuteButton"], refs["trackMuteButton"]
            elif len(candidates) == 1:
                vector, keys = candidates[0]
                labels = {l: [v] for l, v in zip(languages, vector)}
            else:
                keys = []
                labels = {l: [] for l in languages}
                source = "unresolved"
            controls[key] = dict(keys=keys, labels=labels, source=source, roles=["AX" + spec["role"].removeprefix("AX")],
                                 areas=[spec["scope"]], locations={})
            members.append(key)
        if key == "track_mute":
            members.append("region.muted")
        menu = spec.get("menu")
        matches = [c["id"] for c in commands if menu and all(
            c["ancestry"][l] + [c["labels"][l]] == data["locales"][l][key]["find"]["menu"] for l in LOCALES)]
        role = spec.get("role")
        roles = ["AX" + role.removeprefix("AX")] if role else (["AXMenuItem"] if menu else
                sorted({role for m in members for role in controls.get(m, {}).get("roles", [])}))
        routes = row["preferred"] + ([row["fallback"]] if row["fallback"] else [])
        for member in members:
            if member not in controls:
                controls[member] = dict(keys=[], labels={l: [] for l in languages}, roles=roles, locations={})
        plugin = spec.get("scope") if spec.get("scope") in {unit for unit, _ in parameters} | {"Sampler"} else None
        owner = plugin or spec.get("window_title") or pre["window"]
        areas_found = sorted({area for m in members for area in controls[m].get("areas", [])})
        area = spec.get("scope") or ("menu bar" if menu else spec.get("selectors") or areas_found)
        if not area and members:
            # A policy names the actual lookup target even on surfaces absent
            # from the startup fixture (e.g. the key commands window).
            area = members
        if "keyCommandsWindowTitle" in members:
            owner = "keyCommandsWindowTitle"
        elif "sideChainPopupHelp" in members:
            owner = "plug-in editor"
        actions[key] = dict(controls=members, commands=matches, roles=roles, owner=owner, area=area,
                            foldedForms=[],
                            selection=pre.get("recipe_state"), preconditions=pre, routes=[p["path"] for p in routes],
                            readback=row["readback"], lastMeasuredBuild=None)


def generate(*, retain=True):
    from Scripts.livekit.recipe_runner import CENSUS, LEDGER, census_menus, read_table
    ledger = json.loads(LEDGER.read_text())
    if ledger["logic"] != DECLARED:
        raise ValueError("recrawl required for this Logic build")
    labels = ledger["labels"]
    routes, selectors, ids = swift_tables()
    keys, identifiers = source_selectors(labels)
    recipes = {row["op"]: row for row in read_table()["recipes"] if "case" not in row}
    data = dict(schema=2, logic=None, selectors=selectors, sites=drive_sites(), menu_bar={}, locales={}, atlas={})
    trees = {locale: census_menus(locale) for locale in LOCALES}
    for locale in LOCALES:
        with open(CENSUS % locale) as handle:
            header = json.loads(next(handle))
            host = header["host"]
            data["menu_bar"][locale] = header["menu_bar"][2:6]
            if host["locale"] != locale or any(host[k] != v for k, v in LOGIC.items()):
                raise ValueError("wrong census")
            data["logic"] = census_host(host)
            census = [json.loads(line) for line in handle]
        menus = trees[locale]
        observed = {r[attr].casefold() for r in census for attr in ("title", "description", "identifier")
                    if r.get(attr)}
        atlas = {k: dict(labels=localized(labels[k], locale, observed) or [labels[k]["canonical"]],
                         roles=labels[k].get("roles", []), reads=labels[k].get("reads", []),
                         match=labels[k].get("match", "exact"),
                         coverage=labels[k]["coverage"][locale]) for k in keys}
        data["atlas"][locale] = atlas
        rows = data["locales"][locale] = {}
        pipeline(rows, census, menus, labels)
        for identifier in sorted(set(identifiers) | {
                step[3:] for recipe in recipes.values() for step in recipe.get("path", []) if step.startswith("id:")}):
            atlas[identifier] = dict(identifier=identifier)
        for route, paths in routes.items():
            op = public_name(route)
            recipe = recipes.get(op, {})
            selector = dict(operation=op)
            affected = [key for key, ops in selectors.items() if op in ops]
            if affected:
                selector["selectors"] = affected
            if "path" in recipe:
                selector["menu"] = menu_path(menus, recipe["path"], labels)
                selector["steps"] = recipe["path"]
            if recipe:
                read = dict(read=recipe["read"], expect=recipe["expect"])
            else:
                read = observer(route)
            rows[route] = flow(selector, paths, read, state=recipe.get("state"),
                               document=route not in ("project.open", "project.new", "project.launch"))
        for route, key, target in transport_controls(ids):
            spec = rows[route]["find"]
            spec.update(scope="control bar", role="AXCheckBox", policy=key)
            names = {s.casefold() for s in atlas[key]["labels"]}
            candidates = {r["identifier"] for r in census if r["role"] == "AXCheckBox"
                          and r.get("identifier", "").startswith("controlBar/")
                          and r.get("description", "").casefold() in names}
            if candidates:
                spec["identifier"], = candidates
            rows[route]["readback"] = dict(attribute="AXValue", expected="inverted" if target == "nil" else True)
        # Keep the public recipes which bypass ChannelRouter (for example, project export).
        routed = {public_name(r) for r in routes}
        for op, recipe in recipes.items():
            if op not in routed and not op.startswith(("audio.", "system.saga_", "system.get_", "system.list_", "system.clear_", "midi.mmc_")):
                rows[op] = flow(dict(operation=op), ["dispatcher"], dict(read=recipe["read"], expect=recipe["expect"]),
                                state=recipe.get("state"))
        color = ids["tracksSetColorVerified"]
        rows[color] = flow(
            dict(operation=color, controls=["trackHeadersDescription", "trackColorWindow"]),
            ["dispatcher"], "saved target track color equals requested palette index")
        for identifier, pattern, expected in (
            ("systemSetupArmKey", "ArmKeyCommandSetup.swift", "record-arm assignment reads the requested key"),
            ("systemSetupMIDIKeyCommands", "MIDIKeyCommand*.swift", "controller assignment column matches requested binding"),
            ("systemSetupControlSurface", "ControlSurfaceSetup.swift", "surface model and input and output ports match"),
        ):
            op = ids[identifier]
            controls = set()
            for source in (SWIFT / "Accessibility").glob(pattern):
                controls.update(re.findall(r"AXLocalePolicy\.(\w+)", source.read_text()))
            rows[op] = flow(dict(operation=op, controls=sorted(controls & atlas.keys())),
                            ["Accessibility"], expected, document=False)
            rows[op]["preconditions"]["consent"] = True
        rows[ids["navigateGotoBar"]] = flow(dict(operation=ids["navigateGotoBar"], controls=["barSliderLabel"]),
                                             routes["transport.goto_position"], "bar display equals requested bar")
        bind_controls(rows, atlas)
        resources = installed()[4]
        tab, keep = (resources[k]["labels"][locale][0] for k in ("settings.27.label", "settings.FAh-CO-ZL6.title"))
        settings = rows["settings_general"]["find"]
        settings.update(tab=tab, keep=keep, popup="_NS:844")
        atlas[settings["popup"]] = dict(identifier=settings["popup"], roles=["AXPopUpButton"])
        settings["controls"] = [settings["popup"]]
        settings["steps"] = [dict(role="AXRadioButton", title=tab, path="AXPress", when="popup absent"),
                             dict(role="AXPopUpButton", identifier=settings["popup"], paths=["AXValue", "AXPress"],
                                  expected=keep)]
        template = resources["region.muted"]["labels"][locale][0]
        rows["track_mute"]["find"]["region"] = template.split("%@, ")[1].casefold()
        for view in ("mixer", "inspector"):
            identifier = "controlBar/" + view + "Button"
            desc, = {r["description"] for r in census if r.get("identifier") == identifier}
            rows["view.toggle_" + view]["find"]["pane"] = desc
    pipeline_sites(data["locales"], data["atlas"], trees)
    values = {loc: {} for loc in LOCALES}
    for path in PIPELINE:
        for node in ast.walk(ast.parse(path.read_text())):
            if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute) and node.func.attr == "label":
                ko, en = map(ast.literal_eval, node.args[:2])
                for locale, value in zip(LOCALES, (ko, en)):
                    values[locale][ko + "|" + en] = value
    data["values"] = values
    data["bindings"] = bindings(data)
    compile_atlas(data)
    for row in data["controls"].values():
        row["keys"] = cite_keys(row)
    data["resources"]["digest"] = resource_digest(data)
    data["server"] = server_section(data)
    if retain and FILE.exists():
        saved = load()
        if "evidence_host" in saved:
            validate(saved)
            samples = []
            for locale, rows in data["locales"].items():
                for name, row in rows.items():
                    old = saved["locales"][locale].get(name)
                    if (old and all(old[k] == row[k] for k in ("find", "readback", "preconditions"))
                            and sorted(p["path"] for p in plans(old)) == sorted(p["path"] for p in plans(row))):
                        samples.extend(p["evidence"] for p in plans(old) if p["evidence"])
            apply_evidence(data, samples, saved["evidence_host"])
    validate(data)
    return data


# Keep one action per line so a single changed route has a local diff.
def compact(value, depth=0):
    if isinstance(value, list) and depth == 1:
        return "[\n    " + ",\n    ".join(json.dumps(v, ensure_ascii=False) for v in value) + "\n  ]"
    if depth == 3 and isinstance(value, list) and value and isinstance(value[0], dict) and "ref" in value[0]:
        return json.dumps(value, ensure_ascii=False, indent=2).replace("\n", "\n" + "  " * depth)
    if not isinstance(value, dict) or depth == 3:
        return json.dumps(value, ensure_ascii=False)
    indent = "  " * depth
    fields = [f"{indent}  {json.dumps(k)}: {compact(v, depth + 1)}" for k, v in value.items()]
    return "{\n" + ",\n".join(fields) + "\n" + indent + "}"


if __name__ == "__main__":
    import argparse
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--evidence", nargs="+", type=Path, metavar="ATLAS")
    args = parser.parse_args()
    data = generate(retain=not args.evidence)
    if args.evidence:
        publish(data, [json.loads(p.read_text()) for p in args.evidence])
    FILE.write_text(compact(packed(data)) + "\n")
    NATIVE.write_text(native(load()))
