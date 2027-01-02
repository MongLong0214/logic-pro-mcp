#!/usr/bin/env python3
"""Run the qualification recipes (#1697) and show which of them need Logic in front (#1906, #1516).

  recipe_runner.py --check [--labels ui-labels.json]
      Offline. Table against docs/COMMAND-PARAMETERS.md, and every menu path in ten languages
      against the Logic 13.0 menu censuses: the product's labels must lead to the same item.
  recipe_runner.py --menus
      The same menu check against the running Logic, in whatever language it has. Reads only.
  recipe_runner.py --binary SERVER [--behind | --typing] [--only 'edit.split,edit.quantize[1/8T]']
      Live, only under logic-run.sh. --behind brings Finder to the front before each call and
      records whether it stayed there. --typing does it with a text window of its own, types into it
      while the command works, and every character must arrive there.
  recipe_runner.py --binary SERVER --resume DIRECTORY --locale ko-KR --out DIRECTORY/new [--only ...]
      Run only missing or changed rows in one session. Use a fresh output folder per attempt.
      Earlier results without fingerprints require a fresh run. Release runs always execute every row due.
  recipe_runner.py --binary SERVER --promote DIRECTORY
      Offline. Read results.json files below DIRECTORY for those bytes and update the list.
  recipe_runner.py --binary SERVER --release
      Require current candidate passes in every language under OUT/languages or LPM_RECIPE_RESULTS.
      What a release qualification runs: the rows of every operation that is off the NOT_QUALIFIED
      list and that the gate cannot read itself, on a copy of the project that is open in Logic.

A step or row may say "answers": "B" where the command can only say that it was sent.

A row passes when the reading by another path moved as expected, nothing else moved, the undo
brought the first reading back, and the operation refused the wrong call without changing anything.
A refuse.report probe requires a non-error report with those exact JSON fields.
An unknown-key probe only reaches the parser. Its best verdict is "parser only".
"""
from collections import Counter
from contextlib import contextmanager, ExitStack
import argparse, hashlib, json, os, re, shutil, signal, struct, subprocess, sys, tempfile, threading, time, traceback, wave
from pathlib import Path
from functools import wraps

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
TABLE = REPO / "Sources/LogicProMCP/Qualification/QualificationRecipes.swift"
LEDGER = REPO / "docs/locale/ui-labels.json"
CENSUS = str(REPO / "docs/observations/evidence/2026-12-12-%s-navigation-free.census.jsonl")
LOCALES = "en-US ko-KR ja-JP de-DE es-ES fr-FR it-IT pt-BR zh-CN zh-TW".split()
FIXTURE = Path.home() / ".hermes/cache/logic-cto/impl-logic13/R11/fixture/QualFixtureR11.logicx"


RESOURCES = Path("/Applications/Logic Pro.app/Contents/Resources")
PATCH_ROOTS = (Path.home() / "Music/Logic Pro Library.bundle/Patches/Instrument",
               RESOURCES / "Library.bundle/Patches/Instrument")
# The rows of Logic's control bar customization dialog (TransportCustomization.strings) that name its checkboxes.
CUSTOMIZATION_ROWS = {"Autopunch": "100296.title"}
SHOWN_PATCH_NAMES = RESOURCES / "Library.bundle/ContentDatabaseV02.db/%s.lproj/Item.strings"
PRESET_ROOTS = (RESOURCES / "Plug-In Settings", RESOURCES / "Plug-In Settings Internal",
                Path("/Library/Application Support/Logic/Plug-In Settings"),
                Path.home() / "Music/Audio Music Apps/Plug-In Settings")


def raise_walk_error(error):
    raise error


def shown_patch_names(locale):
    """File name -> the name Logic shows for a patch in its Browser and on a strip's Setting button, in the language of its
    menus: its Library's Item.strings, key InsP/<file name>. Simplified and Traditional Chinese translate nearly all."""
    import plistlib
    lproj = dict(zip(LOCALES, "en ko ja de es fr it pt zh_CN zh_TW".split()))[locale]
    with open(str(SHOWN_PATCH_NAMES) % lproj, "rb") as handle:
        return {key[5:]: value for key, value in plistlib.load(handle).items() if key.startswith("InsP/")}


def read_table():
    text = TABLE.read_text().split("// recipes:begin")[1].split("// recipes:end")[0]
    return json.loads(text.split('#"""')[1].split('"""#')[0])


def logic_major(version):
    if isinstance(version, str) and re.fullmatch(r'[0-9]+(?:\.[0-9]+)*', version):
        return int(version.split('.')[0]) or None


def uses_logic13_behavior(version):
    return (logic_major(version) or 0) >= 13


# ---- menu paths

class Item:
    def __init__(self, title, identifier=None):
        self.title, self.identifier, self.kids = title or "", identifier, []


def census_menus(locale):
    root, stack = Item(""), []
    with open(CENSUS % locale, encoding="utf-8") as handle:
        rows = [json.loads(line) for line in handle][1:]
    for row in rows:
        if row["surface"] != "arrange.menus":
            continue
        depth = row["path"].count("/AXMenuBarItem[") + row["path"].count("/AXMenuItem[")
        item = Item(row.get("title"), row.get("identifier"))
        del stack[depth - 1:]
        (stack[-1] if stack else root).kids.append(item)
        stack.append(item)
    return root


def label_matches(text, row):
    names, mode = [row["canonical"], *row["variants"]], row.get("match") or "exact"
    # AXLocalePolicy.plain applies even to exactStrict, which still preserves outer spaces.
    text = text.replace("\xa0", " ").casefold()
    names = [name.replace("\xa0", " ") for name in names]
    if mode == "contains":
        return any(name.casefold() in text for name in names)
    if mode == "exact_strict":
        return any(text == name.casefold() for name in names)
    return any(text.strip() == name.strip().casefold() for name in names)


def everything_below(node):
    return [x for k in node.kids for x in (k, *everything_below(k))]


def follow(root, path, labels):
    """(positions, None), or (None, why). Exactly one sibling may answer to each step."""
    node, positions = root, []
    for step in path:
        kids = node.kids
        if step.startswith("id:"):
            # The product looks for an identifier anywhere below the menu.
            kids = everything_below(node)
            hits = [i for i, k in enumerate(kids) if k.identifier == step[3:]]
        elif step not in labels:
            return None, f"{step} is not in the label ledger"
        else:
            hits = [i for i, k in enumerate(kids) if label_matches(k.title, labels[step])]
        if len(hits) != 1:
            return None, f"{step}: {len(hits)} items answer"
        positions.append(hits[0])
        node = kids[hits[0]]
    return positions, None


def declared_commands():
    allowed, closed, tool = {}, set(), None
    for line in (REPO / "docs/COMMAND-PARAMETERS.md").read_text().splitlines():
        if line.startswith("## `logic_"):
            tool = line.split("`")[1][len("logic_"):]
        elif line.startswith("| `") and tool:
            cells = line.split("|")
            op = f"{tool}.{cells[1].strip().strip('`')}"
            if cells[4].strip() == "closed":
                closed.add(op)
            allowed[op] = set(re.findall(r"`(\w+)`", cells[2]))

    return allowed, closed


# AXLocalePolicy.quantizeGridLabels except the quarter note exercised in every language.
GRID_LABELS = ("WholeNote", "HalfNote", "EighthNote", "SixteenthNote", "ThirtySecondNote",
               "SixtyFourthNote", "QuarterTriplet", "EighthTriplet", "SixteenthTriplet")


def row_locales(row):
    if "locales" not in row:
        return LOCALES
    locales = row["locales"]
    if ("case" not in row or not isinstance(locales, list) or not locales
            or any(loc not in LOCALES for loc in locales) or len(set(locales)) != len(locales)):
        raise ValueError(f"invalid recipe locales for {row['op']}")
    return locales


def row_key(row):
    row_locales(row)
    op = row["op"]
    if "case" not in row:
        return op
    case = row["case"]
    if not isinstance(case, str) or not re.fullmatch(r"[^,\[\]\s]+(?: [^,\[\]\s]+)*", case) or row.get("gate") is not False:
        raise ValueError(f"invalid case or gate for {op}")
    return f"{op}[{case}]"


def check(ledger):
    table, bad = read_table(), []
    labels = json.loads(Path(ledger).read_text())["labels"]
    allowed, closed = declared_commands()

    def call(where, op, params):
        if op not in allowed:
            bad.append(f"{where}: no operation {op}")
        elif set(params) - allowed[op]:
            bad.append(f"{where}: {op} does not take {sorted(set(params) - allowed[op])}")

    def steps(where, items):
        for step in items if isinstance(items, list) else []:
            if "call" in step:
                call(where, step["call"], step.get("params", {}))
            if "use" in step and step["use"] not in table["states"]:
                bad.append(f"{where}: no state {step['use']}")

    for name, items in table["states"].items():
        steps(name, items)
    ops = [r["op"] for r in table["recipes"]]
    keys = Counter(map(row_key, table["recipes"]))
    bad += [f"{key}: two rows" for key, count in keys.items() if count > 1]
    trees = {locale: census_menus(locale) for locale in LOCALES}
    for r in table["recipes"]:
        call(r["op"], r["op"], r.get("params", {}))
        steps(r["op"], r["undo"])
        refuse = r.get("refuse", {})
        if refuse.get("unknown"):
            if r["op"] not in closed or "recipe_unknown" in allowed[r["op"]]:
                bad.append(f"{r['op']}: unknown key is not forbidden")
        elif refuse.get("params") == {"port": "midi"} and r["op"].startswith("midi."):
            if "port" in allowed[r["op"]]:
                bad.append(f"{r['op']}: port is allowed")
        else:
            call(r["op"], r["op"], refuse.get("params", {}))
        if not (refuse.get("unknown") or "params" in refuse or refuse.get("state")):
            bad.append(f"{r['op']}: no refusal")
        if missing_reader(r):
            print("no reader", r["op"], missing_reader(r))
        for state in (r.get("state"), refuse.get("state")):
            if state and state not in table["states"]:
                bad.append(f"{r['op']}: no state {state}")
        if "path" in r:
            want, why = follow(trees["en-US"], r["path"], labels)
            for locale in LOCALES:
                got, why = follow(trees[locale], r["path"], labels)
                if got is None or got != want:
                    bad.append(f"{r['op']} {locale}: {why or 'another item than in English'}")
    listed = {e["operation"] for e in json.loads(
        (REPO / "docs/qualification/not-qualified-logic13.json").read_text())["entries"]}
    paths = sum("path" in r for r in table["recipes"])
    print("outstanding without recipes:", ", ".join(sorted((set(allowed) & listed) - set(ops))))
    print("parser only:", ", ".join(r["op"] for r in table["recipes"] if parser_only(r)))
    print(f"{len(ops)} rows, {len(listed & set(ops))} of {len(listed)} unqualified operations, "
          f"{paths} menu paths in {len(LOCALES)} languages")
    for line in bad:
        print("BAD", line)
    return 1 if bad else 0


# ---- what a row expects

def fill(value, names):
    if isinstance(value, str) and value.startswith("$"):
        value = names[value[1:]]
        return value() if callable(value) else value   # a reference is asked for when it is used
    if isinstance(value, dict):
        return {k: fill(v, names) for k, v in value.items()}
    if isinstance(value, list):
        return [fill(v, names) for v in value]
    return value


def size(value):
    return value if isinstance(value, (int, float)) else len(value)


def values_of(node, key):
    if isinstance(node, dict):
        for k, v in node.items():
            if k == key:
                yield v
            yield from values_of(v, key)
    elif isinstance(node, list):
        for v in node:
            yield from values_of(v, key)


def added(old, new):
    left = list(old)
    return [x for x in new if x not in left or left.remove(x)]


def dig(node, path):
    for key in path.split("."):
        node = node[int(key)] if isinstance(node, list) else node[key]
    return node


def same(told, seen):
    """The answer says what this script read. An object may say more."""
    if isinstance(seen, dict):
        return isinstance(told, dict) and all(same(told.get(k), v) for k, v in seen.items())
    if isinstance(seen, float) and isinstance(told, (int, float)):
        return abs(told - seen) < 0.05
    return told == seen


def smf(path):
    """[tick, pitch, velocity, length] of every note of a MIDI file, as quarter notes, sorted."""
    data = Path(path).read_bytes()
    ppq, at, notes = struct.unpack(">H", data[12:14])[0], 14, []
    while at + 8 <= len(data):
        kind, length = data[at:at + 4], struct.unpack(">I", data[at + 4:at + 8])[0]
        i, end, tick, status, held = at + 8, at + 8 + length, 0, 0, {}
        at = end
        if kind != b"MTrk":
            continue

        def number():
            nonlocal i
            value = 0
            while True:
                i += 1
                value = value << 7 | data[i - 1] & 127
                if data[i - 1] < 128:
                    return value
        while i < end:
            tick += number()
            if data[i] & 128:
                status, i = data[i], i + 1
            if status == 0xFF or status in (0xF0, 0xF7):
                i += status == 0xFF
                skip = number()
                i += skip
                continue
            size_ = 1 if status & 0xE0 == 0xC0 else 2
            body, i = data[i:i + size_], i + size_
            if status & 0xF0 == 0x90 and body[1]:
                held.setdefault(body[0], []).append((tick, body[1]))
            elif status & 0xE0 == 0x80 and held.get(body[0]):
                start, velocity = held[body[0]].pop(0)
                notes.append([round(start / ppq, 3), body[0], velocity, round((tick - start) / ppq, 3)])
    return sorted(notes)


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"))


def mixer_plan(reply, expected, visible):
    steps = reply["steps"]
    if (reply["read_only"] is not True or reply["executable"] is not True or reply["reasons"] != []
            or reply["requires_plan_confirmation"] is not True or reply["approved_names"] != []
            or reply["baseline_snapshot_id"] != expected["snapshot_id"]
            or canonical(reply["approved_policy"]) != canonical(expected["policy"])
            or len(steps) != 1 or canonical(steps) != canonical(reply["preview"])
            or not re.fullmatch(r"plan_.+", reply["plan_id"]) or not re.fullmatch("[a-f0-9]{64}", reply["digest"])):
        return False
    step = steps[0]
    return (step["kind"] == "mixer_visibility" and step["blocked_reasons"] == []
            and step["target_ref"] == expected["policy"]["project_ref"]
            and step["before"]["visible"] is visible and step["after"]["visible"] is (not visible)
            and step["after"]["visible"] is expected["policy"]["presentation"]["mixer_visible"])


def organize_plan(reply, expected, names):
    rows = reply["tracks"]
    rename = [step for step in reply["steps"] if step["kind"] == "rename" and step["target_ref"] == expected["ref"]]
    return (reply["snapshot_id"] == expected["snapshot"] and reply["execution_mode"] == "apply_session_repair"
            and reply["write_attempted"] is False and reply["track_coverage"] == "complete"
            and reply["unmatched_overrides"] == [] and rows[0]["track_ref"] == expected["ref"]
            and sorted((r["track_index"], r["name"]) for r in rows) == list(enumerate(names))   # listed by group
            and len(rename) == 1 and rename[0]["executable"] is True
            and rename[0]["from"] == names[0] and rename[0]["to"] == "Recipe Voice")


def checkbox(value):
    if value not in (0, 1):
        raise ValueError("unreadable checkbox")
    return bool(value)


def level_db(value):
    raw = str(value).strip().replace("−", "-").replace(",", ".")
    if raw == "-∞":
        return raw
    match = re.fullmatch(r"([+-]?\d+(?:\.\d+)?)\s*(?:dB)?", raw)
    if not match:
        raise ValueError("unreadable send level")
    from decimal import Decimal
    return format(Decimal(match[1]).normalize(), "f")


def threshold_plan(reply, before, after, requested):
    entry, = reply["entries"]
    initial, final = entry["read_observations"]
    return (before == after and before != requested and reply["complete"] is True
            and reply["write_attempted"] is False and reply["application_authorized"] is False
            and reply["target_identity"] == dict(track_index=0, insert=1, plugin_id="logic.stock.effect.compressor")
            and entry["request_index"] == 0 and entry["param"] == "threshold" and entry["status"] == "change"
            and entry["requested_value"] == requested and entry["raw_unit"] == "normalized"
            and entry["observed_before"] == before and entry["delta"] == requested - before
            and initial["bookend"] == "initial" and final["bookend"] == "final"
            and initial["response"]["observed_raw"] == final["response"]["observed_raw"] == before)


def selected_strip(held, current, frames, now, children, retired):
    """Match the single renewal Logic permits in adoptSelectedStrip during selection."""
    import math
    child, = children or []
    index, = [i for i, (_, element) in enumerate(current) if element == child]
    if [name for name, _ in held] != [name for name, _ in current]:
        raise ValueError("Mixer names or order changed")
    changed = [i for i, pair in enumerate(current) if pair != held[i]]
    if changed:
        rect = frames[index]
        if (changed != [index] or not rect or rect != now[index] or not all(map(math.isfinite, rect))
                or min(rect[2:]) <= 0 or any(e == child for _, e in held)
                or any(e == held[index][1] for _, e in current)
                or any(e == child and i != index for e, i in retired)):
            raise ValueError(f"unproved Mixer replacement at {changed}, selected {index}")
    return index


def association_sources():
    # Read the Pair producer, including both branches of its source choices.
    producer = REPO / "Sources/LogicProMCP/Channels/AccessibilityChannel+SelectionAssociation.swift"
    sources = set()
    code = re.sub(r"//[^\n]*|/\*.*?\*/", "", producer.read_text(), flags=re.S)
    # Swift may wrap the ternary onto the next line.
    code = re.sub(r"\s*([?:=])\s*", r"\1", code)
    for expression in re.findall(r'\bsource(?:=(?!=)|:)([^,;\n]*)', code):
        sources.update(re.findall(r'(?:^|[?:])"([^"]+)"', expression))
    if not sources:
        raise ValueError("no association proofs found in " + str(producer))
    return sources


def population_matches(reply, seen):
    tracks = reply["tracks"]["rows"]
    strips = reply["strips"]["rows"]
    pairs = reply["associations"]["rows"]
    if (reply["sources"] != dict(tracks="ax_request_read", strips="ax_request_read", expected_count="project_file")
            or not tracks or len(tracks) != len(seen["names"]) or len(pairs) != len(tracks)
            or len(strips) != len(seen["strips"]) or len(set(seen["pairs"])) != len(tracks)):
        return False
    for rows, key in ((tracks, "track_ref"), (strips, "mixer_strip_ref")):
        if any(not isinstance(r[key], str) or not r[key] for r in rows) or len({r[key] for r in rows}) != len(rows):
            return False
    for i, strip in enumerate(strips):
        if strip["strip_index"] != i or strip["name"] != seen["strips"][i]:
            return False
    sources = association_sources()
    for i, track in enumerate(tracks):
        if (track["row"] != i or track["track_index"] != i or track["name"] != seen["names"][i]
                or track["is_selected"] is not (i in seen["selected"])):
            return False
        expected = dict(track_index=i, track_ref=track["track_ref"],
                        mixer_strip_ref=strips[seen["pairs"][i]]["mixer_strip_ref"])
        if sum(pairs.count(dict(expected, source=source)) for source in sources) != 1:
            return False
    return True


def aux_added(before, after):
    names, sends, receiver = before
    new, routes, source = after
    return (receiver is None and "Recipe return" not in names and new.count("Recipe return") == 1
            and [n for n in new if n != "Recipe return"] == names
            and isinstance(source, dict) and source.get("kind") == "bus"
            and type(source.get("number")) is int and source["number"] > 0
            # Logic shows the new Send above the ones that were there (12-31, English).
            and routes.count([source, False]) == 1 and [r for r in routes if r != [source, False]] == sends)


def chord_rows(labels, description, help_text):
    """Read the fixture's whole beats, including members without their own AX item."""
    def words(*keys):
        for key in keys:
            yield from [labels[key]["canonical"], *labels[key]["variants"]]

    def unit(*keys):
        variants = {re.escape(w.replace("%@", "").strip()) for w in words(*keys)}
        return r"\s*(?:" + "|".join(variants) + r")(?![a-z])"

    bar = unit("positionBar", "positionBars")
    beat = unit("positionBeat", "positionBeats", "beatSliderLabel", "beatsUnitWord")
    for template in words("chordTrackChordGroupFormat"):
        match = re.fullmatch(re.escape(template).replace("%@", "(.+)"), description or "", re.I)
        if match:
            names = re.split(r"[,、，]\s*", match[1])
            break
    else:
        raise ValueError(f"unknown chord group {description}")
    rest, rows = help_text or "", []
    for index, name in enumerate(names):
        start = (re.search(re.escape(name) + r"\s+(?=\d+" + bar + ")", rest, re.I)
                 if len(names) > 1 else re.match(r"\D*", rest))
        if not start:
            raise ValueError(f"missing {name} in {help_text}")
        rest = rest[start.end():]
        pos = re.match(r"(\d+)" + bar + r"(?:\s*(\d+)" + beat + ")?", rest, re.I)
        if not pos:
            raise ValueError(f"unknown position {rest}")
        rest = rest[pos.end():]
        # Undo can expose an extension (sharp 9) in the next member's name.
        tail = rest
        if index + 1 < len(names):
            next_member = re.search(re.escape(names[index + 1]) + r"\s+(?=\d+" + bar + ")", rest, re.I)
            if not next_member:
                raise ValueError(f"missing {names[index + 1]} in {help_text}")
            tail = rest[:next_member.start()]
        following = re.search(r"\d+", tail)
        if following and not re.match(bar, tail[following.end():], re.I):
            raise ValueError(f"unverified whole beat {rest}")
        rows.append([int(pos[1]), int(pos[2] or 1), name.strip()])
    return rows


def manifest_matches(rows, reply):
    observed = reply["row_observations"]
    expected = []
    for row in rows:
        name = (row["observed_label"] or "").strip(" \xa0:：")
        roles = row["control_roles"]
        if name and name != "-" and len(roles) == 1 and row.get("paired", True):
            expected.append(dict(index=row["row_index"], page=0, name=name, control_role=roles[0]))
    params = reply.get("parameters", [])
    return (bool(expected) and reply.get("parameter_count") == len(expected) == len(params)
            and all(all(p.get(k) == v for k,v in e.items()) for p,e in zip(params,expected))
            and reply["row_observation_count"] == len(rows) == len(observed)
            and all(all(actual[key] == value for key,value in row.items() if key != "paired")
                    for actual,row in zip(observed,rows)))


EQ_BANDS = (("Low Cut","highPass"), ("Low Shelf","lowShelf"),
            *((f"Peak {i}",f"parametric{i}") for i in range(1,5)),
            ("High Shelf","highShelf"), ("High Cut","lowPass"))
EQ_RECORD = REPO / "Sources/LogicProMCP/OSC/OSCParameterTable+Data.swift"


def eq_reference():
    # Measured Logic 13 OSC start-state capture (LB-157), including the non-band controls.
    block = EQ_RECORD.read_text().split("channelEQ: [",1)[1].split("],",1)[0]
    rows = [dict(position=int(pos),param=name,control=float(raw),display=display)
            for pos,name,raw,display in re.findall(
                r'position: (\d+), name: "([^"]+)", control: ([0-9.]+), display: "([^"]+)"', block)]

    # Independent incoming OSC page capture, probe_955 (Logic 13, 7801).
    # Pin the measured names, displays and four-decimal controls, even if the product table changes.
    captured = {r["param"]:[r["control"],r["display"]] for r in rows}
    if hashlib.sha256(canonical(captured).encode()).hexdigest() != "08edf6b0f3abd8d7803896f9e3aee7dc9706e5398ff5ba3ecc588c1355c35c63":
        raise ValueError("Channel EQ reference differs from the recorded OSC pages")
    for row in rows:
        pos, text = row["position"], row["display"]
        if pos <= 32:
            group,i = divmod(pos-1,8)
            key = EQ_BANDS[i][0].lower().replace(" ","_") + "_" + (
                "slope" if i in (0,7) else "gain","frequency","q","on")[group]
            unit = ("string" if i in (0,7) else "dB","Hz","Q","boolean")[group]
        elif pos >= 40:
            key,unit = (("gain_q_couple","boolean"),("gain_q_couple_strength","string"),("master_gain","dB"))[pos-40]
        else:
            continue
        if unit == "string":
            value = "Proportional" if pos == 41 else text.replace("dB"," dB")
        else:
            value = text == "On" if unit == "boolean" else float(text.split()[0])
        row.update(param_key=key,unit=unit,value=value)
    return rows


def eq_defaults(params):
    result = {}
    for p in params:
        group,i = divmod(p["position"]-1,8)
        if group < 4:
            label = ("Slope" if i in (0,7) else "Gain","Frequency","Q-Factor","On/Off")[group]
            result[EQ_BANDS[i][0]+" "+label] = p["display"]
    return result


def eq_parameters(params, controls):
    expected = eq_reference()
    if (len(params) != len(expected) or len(params) != 41
            or {p["position"] for p in params} != set(range(1,43)) - {39}):
        return False
    for p,e in zip(sorted(params,key=lambda p:p["position"]),expected):
        if (p["position"] != e["position"] or p["param"] != e["param"] or p["display"] != e["display"]
                or any(p.get(k) != e.get(k) for k in ("param_key","unit","value"))
                or isinstance(p.get("value"),bool) != isinstance(e.get("value"),bool)
                or type(p["control"]) not in (int,float) or not abs(p["control"]-e["control"]) <= .000051):
            return False
    def normalized(text):
        return "".join(text.split()).lower().replace(",",".")
    def display(k):
        raw,text = controls[k]
        if k.endswith("On/Off"):
            return "On" if raw else "Off"
        return text
    return all(normalized(display(k)) == normalized(v) for k,v in eq_defaults(expected).items())


def eq_change(before, after, wanted):
    from probe_1906 import db
    key = "Peak 1 Gain"
    return ([db(before[key][1]),db(after[key][1])] == wanted
            and before[key][0] != after[key][0] and dict(before, **{key:after[key]}) == after)


def pasted(before, after):
    if len(before) != 1 or len(after) != 2 or before[0] not in after:
        return False
    track,name,help_text = before[0]
    other, = added(before,after)
    def bars(text):
        return re.findall(r"\d+",text)[:2]
    return (other[:2] == (track,name) and bars(help_text) == ["1","2"]
            and bars(other[2]) == ["5","6"] and re.split(r"\d+",help_text,2)[-1] == re.split(r"\d+",other[2],2)[-1])


def keyboard_opened(before, after):
    from logic_live_ax import matches
    extra = added(before,after)
    return (len(extra) == 1 and not added(after,before)
            and not any(matches(t["title"],"stepInputKeyboardWindowTitle") for t in before)
            and matches(extra[0]["title"],"stepInputKeyboardWindowTitle")
            and all(extra[0]["id"] != w["id"] for w in before))


def eq_bands(bands):
    result = {}
    if len(bands) != 8:
        return None
    for i, band in enumerate(bands, 1):
        if band["band"] != i or (band["name"],band["filter_role"]) != EQ_BANDS[i-1]:
            return None
        for key, label in (("frequency","Frequency"),("q","Q-Factor"),("enabled","On/Off"),
                           ("slope","Slope") if i in (1,8) else ("gain","Gain")):
            field = band[key]
            if field["read_status"] != "read" or (key != "enabled" and field["display_read_status"] != "read"):
                return None
            result[band["name"]+" "+label] = [field["observed_raw"],field["observed_display"]]
    return result


def unmet(expect, before, after, reply):
    """The expectations that do not hold."""
    out = []
    for kind, want in expect.items():
        ok = {
            "host_manifest": lambda: before == after and manifest_matches(after,reply),
            "eq_controls": lambda: before == after == eq_bands(reply["bands"]) and len(after) == 32,
            "eq_parameters": lambda: before == after and eq_parameters(reply["parameters"], after),
            "eq_gain": lambda: eq_change(before,after,want),
            "keyboard": lambda: keyboard_opened(before,after),
            "pasted": lambda: pasted(before,after),
            "no_blocker": lambda: isinstance(reply["findings"],list) and not any(
                f["id"] == "export_blocked_by_modal_dialog" for f in reply["findings"]),
            "refresh": lambda: (reply["operation"] == "system.refresh_cache" and reply["refreshed"] is True
                and reply["source"] == "ax_fallback_poller" and isinstance(reply["changed_sections"],list)
                and "tracks" in reply["changed_sections"]
                and after["revision"] > before["revision"] and after["epoch"] == before["epoch"]
                and after["observed"] > before["observed"] and after["fresh"] is True and after["mute"] is after["ax"] is True),
            "eq_display": lambda: float(level_db(reply["observed_display"])) == want,
            "inverse_params": lambda: reply.get("inverse") == want,
            "threshold_plan": lambda: threshold_plan(reply, before, after, want),
            "population": lambda: before == after and population_matches(reply, after),
            "aux_added": lambda: aux_added(before, after) if want else aux_added(after, before),
            "one_bar": lambda: before == [5,1,1,1,False] and after == [5 + want,1,1,1,False],
            "note_ms": lambda: after[:-2] == before and [x[0] for x in after[-2:]] == ["903C50", "803C00"]
                and abs(after[-1][1] - after[-2][1] - want) <= 6,
            "flip": lambda: isinstance(before, bool) and after is not before and isinstance(after, bool)
                and reply["previous"] is before and reply["observed"] is after,
            "organize": lambda: organize_plan(reply, want, after),
            "mixer_plan": lambda: mixer_plan(reply, want, after),
            "equals": lambda: after == want and before != want,
            "is": lambda: after == want,
            "delta": lambda: size(after) - size(before) == want,
            "differs": lambda: (after != before) is want,
            "grows": lambda: after > before,
            "appends": lambda: after == before + want,
            "adds": lambda: sorted(added(before, after), key=str) == sorted(want, key=str),
            "includes": lambda: all(x in added(before, after) for x in want),
            "removes": lambda: all(x in added(after, before) for x in want),
            "patch_inventory": lambda: reply["root"]["candidatePatchCount"] == after["count"]
                and {k: sorted(v) for k, v in reply["root"]["presetsByCategory"].items()} == after["categories"],
            "preset_inventory": lambda: reply["preset_count"] == sum(map(len, after.values()))
                and all(sorted(map(canonical, reply[k])) == sorted(map(canonical, v)) for k, v in after.items()),
            "reply_names": lambda: sorted(x["name"] for x in reply[want]) == sorted(after),
            "reply_contains": lambda: all(any(isinstance(v, (int, float)) and abs(v - w) < 0.01
                                              for v in values_of(reply, k)) for k, w in want.items()),
            "near": lambda: all(abs(dig(reply, path) - value) <= by for path, (value, by) in want.items()),
            "strongest": lambda: all(abs(max(dig(reply, path), key=lambda b: abs(b[by]))[named] - value) <= near for path, (by, named, value, near) in want.items()),
            "grows_with": lambda: after[-1] > 5 * after[0] and bool(dig(reply, want)),   # uneven, so there is something to even out
            "below": lambda: all(dig(reply, path) < value for path, value in want.items()),
            "reply_lines": lambda: bool(after) and all(x in reply["text"].splitlines() for x in after),
            "reply_notes": lambda: bool(after) and sorted([round(n["start_tick"] / reply["ppq"], 3), n["pitch"], n["velocity"], round(n["duration_ticks"] / reply["ppq"], 3)] for n in reply["notes"]) == after,
            "reply_pitches": lambda: bool(after) and sorted(int(r["Num"]["slider_value"]) for r in reply["raw_rows"]
                                                           if r["Length/Info"].get("group_slider_values")) == sorted(n[1] for n in after),
            "agrees": lambda: all(same(dig(reply, path), after) for path in ([want] if isinstance(want, str) else want)),
            "reply_says": lambda: all(same(dig(reply, path), value) for path, value in want.items()),
            "chord_reply": lambda: bool(after) and before == after and reply.get("count") == len(after)
                and [[x["start_bar"], x["start_beat"], x["name"]] for x in reply.get("chords", [])
                     if x.get("start_position") == f"{x['start_bar']}.{x['start_beat']}"] == after
                and len(reply["chords"]) == len(after),
            "reply_has_all": lambda: bool(after) and all(json.dumps(x, ensure_ascii=False) in json.dumps(reply, ensure_ascii=False) for x in after),
            "reply_text": lambda: want in json.dumps(reply).lower() and after is True,
        }[kind]
        try:
            held = ok()
        except (KeyError, IndexError, TypeError, ValueError):
            held = False
        if not held:
            out.append(kind)
    return out


# ---- the running Logic

def without_mute(name):
    row = json.loads(LEDGER.read_text())["labels"]["mutedRegionDescription"]
    ends = [label.replace("%@", "") for label in (row["canonical"], *row["variants"])]
    return next((name[:-len(end)] for end in ends if name.endswith(end)), name)


def changed(before, after, row):
    moves = set(row.get("moves", []))
    what = row["read"]
    moves.add({"region_names": "regions", "pasted_regions": "regions", "mixer_visible": "mixer"}.get(what, what))
    if (what == "korean_solo" and "regions" in before
            and [[without_mute(name), text] for name, text in after.get("regions") or []] == before["regions"]):
        moves.add("regions")   # Solo mutes the other tracks, and Logic says so in the names of their regions.
    wrong = [f"{k} moved too" for k in before if k != "tracks" and k not in moves and before[k] != after.get(k)]
    if "tracks" in before:
        old, new = before["tracks"], after["tracks"]
        if "tracks" in moves and (row["undo"] == "edit" or "tracks" in row.get("moves", [])):
            # Even a correct count can hide a rename or a toggle on another track.
            removed = row.get("expect", {}).get("removes", [])
            keep = [track for i, track in enumerate(old) if f"$track{i}" not in removed]
            remaining = iter(new)
            if row["op"] == "tracks.sort_verified":
                preserved = not added(new, keep)
            else:
                preserved = all(track in remaining for track in keep)
            if not preserved:
                wrong.append("unrelated track changed")
        else:
            for i, (a, b) in enumerate(zip(old, new)):
                for key in a.keys() | b.keys():
                    # LB-199: other tracks blink between 0 and -1 under solo.
                    if (what == "korean_solo" and len(new) > 1 and i != 1 and key == "mute" and a.get(key) == 0
                            and b.get(key) == -1 and new[1].get("solo") == 1):
                        continue
                    if a.get(key) != b.get(key) and f"{key}:{i}" not in moves:
                        wrong.append(f"track {i} {key} moved too")
            if len(old) != len(new):
                wrong.append("track count changed")
    return wrong


def checked_send_mode(checked):
    labels = json.loads(LEDGER.read_text(encoding="utf-8"))["labels"]
    modes = {title: mode for name, mode in (("postPanMenuItem", "post_pan"), ("preFaderMenuItem", "pre_fader"),
                                            ("postFaderMenuItem", "post_fader"))
             for title in [labels[name]["canonical"], *labels[name]["variants"]]}
    selected = [modes[t] for t in checked if t in modes]
    if len(selected) != 1:
        raise RuntimeError("send mode is not uniquely checked")
    return {"mode": selected[0], "other": [t for t in checked if t not in modes]}


OSC_ROWS = {"plugins.get_parameters_verified", "plugins.apply_parameters_verified", "plugins.undo_parameters_verified"}
STOPPED = {"project.is_running", "system.health", "system.permissions", "edit.toggle_step_input"}


def stopped_negative(op, answer, refused):
    if op == "edit.toggle_step_input":
        # The server's shared dialog check answers first: without a running Logic there is no application to ask.
        return (refused and answer.get("state") == "C" and answer.get("error") == "unsupported_state"
                and answer.get("operation") == op and answer.get("write_attempted") is False
                and answer.get("dialog_presence_reason") == "app_root_unresolvable"
                and answer.get("refusal_names_an_actual_dialog") is False)
    if refused:
        return False
    if op == "project.is_running":
        return answer.get("value") is False
    if op == "system.health":
        return answer.get("logic_pro_running") is False and answer.get("logic_pro_has_document") is False
    return (op == "system.permissions" and answer.get("automation_logic_pro") == "not_verifiable"
            and "all_granted" in answer and answer["all_granted"] is not True
            and "Automation (Logic Pro): NOT VERIFIABLE (Logic Pro not running)" in answer["text"].splitlines())


def cleanup_pair(steps, present):
    duplicates = [s for s in steps if s["id"].startswith("rename_duplicate_")]
    if not present:
        return not duplicates
    return len(duplicates)==1 and same(duplicates[0],dict(id="rename_duplicate_recipepair_0_1",
        target_identifier="tracks:0,1",tool="logic_tracks",command="rename",
        supported_by_current_tools=True,mutates_project=True))


NO_PROJECT = {"navigate.zoom_to_fit", "navigate.capture_markers", "project.get_regions", "edit.read_chords"}
SECOND_CALL = NO_PROJECT | {"project.launch", "system.dialog_state"}


def handler_negative(op, reply, refused):
    if reply.get("write_attempted", False) is not False or refused != (op in NO_PROJECT):
        return False
    if op == "project.launch":
        return reply.get("text") == "Logic Pro is already running"
    if op == "system.dialog_state":
        return (reply.get("operation") == op and reply.get("state") == "A" and reply.get("open") is False
                and reply.get("write_attempted") is False and "dialog_ref" not in reply)
    if op == "project.get_regions":
        return (reply.get("state") == "C" and reply.get("operation") == "region.get_regions"
                and reply.get("error") == "channels_exhausted"
                # For a moment after the last project closed Logic still names a window, without its tracks (12-29).
                and str(reply.get("last_error")).startswith(("Cannot locate Logic Pro main window", "Track Content group not found")))
    if reply.get("state") != "C":
        return False
    if op == "edit.read_chords":
        return (reply.get("operation") == "chord.read" and reply.get("error") == "element_not_found"
                and reply.get("hint") == "The project window could not be verified.")
    return (reply.get("operation") == op.replace("navigate.", "nav.") and reply.get("write_attempted") is False
            and reply.get("error") == ("element_not_found" if op == "navigate.zoom_to_fit" else "readback_unavailable"))


def negative_unchanged(what, before, after):
    if what == "refresh":
        # A background poll may advance the observation, never roll it back or change the state.
        if after["revision"] < before["revision"] or after["observed"] < before["observed"]:
            return False
        before = dict(before,revision=after["revision"],observed=after["observed"])
    return before == after


def modal_refusal(row, refusal):
    if row["op"] == "system.refresh_cache":
        # Reading goes on under a dialog. The report has to be consistent: read and changed, or neither.
        return (refusal.get("operation") == row["op"] and refusal.get("source") == "ax_fallback_poller"
                and refusal.get("refreshed") in (True, False)
                and refusal["refreshed"] is bool(refusal.get("changed_sections")))
    if row["op"] == "project.audit":
        return any(f.get("id") == "export_blocked_by_modal_dialog" and f.get("severity") == "blocker"
                   and f.get("provenance") == "ax_live" and "blocking_dialog_present=true" in f["evidence"]["values"]
                   for f in refusal.get("findings", []))
    # The server's own check answers first for the edit tool; the channel's answer is for a dialog that came later.
    if row["op"] in EDIT_DIALOG and refusal.get("failure_stage") != "preflight_blocking_dialog":
        op = row["op"]
        return (refusal.get("operation") == op and refusal.get("state") == "C"
                and refusal.get("write_attempted") is False
                and ((refusal.get("error") == "unsupported_state"
                      and refusal.get("hint") == f"{op} sent nothing: a dialog is open in Logic")
                     or (refusal.get("error") == "unsafe_focus_for_synthetic_key"
                         and refusal.get("focus_guard_stage") == "before_actuation"
                         and refusal.get("focus_guard") in ("AXTextField","AXTextArea","AXComboBox"))))
    return (refusal.get("refusal_names_an_actual_dialog") is True
            and refusal.get("failure_stage") == "preflight_blocking_dialog"
            and refusal.get("operation") == row["op"].replace("tracks.create_", "track.create_"))


def report_errors(expected, reply, refused):
    """Only the specified report can stand in for a transport refusal."""
    if refused or not expected or not isinstance(reply, dict):
        return ["expected a validation report"]
    for path, value in expected.items():
        try:
            actual = dig(reply, path)
        except (KeyError, IndexError, TypeError, ValueError):
            return [f"missing report field {path}"]
        if json.dumps(actual, sort_keys=True) != json.dumps(value, sort_keys=True):
            return [f"unexpected report field {path}"]
    return []


def effect_view(before, after, effect, reply):
    """Account only for the documented transition. Compare everything else as usual."""
    evidence = reply.get("observed_region_selection", {})
    if effect in ("clear_only_region", "insert_selects_audio_1", "threshold_selects_audio_1", "selected_session_player_region"):
        if effect == "threshold_selects_audio_1":
            if (len(before["tracks_selected"]) != 1 or after["tracks_selected"] != [0]
                    or reply.get("target_identity", {}).get("track_index") != 0
                    or reply.get("observed_track_selection") != {"before": before["tracks_selected"], "after": [0]}):
                return before
            if before["regions_selected"] == after["regions_selected"] and not evidence:
                return dict(before, tracks_selected=[0])
        if effect == "insert_selects_audio_1":
            trace = reply.get("select_trace", {})
            if (trace.get("track_select_verified") is not True or trace.get("requested_track") != 0
                    or len(before["tracks_selected"]) != 1):
                return before
            if before["regions_selected"] == after["regions_selected"] and not evidence:
                return dict(before, tracks_selected=[0])
        def selected_names(view):
            return [view["regions"][i][0] for i in view["regions_selected"]]
        if (evidence.get("regions_before") != len(before["regions"])
                or evidence.get("regions_after") != len(after["regions"])
                or evidence.get("selected_names_before") != selected_names(before)
                or evidence.get("selected_names_after") != selected_names(after)):
            return before
        if effect == "selected_session_player_region":
            selected = after["regions_selected"]
            if len(selected) == 1:
                i = selected[0]
                regions = after["regions"]
                if (after["tracks_selected"] == evidence.get("selected_tracks_after") == [reply.get("observed_track_index")]
                        and regions[:i] + regions[i + 1:] == before["regions"]
                        and len(regions) == len(before["regions"]) + 1):
                    return dict(before, regions=regions, regions_selected=selected)
        elif (before["regions_selected"] == [0] and len(before["regions"]) == 1
              and after["regions"] == before["regions"] and after["regions_selected"] == []
              and evidence.get("selected_tracks_before") == [3] and evidence.get("selected_tracks_after") == []):
            if effect == "clear_only_region":
                return dict(before, regions_selected=[])
            return dict(before, tracks_selected=[0], regions_selected=[])
    if (effect == "arm_selected_track_3" and before["tracks_selected"] == [3]
            and before["tracks"][3].get("armed") == 0 and after["tracks"][3].get("armed") == 1
            and not report_errors({"track": 3, "before": False, "after": True}, reply.get("observed_record_arm"), False)):
        return dict(before, tracks=[dict(t, armed=1) if i == 3 else t for i, t in enumerate(before["tracks"])])
    if (effect == "deselect_only_region" and before["regions_selected"] == [0]
            and len(before["regions"]) == 1 and reply.get("state") == "B"
            and reply.get("reason") == "readback_mismatch" and reply.get("verified") is False
            and reply.get("selected_before") == reply.get("regions_before") == reply.get("regions_after") == 1
            and reply.get("selected_after") == 0):
        return dict(before, regions_selected=[])
    return before


def missing_reader(row):
    for key in ("read", "clean"):
        name = row.get(key)
        if name and not (callable(getattr(Live, "read_" + name, None)) or
                         re.fullmatch(r"notes[0-9]+|(?:strip|track)[0-9]+\.\w+", name)):
            return name


# Read-only predecessors with identical preparation and teardown.
# The bound event reader goes first. The selected reader clears selection for its refusal.
# Bus 5 input, send and receipt-based return allocation are three distinct fixtures.
SHARED_NEXT = {
    "midi.read_region_events": "midi.read_selected_region_events",
    "midi.export_track_midi": "midi.read_track_notes",
    "mixer.get_send_destination_verified": "mixer.get_send_bypass_verified",
    "mixer.get_send_bypass_verified": "mixer.set_send_bypass_verified",
}


def can_share(row, following):
    # These two writers must first prove the inverse and unchanged refusal.
    if following and (row["read"], following["read"]) in (
            ("step_editor_visible", "score_visible"), ("return_volume", "return_pan")):
        return (row.get("state") in ("region", "return_made") and bool(row["undo"]) and
                all(row.get(k) == following.get(k) for k in ("state", "clean", "page"))
                and "state" not in row["refuse"] and not missing_reader(following))
    return (following is not None and SHARED_NEXT.get(row["op"]) == following["op"]
            and row.get("state") in ("sequence", "event_sequence", "send") and row.get("clean")
            and all(row.get(k) == following.get(k) for k in ("state", "clean", "page"))
            and row["undo"] == [] and "state" not in row["refuse"] and not missing_reader(following))


def snapshot_value(view, what):
    if what == "region_names":
        return [r[0] for r in view["regions"]]
    if what == "regions_selected":
        return len(view["regions_selected"])
    if what == "tracks":
        return [t["name"] for t in view["tracks"]]
    return view[what]


def wait_for(read, ready, limit):
    """Sample immediately and cap all sleeps at the former fixed delay."""
    deadline = time.monotonic() + limit
    while True:
        value = read()
        remaining = deadline - time.monotonic()
        if ready(value) or remaining <= 0:
            return value
        time.sleep(min(0.05, remaining))


class RowTiming:
    """Wall phases partition a row. Function totals exclude nested timed functions."""
    def __init__(self, start, op):
        self.op = op
        self.phase, self.since = "setup", start
        self.phases = dict.fromkeys(("setup", "call", "independent", "undo", "cleanup"), 0.0)
        self.functions = Counter()
        self.receive_seconds = Counter()
        self.stack = []

    def switch(self, phase):
        now = time.monotonic()
        self.phases[self.phase] += now - self.since
        self.phase, self.since = phase, now


def timed(function):
    @wraps(function)
    def measure(self, *args, **kwargs):
        timing = vars(self).get("timing")
        if timing is None:
            return function(self, *args, **kwargs)
        start = time.monotonic()
        timing.stack.append(0.0)
        try:
            return function(self, *args, **kwargs)
        finally:
            elapsed = time.monotonic() - start
            exclusive = elapsed - timing.stack.pop()
            timing.functions[function.__name__] += exclusive
            if function.__name__ == "receive":
                timing.receive_seconds[timing.phase] += exclusive
            if timing.stack:
                timing.stack[-1] += elapsed
    return measure


class Live:
    def __init__(self, binary, out, behind, typing=False):
        sys.path.insert(0, str(HERE))
        import logic_live_ax as L
        import AppKit
        self.L, self.AppKit, self.ax, self.out, self.behind = L, AppKit, L.AX(), out, behind
        self.apart = False  # set per row; a probe that calls the readings without a row has a project window
        self.labels = json.loads(LEDGER.read_text())["labels"]
        self.record = open(out / "records.jsonl", "w", encoding="utf-8")
        self.binary, self.server, self.number, self.names, self.held = binary, None, 0, {}, None
        self.listener = self.copy = self.typist = None
        self.typing, self.typed = typing, ""
        self.last = {}
        self.page_hid_mixer = False
        self.owned_mixer = False
        self.created_document = None
        self.owned_documents = set()
        self.owned_lists, self.previous_list_tab = False, None
        self.pinned_document = None

    # server
    def start(self):
        import queue, threading
        # Sagas are off unless the operator asks for them; their rows prove them switched on.
        versioned = {"LOGIC_MCP_ADR006_VERSIONED_CACHE": "1"} if vars(self).get("measure_refresh") else {}
        self.server = subprocess.Popen([self.binary], env={**os.environ, **versioned, "LOGIC_MCP_ADR003_STRICT_PARAMS": "1"}, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                       cwd=getattr(self, "server_directory", None),
                                       stderr=open(self.out / "server.stderr", "a"), text=True, bufsize=1)
        self.lines = queue.Queue()
        self.pending = {}
        threading.Thread(target=lambda: [self.lines.put(x) for x in self.server.stdout], daemon=True).start()
        self.send("initialize", {"protocolVersion": "2024-11-05", "capabilities": {},
                                 "clientInfo": {"name": "recipes", "version": "1"}})
        self.server.stdin.write('{"jsonrpc":"2.0","method":"notifications/initialized"}\n')
        self.server.stdin.flush()

    def switch_surface(self, on):
        """These rows read and write plug-in parameters over OSC. A user starts without that surface, so all others do too."""
        from probe_299 import start_surface
        self.server.stdin.close()
        self.server.wait(15)
        if on:
            os.environ["LOGIC_MCP_OSC_SURFACE"] = "1"
            start_surface(self)      # answers Logic's question whether to connect the new surface
        else:
            os.environ.pop("LOGIC_MCP_OSC_SURFACE", None)
            self.start()
        self.surface_on, self.prepared = on, None
        self.note(osc_surface=on)
        self.call("navigate.capture_markers")
        self.learn()

    def send(self, method, params, limit=90):
        return self.receive(self.submit(method, params), limit)

    def submit(self, method, params):
        self.number += 1
        self.server.stdin.write(json.dumps({"jsonrpc": "2.0", "id": self.number, "method": method, "params": params}) + "\n")
        self.server.stdin.flush()
        return self.number

    @timed
    def receive(self, request, limit=90):
        # A cancellation and its execution may answer in either order.
        end = time.monotonic() + limit
        while request not in self.pending:
            message = json.loads(self.lines.get(timeout=max(0.1, end - time.monotonic())))
            if "id" in message:
                self.pending[message["id"]] = message
        return self.pending.pop(request)

    @timed
    def call(self, op, params=None):
        tool, command = op.split(".")
        front, start = self.front(), time.monotonic()
        result = self.send("tools/call", {"name": f"logic_{tool}", "arguments": {
            "command": command, "params": params or {}}}).get("result", {})
        return self.record_reply(op, params, front, start, result)

    def record_reply(self, op, params, front, start, result):
        text = (result.get("content") or [{}])[0].get("text", "")
        try:
            reply = json.loads(text)
        except ValueError:
            reply = {"text": text}
        if not isinstance(reply, dict):
            reply = {"value": reply}
        if op in ("system.refresh_cache", "system.permissions") and isinstance(result.get("structuredContent"), dict):
            reply.update(result["structuredContent"])
        refused = bool(result.get("isError")) or reply.get("success") is False
        if op in ("tracks.record_sequence", "edit.quantize") and not refused:
            self.sequence_needs_save = True
        self.last[op] = reply
        if reply.get("trace_id") and op not in ("system.get_trace",):
            self.trace = reply["trace_id"], op
        self.note(call=op, params=params, seconds=round(time.monotonic() - start, 2), refused=refused,
                  front_before=front, front_after=self.front(), reply=reply)
        return reply, refused

    def cancel_running_saga(self, params):
        # Hold the checkbox before dispatch. A whole-project read here can
        # outlast the execution and make the cancellation race unwinnable.
        boxes = [self.header_mute_box(h) for h in self.headers()]
        execution = dict(params, steps=self.names["saga_steps"]())
        front, start = self.front(), time.monotonic()
        request = self.submit("tools/call", {"name": "logic_system", "arguments": {
            "command": "saga_execute", "params": execution}})
        try:
            while self.get(boxes[1], "AXValue") != 1:
                if time.monotonic() - start >= 30:
                    raise RuntimeError("saga mute never observed")
                time.sleep(0.01)
            values = [self.get(box, "AXValue") for box in boxes]
            muted = [i for i, v in enumerate(values) if v]
            if None in values or muted != [1]:
                raise RuntimeError("unexpected saga mute state")
            pending, refused = self.call("system.saga_cancel", params)
        finally:
            result = self.receive(request)["result"]
            self.record_reply("system.saga_execute", execution, front, start, result)
        if (refused or pending.get("state") != "B" or pending.get("reason") != "saga_cancellation_pending"
                or pending.get("status") != "cancellation_requested"
                or pending.get("idempotency_key") != params["idempotency_key"]):
            raise RuntimeError("saga cancellation was not acknowledged")
        return muted, self.call("system.saga_cancel", params)

    def recipe_call(self, op, params):
        if op != "mixer.ensure_aux_bus_verified" or params != {"track": 0, "via": "send", "name": "Recipe return"}:
            return self.call(op, params)
        preview, refused = self.call(op, params)
        if (refused or preview.get("outcome") != "preview" or preview.get("will_create_aux") is not True
                or preview.get("write_attempted") is not False or preview.get("menu_closed") is not True):
            raise RuntimeError("The disposable return recipe needs a fresh allocation preview")
        approved = dict(params, confirmed=True, allow_create_aux=True, idempotency_key=preview["idempotency_key"],
                        confirmed_plan_hash=preview["confirmed_plan_hash"])
        return self.call(op, approved)

    def resource(self, uri):
        self.call("system.refresh_cache")
        return json.loads(self.send("resources/read", {"uri": uri})["result"]["contents"][0]["text"])

    def note(self, **row):
        if "call" in row and getattr(self, "timing", None):
            row.update(recipe=self.timing.op, phase=self.timing.phase)
        self.record.write(json.dumps(row, ensure_ascii=False, default=str) + "\n")
        self.record.flush()

    # Accessibility
    def app(self):
        return self.ax.f["AXUIElementCreateApplication"](self.L.logic_pid())

    def get(self, element, name):
        return self.ax.value(element, name)

    @timed
    def window(self):
        """The window with the control bar. The fixture also opens a Marker List, which can be the main one."""
        if self.pinned_document:
            # Opening Second brings its saved pane layout to the front. Monitor
            # the same project's controls before, during and after that switch.
            from urllib.parse import unquote, urlparse
            matches = [w for w in self.get(self.app(), "AXWindows") or []
                       if str(Path(unquote(urlparse(self.get(w, "AXDocument") or "").path)).resolve()) == self.pinned_document
                       and self.L.control_bar_boxes(self.ax, w)]
            if len(matches) != 1:
                raise RuntimeError("cannot identify original project window")
            self.held = matches[0]
            return self.held
        if self.held is None or not self.L.control_bar_boxes(self.ax, self.held):
            self.held = next((w for w in self.get(self.app(), "AXWindows") or [] if self.L.control_bar_boxes(self.ax, w)), None)
        if self.held is None:
            raise RuntimeError("no window with a control bar")
        return self.held

    def ready(self, limit=60):
        end = time.monotonic() + limit
        while True:
            try:
                if self.read_tracks():
                    return
            except (RuntimeError, StopIteration):
                pass
            if time.monotonic() > end:
                raise RuntimeError("the project window did not become readable")
            time.sleep(0.5)

    def content_area(self, window):
        generic = None
        for e, _ in self.ax.walk(window, 8):
            if self.get(e, "AXRole") == "AXGroup":
                desc = self.get(e, "AXDescription")
                if self.L.matches(desc, "trackContentExplicit"):
                    return e
                if generic is None and self.L.matches(desc, "trackContentGeneric"):
                    generic = e
        return generic

    def inside(self, depth, role, key):
        return next((e for e, _ in self.ax.walk(self.window(), depth) if self.get(e, "AXRole") == role
                     and self.L.matches(self.get(e, "AXDescription"), key)), None)

    @timed
    def regions(self, window=None):
        area = self.content_area(window if window is not None else self.window())
        if area is None:
            raise RuntimeError("cannot observe region selection")
        return [e for e, _ in self.ax.walk(area, 8) if self.get(e, "AXRole") == "AXLayoutItem"
                and self.L.matches(self.get(e, "AXHelp"), "regionHelpKeyword")]

    @timed
    def headers(self, window=None):
        window = self.window() if window is None else window
        rail = next(e for e, _ in self.ax.walk(window, 12)
                    if self.L.matches(self.get(e, "AXDescription"), "trackHeadersDescription"))
        return [k for k in self.ax.children(rail) if self.get(k, "AXRole") == "AXLayoutItem"]

    def locale(self):
        titles = {self.get(k, "AXTitle") for k in self.ax.children(self.get(self.app(), "AXMenuBar"))}
        matches = []
        for loc in LOCALES:
            with open(CENSUS % loc, encoding="utf-8") as handle:
                menu = json.loads(next(handle))["menu_bar"]
            if len(menu) >= 6 and set(menu[2:6]) <= titles:
                matches.append(loc)
        if len(matches) != 1:
            raise RuntimeError(f"cannot identify Logic locale: {matches}")
        return matches[0]

    def menus(self):
        def build(element, item):
            for child in self.ax.children(element):
                if self.get(child, "AXRole") == "AXMenu":
                    build(child, item)
                else:
                    item.kids.append(Item(self.get(child, "AXTitle"), self.get(child, "AXIdentifier")))
                    build(child, item.kids[-1])
            return item
        root = build(self.get(self.app(), "AXMenuBar"), Item(""))
        root.kids = [k for k in root.kids if k.title != "Apple"]
        return root

    @timed
    def front(self):
        asn = subprocess.run(["lsappinfo", "front"], capture_output=True, text=True).stdout.strip()
        info = subprocess.run(["lsappinfo", "info", "-only", "bundleid", asn], capture_output=True, text=True).stdout
        return info.strip().split("=")[-1].strip('"')

    def bring(self, bundle):
        if self.front() != bundle:
            subprocess.run(["osascript", "-e", f'tell application id "{bundle}" to activate'], timeout=15, check=True)
        end = time.monotonic() + 4
        while self.front() != bundle:
            if time.monotonic() > end:
                raise RuntimeError(f"{bundle} did not come to the front")
            time.sleep(0.05)

    # another app, in front while the command works
    def other(self):
        """The bundle or process that has to stay in front: Finder, or the text window."""
        if not self.typing:
            return self.bring("com.apple.finder")
        if self.typist is None:
            self.typist = subprocess.Popen(["/usr/bin/python3", "-c", TYPIST, str(self.out / "typed.txt")])
        end = time.monotonic() + 15
        while self.AppKit.NSWorkspace.sharedWorkspace().frontmostApplication().processIdentifier() != self.typist.pid:
            app = self.AppKit.NSRunningApplication.runningApplicationWithProcessIdentifier_(self.typist.pid)
            if app is not None:
                app.activateWithOptions_(2)
            if time.monotonic() > end:
                raise RuntimeError("the text window did not come to the front")
            time.sleep(0.1)

    def stayed(self):
        if not self.typing:
            return self.front() == "com.apple.finder"
        return self.AppKit.NSWorkspace.sharedWorkspace().frontmostApplication().processIdentifier() == self.typist.pid

    def type_while(self, work):
        """Run work() while another thread types. Only the text window may get the characters."""
        import Quartz
        done, sent = threading.Event(), []

        def keys():
            while not done.is_set():
                letter = "abcdefghijklmnopqrstuvwxyz"[len(self.typed + "".join(sent)) % 26]
                for down in (True, False):
                    event = Quartz.CGEventCreateKeyboardEvent(None, 0, down)
                    Quartz.CGEventKeyboardSetUnicodeString(event, 1, letter)
                    Quartz.CGEventPost(Quartz.kCGHIDEventTap, event)
                sent.append(letter)
                done.wait(0.08)
        thread = threading.Thread(target=keys, daemon=True)
        thread.start()
        try:
            return work()
        finally:
            done.set()
            thread.join(2)
            self.typed += "".join(sent)
            self.sent = len(sent)

    def arrived(self, limit=3):
        end = time.monotonic() + limit
        while (text := (self.out / "typed.txt").read_text()) != self.typed and time.monotonic() < end:
            time.sleep(0.05)
        lost = text != self.typed
        self.typed = text
        return not lost

    # readings; none of them comes from the reply of the operation under test
    @timed
    def read(self, what):
        if what.startswith("strip") and "." in what:
            index, field = what[5:].split(".")
            return [n for n, _ in self.read_strip(index, "inserts")] if field == "insert_names" else self.read_strip(index, field)
        if what.startswith("notes"):
            return self.notes(int(what[5:]))
        if what.startswith("track") and "." in what:
            index, field = what[5:].split(".")
            return self.resource("logic://tracks")["data"][int(index)][field]
        return getattr(self, "read_" + what)()

    def read_regions(self):
        return self.region_details(self.regions())

    def region_details(self, regions):
        return [[self.get(r, "AXDescription"), self.get(r, "AXHelp")] for r in regions]

    def read_region_names(self):
        return [self.get(r, "AXDescription") for r in self.regions()]

    def read_regions_selected(self):
        return sum(bool(self.get(r, "AXSelected")) for r in self.regions())

    def read_tracks(self):
        return [next((self.get(k, "AXDescription") for k in self.ax.children(h)
                      if self.get(k, "AXRole") == "AXTextField"), None) for h in self.headers()]

    def window_evidence(self):
        """Best-effort native observations, never a source of a passing verdict."""
        seen = {}
        try:
            window = self.window()
            seen.update(title=self.get(window, "AXTitle"), document=self.get(window, "AXDocument"),
                        main=self.get(self.app(), "AXMainWindow") == window)
            seen["headers"] = self.read_tracks()
            seen["selected"] = self.read_tracks_selected()
            seen["mixers"] = []
            for area in self.project_mixers(window):
                strips = list(self.named_strips(area))
                children = self.get(area, "AXSelectedChildren")
                seen["mixers"].append(dict(names=[n for n, _ in strips],
                    selected=None if children is None else [i for i, (_, e) in enumerate(strips) if e in children],
                    frames=[self.ax.frame(e) for _, e in strips]))
        except Exception as error:
            seen["unreadable"] = str(error)
        seen["windows"] = self.shown_windows()
        if not seen["windows"] and (pid := self.L.logic_pid()):
            # Logic runs and shows no window: its main thread is held (16 s on 2027-01-01). Keep what it was doing.
            path = Path(self.out) / f"logic-held-{time.monotonic_ns()}.txt"
            try:
                subprocess.run(["sample", str(pid), "2", "-file", str(path)], capture_output=True, timeout=15)
                seen["sample"] = str(path)
            except Exception as error:
                seen["sample"] = str(error)
        return seen

    def shown_windows(self):
        """Every window of Logic by its title, and those without a project also by their texts. Evidence only."""
        try:
            return [[self.get(w, "AXSubrole"), self.get(w, "AXTitle")] if self.get(w, "AXDocument") else self.overlay_text(w)
                    for w in self.get(self.app(), "AXWindows") or []]
        except Exception as error:
            return str(error)

    def read_population(self, *, retain_elements=False):
        # Prove the association by moving exclusive header selection on the
        # disposable project and observing the actual Mixer selected child.
        original = self.whole()
        selected, = original["tracks_selected"]
        names = self.read_tracks()
        if not original["mixer"] or not all(names) or names != [t["name"] for t in original["tracks"]]:
            raise ValueError("unreadable or hidden population")
        rail, = [e for e, _ in self.ax.walk(self.window(), 12)
                 if self.L.matches(self.get(e, "AXDescription"), "trackHeadersDescription")]
        headers = self.headers()
        window = self.window()
        area, = self.project_mixers(window)
        strips = list(self.named_strips(area))
        if not strips or any(not name for name, _ in strips):
            raise ValueError("incomplete strip census")
        frames = [self.ax.frame(e) for _, e in strips]
        retired = []
        initial = self.get(area, "AXSelectedChildren")
        if initial == []:
            # LB-200: after an Undo a track is selected and no strip is. Give it its strip, found by its only name.
            strip, = [e for name, e in strips if name == names[selected]]
            self.ax.set(area, "AXSelectedChildren", [strip])
            initial = wait_for(lambda: self.get(area, "AXSelectedChildren"), bool, 1)
        original_index = selected_strip(strips, strips, frames, frames, initial, retired)
        pairs = [None] * len(headers)
        self.note(population_start=self.window_evidence())

        def select(i, via_mixer=False):
            if (self.window() != window or self.headers() != headers
                    or list(self.project_mixers(window)) != [area]):
                raise ValueError("held project, headers or Mixer changed")
            preceding, = self.get(area, "AXSelectedChildren") or []
            prior = self.read_tracks_selected()
            if via_mixer:
                # A name proposes a control only. The selected child AND the
                # independently selected header must prove the physical pair.
                candidate, = [e for name, e in strips if name == names[i]]
                if self.ax.set(area, "AXSelectedChildren", [candidate]) != 0:
                    raise ValueError("cannot select held Mixer strip")
            elif self.ax.set(rail, "AXSelectedChildren", [headers[i]]) != 0:
                raise ValueError("cannot select held header")
            # The header and its reciprocal Mixer child settle on different turns.
            for delay in (0, 0.15, 0.1, 0.2, 0.3):
                if delay:
                    time.sleep(delay)
                active = self.read_tracks_selected()
                current = list(self.named_strips(area))
                children = self.get(area, "AXSelectedChildren")
                now = [self.ax.frame(e) for _, e in current]
                changed = [k for k, (old, new) in enumerate(zip(strips, current)) if old != new]
                child_indices = [k for k, (_, e) in enumerate(current) if e in (children or [])]
                sample = dict(requested=i, via_mixer=via_mixer, selected=active, mixer_selection=child_indices,
                              changed=changed, names=[n for n, _ in current], frames=now)
                self.note(population_selection=sample)
                if self.headers() != headers or self.window() != window or list(self.project_mixers(window)) != [area]:
                    raise ValueError("project changed during selection")
                try:
                    index = selected_strip(strips, current, frames, now, children, retired)
                except ValueError as error:
                    raise ValueError(f"{error} during selection {sample}") from error
                if changed:
                    retired.append((strips[index][1], index))
                    strips[index] = current[index]
                if active == [i] and (index == original_index if i == selected else current[index][1] != preceding):
                    if via_mixer and current[index][0] != names[i]:
                        raise ValueError("selected strip changed during reciprocal check")
                    return index
            if not via_mixer and active == prior and current[index][1] == preceding:
                return select(i, via_mixer=True)
            raise ValueError(f"selection did not settle: {sample}")

        try:
            for i in range(len(headers)):
                if i != selected:
                    pairs[i] = select(i)
        finally:
            pairs[selected] = select(selected)
            self.restore_selection(original)
            if pairs[selected] != original_index or self.whole() != original:
                raise RuntimeError("population observation did not restore selection")
        if len(set(pairs)) != len(headers):
            raise ValueError("ambiguous associations")
        population = dict(names=names, selected=[selected], strips=[name for name, _ in strips], pairs=pairs)
        if retain_elements:
            population["elements"] = [element for _, element in strips]
        return population

    def read_tracks_selected(self):
        selected = [self.get(h, "AXSelected") for h in self.headers()]
        if None in selected:
            raise RuntimeError("unreadable track selection")
        return [i for i, value in enumerate(selected) if value]

    def flags(self, field):
        return [t["id"] for t in self.resource("logic://tracks")["data"] if t.get(field)]

    def read_tracks_armed(self):
        return self.flags("isArmed")

    def read_tracks_monitoring(self):
        return self.flags("isInputMonitoring")

    def marker_rows(self):
        return self.resource("logic://markers")["data"]

    def read_markers(self):
        """The names in Logic's Marker List, opened and closed by this script when it is not open."""
        def settled(limit):
            previous = None
            end = time.monotonic() + limit
            while time.monotonic() < end:
                names = self.read_marker_window()
                if names and names == previous:
                    return names
                previous = names
                time.sleep(0.05)
            return []

        names = settled(0.6)
        if names:
            return names
        own = list(self.get(self.app(), "AXWindows") or [])
        try:
            self.press_menu(["navigateMenuBar", "openMarkerListMenuItem"])
            names = settled(5)
            if not names:
                raise RuntimeError("unreadable Marker List")
            return names
        finally:
            for window in self.get(self.app(), "AXWindows") or []:
                if window not in own and (button := self.get(window, "AXCloseButton")) is not None:
                    self.ax.perform(button, "AXPress")

    def read_marker_count(self):
        return len(self.read_markers())

    def read_bar_beat(self):
        state = self.resource("logic://transport/state")["data"]["state"]
        return str(state["position"]).split(".")[:2]

    def current_position_dialog(self):
        # Compact LCD omits division and tick. The disabled Current group
        # in Go To Position carries all four segments, unlike the editable New.
        if self.dialog_window() is not None:
            raise ValueError("a dialog was already open")
        self.by_menu(["navigateMenuBar", "goToMenuItem", 0])
        dialog = self.dialog_window()
        if dialog is None or not self.L.matches(self.get(dialog, "AXTitle"), "goToPositionDialogTitle"):
            raise ValueError("cannot identify Go To Position")
        try:
            values = [self.get(e, "AXValue") for e, _ in self.ax.walk(dialog, 6)
                      if self.get(e, "AXRole") == "AXGroup" and self.get(e, "AXEnabled") == 0]
            position, = [v for v in values if isinstance(v, str) and re.fullmatch(r"\s*\d+(?:\s+\d+){3}\s*", v)]
            return list(map(int, position.split()))
        finally:
            if self.dialog_window() != dialog:
                raise RuntimeError("position dialog changed")
            self.by_menu(["cancel"])

    def read_stopped_position(self):
        def sample():
            parts = [self.position_part(key + "SliderLabel", optional=key != "bar")
                     for key in ("bar", "beat", "subdivision", "tick")]
            return parts, checkbox(self.get(self.pane("play"), "AXValue"))
        first, playing = sample()
        if playing:
            raise ValueError("transport still playing")
        position = self.current_position_dialog() if None in first else first
        time.sleep(0.12)
        if (sample() != (first, False)
                or any(x is not None and x != y for x, y in zip(first, position))):
            raise ValueError("transport not settled and stopped")
        return position + [False]

    def read_bar(self):
        return self.position_part("barSliderLabel")

    def position_part(self, label, optional=False):
        group, = [e for e, _ in self.ax.walk(self.window(), 8) if self.get(e, "AXRole") == "AXGroup"
                  and self.L.matches(self.get(e, "AXDescription"), "playheadPositionGroupLabel")]
        sliders = [e for e, _ in self.ax.walk(group, 8) if self.get(e, "AXRole") == "AXSlider"
                   and self.L.matches(self.get(e, "AXDescription"), label)]
        if optional and not sliders:
            return None
        slider, = sliders
        value = self.get(slider, "AXValue")
        if isinstance(value, bool) or not isinstance(value, (int, float)) or not float(value).is_integer():
            raise ValueError("unreadable bar slider")
        return int(value)

    def pane(self, name, window=None):
        """A button of the control bar. Its identifier is the same in every language."""
        window = self.window() if window is None else window
        return next((e for e, _ in self.ax.walk(window, 4) if self.get(e, "AXIdentifier") == f"controlBar/{name}Button"), None)

    @timed
    def read_mixer_visible(self, window=None):
        if self.pinned_document:
            # The inactive project's control-bar toggle follows the front
            # document. Inspect the pinned window's actual Mixer on both reads.
            # The inactive area can stop exposing its strips. Its pane is
            # a direct window child, unlike the Inspector's nested Mixer.
            roots = self.ax.children(self.window() if window is None else window)
            if not roots:
                raise RuntimeError("original window children unavailable")
            panes = []
            for group in roots:
                if (self.get(group, "AXRole") == "AXGroup"
                        and self.L.matches(self.get(group, "AXDescription") or "", "mixerNamedElement")
                        and group not in panes):
                    panes.append(group)
            if len(panes) > 1:
                raise RuntimeError("ambiguous Mixer in original project")
            return bool(panes)
        value = self.get(self.pane("mixer", window), "AXValue")
        if value not in (0, 1):
            raise RuntimeError("unreadable Mixer visibility")
        return bool(value)

    def compare_open_mixer(self, before, during, restored):
        """Replay only a pane discrepancy, using Logic's own Open on the same disposable pair."""
        second = self.out / "Second.logicx"
        original = [self.copy.name]
        both = sorted(original + [second.name])
        def reset():
            if self.read_documents() != original or self.window() is None:
                raise RuntimeError("original project not alone after close")
            if self.read_mixer_visible() != before:
                self.ax.perform(self.pane("mixer"), "AXPress")
                if self.settle("mixer_visible", lambda v: v == before) != before:
                    raise RuntimeError("original Mixer not restored")

        reset()
        try:
            try:
                subprocess.run(["open", "-b", "com.apple.logic10", str(second)], check=True, timeout=30)
                if self.settle("documents", lambda v: v == both) != both:
                    raise RuntimeError("native open did not show both projects")
                native = self.read_mixer_visible()
            finally:
                paths = self.osa("get path of every document").split(", ")
                if (sorted(Path(path).resolve() for path in paths) == sorted([self.copy.resolve(), second.resolve()])
                        and self.read_documents() == both):
                    self.osa("close (first document whose path is " + json.dumps(str(second), ensure_ascii=False) + ") saving no")
                if self.settle("documents", lambda v: v == original) != original:
                    raise RuntimeError("native comparison did not close Second")
            closed = self.read_mixer_visible()
            self.note(mixer_original=before, server_open=during, server_close=restored,
                      native_open=native, native_close=closed)
            return (during, restored) == (native, closed)
        finally:
            reset()

    def read_library_visible(self):
        return bool(self.get(self.pane("library"), "AXValue"))

    def read_inspector_visible(self):
        return bool(self.get(self.pane("inspector"), "AXValue"))

    def read_editors_visible(self):
        return bool(self.get(self.pane("editors"), "AXValue"))

    def read_score_visible(self):
        if not checkbox(self.get(self.pane("editors"), "AXValue")):
            return False
        tab, = [e for e, _ in self.ax.walk(self.window(), 4) if self.get(e, "AXRole") == "AXRadioButton"
                and any(self.L.matches(self.get(e, key), "scoreEditorTab") for key in ("AXTitle", "AXDescription"))]
        return checkbox(self.get(tab, "AXValue"))

    def read_step_editor_visible(self):
        windows = self.get(self.app(), "AXWindows")
        if not windows:
            raise ValueError("unreadable window inventory")
        return any(self.L.matches((self.get(w, "AXTitle") or "").split(" - ")[-1], "stepEditorWindowTitle")
                   for w in windows)

    def read_automation_visible(self):
        # LB-138. The help tag may include the current shortcut.
        _, labels = self.L.label("tracksAutomationButtonHelp")
        prefixes = tuple(x.casefold() for x in labels)
        button, = [e for e, _ in self.ax.walk(self.window(), 5)
                   if self.get(e, "AXRole") == "AXCheckBox" and self.get(e, "AXSubrole") == "AXSegment"
                   and (self.get(e, "AXHelp") or "").casefold().startswith(prefixes)]
        return checkbox(self.get(button, "AXValue"))

    def read_playing(self):
        return bool(self.get(self.pane("play"), "AXValue"))

    def read_recording(self):
        return checkbox(self.get(self.pane("record"), "AXValue"))

    def read_windows(self):
        windows = self.get(self.app(), "AXWindows")
        if not windows:
            raise ValueError("unreadable window inventory")
        held = vars(self).setdefault("held_windows", [])
        inventory = []
        for window in windows:
            if window not in held:
                held.append(window)
            inventory.append(dict(id=held.index(window),title=self.get(window,"AXTitle") or ""))
        return sorted(inventory,key=lambda w:w["id"])

    def read_pasted_regions(self):
        from probe_1516 import regions
        return regions(self)

    def read_zoom(self):
        area = self.content_area(self.window())
        return round(self.ax.frame(area)[2])

    def read_undo_title(self):
        return next(self.get(e, "AXTitle") for e, _ in self.ax.walk(self.get(self.app(), "AXMenuBar"), 3) if self.get(e, "AXIdentifier") == "undo:")

    def read_midi_in(self, surface=False):
        """What the server's own MIDI source sent, heard by a CoreMIDI client of this script."""
        lines = (self.out / "midi.txt").read_text().split("\n")[:-1] if (self.out / "midi.txt").exists() else []
        return [line.split(" ", 1)[1] for line in lines if line.split(" ", 1)[1].startswith("MCU:") == surface]

    def read_timed_notes(self):
        lines = (self.out / "midi.txt").read_text().split("\n")[:-1]
        return [[msg, float(ms)] for ms, msg in (line.split(" ", 1) for line in lines) if not msg.startswith("MCU:")]

    def read_surface_out(self):
        """What the server pressed on its Mackie Control port."""
        return self.read_midi_in(True)

    def read_saved_file(self):
        return sorted(p.name for p in self.out.glob("*.logicx"))

    def read_project_bytes(self):
        return sorted((p.stat().st_mtime_ns, p.stat().st_size) for p in self.copy.rglob("ProjectData"))

    def read_clipboard(self):
        return self.AppKit.NSPasteboard.generalPasteboard().changeCount()

    def stopped_checks(self, operations):
        # One ordinary quit before opening any fixture. Never answer a save prompt.
        apps = self.AppKit.NSRunningApplication
        def running():
            return list(apps.runningApplicationsWithBundleIdentifier_(self.L.LOGIC_BUNDLE))
        if running():
            app, = running()
            if (app.processIdentifier() != self.L.logic_pid() or self.overlays()
                    or self.osa("get count of documents") != "0" or not app.terminate()):
                raise RuntimeError("cannot obtain idle Logic for stopped-app checks")
        if wait_for(running, lambda found: not found, 25) or self.L.logic_pid() is not None:
            raise RuntimeError("Logic did not exit")
        self.stopped_passes = set()
        for op in operations:
            if running() or self.L.logic_pid() is not None:
                raise RuntimeError("Logic restarted during negative checks")
            answer, refused = self.call(op, {})
            if running() or self.L.logic_pid() is not None:
                raise RuntimeError(f"Logic opened during {op}")
            self.note(stopped_operation=op, logic_processes_before=[], logic_processes_after=[])
            if stopped_negative(op,answer,refused):
                self.stopped_passes.add(op)

    def read_logic_running(self):
        return self.L.logic_pid() is not None

    def read_tone(self):
        with wave.open(self.names["tone"]) as f:
            return [f.getframerate(), f.getnchannels(), f.getnframes() / f.getframerate()]

    def read_resonant(self):
        with wave.open(self.names["resonant"]) as f:
            samples = struct.unpack("<44100h", f.readframes(44100))
        import math
        # Project one second onto the known test frequency, independently of the server.
        return round(2 * sum(x * math.sin(2 * math.pi * 2500 * i / 44100)
                             for i, x in enumerate(samples)) / len(samples))

    def read_midi_ports(self):
        source = ('import CoreMIDI\nfor i in 0..<MIDIGetNumberOfSources() {var n: Unmanaged<CFString>?\n'
                  'MIDIObjectGetStringProperty(MIDIGetSource(i), kMIDIPropertyName, &n)\nprint(n?.takeRetainedValue() ?? "" as CFString)}')
        return subprocess.run(["swift", "-e", source], capture_output=True, text=True, timeout=60, check=True).stdout.split("\n")[:-1]

    def listen(self):
        """Print every message of the server's MIDI source, one line of hex each, to midi.txt."""
        source = '''import CoreMIDI
import Foundation
setvbuf(stdout, nil, _IOLBF, 0)
var client = MIDIClientRef(), port = MIDIPortRef(), joined = Set<MIDIEndpointRef>()
MIDIClientCreateWithBlock("recipes" as CFString, &client, nil)
MIDIInputPortCreateWithBlock(client, "in" as CFString, &port) { list, from in
  for packet in list.unsafeSequence() {
    let bytes = packet.bytes().map { $0 }
    var i = 0
    while i < bytes.count {
      let kind = bytes[i] & 0xF0
      let n = bytes[i] == 0xF0 ? bytes.count - i : (kind == 0xC0 || kind == 0xD0) ? 2 : 3
      print(String(ProcessInfo.processInfo.systemUptime * 1000) + " " + (from.map { $0.assumingMemoryBound(to: Int.self).pointee } == 1 ? "MCU:" : "") + bytes[i..<min(i + n, bytes.count)].map { String(format: "%02X", $0) }.joined())
      i += n
    }
  }
}
FileHandle.standardError.write("ready\\n".data(using: .utf8)!)
Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { _ in
  for i in 0..<MIDIGetNumberOfSources() {
    let source = MIDIGetSource(i); var name: Unmanaged<CFString>?
    MIDIObjectGetStringProperty(source, kMIDIPropertyName, &name)
    if let text = name?.takeRetainedValue() as String?, text == "LogicProMCP-MIDI-Internal" || text == "LogicProMCP-MCU-Internal", joined.insert(source).inserted {
      let tag = UnsafeMutablePointer<Int>.allocate(capacity: 1); tag.pointee = text.contains("MCU") ? 1 : 0
      if MIDIPortConnectSource(port, source, tag) == noErr {
        FileHandle.standardError.write(("connected " + text + "\\n").data(using: .utf8)!)
      } else {
        joined.remove(source)
        tag.deallocate()
      }
    }
  }
}
RunLoop.main.run()
'''
        if getattr(self, "listen_key_commands", False):
            source = source.replace("LogicProMCP-MIDI-Internal", "LogicProMCP-KeyCmd-Internal")
        (self.out / "listen.swift").write_text(source)
        self.listener = subprocess.Popen(["/usr/bin/swift", str(self.out / "listen.swift")], stdin=subprocess.DEVNULL,
                                         stdout=open(self.out / "midi.txt", "w"), stderr=open(self.out / "listen.log", "w"))
        end = time.monotonic() + 60
        while "ready" not in (self.out / "listen.log").read_text():   # it is compiled first
            if time.monotonic() > end:
                raise RuntimeError("the MIDI listener did not start")
            time.sleep(0.2)

    # Mixer strips, by Logic's own labels in whatever language it has
    def project_mixers(self, window):
        for e, _ in self.ax.walk(window, 9):
            if (self.get(e, "AXRole") == "AXLayoutArea" and self.L.matches(self.get(e, "AXDescription"), "mixerNamedElement")
                    and sum(self.get(k, "AXRole") == "AXLayoutItem" for k in self.ax.children(e)) > 2):
                yield e

    @timed
    def mixer_area(self):
        from urllib.parse import unquote, urlparse
        window = self.window()
        document = urlparse(self.get(window, "AXDocument") or "")
        if (document.scheme != "file" or document.netloc not in ("", "localhost")
                or Path(unquote(document.path)).resolve() != self.copy.resolve()
                or window not in (self.get(self.app(), "AXWindows") or [])):
            raise RuntimeError("Mixer window is not the disposable fixture")
        areas = list(self.project_mixers(window))
        if len(areas) != 1:
            raise RuntimeError(f"expected one fixture Mixer, found {len(areas)}")
        return areas[0]

    @timed
    def strips(self):
        return [self.strip(e) for e in self.ax.children(self.mixer_area()) if self.get(e, "AXRole") == "AXLayoutItem"]

    def named_strips(self, area):
        # Decode slots only on the target. Still inspect every name for ambiguity.
        for e in self.ax.children(area):
            if self.get(e, "AXRole") == "AXLayoutItem":
                name = None
                for k in self.ax.children(e):
                    if (self.get(k, "AXRole") == "AXTextField"
                            and self.L.matches(self.get(k, "AXDescription"), "mixerStripNameField")):
                        name = self.get(k, "AXValue")
                yield name, e

    @timed
    def target_strip(self, index, area):
        entries = list(self.named_strips(area))
        target = self.names[f"track{index}"]
        element, = [e for name, e in entries if name == target]
        strip = self.strip(element)
        if strip["name"] != target:
            raise ValueError("Mixer strip changed during read")
        return element, strip, [name for name, _ in entries]

    def slot_kinds(self, children):
        """The slot kind of every child, from one list: a second reading can differ while the Mixer redraws. Italian, Portuguese and Traditional Chinese Logic publishes no help:
        there by names and places, the rule that English help confirmed slot for slot (probe_slot_kinds.py)."""
        tips = [self.get(k, "AXHelp") or "" for k in children]
        if any(tips):
            keys = {"outputSlotHelpKeyword": "output", "inputSlotHelpKeyword": "input",
                    "sendSlotHelpKeyword": "send", "sendLevelKnobHelpKeyword": "sendLevel"}
            return [next((kind for key, kind in keys.items() if self.L.matches(tip, key)), "other") for tip in tips]
        import probe_slot_kinds
        return probe_slot_kinds.positional([dict(
            Role=self.get(k, "AXRole"), Description=self.get(k, "AXDescription") or "",
            children=[dict(Role=self.get(c, "AXRole")) for c in self.ax.children(k)]) for k in children]) or ["other"] * len(children)

    def strip(self, element):
        m, out = self.L.matches, dict(name=None, output=None, input=None, inserts=[], sends=[], levels=[], pan=None, sliders=0)
        children = self.ax.children(element)
        for k, kind in zip(children, self.slot_kinds(children)):
            role, text = self.get(k, "AXRole"), self.get(k, "AXDescription") or ""
            if role == "AXTextField" and m(text, "mixerStripNameField"):
                out["name"] = self.get(k, "AXValue")
            elif role == "AXSlider" and kind == "sendLevel":
                out["levels"].append(self.get(k, "AXValueDescription"))
            elif role == "AXSlider":
                out["sliders"] += 1
                out["volume" if out["sliders"] == 1 else "pan"] = self.get(k, "AXValueDescription")
            elif role == "AXButton" and kind == "output":
                out["output"] = self.route(text)
            elif role == "AXButton" and kind == "input":
                out["input"] = self.route(text)
            elif role == "AXGroup" and any(m(self.get(b, "AXDescription"), "automationModeContext") for b in self.ax.children(k)):
                words = [w.strip() for w in re.split("[,\uff0c\u3001]", text)]
                out["automation"] = next((mode for mode in ("read", "touch", "latch", "write", "off") if any(m(w, "automationMode" + mode.title()) for w in words)), text)
            elif role == "AXGroup":
                boxes = [b for b in self.ax.children(k) if self.get(b, "AXRole") == "AXCheckBox" and m(self.get(b, "AXDescription"), "pluginBypassControl")]
                if len(boxes) > 1:
                    raise ValueError("ambiguous bypass control")
                if boxes:
                    opens = any(m(self.get(b, "AXDescription"), "pluginSlotOpenControl") for b in self.ax.children(k))
                    out["inserts" if opens else "sends"].append([text if opens else self.route(text), checkbox(self.get(boxes[0], "AXValue"))])
        return out

    def route(self, text):
        """What a routing slot shows, as the server names it."""
        m, number = self.L.matches, re.search(r"\d+$", text)
        if m(text, "noOutputLabel"):
            return {"kind": "no_output"}
        if m(text, "stereoOutputLabel") or text == "Stereo Output":
            return {"kind": "stereo_output"}
        if number and (text[:number.start()].strip() == "B" or m(text[:number.start()].strip(), "busOutputLabelPrefix")):
            return {"kind": "bus", "number": int(number.group())}
        return {"text": text}

    @contextmanager
    def mixer_for_read(self, needed=True):
        # Borrow for the independent measurement only. The command must still
        # encounter the original pane state, even when the Mixer was hidden.
        if not needed or self.read_mixer_visible():
            yield
            return
        button = self.pane("mixer")
        if self.get(button, "AXValue") != 0:
            raise RuntimeError("cannot confirm hidden Mixer")
        self.owned_mixer = True
        try:
            self.ax.perform(button, "AXPress")
            if not self.settle("mixer_visible", bool):
                raise RuntimeError("cannot show Mixer for measurement")
            yield
        finally:
            self.restore_mixer()

    @timed
    def read_strip(self, index, field):
        with self.mixer_for_read(field == "automation"):
            _, strip, _ = self.target_strip(index, self.mixer_area())
            return strip[field]

    def read_side_chain(self):
        return self.read_threshold(side_chain=True)

    def side_chain_source(self, editor):
        # LB-158: AXValue can still name the previous source. Inspect only the
        # checked menu leaves of the newly opened Compressor, then cancel.
        controls = self.ax.children(editor)
        if any(self.get(e, "AXHelp") for e in controls):
            popup, = [e for e in controls if self.get(e, "AXRole") == "AXPopUpButton"
                      and self.L.matches(self.get(e, "AXHelp"), "sideChainPopupHelp")]
        else:   # it, pt and zh-TW publish no help; the caption stands behind its pop-up
            popup, = [e for e, caption in zip(controls, controls[1:]) if self.get(e, "AXRole") == "AXPopUpButton"
                      and self.L.matches(self.get(caption, "AXValue") or "", "sideChainCaption")]

        def menus():
            return [e for parent in (popup, editor) for e in self.ax.children(parent)
                    if self.get(e, "AXRole") == "AXMenu"]

        if menus():
            raise RuntimeError("side chain menu already open")
        status = self.ax.perform(popup, "AXPress")
        roots = wait_for(menus, bool, 2)
        if len(roots) != 1:
            raise RuntimeError(f"expected one fresh side chain menu, found {len(roots)}, AXPress={status}")
        menu = roots[0]
        try:
            leaves = []
            def visit(parent, depth):
                if depth > 3 or not self.ax.children(parent):
                    raise RuntimeError("unreadable side chain menu")
                for item in self.ax.children(parent):
                    if self.get(item, "AXRole") != "AXMenuItem":
                        raise RuntimeError("unknown side chain menu child")
                    sub = [e for e in self.ax.children(item) if self.get(e, "AXRole") == "AXMenu"]
                    if sub:
                        child, = sub
                        visit(child, depth + 1)
                    elif title := self.get(item, "AXTitle"):
                        leaves.append((title, depth, bool(self.get(item, "AXMenuItemMarkChar"))))
            visit(menu, 0)
            marked = [name for name, _, checked in leaves if checked]
            nested = [name for name, depth, _ in leaves if depth]
            defaults = [name for name, depth, _ in leaves if not depth and name not in nested]
            if len(defaults) == 1 and marked == defaults and nested:
                return {"kind": "none"}
            checked = [name for name, depth, mark in leaves if depth and mark]
            if (len(checked) == 1 and set(marked) == set(checked) and nested.count(checked[0]) == 1
                    and re.fullmatch(r"Input 1(?:  \([^0-9()]+1\))?", checked[0])):
                return {"kind": "input", "ports": [1]}
            raise RuntimeError("no unique checked side chain source for this fixture")
        finally:
            self.ax.perform(menu, "AXCancel")
            if wait_for(menus, lambda current: not current, 2):
                raise RuntimeError("side chain menu still open")

    def read_threshold(self, *, side_chain=False):
        """Read the native Compressor slider without using either parameter command."""
        strip, = [e for e in self.ax.children(self.mixer_area()) if self.get(e, "AXRole") == "AXLayoutItem"
                  and self.strip(e)["name"] == self.names["track0"]]
        slots = [(g, b) for g in self.ax.children(strip) if self.get(g, "AXRole") == "AXGroup"
                 for b in self.ax.children(g) if self.get(b, "AXRole") == "AXButton"
                 and self.L.matches(self.get(b, "AXDescription"), "pluginSlotOpenControl")]
        # Logic lists insert groups in reverse order in the Korean capture.
        if sorted(self.get(g, "AXDescription") or "" for g, _ in slots) != ["Channel EQ", "Compressor"]:
            raise RuntimeError("expected exactly Channel EQ and Compressor on the first audio track")
        button, = [b for g, b in slots if self.get(g, "AXDescription") == "Compressor"]

        def windows():
            current = self.get(self.app(), "AXWindows")
            if not current:
                raise RuntimeError("cannot read the editor window list")
            return list(current)

        baseline = windows()
        editor = None
        try:
            self.ax.perform(button, "AXPress")
            end = time.monotonic() + 5
            while time.monotonic() < end:
                opened = [w for w in windows() if w not in baseline]
                if len(opened) == 1 and not self.get(opened[0], "AXModal") and not self.get(opened[0], "AXDocument"):
                    editor = opened[0]
                    if side_chain:
                        return self.side_chain_source(editor)
                    sliders = [e for e, _ in self.ax.walk(editor, 12) if self.get(e, "AXRole") == "AXSlider"
                               and self.get(e, "AXDescription") == "Threshold"]
                    if len(sliders) == 1:
                        value = self.get(sliders[0], "AXValue")
                        if value is not None and 0 <= float(value) <= 100:
                            return float(value)
                time.sleep(0.1)
            raise RuntimeError("no unique native Compressor Threshold slider")
        finally:
            if editor is not None and editor in windows():
                close = self.get(editor, "AXCloseButton")
                if close is None:
                    raise RuntimeError("no close button for the opened Compressor")
                self.ax.perform(close, "AXPress")
                end = time.monotonic() + 3
                while editor in windows():
                    if time.monotonic() >= end:
                        raise RuntimeError("Compressor editor did not close")
                    time.sleep(0.1)

    def read_strip_names(self):
        return [name for name, _ in self.named_strips(self.mixer_area())]

    def read_levels(self):
        """Loudest and quietest quarter second of the uneven tone."""
        with wave.open(self.names["uneven"]) as f:
            data = struct.unpack(f"<{f.getnframes()}h", f.readframes(f.getnframes()))
        return sorted(max(map(abs, data[i:i + 11025])) for i in range(0, 88200, 11025))[::7]

    def bind_bus_output(self, receiver_name, number=5):
        area = self.mixer_area()
        entries = list(self.named_strips(area))
        receiver, = [e for name, e in entries if name == receiver_name]
        if self.strip(receiver)["input"] != {"kind":"bus", "number":number}:
            raise RuntimeError(f"new return is not receiving Bus {number}")

        def mode(element):
            raw = [self.get(c, "AXValue") for c in self.ax.children(element)
                   if self.get(c, "AXRole") == "AXButton"
                   and self.L.matches(self.get(c, "AXDescription"), "mixerChannelModeControl")]
            if len(raw) == 1 and isinstance(raw[0], str):
                for key in ("pluginFormatMono", "pluginFormatStereo"):
                    if self.L.matches(raw[0], key):
                        return key
            return None

        destination = mode(receiver)
        tracks = self.read_tracks()
        modes = [(name, mode(e)) for name, e in entries if name in tracks]
        self.note(bus_receiver=receiver_name, receiver_mode=destination, track_modes=modes)
        candidates = []
        for index, name in enumerate(tracks):
            source = [m for n, m in modes if n == name]
            if (destination and name and self.names.get(f"track{index}") == name and tracks.count(name) == 1
                    and len(source) == 1 and source[0]):
                # R11's first two tracks are audio. Prefer any exact match,
                # then route the first unique audio source without changing its mode.
                if source[0] == destination or index < 2:
                    candidates.append((source[0] != destination, index, source[0]))
        if not candidates:
            raise RuntimeError(f"no readable unique source for {receiver_name} ({destination}): {modes}")
        _, index, source_mode = min(candidates)
        self.note(source_index=index, source_mode=source_mode, receiver_mode=destination)
        self.names["bus_source"] = index
        self.names["output0"] = lambda: self.reference(index)

    def read_bus_output(self):
        return self.read_strip(self.names["bus_source"], "output")

    def read_aux_setup(self):
        _, strip, names = self.target_strip(0, self.mixer_area())
        source = None
        if "Recipe return" in names:
            receiver, = [e for n, e in self.named_strips(self.mixer_area()) if n == "Recipe return"]
            source = self.strip(receiver)["input"]
            if not source:
                raise ValueError("unreadable return input")
        return [names, strip["sends"], source]

    def read_input_setup(self):
        _, strip, names = self.target_strip(0, self.mixer_area())
        return [names, strip["input"]]

    def input_bus_leaf(self, title, number):
        # Korean input popups repeat the localized name, e.g. Bus 5 (버스 5).
        # Both numbers must agree. A source after the incoming arrow is not the destination.
        if "→" in title or title.count("←") > 1:
            return False
        match = re.fullmatch(r"([^()]+?)(?:\s*\(([^()]+)\))?", title.partition("←")[0].strip())
        return bool(match and all(self.route(label.strip()) == {"kind": "bus", "number": number}
                                  for label in match.groups() if label))

    @timed
    def prepare_bus_input(self, *, send=False, number=5):
        # A Mixer-only return has no Arrange header. Use the fixture's first audio track.
        if (self.read_document_count() != 1
                or Path(self.osa("get path of front document")).resolve() != self.copy.resolve()):
            raise RuntimeError("Bus setup requires the disposable project alone")
        window = self.window()
        area = self.mixer_area()
        if (self.front() != "com.apple.logic10" or self.get(self.app(), "AXMainWindow") != window
                or self.overlays()):
            raise RuntimeError("fixture must be frontmost without an existing popup")
        population = self.read_population(retain_elements=True)
        entries = list(self.named_strips(area))
        strip, fields, names = self.target_strip(0, area)
        if (population["names"][0] != self.names["track0"] or population["strips"] != names
                or population["elements"] != [e for _, e in entries]
                or entries[population["pairs"][0]][1] != strip):
            raise RuntimeError("Bus setup strip is not physically paired with track 0")
        wanted = "send" if send else "input"
        children = self.ax.children(strip)
        buttons = [k for k, kind in zip(children, self.slot_kinds(children))
                   if self.get(k, "AXRole") == "AXButton" and kind == wanted]
        bus = {"kind": "bus", "number": number}
        if send:
            # Build the return with the first empty send, independently of
            # the server's assignment and track-selection mechanisms.
            if fields["sends"] or not buttons:
                raise RuntimeError("expected an unused send on track 0")
            button = buttons[0]
        else:
            button, = buttons
            if fields["input"] == bus:
                raise RuntimeError(f"fixture already uses Bus {number}")
        def menus():
            return [e for e in self.ax.children(area) if self.get(e, "AXRole") == "AXMenu"]

        def held():
            return (self.front() == "com.apple.logic10" and self.get(self.app(), "AXMainWindow") == window
                    and self.window() == window and self.mixer_area() == area
                    and list(self.named_strips(area)) == entries
                    and self.get(strip, "AXParent") == area and self.get(button, "AXParent") == strip
                    and button in self.ax.children(strip))

        if self.overlays() or menus() or not held():
            raise RuntimeError("unowned popup or changed Mixer before Bus setup")
        frame = self.ax.frame(button)
        evidence = dict(control=wanted, strip=self.names["track0"], button_frame=frame,
                        description=self.get(button, "AXDescription"), enabled=self.get(button, "AXEnabled"))
        if not frame:
            evidence.update(position=self.get(button, "AXPosition"), size=self.get(button, "AXSize"))
            self.note(bus_open=evidence)
            raise RuntimeError(f"unreadable Bus control frame before press: {evidence}")
        # Logic can return cannotComplete (-25204) while the menu is up.
        # Only the new menu anchored to this button proves the press landed.
        start = time.monotonic()
        status = self.ax.perform(button, "AXPress")
        evidence.update(press_status=status, press_seconds=round(time.monotonic() - start, 3))
        roots = wait_for(menus, bool, 5)
        menu = roots[0] if len(roots) == 1 else None

        def attached():
            if (not held() or menus() != [menu] or self.get(menu, "AXParent") != area
                    or self.ax.frame(button) != frame):
                return False
            rect = self.ax.frame(menu)
            if not rect:
                return False
            x, y, w, h = frame
            left, top, width, height = rect
            return (min(w, h, width, height) > 0 and left <= x + w and x <= left + width
                    and top <= y + h and y <= top + height)

        try:
            evidence.update(menu_frames=[self.ax.frame(root) for root in roots],
                            menu_in_mixer=[self.get(root, "AXParent") == area for root in roots])
            if not roots:
                evidence.update(mixer_children_read=self.get(area, "AXChildren") is not None,
                                popup_windows=self.popup_windows())
            self.note(bus_open=evidence)
            if menu is None:
                raise RuntimeError(f"expected one new Bus popup: {evidence}")
            if not attached():
                raise RuntimeError(f"new menu not anchored to held Bus control: {frame}, {self.ax.frame(menu)}")
            parent, = [e for e in self.ax.children(menu) if self.L.matches(self.get(e, "AXTitle") or "", "outputPopupBusSubmenuTitle")]
            def leaves():
                return [e for e, _ in self.ax.walk(parent, 4) if self.get(e, "AXRole") == "AXMenuItem"
                        and self.input_bus_leaf(self.get(e, "AXTitle") or "", number)]
            item, = leaves()
            if parent not in self.ax.children(menu) or leaves() != [item] or not attached():
                raise RuntimeError("Bus menu changed before selection")
            self.ax.perform(item, "AXPress")
        finally:
            if menu is not None and menu in self.ax.children(area) and attached():
                self.ax.perform(menu, "AXCancel")
                if menu in wait_for(menus, lambda roots: menu not in roots, 2):
                    raise RuntimeError("owned Bus popup did not close")
        if send:
            expected = [[bus, False]]
            sends = self.settle("strip0.sends", lambda value: value == expected)
            after = self.settle("strip_names", lambda value: len(value) == len(names) + 1)
            if sends != expected or len(added(names, after)) != 1 or added(after, names):
                raise RuntimeError(f"Bus {number} send and its new return did not settle")
            self.bind_bus_output(added(names, after)[0], number)
        elif self.settle("strip0.input", lambda value: value == bus) != bus:
            raise RuntimeError(f"Bus {number} input did not settle")

    def mix_name(self, stereo):
        if not stereo:
            return "Recipe return"
        with self.mixer_for_read():
            name, = [n for n, _ in self.named_strips(self.mixer_area()) if self.L.matches(n, "stereoOutputLabel")]
            return name

    def read_return_volume(self):
        with self.mixer_for_read():
            return float(level_db(self.target_strip("mix", self.mixer_area())[1]["volume"]))

    def read_return_pan(self):
        with self.mixer_for_read():
            element, _, _ = self.target_strip("mix", self.mixer_area())
            knob, = [e for e in self.ax.children(element) if self.get(e, "AXRole") == "AXSlider"
                     and (self.get(e, "AXMinValue"), self.get(e, "AXMaxValue")) == (-64, 63)]
            value = self.get(knob, "AXValue")
            return value / (64 if value < 0 else 63)

    def read_stereo_volume(self):
        with self.mixer_for_read():
            area = self.mixer_area()
            output, strip, _ = self.target_strip("mix", area)
            master, = [e for _, e in self.named_strips(area) if any(
                self.get(k, "AXRole") == "AXButton" and self.L.matches(self.get(k, "AXDescription"), "masterStripDimButton")
                for k in self.ax.children(e))]
            if output == master:
                raise ValueError("output and Master not distinct")
            return [float(level_db(strip["volume"])), float(level_db(self.strip(master)["volume"]))]

    def read_master(self):
        with self.mixer_for_read():
            return float(next(s for s in self.strips() if s["sliders"] == 1 and s["output"] is None)["volume"].split()[0].replace("-\u221e", "-inf"))

    @timed
    def reference(self, index, *, require_header=True):
        """Obtain a fresh binding after every strip write."""
        name = self.names[f"track{index}"]
        # Use the exact reference issued by the association-producing inspection.
        # A refresh between that inspection and the call can retire the binding.
        reason = ""
        for attempt in range(2):
            if attempt:
                time.sleep(0.5)
            report, refused = self.call("project.inspect_session", {"allow_ui_navigation": True})
            if refused:
                break
            if any("target_snapshot_stale" in report.get(section, {}).get("reasons", [])
                   for section in ("tracks", "strips")):
                project = report.get("project", {})
                reason = (f" target_snapshot_stale epoch={project.get('project_epoch')}"
                          f" topology={project.get('topology_generation')}")
                gaps = (report.get("associations") or {}).get("unresolved", [])
                reason += f" unresolved={[(g.get('track_index'), g.get('reason')) for g in gaps]}"
                self.note(stale_binding=reason, attempt=attempt + 1, window=self.window_evidence())
                if not attempt:
                    # Recovery reopens the same path in a new window. Refresh only
                    # after a rejected snapshot, never between binding and use.
                    _, rejected = self.call("system.refresh_cache")
                    if rejected:
                        break
                continue
            found = [row for row in report["strips"]["rows"] if row.get("name") == name]
            if len(found) == 1 and found[0].get("mixer_strip_ref"):
                ref = found[0]["mixer_strip_ref"]
                associations = report.get("associations") or {}
                bound = [a["track_index"] for a in associations.get("rows", []) if a.get("mixer_strip_ref") == ref]
                if (not require_header and not bound) or (associations.get("coverage") in ("partial", "complete") and bound == [index]):
                    self.send_slots = found[0].get("send_slots", [])
                    return ref
        raise RuntimeError(f"no uniquely associated strip for {name}{reason}")

    def insert_ref(self, slot):
        # In the first seconds after a project was reopened the inventory names the plug-ins without their references.
        row = wait_for(lambda: self.call("plugins.get_inventory", {"track": 0})[0]["plugins"][slot], lambda row: row.get("plugin_insert_ref"), 10)
        return row["plugin_insert_ref"]

    def midi_refs(self, index):
        # One coherent binding per request. Undo/import can retire even an
        # unchanged-looking track, so never carry its ref across a write.
        # A background poll right after a write or a save makes the report say "unstable": it is asked again.
        for wait in (0, 1, 2):
            time.sleep(wait)
            report, refused = self.call("project.inspect_session", {"scope": "whole_project", "domains": ["tracks"]})
            tracks = report.get("tracks", {})
            if refused or "target_snapshot_stale" not in tracks.get("reasons", []):
                break
        matches = [t for t in tracks.get("rows", []) if t.get("track_index") == index]
        if (refused or tracks.get("coverage") != "complete" or len(matches) != 1
                or matches[0].get("name") != self.names[f"track{index}"] or not matches[0].get("track_ref")):
            raise RuntimeError("unproved MIDI target")
        return dict(project_ref=report["project"]["project_ref"], target_ref=matches[0]["track_ref"])

    def track_field(self, index, field):
        return self.resource("logic://tracks")["data"][index][field]

    def stop(self, number, _):
        reason = f"stopped by signal {number}"
        if vars(self).get("restoring_source"):
            self.pending_stop = reason
            return
        raise SystemExit(reason)

    @contextmanager
    def korean_input(self):
        if str(HERE.parent) not in sys.path:
            sys.path.insert(0, str(HERE.parent))
        source = self.input_source = self.L.Source()
        old = source.current()
        if not old:
            raise RuntimeError("unreadable input source")

        def select(target):
            if source.current() != target:
                source.runtime.select_source_id(target)
            if wait_for(source.current, lambda v: v == target, 2) != target:
                raise RuntimeError(f"cannot select input source {target}")

        self.names["korean"] = self.L.KOREAN_2SET
        try:
            select(self.L.KOREAN_2SET)
            yield
        finally:
            self.restoring_source = True
            try:
                select(old)
            finally:
                self.restoring_source = False
            if vars(self).get("pending_stop"):
                raise SystemExit(self.pending_stop)

    def read_korean_mute(self):
        return [checkbox(self.get(self.mute_box(1), "AXValue")), self.input_source.current()]

    def read_korean_solo(self):
        box, = [e for e in self.ax.children(self.headers()[1]) if self.get(e, "AXRole") == "AXCheckBox"
                and self.L.matches(self.get(e, "AXDescription"), "trackSoloButton")]
        return [checkbox(self.get(box, "AXValue")), self.input_source.current()]

    def read_mutes(self):
        values = [self.get(self.header_mute_box(h), "AXValue") for h in self.headers()]
        if None in values:
            raise RuntimeError("unreadable mute checkbox")
        return [i for i, value in enumerate(values) if value]

    def mute_box(self, index):
        return self.header_mute_box(self.headers()[index])

    def header_mute_box(self, header):
        return next(k for k in self.ax.children(header) if self.get(k, "AXRole") == "AXCheckBox"
                    and self.L.matches(self.get(k, "AXDescription"), "trackMuteButton"))

    def read_send0_route(self):
        return self.read_strip(0, "sends")[0][0]

    def read_send0_bypass(self):
        return self.read_strip(0, "sends")[0][1]

    def read_send0_level(self):
        level, = self.read_strip(0, "levels")
        return level_db(level)

    def send_ordinal(self):
        occupied = [r["ordinal"] for r in self.send_slots if r["state"].startswith("occupied")]
        if len(occupied) != 1:
            raise RuntimeError("expected one occupied send on the bound strip")
        return occupied[0]

    @timed
    def read_send0_mode(self):
        """Which routing mode the send's own menu has checked: this script opens it, reads and closes it."""
        area = next(e for w in self.get(self.app(), "AXWindows") or [] for e, _ in self.ax.walk(w, 9) if self.get(e, "AXRole") == "AXLayoutItem"
                    and any(self.get(k, "AXRole") == "AXTextField" and self.get(k, "AXValue") == self.names["track0"] for k in self.ax.children(e)))
        group = next(k for k in self.ax.children(area) if self.get(k, "AXRole") == "AXGroup" and self.L.matches(self.get(self.ax.children(k)[0], "AXDescription"), "pluginBypassControl"))
        self.ax.perform(next(b for b in self.ax.children(group) if self.get(b, "AXRole") == "AXButton"), "AXPress")
        end = time.monotonic() + 5
        while time.monotonic() < end:
            menu = next((e for e in self.ax.children(self.get(area, "AXParent")) if self.get(e, "AXRole") == "AXMenu"), None)   # it hangs under the Mixer
            if menu is not None:
                try:
                    checked = [self.get(k, "AXTitle") for k in self.ax.children(menu) if self.get(k, "AXMenuItemMarkChar")]
                    return checked_send_mode(checked)
                finally:
                    self.ax.perform(menu, "AXCancel")
            time.sleep(0.1)
        raise RuntimeError("the send's menu did not open")

    def read_marker_window(self):
        """The names in Logic's own Marker List window, which the fixture has open."""
        for window in self.get(self.app(), "AXWindows") or []:
            for table, _ in self.ax.walk(window, 8):
                if self.get(table, "AXRole") == "AXTable":
                    rows = list(self.get(table, "AXRows") or [])
                    names = []
                    for row in rows:
                        cells = self.ax.children(row)
                        # Logic can rebuild the list between AX calls. Read the
                        # name cell only once and reject the entire partial list.
                        fields = self.ax.children(cells[2]) if len(cells) > 3 else []
                        name = self.get(fields[0], "AXDescription") if fields else None
                        if not isinstance(name, str) or not name:
                            break
                        names.append(name)
                    if names and len(names) == len(rows):
                        return names
        return []

    def chord_track(self):
        lanes, headers = [], []
        for e, _ in self.ax.walk(self.window(), 14):
            role = self.get(e, "AXRole")
            if role == "AXLayoutArea" and self.L.matches(self.get(e, "AXDescription"), "chordTrackLane"):
                lanes.append(e)
            if role == "AXButton" and self.L.matches(self.get(e, "AXDescription"), "chordTrackCreateChordButton"):
                headers.append(e)
        if len(lanes) > 1 or len(lanes) != len(headers):
            raise RuntimeError("ambiguous Chord Track")
        return lanes[0] if lanes else None

    def toggle_chords(self):
        for title in ("showChordTrackMenuItem", "hideChordTrackMenuItem", "chordTrackMenuItem"):
            try:
                self.press_menu(["trackMenuBar", "chordTrackGlobalTracksMenuItem", title])
                return
            except StopIteration:
                continue
        raise RuntimeError("missing Chord Track menu")

    def read_chords(self):
        lane = self.chord_track()
        hidden = lane is None
        try:
            for _ in range(2):  # first press may only refresh the menu
                if lane is not None:
                    break
                self.toggle_chords()
                lane = wait_for(self.chord_track, lambda value: value is not None, 1)
            if lane is None:
                raise RuntimeError("missing Chord Track")
            status, children = self.ax.f["AXUIElementCopyAttributeValue"](lane, "AXChildren", None)
            if status == -25212:  # kAXErrorNoValue for an empty lane
                import objc
                from Foundation import NSBundle
                functions = {}
                objc.loadBundleFunctions(NSBundle.bundleWithPath_(self.L.HISERVICES), functions,
                                         [("AXUIElementGetAttributeValueCount", b"i@@o^q")])
                count = functions["AXUIElementGetAttributeValueCount"]
                if (count(lane, "AXChildren", None) != (0, 0) or self.get(lane, "AXSelectedChildren") != []
                        or count(lane, "AXChildren", None) != (0, 0)):
                    raise RuntimeError("unreadable Chord Track")
            elif status or children is None:
                raise RuntimeError(f"Chord Track AXChildren failed ({status})")
            groups, rows, members = [], [], []
            for item in children or []:
                role = self.get(item, "AXRole")
                if not role:
                    raise RuntimeError("unreadable chord item")
                if role in ("AXLayoutItem", "AXGroup"):
                    pair = [self.get(item, key) for key in ("AXDescription", "AXHelp")]
                    groups.append(pair)
                    try:
                        parsed = chord_rows(self.labels, *pair)
                    except ValueError as exc:
                        raise ValueError(f"{exc} AX group={pair}") from exc
                    rows.extend(parsed)
                    members.extend((row, row[2] if len(parsed) > 1 else pair[0]) for row in parsed)
            self.chord_members = [description for _, description in sorted(members)]
            self.chord_descriptions = [description for description, _ in groups]
            self.note(chord_groups=groups, positions=rows)
            return sorted(rows)
        finally:
            if hidden and self.chord_track() is not None:
                self.toggle_chords()
                if wait_for(self.chord_track, lambda value: value is None, 1) is not None:
                    raise RuntimeError("Chord Track remained visible")

    # menus and dialogs, by this script's own hand
    def by_menu(self, path):
        if path == ["cancel"]:
            self.dismiss(self.dialog_window())
            if self.settle("dialog", lambda title: not title):
                raise RuntimeError("dialog remained open")
            return
        self.press_menu(path)
        if not self.settle("dialog", bool):
            raise RuntimeError("dialog did not open")

    def press_menu(self, path):
        node = self.get(self.app(), "AXMenuBar")
        for step in path:
            items = [k for m in ([node] if self.get(node, "AXRole") == "AXMenuBar" else self.ax.children(node)) for k in self.ax.children(m)]
            node = items[step] if isinstance(step, int) else next(k for k in items if self.L.matches(self.get(k, "AXTitle"), step))
        self.ax.perform(node, "AXPress")

    def popup_windows(self):
        # Some transient Mixer menus have no reachable AXMenu. They still
        # block Apple events, so check the window server before any recovery.
        import Quartz
        pid = self.L.logic_pid()
        if not pid:
            return []
        level = Quartz.CGWindowLevelForKey(Quartz.kCGPopUpMenuWindowLevelKey)
        windows = Quartz.CGWindowListCopyWindowInfo(Quartz.kCGWindowListOptionOnScreenOnly, 0)
        if windows is None:
            raise RuntimeError("cannot read Logic popup windows")
        return [("popup", pid, int(w[Quartz.kCGWindowNumber])) for w in windows
                if w.get(Quartz.kCGWindowOwnerPID) == pid and w.get(Quartz.kCGWindowLayer) == level]

    def popup_escape_allowed(self, pid):
        import Quartz
        if self.front() != "com.apple.logic10" or self.L.logic_pid() != pid:
            return False
        modal = Quartz.CGWindowLevelForKey(Quartz.kCGModalPanelWindowLevelKey)
        windows = Quartz.CGWindowListCopyWindowInfo(Quartz.kCGWindowListOptionOnScreenOnly, 0)
        owner = next((w for w in windows or [] if w.get(Quartz.kCGWindowLayer) in (0, modal)), None)
        return (owner is not None and owner.get(Quartz.kCGWindowOwnerPID) == pid
                and owner.get(Quartz.kCGWindowLayer) == 0)

    @timed
    def overlays(self):
        if not self.read_logic_running():
            return []
        self.close_load_notice()
        app = self.app()
        windows = self.get(app, "AXWindows")
        if windows is None:
            raise RuntimeError("unreadable Logic windows")
        menus, sheets, dialogs = [], [], []
        for w in windows:
            if self.get(w, "AXModal") or self.get(w, "AXSubrole") in ("AXDialog", "AXSystemDialog"):
                dialogs.append(w)
            sheets.extend(self.get(w, "AXSheets") or [])
            for e, _ in self.ax.walk(w, 10):
                role = self.get(e, "AXRole")
                if role == "AXSheet":
                    sheets.append(e)
                elif role == "AXMenu":
                    menus.append(e)
        for e in self.ax.children(app):
            if self.get(e, "AXRole") == "AXMenu":
                menus.append(e)
        bar = self.get(app, "AXMenuBar")
        if bar is not None:
            for item in self.ax.children(bar):
                if self.get(item, "AXSelected"):
                    menus.extend(e for e in self.ax.children(item) if self.get(e, "AXRole") == "AXMenu")
        return menus + self.popup_windows() + sheets + dialogs

    def dialog_window(self):
        return next((e for e in self.overlays() if not isinstance(e, tuple) and self.get(e, "AXRole") != "AXMenu"), None)

    def owned_go_to(self):
        dialog = self.dialog_window()
        attrs = {key: self.get(dialog, key) for key in ("AXRole", "AXSubrole", "AXTitle", "AXModal")} if dialog is not None else {}
        self.note(go_to_window=attrs)
        if attrs.get("AXRole") != "AXWindow" or not self.L.matches(attrs.get("AXTitle"), "goToPositionDialogTitle"):
            raise RuntimeError(f"expected owned Go To Position window, saw {attrs}")
        return dialog

    def dismiss(self, window):
        if window is None:
            raise RuntimeError("no dialog to cancel")
        if self.get(window, "AXRole") != "AXMenu":
            button = self.get(window, "AXCancelButton")
            if button is None:
                button = next((e for e, _ in self.ax.walk(window, 12) if self.get(e, "AXRole") == "AXButton"
                               and any(self.L.matches(self.get(e, k), "cancelButton")
                                       for k in ("AXTitle", "AXDescription", "AXValue"))), None)
            if button is not None:
                self.ax.perform(button, "AXPress")
                return  # cleanup rechecks the held dialog before any fallback
            # A plug-in window opened from behind does not answer AXCancel (LB-226).
            close = None if self.get(window, "AXModal") else self.get(window, "AXCloseButton")
            if close is not None:
                self.ax.perform(close, "AXPress")
                return
        self.ax.perform(window, "AXCancel")

    def overlay_text(self, target):
        """What a leftover menu, sheet or dialog says about itself."""
        if isinstance(target, tuple):
            return str(target)[:120]
        texts = [self.get(e, key) for e, _ in self.ax.walk(target, 5) for key in ("AXTitle", "AXValue", "AXDescription")]
        return [self.get(target, "AXRole"), self.get(target, "AXTitle")] + [t for t in texts if isinstance(t, str) and t.strip()][:14]

    @timed
    def cleanup(self, original):
        self.pinned_document = None
        end = time.monotonic() + 6
        previous = None
        while True:
            pending = [e for e in self.overlays() if e not in original]
            if not pending:
                break
            if time.monotonic() > end:
                raise RuntimeError(f"Logic menu, sheet or dialog still open: {[self.overlay_text(e) for e in pending]}")
            target = pending[0]
            if isinstance(target, tuple) and target[0] == "popup":
                import Quartz
                if self.popup_escape_allowed(target[1]) and self.popup_windows()[:1] == [target]:
                    for down in (True, False):
                        Quartz.CGEventPostToPid(target[1], Quartz.CGEventCreateKeyboardEvent(None, 53, down))
            elif target == previous:
                # AXPress/AXCancel can report success while leaving the UI up.
                self.ax.perform(target, "AXCancel")
                if target in self.overlays() and self.front() == "com.apple.logic10":
                    import Quartz
                    pid = self.L.logic_pid()
                    if pid and self.popup_escape_allowed(pid) and self.overlays()[:1] == [target]:
                        for down in (True, False):
                            Quartz.CGEventPostToPid(pid, Quartz.CGEventCreateKeyboardEvent(None, 53, down))
            else:
                self.dismiss(target)
            previous = target
            time.sleep(0.2)
        self.restore_event_list()
        self.restore_mixer()
        self.restore_rail()
        if getattr(self, "original_zoom", None) is not None:
            self.vertical_zoom(self.original_zoom)
            self.original_zoom = None

    def restore_mixer(self):
        if self.owned_mixer:
            if self.read_mixer_visible():
                self.ax.perform(self.pane("mixer"), "AXPress")
                if self.settle("mixer_visible", lambda x: not x):
                    raise RuntimeError("Mixer not restored")
            self.owned_mixer = False

    def read_dialog(self):
        window = self.dialog_window()
        if window is None:
            return ""
        title = self.get(window, "AXTitle")
        if title:
            return title
        labels = [self.get(e, "AXValue") for e, _ in self.ax.walk(window, 10)
                  if self.get(e, "AXRole") == "AXStaticText"]
        return next((v for v in reversed(labels) if v), "untitled")

    # the machine
    def read_logic_version(self):
        app = self.AppKit.NSRunningApplication.runningApplicationWithProcessIdentifier_(self.L.logic_pid())
        import plistlib
        return plistlib.loads((Path(app.bundleURL().path()) / "Contents/Info.plist").read_bytes())["CFBundleShortVersionString"]

    def read_permission_lines(self):
        import Quartz, objc
        from Foundation import NSBundle
        objc.loadBundleFunctions(NSBundle.bundleWithPath_(self.L.HISERVICES), self.ax.f, [("AXIsProcessTrusted", b"Z")])
        word = {True: "granted", False: "denied"}
        return ["Accessibility: " + word[bool(self.ax.f["AXIsProcessTrusted"]())], "PostEvent (CGEvent): " + word[bool(Quartz.CGPreflightPostEventAccess())]]

    def read_refresh(self):
        body = json.loads(self.send("resources/read", {"uri":"logic://tracks"})["result"]["contents"][0]["text"])
        track, = [t for t in body["data"] if t["id"] == 0 and t["name"] == self.names["track0"]]
        return dict(epoch=body["project_epoch"],revision=body["section_revision"],mute=track["isMuted"],
                    observed=body["observed_at_unix"],
                    ax=0 in self.read_mutes(),fresh=body["source"] == "ax_live" and body["ax_occluded"] is False
                    and 0 <= body["cache_age_sec"] < 2)

    def read_cached_mute(self):
        tracks = json.loads(self.send("resources/read", {"uri": "logic://tracks"})["result"]["contents"][0]["text"])["data"]
        return next(t["isMuted"] for t in tracks if t["id"] == 0 and t["name"] == self.names["track0"])

    def read_last_trace(self):
        return [self.trace[0]]

    def read_trace_subject(self):
        return self.trace[1]

    def read_trace_count(self):
        return len(self.call("system.list_recent_traces")[0]["traces"])

    def settle_parameter(self, read):
        from probe_1906 import Background
        return Background.settle_parameter(self, read)

    def eq_gain(self, editor):
        # The Controls view exposes one labelled cell per parameter.
        table, = [e for e,_ in self.ax.walk(editor,12) if self.get(e,"AXRole") == "AXTable"]
        if self.reading_manifest or self.full_eq:
            rows = []
            for index,row in enumerate(self.get(table,"AXRows")):
                nodes = [(e,self.get(e,"AXRole")) for e,_ in self.ax.walk(row,8)]
                labels = [self.get(e,"AXValue").strip() for e,role in nodes if role == "AXStaticText"]
                controls = [(role,self.get(e,"AXValue")) for e,role in nodes
                            if role in ("AXSlider","AXCheckBox","AXPopUpButton","AXRadioButton")]
                if any(v is None for _,v in controls):
                    raise ValueError(f"unreadable host row {index}")
                paired = False
                if len(labels) == len(controls) == 1:
                    for cell in self.ax.children(row):
                        if self.get(cell,"AXRole") == "AXCell":
                            roles = [self.get(e,"AXRole") for e,_ in self.ax.walk(cell,6)]
                            paired |= "AXStaticText" in roles and controls[0][0] in roles
                # The server tells the Chinese colon in the other languages' form; every other label as Logic shows it.
                label = labels[0] if len(labels)==1 else None
                label = label[:-1] + ":" if label and label.endswith("：") else label
                rows.append(dict(row_index=index, paired=paired, observed_label=label,
                                 control_roles=sorted(k for k,_ in controls),control_values=[v for _,v in controls]))
            if not any(r["control_roles"] and (r["observed_label"] or "").strip(" \xa0:：") == "Peak 1 Gain" for r in rows):
                raise ValueError(f"unbound Channel EQ manifest: {[r['observed_label'] for r in rows][:12]}")
            if self.reading_manifest:
                return rows
        fields = {}
        for row in self.get(table,"AXRows"):
            for cell in self.ax.children(row):
                if self.get(cell,"AXRole") != "AXCell":
                    continue
                for label in self.ax.children(cell):
                    if self.get(label,"AXRole") != "AXStaticText":
                        continue
                    name = (self.get(label,"AXValue") or "").strip(" \xa0:：")     # French puts a space before the colon
                    if not re.fullmatch(r"(?:(?:Low|High) (?:Cut|Shelf)|Peak [1-4]) (?:Frequency|Q-Factor|On/Off|Gain|Slope)",name):
                        continue
                    role = "AXCheckBox" if name.endswith("On/Off") else "AXPopUpButton" if name.endswith("Slope") else "AXSlider"
                    controls = [e for e,_ in self.ax.walk(cell,5) if self.get(e,"AXRole")==role]
                    if name in fields or len(controls) not in ((1,2) if role=="AXSlider" else (1,)):
                        raise ValueError(f"ambiguous EQ field {name}")
                    raw, = {self.get(e,"AXValue") for e in controls}
                    if role=="AXSlider":
                        display, = {v for e in controls if (v:=self.get(e,"AXValueDescription"))}
                        fields[name] = [float(raw),display]
                    elif role=="AXCheckBox":
                        fields[name] = [checkbox(raw),None]
                    elif raw:
                        fields[name] = [raw,raw]
        if len(fields)!=32:
            raise ValueError(f"incomplete EQ Controls: {sorted(fields)}")
        if self.full_eq:
            # Preserve non-band controls as well as all 31 peer band fields.
            fields["other_controls"] = [r for r in rows if (r["observed_label"] or "").strip(" \xa0:：") not in fields]
        return fields

    def read_host_rows(self):
        return self.read_parameter()

    def read_eq_controls(self):
        return self.read_parameter()

    def read_eq_gain(self):
        return self.read_parameter()

    def read_saved_colors(self):
        from probe_970 import document, snapshot, saved_rows
        if document(self):
            raise RuntimeError("color requires the clean disposable project")
        inventory = []
        rows = saved_rows(snapshot(self.copy)[1],inventory=inventory)
        # The tracks' own colours are judged in the rows; everything else in the file has to stay what it was.
        tracks = {row.get("uuid") for row in rows}
        inventory = [r for r in inventory if not (len(r) == 2 and isinstance(r[1], tuple) and isinstance(r[1][0], bytes)
                                                  and r[1][0].hex() in tracks)]
        return dict(rows=rows,inventory=hashlib.sha256(repr(inventory).encode()).hexdigest())

    def read_tempo_mode(self):
        from probe_304 import read_mode
        return read_mode(self)

    def read_tempo_events(self):
        from probe_304 import read
        return read(self, self.tempo_window)

    def prepare_tempo_event(self):
        from probe_304 import owned, resource_edit
        def windows():
            return list(self.get(self.app(), "AXWindows"))
        old = windows()
        self.press_menu(["editMenuBar", "tempoMenuItem", "showTempoListMenuItem"])
        self.tempo_window, = wait_for(lambda: [w for w in windows() if w not in old and owned(self,w)], bool, 5)
        def close():
            if self.tempo_window in windows() and owned(self, self.tempo_window):
                self.ax.perform(self.get(self.tempo_window, "AXCloseButton"), "AXPress")
            if self.tempo_window in wait_for(windows, lambda ws: self.tempo_window not in ws, 3):
                raise RuntimeError("owned Tempo List did not close")
        self.adjustments.callback(close)
        event, = self.read_tempo_events()
        token = resource_edit(self, self.tempo_window, [event], set())["generation"]
        if event["position"].split() != ["1"]*4 or not event["tempo"].is_integer():
            raise RuntimeError("unexpected initial tempo event")
        bpm = event["tempo"] + 0.1
        self.names.update(initial_rows=[event], expected_rows=[dict(event,tempo=bpm)],
                          event_position=event["position"], old_bpm=event["tempo"], new_bpm=bpm, generation=token)

    def read_instrument_patch(self):
        # A named track keeps its name across a patch load (LB-146). The reading is the file's name of what the
        # Setting shows, in Chinese a translation (寬闊底部 for Punchy Bottom).
        shown = shown_patch_names(self.locale())
        files = {shown.get(name, name): name for name in ("Deluxe Classic", "Punchy Bottom")}
        names = self.read_tracks()
        if (len(names) != 4 or self.read_tracks_selected() != [2] or names.count(names[2]) != 1
                or names[2] not in (self.names["track2"], *files)
                or self.get(self.pane("library"), "AXValue") != 0):
            raise ValueError("unproved patch target or open Browser")
        strip, = [e for name, e in self.named_strips(self.mixer_area()) if name == names[2]]
        setting, = [files[self.get(e, "AXDescription")] for e in self.ax.children(strip)
                    if self.get(e, "AXRole") == "AXButton"
                    and self.get(e, "AXDescription") in files]
        return setting

    def read_patch_inventory(self):
        paths = set()
        for root in PATCH_ROOTS:
            if not root.exists():
                continue
            for directory, dirs, _ in os.walk(root, onerror=raise_walk_error):
                dirs[:] = [name for name in dirs if not name.startswith(".")]
                for name in dirs.copy():
                    path = Path(directory) / name
                    if path.is_symlink():
                        raise RuntimeError("ambiguous patch directory")
                    if name.endswith(".patch"):
                        dirs.remove(name)
                        paths.add(path.relative_to(root).with_name(name[:-6].strip()))
        bass = sorted(path.name for path in paths if path.parts[0] == "Bass")
        if not bass:
            raise RuntimeError("missing Bass patches")
        # Logic exposes panel categories, not the bundle's top-level folders.
        groups = {"Keyboard": {"Acoustic Piano", "Clavinet", "Electric Piano", "Mellotron", "Organ"},
                  "Drums & Percussion": {"Acoustic Drums", "Electronic Drums", "Percussion"},
                  "Brass & Woodwind": {"Studio Horns"}, "Strings": {"Studio Strings"},
                  "z_Legacy": {"World", "Orchestral"}}
        panel = set()
        for path in paths:
            top, *tail = path.parts
            if tail and tail[0] in groups.get(top, ()):
                top, *tail = tail
            elif top == "Strings":
                top = "Orchestral"
            elif top not in ("Bass", "Guitar", "Mallet", "Synthesizer"):
                continue
            if (top == "Electronic Drums" and tail[:2] == ["z01 Kit Pieces", "Template"]
                    and tail[2:] in (["Empty Pad"], ["Empty Quick Sampler"])):
                continue
            panel.add((top, *[{"z01 Kit Pieces":"Kit Pieces", "z02 Multi-Channel Kits":"Multi-Channel Kits"}.get(n,n)
                               for n in tail]))
        categories = {}
        for parts in panel:
            leaves = categories.setdefault(parts[0], [])
            if len(parts) > 1:
                leaves.append(parts[-1])
        return dict(count=len(paths), categories={k: sorted(v) for k, v in categories.items()})

    def read_bass_patch(self):
        path = "Bass/Punchy Bottom"
        if not any((root / (path + ".patch")).is_dir() for root in PATCH_ROOTS):
            raise RuntimeError("missing stock patch " + path)
        return path

    def read_compressor_presets(self):
        counts = dict(factory_presets=[], user_presets=[])
        for root in PRESET_ROOTS:
            folder = root / "Compressor"
            if not folder.exists():
                continue
            values = counts["user_presets" if root == PRESET_ROOTS[-1] else "factory_presets"]
            for directory, _, files in os.walk(folder, onerror=raise_walk_error):
                category = Path(directory).relative_to(folder)
                values.extend(dict(name=name[:-4], folder=str(folder),
                                   category=str(category) if category.parts else None)
                              for name in files if name.endswith(".pst"))
        if not counts["factory_presets"]:
            raise RuntimeError("missing Compressor settings")
        return counts

    def read_project_facts(self):
        # The audit tells what the session read; a tempo nobody read is left out (#2054).
        return {"track_count": len(self.read_tracks()), "name": self.copy.name, "file_path": str(self.copy)}

    def ui_strings(self, table="Localizable"):
        locale = self.locale()
        lang = locale.replace("-", "_") if locale.startswith("zh-") else locale.split("-")[0]
        file = RESOURCES.parent / "Frameworks/Logic.framework/Resources" / (lang + ".lproj") / (table + ".strings")
        if table != "Localizable" and not file.exists():
            return {}   # English has only the dialog's own nib, whose titles are the Localizable ones
        return json.loads(subprocess.check_output(["plutil", "-convert", "json", "-o", "-", str(file)]))

    @contextmanager
    def visible_type_label(self):
        from probe_slot_kinds import components
        strings = self.ui_strings()
        initial = components(self)
        self.note(mixer_components=initial)
        titles = {strings[k] for k in ("Type and Number Label", "Channel Strip Type and Number")}
        matches = titles.intersection(initial)
        if len(matches) != 1:
            raise RuntimeError(f"no unique type label among Mixer components: {initial}")
        title, = matches
        if initial[title]:
            yield
            return
        shown = {**initial, title:True}
        try:
            components(self, title, initial)
            if components(self) != shown:
                raise RuntimeError("Mixer type label did not appear alone")
            yield
        finally:
            current = components(self)
            if current == shown:
                components(self, title, shown)
            if components(self) != initial:
                raise RuntimeError("Mixer components not restored")

    def customization_title(self, key, strings):
        """The title of a checkbox in the control bar customization dialog. The dialog takes it from its own table, which
        can differ from Localizable.strings: Portuguese has "Punch Automático" there and "Punch automático" in Localizable."""
        return self.ui_strings("TransportCustomization").get(CUSTOMIZATION_ROWS.get(key), strings[key])

    def customize_autopunch(self, show, *, options=None, original=None):
        from probe_slot_kinds import owned
        window = owned(self)
        if self.overlays():
            raise RuntimeError("unexpected overlay before control bar customization")
        strings = self.ui_strings()
        def item():
            view, = [e for e in self.ax.children(self.get(self.app(), "AXMenuBar"))
                     if self.L.matches(self.get(e, "AXTitle"), "viewMenuBar")]
            def found():
                return [e for menu in self.ax.children(view) for e in self.ax.children(menu)
                        if (self.get(e, "AXTitle") or "").replace("\xa0", " ")
                        == strings["Customize Control Bar and Display…"].replace("\xa0", " ")]
            only, = wait_for(found, bool, 3)
            return only
        prior = self.get(self.app(), "AXWindows")
        if not prior or window not in prior:
            raise RuntimeError("cannot identify original control bar window")
        def opened():
            # 13.0.1 shows it as a popover of the control bar; its window has no title and no subrole (12-29).
            popovers = [e for e, _ in self.ax.walk(window, 5) if self.get(e, "AXRole") == "AXPopover"]
            return popovers or [w for w in self.get(self.app(), "AXWindows") or [] if w not in prior] + list(self.get(window, "AXSheets") or [])
        # A press on a menu item whose menu was never opened can answer 0 and do nothing; nothing is shown then, so it is repeated once.
        for _ in range(2):
            self.ax.perform(item(), "AXPress")
            dialogs = wait_for(opened, bool, 3)
            if dialogs:
                break
        if len(dialogs) != 1:
            raise RuntimeError(f"expected one customization dialog, saw {[self.get(w,'AXTitle') for w in dialogs]}")
        dialog, = dialogs
        try:
            controls = [(e, self.get(e,"AXRole"), self.get(e,"AXTitle") or self.get(e,"AXDescription"))
                        for e, _ in self.ax.walk(dialog, 10) if self.get(e,"AXRole") in ("AXCheckBox","AXButton")]
            self.note(control_bar_options=[(role,title) for _,role,title in controls])
            boxes = {}
            for key in options or ["Autopunch"]:
                boxes[key], = [e for e,role,title in controls if role == "AXCheckBox" and title == self.customization_title(key, strings)]
            done = [e for e,role,title in controls if role == "AXButton" and title in (strings["Done"],strings["OK"])]
            if len(done) != (self.get(dialog, "AXRole") != "AXPopover"):      # a popover has no such button
                raise RuntimeError(f"unexpected buttons {[c[1:] for c in controls if c[1] == 'AXButton']}")
            for key, box in boxes.items():
                before = checkbox(self.get(box, "AXValue"))
                if original is not None:
                    original.setdefault(key, before)
                target = options[key] if options else show
                if options and before == target:
                    continue
                if before == target or opened() != [dialog]:
                    raise RuntimeError(f"unexpected {key} visibility before customization")
                self.ax.perform(box, "AXPress")
                if wait_for(lambda: self.get(box,"AXValue"), lambda v: v == target, 1) != target or opened() != [dialog]:
                    raise RuntimeError(f"{key} visibility did not change")
            if done:
                self.ax.perform(done[0], "AXPress")
            else:
                self.ax.perform(dialog, "AXCancel")
            if wait_for(opened, lambda v: not v, 3):
                raise RuntimeError("control bar customization did not close")
        finally:
            if opened() == [dialog]:
                self.dismiss(dialog)

    def autopunch_boxes(self):
        boxes = self.L.control_bar_boxes(self.ax, self.window(), transport=True)
        labelled = []
        for description, value, element in boxes or []:
            title = self.get(element, "AXTitle") if not self.L.matches(description, "transportAutopunchControl") else None
            label = title or description
            if (not self.L.matches(label, "transportAutopunchControl")
                    and self.get(element, "AXIdentifier") == "controlBar/autopunchButton"):
                label = self.L.label("transportAutopunchControl")[1][0]
            labelled.append((label, value, element))
        return labelled

    @contextmanager
    def visible_autopunch(self):
        def targets():
            return [b for b in self.autopunch_boxes() if self.L.matches(b[0], "transportAutopunchControl")]
        if targets():
            yield
            return
        self.customize_autopunch(True)
        try:
            if not wait_for(targets, bool, 2):
                raise RuntimeError("Autopunch still hidden after customization")
            yield
        finally:
            self.customize_autopunch(False)
            if wait_for(targets, lambda v: not v, 2):
                raise RuntimeError("Autopunch visibility not restored")

    def read_autopunch(self):
        labelled = self.autopunch_boxes()
        initial = getattr(self, "reveal_autopunch", False)
        self.reveal_autopunch = False
        if initial and labelled and not any(self.L.matches(d, "transportAutopunchControl") for d, _, _ in labelled):
            self.note(transport_checkboxes=[d for d, _, _ in labelled])
            self.adjustments.enter_context(self.visible_autopunch())
            labelled = self.autopunch_boxes()
        target = self.L.target_box(labelled, "transportAutopunchControl")
        if target is None or target[1] not in (0, 1):
            raise RuntimeError(f"no unique readable Autopunch checkbox: {[(d,v) for d,v,_ in labelled]}")
        return bool(target[1])

    # files and documents
    def osa(self, text):
        return subprocess.run(["osascript", "-e", 'if application "Logic Pro" is running then tell application "Logic Pro" to ' + text],
                              capture_output=True, text=True, timeout=30).stdout.strip()

    def read_reopened_mutes(self):
        return self.read_mutes()

    def saving_row(self, row):
        # Quit applies to every document. Give it only a fresh disposable second project.
        self.close_own()
        second = self.out / (row["op"] + "-" + row["case"] + ".logicx")
        shutil.copytree(self.fixture, second)
        self.owned_documents.add(str(second))

        def open_second():
            subprocess.run(["open", "-b", "com.apple.logic10", str(second)], check=True, timeout=30)
            self.held = None
            self.bring("com.apple.logic10")
            self.ready()
            if self.osa("get path of every document") != str(second) or self.read_document_count() != 1:
                raise RuntimeError("expected only the second project")

        open_second()
        self.apart = False  # Both snapshots have an Arrange window, even for quit.
        initial = self.whole()
        if self.read_mutes():
            raise RuntimeError("expected unmuted fixture")
        self.steps([{"call": "tracks.mute", "params": {"index": 0, "enabled": True}}], {})
        before = self.read_mutes()
        dirty = self.whole()
        if before != [0] or self.osa("get modified of front document") != "true":
            raise RuntimeError("mute did not dirty second project")
        bindings = dict(second=str(second))
        op = row["op"]
        self.timing.switch("call")
        denial, refused = self.call(op, fill(row["refuse"]["params"], bindings))
        if (not refused or denial.get("error") != "unsupported_state" or denial.get("write_attempted") is not False
                or self.whole() != dirty
                or self.osa("get modified of front document") != "true"
                or self.osa("get path of every document") != str(second) or self.read_document_count() != 1):
            raise RuntimeError("missing saving did not preserve dirty project")
        if self.behind:
            self.other()
        params = fill(row["params"], bindings)
        reply, refused = self.type_while(lambda: self.call(op, params)) if self.typing else self.call(op, params)
        wrong = []
        if refused or reply.get("state") != "A":
            wrong.append("saving command not verified")
        if (self.behind and not self.stayed()) or (self.typing and not self.arrived()):
            wrong.append("interrupted background work")
        self.timing.switch("independent")
        if (self.read_logic_running() if op == "project.quit" else self.read_document_count() != 0):
            raise RuntimeError("still running or open")
        open_second()
        after = self.read_reopened_mutes()
        wrong += unmet(row["expect"], before, after, reply)
        if self.whole() != (dirty if params["saving"] == "yes" else initial):
            wrong.append("reopened project differs")
        self.timing.switch("undo")
        self.recover()
        return wrong, [], before, after

    def read_bounced(self):
        return self.read_wav()

    def read_resume_files(self):
        return [(p.name, p.stat().st_mtime_ns, hashlib.sha256(p.read_bytes()).hexdigest())
                for p in sorted((self.out / "resume").glob("*.wav"))]

    def read_documents(self):
        return sorted(filter(None, self.osa("get name of every document").split(", ")))

    def remember_created_document(self, reply, refused):
        # This is custody for cleanup only. A pending creation still fails.
        phase = reply.get("phase")
        if phase == "created_project_window_observed" and not refused and reply.get("verified") is True:
            path = reply.get("document_path")
        elif (phase == "created_project_window_pending" and reply.get("operation") == "project.new"
              and reply.get("write_attempted") is True and reply.get("state") == "B"):
            path = reply.get("observed_document_path")
        else:
            return
        if (path and Path(path).is_absolute() and Path(path).suffix == ".logicx"
                and self.read_document_count() == 1 and self.osa("get path of every document") == path):
            self.created_document = path

    def close_own(self):
        """Validate the full inventory before closing any specific project."""
        paths = self.osa("get path of every document").split(", ")
        if paths == [""]:
            paths = []
        count = self.read_document_count()
        owned = set(vars(self).get("owned_documents", ()))
        # Standalone probes assign their disposable copy directly, outside session().
        copy = vars(self).get("copy")
        if isinstance(copy, Path) and copy.is_absolute() and copy.suffix == ".logicx":
            owned.add(str(copy))
        if count == 1 and self.created_document:
            owned.add(self.created_document)
        if count != len(paths) or len(set(paths)) != count or not set(paths) <= owned:
            raise RuntimeError(f"cannot establish document ownership: {paths}")
        for path in paths:
            self.osa("close (first document whose path is " + json.dumps(path, ensure_ascii=False) + ") saving no")
        if wait_for(self.read_document_count, lambda n: n == 0, 2) != 0:
            raise RuntimeError("owned documents did not close")
        self.created_document = None

    def read_document_count(self):
        count = self.osa("get count of documents")
        if not count.isdecimal():
            raise RuntimeError("unreadable Logic document count")
        return int(count)

    def read_wav(self):
        """Read the container and PCM encoding independently of the bounce reply."""
        out = []
        for path in sorted((self.out / "bounces").rglob("*")):
            if path.suffix.lower() not in (".wav", ".aif", ".aiff", ".caf"):
                continue
            info = subprocess.run(["afinfo", str(path)], capture_output=True, text=True).stdout
            seconds = float(re.search(r"estimated duration: ([\d.]+)", info).group(1)) if "estimated duration" in info else 0
            rate, channels = re.search(r"(\d+) ch, +(\d+) Hz", info).group(2, 1)
            row = [path.name, int(rate), int(channels), seconds > 0.5]
            if path.suffix != ".wav":
                with path.open("rb") as stream:
                    header = stream.read(12)
                if header[:4] == b"FORM" and header[8:] in (b"AIFF", b"AIFC") and re.search(r"Int24\b|\b24-bit\b.* signed integer", info):
                    row.append("24")
                elif header[:4] == b"caff" and re.search(r"Float32\b|\b32-bit\b.* float", info):
                    row.append("32f")
                else:
                    raise ValueError(f"unexpected bounce encoding: {info}")
            out.append(row)
        return out

    def arrange_control(self, role, key):
        matches = [e for e, _ in self.ax.walk(self.window(), 12) if self.get(e, "AXRole") == role
                   and label_matches((self.get(e, "AXDescription") or "").split("   ")[0], self.labels[key])]
        if len(matches) != 1:
            raise RuntimeError(f"cannot identify {key}")
        return matches[0]

    @timed
    def vertical_zoom(self, value):
        slider = self.arrange_control("AXSlider", "verticalZoomSlider")
        if self.get(slider, "AXValue") != value:
            self.ax.set(slider, "AXValue", value)

            def reached(current):
                return current is not None and abs(current - value) <= 0.001

            if not reached(wait_for(lambda: self.get(slider, "AXValue"), reached, 0.5)):
                raise RuntimeError("vertical zoom did not settle")

    def event_tabs(self):
        tabs = [e for e, _ in self.ax.walk(self.window(), 20)
                if self.get(e, "AXRole") == "AXRadioButton" and not self.get(e, "AXTitle")
                and self.L.matches(self.get(e, "AXDescription"), "eventListTab")]
        if len(tabs) != 1:
            return None, None
        siblings = self.ax.children(self.get(tabs[0], "AXParent"))
        active = [e for e in siblings if self.get(e, "AXRole") == "AXRadioButton" and self.get(e, "AXValue") == 1]
        return tabs[0], active[0] if len(active) == 1 else None

    def prepare_event_list(self):
        # The reader proves ownership from the Event List path. Leave the
        # recorded region as Logic named it and distinguish the fixture region.
        names = self.read_region_names()
        if len(names) != 2 or len(set(names)) != 2 or "Recipe original" not in names:
            raise RuntimeError("Event List needs two distinct region names")
        button = self.pane("listEditors")
        if button is None or self.get(button, "AXValue") != 0:
            raise RuntimeError("expected closed List Editors after fixture setup")
        self.owned_lists = True
        self.ax.perform(button, "AXPress")
        end = time.monotonic() + 5
        while time.monotonic() < end:
            event, active = self.event_tabs()
            if event is not None and active is not None:
                if event == active:
                    return
                if self.previous_list_tab is None:
                    self.previous_list_tab = active
                    self.ax.perform(event, "AXPress")
            time.sleep(0.1)
        raise RuntimeError("Event tab not selected")

    def restore_event_list(self):
        if not getattr(self, "owned_lists", False):
            return
        button = self.pane("listEditors")
        if self.get(button, "AXValue") == 1:
            if self.previous_list_tab is not None:
                self.ax.perform(self.previous_list_tab, "AXPress")
            self.ax.perform(button, "AXPress")
        end = time.monotonic() + 4
        while self.get(button, "AXValue") != 0:
            if time.monotonic() >= end:
                raise RuntimeError("List Editors did not close")
            time.sleep(0.1)
        self.owned_lists, self.previous_list_tab = False, None

    @timed
    def fit_notes(self):
        # Zoom to Fit changes the number of sliders exposed on each header.
        # Keep the same vertical scale on both sides of every comparison.
        selected = self.snapshot()
        try:
            self.steps([{"regions": "none"}], {})
            reply, refused = self.call("navigate.zoom_to_fit")
            if refused or reply.get("scope") != "all_regions":
                raise RuntimeError("cannot fit the whole timeline")
        finally:
            self.vertical_zoom(0.0)
            self.restore_selection(selected)
        if self.snapshot()["regions_selected"] != selected["regions_selected"]:
            raise RuntimeError("selection lost fitting the timeline")

    @timed
    def save_rail(self, *, force=False):
        # The clean, saved track order is the independent end witness when
        # Logic omits the Hide control. Only the disposable project may be saved.
        close = self.get(self.window(), "AXCloseButton")
        if close is None:
            raise RuntimeError("missing project edit indicator")
        # A newly imported sequence can precede the window's edited mark.
        # Require an actual save receipt for the write even on a clean-looking window.
        if not force and not getattr(self, "sequence_needs_save", False) and self.get(close, "AXEdited") == False:
            return
        reply, refused = self.call("project.save", {"path": str(self.copy)})
        if (refused or reply.get("verified") is not True or reply.get("document_path") != str(self.copy)
                or reply.get("unsaved_changes") is not False or reply.get("verify_source") != "file_mtime"
                or self.get(self.get(self.window(), "AXCloseButton"), "AXEdited") != False):
            raise RuntimeError("could not establish a clean saved track order")
        self.sequence_needs_save = False

    def check_grid_menu(self, inspector, button, current):
        def menus():
            app = self.app()
            candidates = self.ax.children(app) + self.ax.children(self.window())
            def descend(root, depth):
                if depth:
                    for child in self.ax.children(root):
                        if self.get(child, "AXRole") == "AXMenu":
                            candidates.append(child)
                        else:
                            descend(child, depth - 1)
            descend(inspector, 14)
            focus = self.get(app, "AXFocusedUIElement")
            for _ in range(5):
                if focus is None:
                    break
                candidates.append(focus)
                focus = self.get(focus, "AXParent")
            found = []
            for e in candidates:
                if self.get(e, "AXRole") == "AXMenu" and e not in found:
                    found.append(e)
            return found

        if self.overlays() or menus() or self.get(button, "AXEnabled") != 1:
            raise RuntimeError("grid popup unavailable or menu already open")
        self.ax.perform(button, "AXPress")
        menu, = wait_for(menus, bool, 3)
        try:
            entries, marked, strings = [], [], self.ui_strings()
            for item in self.ax.children(menu):
                title, identifier, enabled = (self.get(item, k) for k in ("AXTitle", "AXIdentifier", "AXEnabled"))
                if self.get(item, "AXRole") != "AXMenuItem":
                    raise RuntimeError("unknown grid menu child")
                if title == "" and not identifier and enabled == 0:
                    continue  # Logic 13.0.1 separator
                if title and identifier and title != identifier and strings.get(identifier) == title:
                    continue  # a command beside the grids, "Make Groove Template": Logic names it by its English key
                if not title or not identifier or title.replace("\xa0", " ") != identifier.replace("\xa0", " "):
                    raise RuntimeError(f"unverified grid item {title!r}, {identifier!r}")
                if self.get(item, "AXMenuItemMarkChar"):
                    marked.append(title)
                entries.append((title, enabled == 1))
            self.note(grid_items=entries, current=current)
            if marked != [current]:
                raise RuntimeError(f"wrong current grid {marked}")
            for suffix in GRID_LABELS:
                label = self.labels["quantizeGrid" + suffix]
                matches = [enabled for title, enabled in entries if label_matches(title, label)]
                if matches != [True]:
                    raise RuntimeError(f"expected one enabled {suffix}: {matches}")
            return dict(grid_items=entries)
        finally:
            if menus() != [menu]:
                raise RuntimeError("grid menu changed before dismissal")
            self.ax.perform(menu, "AXCancel")
            if wait_for(lambda: menus() or self.overlays(), lambda opened: not opened, 3):
                raise RuntimeError("grid menu remained open")

    def fit_rail(self):
        # In the saved layout the Mixer leaves room for only part of the rail.
        if self.read_mixer_visible():
            self.page_hid_mixer = True
            self.ax.perform(self.pane("mixer"), "AXPress")
            if self.settle("mixer_visible", lambda x: not x):
                raise RuntimeError("cannot make room for the whole track list")
        self.vertical_zoom(0.0)

    def restore_rail(self):
        if self.page_hid_mixer:
            if not self.read_mixer_visible():
                self.ax.perform(self.pane("mixer"), "AXPress")
                if not self.settle("mixer_visible", bool):
                    raise RuntimeError("Mixer did not return after reading the track list")
            self.page_hid_mixer = False

    def notes(self, index):
        """An independent export may need space even when the row itself does not."""
        borrowed = not self.page_hid_mixer
        try:
            self.fit_rail()
            return self.export_notes(index)
        finally:
            if borrowed:
                self.restore_rail()

    def export_notes(self, index):
        self.exports = getattr(self, "exports", 0) + 1
        self.fit_notes()
        self.save_rail()
        inventory, refused = self.call("project.get_regions")
        if not refused and inventory.get("complete") is True and all(
                r["trackIndex"] >= 0 and r["trackIndex"] != index for r in inventory["regions"]):
            return []
        path = self.out / f"notes-{self.exports}.mid"
        _, refused = self.call("midi.export_track_midi", {**self.midi_refs(index), "path": str(path)})
        if refused or not path.exists():
            raise RuntimeError("independent MIDI export unavailable")
        return smf(path)

    def read_exported(self):
        return smf(self.names["midi_out"]) if Path(self.names["midi_out"]).exists() else []

    # rows
    @timed
    def settle(self, what, good, limit=5):
        """The reading, taken again until it is as wanted or the time is up."""
        end = time.monotonic() + limit
        while True:
            try:
                value = self.read(what)
                if good(value) or time.monotonic() > end:
                    return value
            except ValueError:  # a new return redraws the Mixer: for a moment no strip has the name
                if time.monotonic() > end:
                    raise
            time.sleep(0.1)

    def whole(self):
        # Compact headers hide controls. Inspect every slider at the original scale.
        if getattr(self, "original_zoom", None) is None:
            return self.snapshot()
        try:
            self.vertical_zoom(self.original_zoom)
            return self.snapshot()
        finally:
            self.vertical_zoom(0.0)

    @timed
    def snapshot(self):
        if self.apart:
            return {}  # document lifecycle rows can have no Arrange window
        window = self.window()
        headers, regions = self.headers(window), self.regions(window)
        if not headers:
            raise RuntimeError("no track headers")
        tracks = []
        for header in headers:
            fields = {}
            for k in self.ax.children(header):
                role, desc = self.get(k, "AXRole"), self.get(k, "AXDescription")
                if role == "AXTextField":
                    fields.setdefault("name", desc)
                elif role == "AXSlider":
                    fields.setdefault("sliders", []).append(self.get(k, "AXValue"))
                elif role == "AXCheckBox":
                    for key, label in (("mute", "MuteButton"), ("solo", "SoloButton"),
                                       ("armed", "RecordEnableCheckbox"), ("armed", "RecordButton"),
                                       ("armed", "RecordEnableRecording"),
                                       ("monitoring", "InputMonitoringButton")):
                        if label_matches(desc or "", self.labels["track" + label]):
                            fields[key] = self.get(k, "AXValue")
            if not fields.get("name"):
                raise RuntimeError("unreadable track header")
            tracks.append(fields)

        def selected(items):
            values = [self.get(k, "AXSelected") for k in items]
            if None in values:
                raise RuntimeError("unreadable selection")
            return [i for i, value in enumerate(values) if value]

        return {"tracks": tracks, "tracks_selected": selected(headers), "regions_selected": selected(regions),
                "regions": [[self.get(k, "AXDescription"), self.get(k, "AXHelp")] for k in regions],
                "mixer": self.read_mixer_visible(window)}

    @timed
    def steps(self, items, states):
        for step in items:
            if "use" in step:
                self.steps(states[step["use"]], states)
            elif "menu" in step:
                self.by_menu(step["menu"])
            elif "close" in step:
                self.close_own()
            elif "send_bus" in step:
                self.prepare_bus_input(send=True, number=step["send_bus"])
            elif step.get("input_bus") == 5:
                self.prepare_bus_input()
            elif "mute" in step:
                # AXPress on the header checkbox is a no-op. Use Logic's M command
                # only on the exclusively selected track, then verify the header itself.
                import Quartz
                index, enabled = step["mute"], step["enabled"]
                self.steps([{"call": "tracks.select", "params": {"index": index}}], states)
                pid = self.L.logic_pid()
                if (not pid or self.front() != "com.apple.logic10" or self.overlays()
                        or self.get(self.mute_box(index), "AXValue") != int(not enabled)
                        or self.read_tracks_selected() != [index]):
                    raise RuntimeError("unsafe mute preparation")
                if enabled and self.read_cached_mute() is not False:
                    raise RuntimeError("mute cache was not clear before preparation")
                for down in (True, False):
                    Quartz.CGEventPostToPid(pid, Quartz.CGEventCreateKeyboardEvent(None, 46, down))
                if (index in self.settle("mutes", lambda v: (index in v) == enabled)) != enabled:
                    raise RuntimeError("mute did not change")
                if not enabled and self.settle("cached_mute", lambda x: x is False) is not False:
                    raise RuntimeError("mute cache did not return to its initial value")
            elif "regions" in step:
                if step["regions"] == "new":
                    self.fit_notes()
                regions = self.regions()
                if step["regions"] == "new":
                    rows = self.region_details(regions)
                    new = added(self.sequence_before, rows)
                    if len(new) != 1 or rows.count(new[0]) != 1:
                        raise RuntimeError("recorded region not uniquely identifiable")
                    new_index = rows.index(new[0])
                for i, region in enumerate(regions):
                    want = {"all": True, "none": False, "first": i == 0,
                            "new": step["regions"] == "new" and i == new_index,
                            "audio": "_bip" in (self.get(region, "AXDescription") or "")}[step["regions"]]
                    if bool(self.get(region, "AXSelected")) != want:
                        self.ax.set(region, "AXSelected", True)   # a write toggles, whatever its value
            else:
                params = fill(step.get("params", {}), self.names)
                if step["call"] == "tracks.record_sequence":
                    self.sequence_before = self.read_regions()
                reply, refused = self.recipe_call(step["call"], params)
                if refused and step["call"] == "transport.goto_position":
                    # Setup needs a stopped beat. A documented unchanged prefix
                    # proves no move, so require the same independent reading too.
                    target = params["position"].split(".")
                    beat = ".".join(target[:2])
                    if (target[2:] == ["1", "1"] and reply.get("state") == "B"
                            and reply.get("verification_withheld") == "observed_effect_unavailable"
                            and reply.get("dialog_cleanup") == "closed"
                            and reply.get("observed_before") == reply.get("observed") == beat
                            and not self.read_playing() and self.read_bar_beat() == target[:2]):
                        continue
                if refused:
                    raise RuntimeError(f"preparing with {step['call']} was refused: "
                                       f"{(reply.get('hint') or reply.get('text') or reply.get('error') or '')[:160]}")

    @timed
    def edit_undo(self, what, first, limit=4, *, changed_now=False):
        """Undo until the reading is the first one again. A row may leave more than one step."""
        for step in range(limit):
            # The command's independent postcondition is already a sample.
            # After each Undo, always wait for a fresh restoration reading.
            if (step or not changed_now) and self.settle(what, lambda x: x == first, 1.5) == first:
                return True
            self.call("edit.undo")
        return self.settle(what, lambda x: x == first) == first

    def prepare_cleanup(self, original, names):
        # Applying the rename is itself the inverse of the two setup writes.
        if (len(original) != 4 or len(set(original)) != 4 or not all(original)
                or "RecipePair" in original or names != ["RecipePair", "RecipePair"] + original[2:]):
            raise ValueError("unexpected cleanup fixture")
        plan, refused = self.call("project.cleanup_plan")
        step, = [step for step in plan["steps"] if step["id"] == "rename_duplicate_recipepair_0_1"]
        if (refused or step["target_identifier"] != "tracks:0,1" or step["tool"] != "logic_tracks"
                or step["command"] != "rename" or step["supported_by_current_tools"] is not True
                or step["mutates_project"] is not True):
            raise ValueError("unbound cleanup rename")
        self.names.update(cleanup_step=step["id"], cleanup_names=original[:2], cleanup_original=original)

    def prepare_plan(self, op):
        original = self.whole()
        organize = op == "project.organize_plan"
        capture, refused = self.call("project.inspect_session",
                                     {"allow_ui_navigation": True} if organize else {"domains": ["strips"]})
        if (organize and not refused and "target_snapshot_stale" in capture["tracks"].get("reasons", [])
                and original == self.whole()):
            # A background poll can win the race. Only the second inspection
            # can prove whether we have a complete, current target.
            self.call("system.refresh_cache")
            capture, refused = self.call("project.inspect_session", {"allow_ui_navigation": True})
        if (organize and not refused and original == self.whole()
                and capture["tracks"].get("rows") and capture["tracks"]["rows"][0].get("type") == "unknown"
                and not any(r.get("observed_type_label") for r in capture["strips"]["rows"])):
            self.adjustments.enter_context(self.visible_type_label())
            capture, refused = self.call("project.inspect_session", {"allow_ui_navigation": True})
        if refused or capture["snapshot_retention"]["retained"] is not True or original != self.whole():
            raise RuntimeError("no preserved and retained session inspection")
        snapshot = capture["snapshot_id"]
        if not snapshot:
            raise RuntimeError("missing snapshot")
        self.names["snapshot"] = snapshot
        if organize:
            rows = capture["tracks"]["rows"]
            names = self.read_tracks()
            if (capture["tracks"]["coverage"] != "complete" or not rows or "Recipe Voice" in names
                    or "target_snapshot_stale" in capture["tracks"].get("reasons", [])
                    or [(r["track_index"], r["name"]) for r in rows] != list(enumerate(names))
                    or not rows[0]["track_ref"] or sum(r.get("track_ref") == rows[0]["track_ref"] for r in rows) != 1):
                raise RuntimeError(f"unproved organize target: {capture['tracks'].get('reasons')}, headers={names}")
            self.names.update(organize_ref=rows[0]["track_ref"],
                              organize_expect=dict(snapshot=snapshot, ref=rows[0]["track_ref"]))
            return
        visible = self.read_mixer_visible()
        project = capture["project"]["project_ref"]
        if not project or original["mixer"] is not visible:
            raise RuntimeError("unbound or changing Mixer")
        policy = dict(schema="logic_pro_mcp_repair_policy.v1", project_ref=project, targets=[], roles=[], outputs=[],
                      presentation=dict(mixer_visible=not visible))
        request = dict(snapshot_id=snapshot, policy=policy)
        self.names.update(repair_policy=policy, repair_request=request)
        if op == "project.apply_session_repair":
            plan, refused = self.call("project.plan_session_repair", request)
            if refused or not mixer_plan(plan, request, visible) or original != self.whole():
                raise RuntimeError("not a single executable Mixer visibility change")
            self.names.update(plan_id=plan["plan_id"], plan_digest=plan["digest"])

    def learn_sort(self, original):
        # Give every name the same script and width. A single digit-prefixed
        # name among localized names did not reliably move to the front.
        before = [f"{i:03} Recipe sort" for i in reversed(range(4))]
        if (len(original) != 4 or not all(original) or len(set(original)) != 4
                or set(before).intersection(original) or self.read_tracks() != original):
            raise RuntimeError("ambiguous sort fixture")
        for index, name in enumerate(before):
            expected = before[:index + 1] + original[index + 1:]
            reply, refused = self.call("tracks.rename", {"index": index, "name": name})
            if refused or not reply.get("verified") or self.settle("tracks", lambda v: v == expected) != expected:
                raise RuntimeError(f"sort fixture rename failed at {index}")
        order = list(reversed(before))
        self.save_rail(force=True)
        rows = self.resource("logic://tracks")["data"]
        refs = {t["name"]: t["track_ref"] for t in rows}
        if ([t["name"] for t in rows] != before or not all(refs.values())
                or len(set(refs.values())) != len(before) or self.read_tracks() != before):
            raise RuntimeError("sort references do not match the renamed rail")
        self.names.update(sorted_names=order, sorted_refs=[refs[name] for name in order])

    def learn(self):
        lists = self.pane("listEditors")   # beside them the server cannot tie a strip to its track
        if lists is not None and self.get(lists, "AXValue"):
            self.ax.perform(lists, "AXPress")
            wait_for(lambda: self.get(lists, "AXValue"), lambda v: v == 0, 1)
        tracks, regions = self.read_tracks(), self.call("project.get_regions")[0]["regions"]
        self.names.update({f"track{i}": n for i, n in enumerate(tracks)})
        key = [f"recipes-{int(time.time())}-0"]

        def saga_key():   # a new key for each saga, and the last one again for its status
            key.append(f"recipes-{int(time.time())}-{len(key)}")
            return key[-1]
        self.names.update(regions=[r["name"] for r in regions], project_ref=lambda: self.call("project.inspect_session", {"scope": "whole_project", "domains": ["tracks"]})[0]["project"]["project_ref"], track_ref2=lambda: self.track_field(2, "track_ref"),
                          strip0=lambda: self.reference(0), output0=lambda: self.reference(0, require_header=False),
                          send0=self.send_ordinal, send0_level=self.read_send0_level, trace=lambda: self.trace[0],
                          insert0=lambda: self.insert_ref(0), receipt=lambda: self.last["mixer.ensure_aux_bus_verified"]["receipt"],
                          insert1=lambda: self.insert_ref(1),
                          dialog=lambda: self.call("system.dialog_state")[0]["dialog_ref"], saga_key=saga_key, saga_last=lambda: key[-1],
                          saga_steps=lambda: [{"operation_id": "tracks.mute", "target_ref": self.track_field(1, "track_ref"), "params": {"enabled": True},
                                               "expected_inverse": {"operation_id": "tracks.mute", "value_parameter": "enabled"}}])
        free = 101   # behind the fixture's markers and its region
        self.names.update(free_bar=free, free_position=f"{free}.1.1.1")
        self.names.update(region_track=regions[0]["trackIndex"], region_name=regions[0]["name"], region_count=len(regions))

    def restore_sort_selection(self, start, end, states):
        # Undoing the setup renames can leave the last renamed header selected.
        # Only restore on the original rail, after checking the sort itself.
        if any(end[k] != start[k] for k in ("tracks", "regions", "mixer")):
            raise RuntimeError("sort cleanup changed the project or Mixer")
        if end["tracks_selected"] != start["tracks_selected"]:
            if len(start["tracks_selected"]) != 1:
                raise RuntimeError("cannot restore original sort selection")
            self.steps([{"call": "tracks.select", "params": {"index": start["tracks_selected"][0]}}], states)
        self.restore_selection(start)
        if self.whole() != start:
            raise RuntimeError("sort selection not restored")

    def restore_selection(self, view):
        regions = self.regions()
        if self.region_details(regions) != view["regions"]:
            raise RuntimeError("regions changed before restoring selection")
        for i, region in enumerate(regions):
            if self.get(region, "AXSelected") != (i in view["regions_selected"]):
                self.ax.set(region, "AXSelected", True)   # Logic toggles the bit

    @timed
    def open_copy(self):
        """A Logic that starts with a project can keep a window without a document as its main one: keys and Undo do
        not reach the project. So Logic starts alone, and only then opens it. First comes the start picture, which goes
        by itself; whatever follows is closed, until nothing is shown for two seconds."""
        if not self.read_logic_running():
            subprocess.run(["open", "-b", "com.apple.logic10"], check=True, timeout=30)
            def shown():
                return list(self.get(self.app(), "AXWindows") or []) if self.read_logic_running() else []
            wait_for(shown, bool, 30)
            end, quiet, seen = time.monotonic() + 45, None, []
            while quiet is None or time.monotonic() - quiet < 2:
                if time.monotonic() > end:
                    raise RuntimeError("a window of the started Logic did not close")
                found = shown()
                quiet = None if found else quiet or time.monotonic()
                if found and (now := self.shown_windows()) not in seen:
                    seen.append(now)
                for window in found:
                    button = None if self.get(window, "AXDocument") else self.get(window, "AXCloseButton")
                    if button is not None:
                        self.ax.perform(button, "AXPress")
                time.sleep(0.2)
            self.note(started_logic=True, windows=seen)
        subprocess.run(["open", "-b", "com.apple.logic10", str(self.copy)], check=True, timeout=30)

    def close_load_notice(self):
        """Logic explains that plug-ins load as needed when one is touched. Press OK, by Logic's own words. Its "do not
        show again" stays as it is: that would change the user's Logic for good."""
        for window in self.get(self.app(), "AXWindows") or []:
            if self.get(window, "AXTitle") or self.get(window, "AXSubrole") not in ("AXDialog", "AXSystemDialog"):
                continue
            items = [(e, self.get(e, "AXRole")) for e, _ in self.ax.walk(window, 6)]
            strings = self.strings = vars(self).get("strings") or self.ui_strings()
            text, = [value for key, value in strings.items() if key.startswith("Plug-ins load as needed\n")]
            if text.split("\n")[0] not in [self.get(e, "AXValue") for e, role in items if role == "AXStaticText"]:
                continue
            ok, = [e for e, role in items if role == "AXButton" and self.get(e, "AXTitle") == strings["OK"]]
            self.ax.perform(ok, "AXPress")
            if wait_for(lambda: window in (self.get(self.app(), "AXWindows") or []), lambda open_: not open_, 3):
                raise RuntimeError("the plug-in loading notice did not close")
            self.note(closed_load_notice=True)

    def recover(self):
        """Never measure the next command on a copy that failed its restoration."""
        previous_window = self.held
        if self.read_logic_running():
            self.close_own()
        self.copy.rename(self.out / f"failed-{time.monotonic_ns()}.logicx")
        shutil.copytree(self.fixture, self.copy)
        self.page_hid_mixer = self.sequence_needs_save = False
        self.held, self.owned_mixer = None, False
        self.last.clear()
        vars(self).pop("trace", None)
        self.send_slots = []
        self.prepared = None
        self.open_copy()
        self.bring("com.apple.logic10")
        self.ready()
        self.note(reopened=True, same_window=None if previous_window is None else self.window() == previous_window,
                  window=self.window_evidence())
        # References issued before the server has seen the new project would be stale a moment later.
        self.call("system.refresh_cache")
        self.call("navigate.capture_markers")
        self.learn()

    @timed
    def row(self, r, states):
        if self.behind:
            self.bring("com.apple.logic10")
        self.apart = r.get("apart", False)   # a row about documents: there may be no project window to compare
        if r["read"] == "reopened_mutes":
            try:
                return self.saving_row(r)
            finally:
                # A broken reply can still mean that Logic exited. Restart before AX cleanup.
                if r["op"] == "project.quit" and not self.read_logic_running():
                    self.recover()
        if r["op"] == "project.open":
            self.pinned_document = str(self.copy.resolve())
        if r.get("page"):
            self.original_zoom = self.get(self.arrange_control("AXSlider", "verticalZoomSlider"), "AXValue")
            if self.original_zoom is None:
                raise RuntimeError("unreadable initial vertical zoom")
            # whole() samples at this scale and compacts the rail on exit.
        start_view, what = self.whole(), r["read"]
        self.reveal_autopunch = what == "autopunch"
        if r["op"] == "mixer.set_output_verified":
            self.adjustments.callback(self.names.update, output0=self.names["output0"])
        # Any packet row can be first after a restart. The virtual source is lazy.
        if what in ("midi_in", "timed_notes"):
            connected = "connected LogicProMCP-MIDI-Internal"
            log = self.out / "listen.log"
            if connected not in log.read_text().splitlines():
                self.steps(states["midi_port"], states)
                deadline = time.monotonic() + 5
                while connected not in log.read_text().splitlines():
                    if time.monotonic() >= deadline:
                        raise RuntimeError("MIDI listener did not connect to the server source")
                    time.sleep(0.05)
        shared = vars(self).get("prepared")
        self.prepared = None
        if r["op"] == "project.new":
            if self.dialog_window() is not None:
                raise RuntimeError("unexpected dialog before project.new")
            self.steps([{"use":"go_to_dialog"}], states)
            dialog = self.owned_go_to()
            denied, failed = self.call(r["op"], {})
            if self.dialog_window() != dialog:
                raise RuntimeError("new changed the blocking dialog")
            self.by_menu(["cancel"])
            if (not failed or denied.get("write_attempted") is not False or denied.get("error") != "unsupported_state"
                    or not modal_refusal(r, denied) or self.read_document_count() != 1):
                raise RuntimeError("new did not preserve the fixture under a dialog")
        if shared is None:
            clean = self.read(r["clean"]) if "clean" in r else None
            self.steps([{"use": r["state"]}] if "state" in r else [], states)
        else:
            original, clean, prepared_view, witness = shared
            if start_view != prepared_view:
                raise RuntimeError("prepared project changed between rows")
            start_view = original
            if r["state"] == "send" and self.read(r["clean"]) != witness:
                raise RuntimeError("prepared send changed between rows")
        if r["op"] in ("midi.export_track_midi", "midi.read_track_notes", "midi.read_selected_region_events", "tracks.sort_verified"):
            # No fitting of the view: a user has the Mixer open and rows out of sight, and these commands must work then.
            if r["op"] == "midi.read_selected_region_events":
                self.prepare_event_list()
            if r["op"] == "tracks.sort_verified":
                self.learn_sort(clean)
            else:
                self.save_rail()
        if r["op"] == "midi.transform_region":
            self.prepare_event_list()
            self.save_rail()
            self.names["note_plan"] = None
        if r["op"] == "midi.read_region_events":
            self.prepare_event_list()
            self.save_rail()
            observation, refused = self.call("midi.read_selected_region_events")
            if refused or observation.get("region_ref_scope") != "session_project":
                raise RuntimeError("missing retained region binding")
            self.names["region_ref"] = observation["region_ref"]
        if "$marker_new" in json.dumps(r):
            self.names["marker_new"] = self.last["navigate.create_marker"]["observed_marker_id"]
        if r["op"] == "project.export_resume":
            seed = self.last["project.export_run"]
            if seed.get("artifacts_verified") != 1 or len(self.read_resume_files()) != 1:
                raise RuntimeError("no verified export to resume")
        if r["op"] == "project.cleanup_apply":
            self.prepare_cleanup([t["name"] for t in start_view["tracks"]], self.read_tracks())
        if r["op"] in ("project.organize_plan", "project.plan_session_repair", "project.apply_session_repair"):
            self.prepare_plan(r["op"])
        if what in ("eq_gain", "eq_controls", "host_rows"):
            from probe_1906 import Background
            self.names.update(eq_ref=self.names["insert0"](), eq_key="recipe-"+os.urandom(12).hex())
            self.reading_manifest = what == "host_rows"
            self.full_eq = what == "eq_gain"
            if self.reading_manifest:
                app = self.AppKit.NSRunningApplication.runningApplicationWithProcessIdentifier_(self.L.logic_pid())
                self.names["logic_build"] = "sha256:" + sha256(Path(app.bundleURL().path()) / "Contents/Info.plist")
            editor_op = "plugins.get_channel_eq_state_verified"
            self.adjustments.enter_context(Background.parameter_editor(self, editor_op))
            if r["op"] == "plugins.undo_parameters_verified":
                original = self.whole()
                flat_eq = self.read_eq_gain()
                if float(level_db(flat_eq["Peak 1 Gain"][1])) != 0:
                    raise RuntimeError("expected flat EQ before undo preparation")
                applied, denied = self.call("plugins.apply_parameters_verified",dict(
                    target_ref=self.names["eq_ref"], idempotency_key=self.names["eq_key"],confirmed=True,
                    changes=[dict(param="Peak1Gai",value=-3)]))
                now = self.whole()
                if denied or applied.get("state") != "A" or now != effect_view(original, now, r.get("effect"), applied):
                    raise RuntimeError("EQ preparation not verified")
                if now != original:      # the write leaves its track selected, and says so
                    self.steps([{"call": "tracks.select", "params": {"index": original["tracks_selected"][0]}}], states)
                    self.restore_selection(original)
        if what == "saved_colors":
            # Logic's first save of a project renumbers headers and clears strip flags, whatever was changed (13.0.1,
            # 2026-12-29). Let it save once without a colour, so that the comparison shows only what the colour does.
            for op, params in (("tracks.mute", {"index": 0, "enabled": True}), ("tracks.mute", {"index": 0, "enabled": False}),
                               ("project.save", {"path": str(self.copy)})):
                reply, denied = self.call(op, params)
                if denied or reply.get("state") != "A":
                    raise RuntimeError(f"no saved baseline: {op} {reply.get('error') or reply.get('reason')}")
            baseline = self.read_saved_colors()
            initial = baseline["rows"]
            if ([t["name"] for t in initial] != self.read_tracks() or initial[2]["color"] != 9
                    or self.read_tracks_selected() != [2]):
                raise RuntimeError("unexpected saved color target")
            # Within a few seconds after the project was opened again the report can say "unstable" and give no references yet.
            for wait in (0, 1.5, 3):
                time.sleep(wait)
                report, denied = self.call("project.inspect_session", {"scope":"whole_project","domains":["tracks","color"]})
                target, = [t for t in report["tracks"]["rows"] if t["track_index"] == 2 and t["name"] == initial[2]["name"]]
                if denied or target.get("track_ref"):
                    break
            if denied or not target.get("track_ref"):
                raise RuntimeError("no bound color target")
            expected = [dict(t) for t in initial]
            expected[2]["color"] = 81
            self.names.update(initial_rows=baseline, expected_rows=dict(baseline,rows=expected), color_ref=target["track_ref"])
        if what == "tempo_mode":
            old = self.read_tempo_mode()
            new = "adapt" if old == "keep" else "keep"
            self.names.update(old_mode=old, new_mode=new, initial_rows=old, expected_rows=new)
        if what == "tempo_events":
            self.prepare_tempo_event()
        if what in ("saved_colors", "tempo_events", "tempo_mode"):
            self.names["saved_inverse"] = fill(r["undo"][0]["params"], self.names)
        if what in ("return_volume", "return_pan", "stereo_volume"):
            if what.startswith("return_"):
                allocation = self.read_aux_setup()
                if not aux_added(clean, allocation) or (shared is not None and allocation != witness):
                    raise RuntimeError("unproved return allocation")
            self.names["trackmix"] = self.mix_name(what == "stereo_volume")
            self.names["mix_target"] = lambda: self.reference("mix", require_header=False)
        template = r.get("params", {})
        if template.get("project_ref") == "$project_ref" and template.get("target_ref") == "$track_ref2":
            template = {**template, **self.midi_refs(2)}
        if what == "send0_mode":
            # Bind the strip first, then use the same checked menu for the baseline and expected_current.
            template = dict(template, target_ref=fill(template["target_ref"], self.names))
            mode = self.read_send0_mode()
            other = "pre_fader" if mode["mode"] != "pre_fader" else "post_pan"
            self.names.update(mode_before=mode["mode"], mode_after=other, checked_after=dict(mode, mode=other))
        params = fill(template, self.names)
        self.timing.switch("independent")
        from_snapshot = (not r.get("page") and not self.apart and what in
                         ("regions", "region_names", "tracks", "tracks_selected", "regions_selected"))
        if from_snapshot:
            view = self.whole()
            before = snapshot_value(view, what)
        else:
            before = mode if what == "send0_mode" else self.read(what)
            view = self.whole()
        if r["op"] == "midi.transform_region":
            from probe_302 import event_table
            # At bar 1 record_sequence needs no placement controller: a region that holds one is not only notes, and the edit refuses it.
            table = event_table(self, 2)
            row, = [item for item in self.get(table, "AXRows")
                    if self.get(self.ax.children(self.ax.children(item)[5])[0], "AXValue") == 60]
            self.ax.set(table, "AXSelectedRows", [row])
            if list(self.get(table, "AXSelectedRows") or []) != [row]:
                raise RuntimeError("cannot select the fixture note")
            observation, refused = self.call("midi.read_selected_region_events")
            if refused or observation.get("canonical_notes_complete") is not True:
                raise RuntimeError("incomplete transform baseline")
            plan, refused = self.call("midi.transform_region", {
                "action": "preview", "region_ref": observation["region_ref"], "velocity": 90})
            if refused or plan.get("write_attempted") is not False or plan.get("before", {}).get("pitch") != 60:
                raise RuntimeError("incorrect transform preview")
            params["plan_ref"] = self.names["note_plan"] = plan["plan_ref"]
        if r["op"] == "project.cleanup_apply" and before != ["RecipePair", "RecipePair"] + self.names["cleanup_original"][2:]:
            raise RuntimeError("cleanup targets moved")
        if r["op"] == "plugins.undo_parameters_verified" and not eq_change(flat_eq,before,[0,-3]):
            raise RuntimeError("EQ preparation changed another control")
        if "eq_gain" in r["expect"] and float(level_db(before["Peak 1 Gain"][1])) != r["expect"]["eq_gain"][0]:
            raise RuntimeError("EQ gain moved before write")
        if what in ("saved_colors", "tempo_events", "tempo_mode") and before != self.names["initial_rows"]:
            raise RuntimeError("fixture changed before write")
        if what == "stereo_volume":
            self.names["mix_before"], self.names["master_before"] = before
        if what in ("return_volume", "return_pan"):
            self.names["mix_before"] = before
        if r.get("case") == "2set" and before != [False, self.L.KOREAN_2SET]:
            raise RuntimeError("expected disabled header switch and Korean input")
        if what == "send0_level":
            if params["expected_current"] != before:
                raise RuntimeError("send level moved before write")
            self.names["initial_send_level"] = before
        if what == "instrument_patch" and (before != "Deluxe Classic" or self.read_bass_patch() != params["path"]):
            raise RuntimeError("unexpected patch fixture")
        if shared is not None and r["state"] in ("sequence", "event_sequence") and before != witness:
            raise RuntimeError("independent MIDI export differs from prepared notes")
        if r["op"] == "plugins.set_param_verified":
            # Logic's edit undo removes the insert itself on this path.
            self.names["threshold_before"] = before
        self.timing.switch("call")
        if self.behind:
            self.other()
        if r["op"] == "edit.quantize" and r.get("case") == "grid-labels":
            from probe_menu_interruptions import LiveMenu
            def inspect():
                return LiveMenu.grid(self, inspect_menu=self.check_grid_menu)
            reply = self.type_while(inspect) if self.typing else inspect()
            refused = False
        elif r["op"] == "system.saga_cancel":
            if before != []:
                raise RuntimeError("saga requires an unmuted fixture")
            before, (reply, refused) = (self.type_while(lambda: self.cancel_running_saga(params))
                                       if self.typing else self.cancel_running_saga(params))
        else:
            reply, refused = self.type_while(lambda: self.recipe_call(r["op"], params)) if self.typing else self.recipe_call(r["op"], params)
        if (r["op"] == "project.save_as" and not refused and "Saved.logicx" not in before
                and (self.out / "Saved.logicx").is_dir()
                and self.osa("get path of every document") == self.names["saved"]):
            self.owned_documents.add(self.names["saved"])
        if r["op"] == "project.new" and before == 0:
            self.remember_created_document(reply, refused)
        stayed = not self.behind or self.stayed()
        arrived = not self.typing or self.arrived()
        self.timing.switch("independent")
        expect = fill(r["expect"], self.names)
        # The independent Compressor read opens the editor a second time.
        command_view = self.whole() if what in ("threshold", "side_chain") else None
        if what in ("eq_gain", "eq_controls") and (self.behind or self.typing):
            # From behind, a window that was opened in front shows no state on its switches (LB-226).
            self.bring("com.apple.logic10")
        # A later background poll cannot stand in for this synchronous refresh.
        after = self.read(what) if what == "refresh" else self.settle(what, lambda x: not unmet(expect, before, x, reply))
        wrong = unmet(expect, before, after, reply) + (["refused"] if refused else [])
        if r["op"] in STOPPED and r["op"] not in vars(self).get("stopped_passes", set()):
            wrong.append("missing stopped-app negative")
        if r["op"] == "project.cleanup_plan" and not cleanup_pair(reply["steps"],False):
            wrong.append("spurious duplicate rename")
        if r["op"] == "project.organize_plan" and "organize" in wrong:
            wrong.append(f"unmatched={reply.get('unmatched_overrides')}, steps={reply.get('steps')}, "
                         f"exclusions={[(t.get('track_index'), t.get('excluded')) for t in reply.get('tracks', [])]}")
        if r["op"] == "edit.read_chords":
            if [x.get("description") for x in reply.get("chords", [])] != self.chord_members:
                wrong.append("chord descriptions")
        if not stayed:
            wrong.append("took the front")
        if not arrived:
            wrong.append(f"typed characters lost ({self.sent} sent)")
        if reply.get("state") in ("B", "C") and reply["state"] != r.get("answers"):
            wrong.append(f"state {reply['state']}")
        observed = self.whole()
        if command_view is not None and command_view != observed:
            wrong.append("independent threshold read changed state")
        expected_view = effect_view(view, command_view or observed, r.get("effect"), reply)
        self.timing.switch("undo")
        if self.behind:
            self.bring("com.apple.logic10")
        if refused and reply.get("write_attempted") is False:
            back = after == before and observed == view
        elif r["op"] == "plugins.undo_parameters_verified":
            back = after == flat_eq and self.read_eq_gain() == flat_eq
        elif what == "eq_gain" and r["undo"]:
            moved, again, now = eq_change(before,after,expect["eq_gain"]), self.read_eq_gain(), self.whole()
            if not moved or again != after or now != expected_view:
                differs = [k for k in set(expected_view) | set(now) if expected_view.get(k) != now.get(k)]
                return wrong, [f"unproved EQ inverse: changed={moved} read_again={again == after} view={differs}"], before, after
            step, = r["undo"]
            inverse, denied = self.call(step["call"], fill(step["params"],self.names))
            back = not denied and inverse.get("state") == "A" and self.settle(what, lambda x:x==before) == before
        elif what in ("saved_colors", "tempo_events", "tempo_mode"):
            if (after != self.names["expected_rows"] or self.read(what) != after or view != observed
                    or self.whole() != observed):
                return wrong, ["unproved target before inverse"], before, after
            inverse, denied = self.call(r["op"], self.names["saved_inverse"])
            back = not denied and inverse.get("state") == "A" and self.read(what) == before
        elif what == "autopunch" and (after == before or self.read(what) != after):
            return wrong, ["cannot safely invert Autopunch"], before, after
        elif r["op"] == "project.apply_session_repair" and (before == after or self.read(what) != after):
            return wrong, ["cannot safely invert Mixer visibility"], before, after
        elif what == "windows" and (not keyboard_opened(before,after) or self.read_windows() != after):
            return wrong, ["unproved keyboard inverse"], before, after
        elif what == "pasted_regions":
            if not pasted(before,after) or self.read_pasted_regions() != after or self.whole() != observed:
                return wrong, ["unproved pasted region"], before, after
            back = self.edit_undo(what,before,limit=1,changed_now=True)
        elif what == "instrument_patch":
            back = after == "Punchy Bottom" and self.edit_undo(what, before, limit=1, changed_now=True)
        elif r["undo"] == "edit":
            back = self.edit_undo(what, before, changed_now=(
                not wrong and not self.behind and after != before and what in
                ("notes2", "chords", "tracks", "regions", "region_names", "marker_count", "markers")))
            if back and r["op"] == "tracks.record_sequence":
                # The notes leave the target one step before the imported track goes.
                back = self.edit_undo("tracks", [t["name"] for t in view["tracks"]])
        else:
            self.steps(r["undo"], states)
            back = not r["undo"] or r.get("inverse") is False or self.settle(what, lambda x: x == before) == before
        if self.pinned_document and back and not refused and after == sorted([self.copy.name, "Second.logicx"]):
            restored = self.whole()
            if observed["mixer"] != view["mixer"] or restored["mixer"] != view["mixer"]:
                if self.compare_open_mixer(view["mixer"], observed["mixer"], restored["mixer"]):
                    expected_view = dict(expected_view, mixer=observed["mixer"])
                else:
                    wrong.append("original Mixer differs from native open/close")
                if self.whole() != dict(restored, mixer=view["mixer"]):
                    wrong.append("native comparison changed original project")
        wrong += changed(expected_view, observed, r)
        if back and (not wrong or r.get("effect") == "threshold_selects_audio_1"):
            # Logic's Undo of an inline rename or of an import can select its
            # track. The operation itself already had to preserve selection above.
            if ((r["op"] in ("edit.rename_region", "tracks.record_sequence") and (self.read_tracks_selected() != view["tracks_selected"]
                                                      or self.whole()["regions_selected"] != view["regions_selected"]))
                    or (r.get("effect") in ("insert_selects_audio_1", "threshold_selects_audio_1") and expected_view != view)):
                if self.read_tracks() != [t["name"] for t in view["tracks"]] or len(view["tracks_selected"]) != 1:
                    raise RuntimeError("cannot restore the original track safely")
                if self.read_tracks_selected() != view["tracks_selected"]:
                    self.steps([{"call": "tracks.select", "params": {"index": view["tracks_selected"][0]}}], states)
                self.restore_selection(view)
            elif r.get("effect") == "clear_only_region" and expected_view != view:
                self.restore_selection(view)
        lost = [] if back else ["not undone"]
        # No inverse, focus switch or selection repair between these checks.
        untouched = (not r["undo"] and not self.behind and not r.get("effect")
                     and not self.pinned_document and not self.apart and not r.get("page")
                     and what != "logic_running"
                     and r["op"] not in ("edit.rename_region", "tracks.record_sequence"))
        restored = observed if untouched else self.whole()
        if what == "instrument_patch":
            self.note(patch_probe=r["op"], before=view, after=observed, restored=restored)
        if "mixer" in view and (r["op"] == "tracks.create_drummer" or
                                view["mixer"] != observed.get("mixer") or view["mixer"] != restored.get("mixer")):
            self.note(mixer_probe=r["op"], before=view["mixer"], after=observed.get("mixer"),
                      restored=restored.get("mixer"))
        if "mixer" in r.get("moves", []) and view.get("mixer") and restored.get("mixer") is False:
            # Logic puts its own editor where the Mixer was. The rows after this one start with the Mixer shown.
            self.ax.perform(self.pane("mixer"), "AXPress")
            if not self.settle("mixer_visible", bool):
                raise RuntimeError("cannot show the Mixer again")
            restored = self.whole()
        if "mixer" not in r.get("moves", []) and restored.get("mixer") != view.get("mixer"):
            lost.append("original Mixer not restored")
        for key in ("tracks_selected", "regions_selected"):
            if key not in r.get("moves", []) and restored.get(key) != view.get(key):
                lost.append(f"{key} not restored")
        if lost:
            return wrong, lost, before, after
        self.timing.switch("setup")
        negative = r["refuse"]
        modal = negative.get("state") == "go_to_dialog"
        if modal and self.dialog_window() is not None:
            raise RuntimeError("another dialog is already open")
        if "state" in negative:
            self.steps([{"use": negative["state"]}], states)
        if modal:
            dialog = self.owned_go_to()
        bindings = self.names
        # A successful getter did not retire its binding. Reuse only for
        # the immediately adjacent bad ordinal / invalid track probe.
        unchanged = (not wrong and not self.behind and not r["undo"] and "state" not in negative
                     and view == observed == restored and before == after)
        if unchanged and r["op"] in ("mixer.get_send_destination_verified", "mixer.get_send_bypass_verified"):
            bindings = dict(bindings, strip0=params["target_ref"])
        if unchanged and r["op"] == "midi.read_track_notes":
            bindings = dict(bindings, project_ref=params["project_ref"])
        params = ({"recipe_unknown": True} if negative.get("unknown") else
                  fill(negative.get("params", r.get("params", {})), bindings))
        self.timing.switch("independent")
        if bindings is not self.names:
            still, prior = after, restored
        elif (not wrong and not self.behind and "state" not in negative and view == restored
              and r["op"] in ("edit.quantize", "midi.transform_region", "midi.read_region_events", "edit.write_chord")
              and what in ("notes2", "chords") and (r["undo"] or unchanged)):
            # The inverse just verified before (the getter verified after). Only literal
            # refusal parameters follow. Always read again after the refusal.
            still, prior = before, restored
        elif from_snapshot:
            prior = self.whole()
            still = snapshot_value(prior, what)
        else:
            still, prior = self.read(what), self.whole()
        self.timing.switch("call")
        refusal, refused = self.call(r["op"], params)
        self.timing.switch("independent")
        if modal:
            if self.dialog_window() != dialog:
                return wrong, ["blocking dialog changed"], before, after
            if not modal_refusal(r, refusal):
                wrong.append("no verified modal refusal")
            self.by_menu(["cancel"])
        if "report" in negative:
            wrong += report_errors(negative["report"], refusal, refused)
        elif not refused:
            wrong.append("the wrong call was not refused")
        if (bindings is not self.names and r["op"].startswith("mixer.")
                and refusal.get("error") != "readback_unavailable"):
            wrong.append("bad ordinal probe did not reach send readback")
        if r["op"] == "project.cleanup_apply" and not same(refusal, dict(
                state="C", error="invalid_params", step_id=params["step_id"], op=r["op"], terminal=True)):
            wrong.append("missing unconfirmed cleanup refusal")
        if "error" in negative and (refusal.get("error") != negative["error"]
                                    or refusal.get("write_attempted") is not False):
            wrong.append("missing zero-write refusal: " + negative["error"])
        if "reason" in negative and (refusal.get("state") != "C" or refusal.get("reason") != negative["reason"]):
            wrong.append("unexpected handler refusal")
        if negative.get("unknown") and (refusal.get("unknown_params") != ["recipe_unknown"]
                                        or refusal.get("write_attempted") is not False):
            wrong.append("missing strict parameter refusal")
        current = self.whole()
        expected = effect_view(prior, current, negative.get("effect"), refusal)
        now = snapshot_value(current, what) if from_snapshot else self.read(what)
        if current != expected or not negative_unchanged(what,still,now):
            if r["op"] == "mixer.set_input_bus_verified":
                self.note(input_refusal_delta={key: [expected.get(key), current.get(key)]
                                              for key in expected.keys() | current.keys()
                                              if expected.get(key) != current.get(key)},
                          input_before=still, input_after=self.read(what))
            return wrong, ["refusal changed state"], before, after
        self.timing.switch("undo")
        if expected != prior:
            self.restore_selection(prior)
            if self.whole() != prior:
                return wrong, ["refusal selection not restored"], before, after
        if r["op"] in MODAL_PROBES:
            if self.dialog_window() is not None:
                raise RuntimeError("another dialog is already open")
            self.steps([{"use": "go_to_dialog"}], states)
            dialog = self.owned_go_to()
            self.timing.switch("call")
            refusal, refused = self.call(r["op"], {})
            self.timing.switch("independent")
            if self.dialog_window() != dialog:
                return wrong, ["blocking dialog changed"], before, after
            self.by_menu(["cancel"])
            if r["op"] in ("project.audit", "system.refresh_cache"):
                if refused or not modal_refusal(r, refusal):
                    wrong.append("missing blocked report")
            elif (not refused or (r["op"] not in EDIT_DIALOG and refusal.get("error") != "unsupported_state")
                    or refusal.get("write_attempted") is not False or not modal_refusal(r, refusal)):
                wrong.append("missing zero-write modal refusal")
            if not negative_unchanged(what,still,self.read(what)) or self.whole() != restored:
                return wrong, ["modal refusal changed state"], before, after
        if (vars(self).get("share_next") and not wrong and view == observed == restored == prior == current
                and (r["state"] != "send" or all(current[k] == start_view[k] for k in ("tracks", "regions")))):
            if r["state"] in ("sequence", "event_sequence"):
                witness = after  # parsed SMF, compared to a fresh export on entry
            elif r["state"] == "region":
                witness = None  # prepared_view includes the selected region
            elif r["state"] == "return_made":
                witness = self.read_aux_setup()
                if witness != allocation:
                    raise RuntimeError("return changed after inverse")
            else:
                witness = self.read(r["clean"])
                if witness != [[{"kind": "stereo_output"}, False]]:
                    raise RuntimeError("unexpected prepared send")
            self.prepared = start_view, clean, current, witness
            return wrong, lost, before, after
        # Four renames before the sort can leave a fifth, unseen step in Logic's Undo list.
        if what in ("return_volume", "return_pan"):
            self.steps([{"call": "mixer.remove_aux_bus_verified", "params": {"receipt": "$receipt", "confirmed": True}}], states)
            if self.read_aux_setup() != clean:
                lost.append("return not removed")
        elif "clean" in r:
            state = r.get("state")
            limit = (9 if state in ("event_sequence", "note_sequence", "return_beside") else
                     8 if state in ("sequence", "grid_notes") or r["op"] == "tracks.sort_verified" else 4)
            # No edit is pending before the first setup Undo. A fresh mismatch
            # needs no settling delay. Keep every post-Undo restoration poll.
            if not wrong and not self.behind and (state in ("sequence", "grid_notes", "event_sequence", "note_sequence")
                                                  or r["op"] == "edit.write_chord"):
                sample = now if what == r["clean"] else self.read(r["clean"])
                undone = sample == clean or self.edit_undo(r["clean"], clean, limit=limit, changed_now=True)
            else:
                undone = self.edit_undo(r["clean"], clean, limit=limit)
            if not undone:
                lost.append("preparation not undone")
        # These readers do not touch Logic's UI. With no inverse or preparation
        # left to run, the post-refusal snapshot is also the final snapshot.
        passive = what in ("tracks", "regions", "region_names", "regions_selected", "tracks_selected",
                           "midi_in", "mutes", "tone", "levels", "resonant", "logic_running",
                           "windows", "mixer_visible", "recording", "project_bytes", "clipboard")
        end_view = current if passive and expected == prior and "clean" not in r else self.whole()
        if not lost and r["op"] == "tracks.sort_verified":
            self.restore_sort_selection(start_view, end_view, states)
        # Setup itself can select a different track or region. Compare selection around
        # each command above, and the project contents across the entire recipe.
        lost += [k for k in ("tracks", "regions") if end_view.get(k) != start_view.get(k)]
        if not lost and r["op"] == "project.cleanup_plan":
            original = self.read_tracks()
            self.steps(states["duplicate_pair"],states)
            duplicates = self.whole()
            names = self.read_tracks()
            if names != ["RecipePair","RecipePair"] + original[2:]:
                raise RuntimeError("cleanup plan duplicate setup moved")
            plan, denied = self.call(r["op"], {})
            if denied or not cleanup_pair(plan["steps"],True):
                wrong.append("missing duplicate rename")
            if self.whole() != duplicates or not self.edit_undo("tracks",original,limit=2):
                return wrong, ["duplicate fixture moved"], before, after
            if self.read_tracks_selected() != end_view["tracks_selected"]:   # Undo of a rename selects the track it renamed
                selected, = end_view["tracks_selected"]
                self.call("tracks.select", {"index": selected})
            self.restore_selection(end_view)
            left = self.whole()
            if left != end_view:
                self.note(not_restored={k: [end_view.get(k), left.get(k)] for k in {*end_view, *left} if end_view.get(k) != left.get(k)})
                lost.append("cleanup plan fixture not restored")
        if not lost and r["op"] in SECOND_CALL:
            op = r["op"]
            if op in NO_PROJECT:
                shown = [w for w in self.get(self.app(), "AXWindows") or [] if self.get(w, "AXDocument")]
                self.close_own()
                # The document is gone before its window is, and a call in between still finds the rest of the window (12-29).
                wait_for(lambda: not any(w in shown for w in self.get(self.app(), "AXWindows") or []), bool, 5)
                read, required = self.read_document_count, 0
            elif op == "project.launch":
                read, required = self.L.logic_pid, self.L.logic_pid()
                if not required:
                    raise RuntimeError("missing launched process")
            else:
                read, required = self.read_dialog, ""
            if read() != required:
                raise RuntimeError("negative precondition moved")
            self.timing.switch("call")
            answer, failed = self.call(op, {})
            self.timing.switch("independent")
            if not handler_negative(op, answer, failed):
                wrong.append("missing handler negative")
            if read() != required or (op not in NO_PROJECT and self.whole() != end_view):
                lost.append("negative changed the fixture")
        return wrong, lost, before, after


TYPIST = '''
import sys, AppKit
from PyObjCTools import AppHelper
app = AppKit.NSApplication.sharedApplication(); app.setActivationPolicy_(0)
window = AppKit.NSWindow.alloc().initWithContentRect_styleMask_backing_defer_(((40, 40), (420, 160)), 1, 2, False)
view = AppKit.NSTextView.alloc().initWithFrame_(((0, 0), (420, 160)))
for off in ("setAutomaticTextReplacementEnabled_", "setAutomaticSpellingCorrectionEnabled_", "setAutomaticQuoteSubstitutionEnabled_"): getattr(view, off)(False)
window.setTitle_("Recipe typing"); window.setContentView_(view); window.makeKeyAndOrderFront_(None); window.makeFirstResponder_(view); app.activateIgnoringOtherApps_(True)
def save():
    open(sys.argv[1], "w").write(str(view.string())); AppHelper.callLater(0.05, save)
save(); AppHelper.runEventLoop()
'''


def tone(path, *partials, steps=(1.0,)):
    """Two seconds of sines: (Hz, amplitude) each; `steps` are the levels it changes between, a quarter second each."""
    import math
    with wave.open(str(path), "wb") as f:
        f.setnchannels(1), f.setsampwidth(2), f.setframerate(44100)
        f.writeframes(b"".join(struct.pack("<h", int(steps[i // 11025 % len(steps)] * sum(a * math.sin(2 * math.pi * hz * i / 44100) for hz, a in partials))) for i in range(88200)))
    return str(path)


def released(row):
    """A row the release gate leaves to this script (QualificationRecipes.gateRow says which it runs itself)."""
    if row["op"] == "tracks.select":  # QualificationTransport's dedicated trackSelection cycle
        return False
    own = {"regions", "region_names", "tracks", "tracks_armed", "tracks_monitoring"}
    return not (row.get("gate") is not False and row["read"] in own and row["undo"] != []
                and set(row["expect"]) <= {"delta", "adds", "removes", "equals", "differs"})


LIST = REPO / "docs/qualification/not-qualified-logic13.json"


# Keep the strict parser probe. The one-bar commands also have to refuse a
# well-formed command with Logic's Go To dialog in front.
EDIT_DIALOG = {"edit.undo", "edit.redo", "edit.paste", "edit.select_all"}
MODAL_PROBES = EDIT_DIALOG | {"project.audit", "system.refresh_cache", "transport.rewind", "transport.fast_forward", "transport.record",
                "transport.rewind_continuous", "transport.fast_forward_continuous",
                "tracks.create_audio", "tracks.create_instrument", "tracks.create_drummer",
                "tracks.create_external_midi"}


def parser_only(row):
    return row["refuse"].get("unknown") is True and row["op"] not in MODAL_PROBES | SECOND_CALL | STOPPED | {"project.new", "project.cleanup_plan"}


def select_rows(rows, only, release, locale=None):
    wanted = None if only is None else {x.strip() for x in only.split(",")}
    if release:
        data = json.loads(LIST.read_text())
        entries = data["entries"]
        if data.get("schema") != 1 or not isinstance(entries, list):
            raise ValueError("invalid not-qualified list")
        listed = {e["operation"] for e in entries}
        names = set(map(row_key, rows))
        if (not rows or len(names) != len(rows) or len(listed) != len(entries)
                or any(not isinstance(op, str) or not op.strip() for op in names | listed)):
            raise ValueError("invalid operations in recipe table or not-qualified list")
        for row in rows:
            if (not isinstance(row["read"], str) or not row["read"]
                    or not isinstance(row["expect"], dict) or not row["expect"]
                    or not isinstance(row.get("gate", True), bool)
                    or not (row["undo"] == "edit" or isinstance(row["undo"], list))
                    or not isinstance(row["refuse"], dict) or not row["refuse"]):
                raise ValueError(f"invalid recipe for {row['op']}")
        wanted = {row_key(r) for r in rows if released(r) and r["op"] not in listed}
        if not wanted:
            return []
    selected = [r for r in rows if wanted is None or row_key(r) in wanted]
    names = set(map(row_key, selected))
    if not selected or len(names) != len(selected) or (wanted is not None and names != wanted):
        raise SystemExit("empty or unknown recipe selection")
    if locale is not None:
        if locale not in LOCALES:
            raise ValueError("unknown recipe locale")
        due = [r for r in selected if locale in row_locales(r)]
        print(f"{locale}: skipped {len(selected) - len(due)} rows outside their locales")
        return due
    return selected


def observed_rows(rows, report):
    """When --locale is absent, narrow the provisional report once Logic is open."""
    due = select_rows(rows, None, False, report["locale"])
    report["selected"] = list(map(row_key, due))
    for key in set(report["results"]) - set(report["selected"]):
        del report["results"][key]
        report.get("fingerprints", {}).pop(key, None)
    return due


def sha256(binary):
    return hashlib.sha256(Path(binary).read_bytes()).hexdigest()


def fixture_files(root):
    if root.is_symlink() or not (root / "Alternatives/000/ProjectData").is_file():
        raise ValueError("missing fixture project data")
    files = []
    for directory, dirs, names in os.walk(root, onerror=raise_walk_error):
        for name in dirs + names:
            path = Path(directory) / name
            if path.is_symlink():
                raise ValueError("fixture contains a symbolic link")
            if path.is_file():
                files.append((str(path.relative_to(root)), sha256(path)))
    return sorted(files)


def recipe_fingerprints(rows, states):
    """Hash the reader and the setup, inverse and refusal actually used by each row."""
    common = [sha256(path) for path in (__file__, HERE / "logic_live_ax.py", LEDGER)]
    common.append(sha256(HERE / "probe_slot_kinds.py"))
    common.append(fixture_files(FIXTURE))
    fingerprints = {}
    for row in rows:
        used = {}

        def include(name, stack=()):
            if name in stack:
                raise ValueError(f"recursive preparation: {name}")
            if name not in used:
                used[name] = states[name]
                for step in states[name]:
                    if "use" in step:
                        include(step["use"], stack + (name,))

        if row["op"] == "project.cleanup_plan":
            include("duplicate_pair")
        if row["op"] in MODAL_PROBES or row["op"] == "project.new":
            include("go_to_dialog")
        if row["read"] in ("midi_in", "timed_notes"):
            include("midi_port")
        for part in (row, row["refuse"]):
            if "state" in part:
                include(part["state"])
        if isinstance(row["undo"], list):
            for step in row["undo"]:
                if "use" in step:
                    include(step["use"])
        if row["read"] in ("eq_gain","eq_controls","host_rows"):
            used["readers"] = [sha256(HERE / name) for name in ("probe_1906.py","probe_1921.py")]
        if row["read"] == "eq_gain":
            used["osc_reference"] = sha256(EQ_RECORD)
        if row["read"] == "pasted_regions":
            used["reader"] = sha256(HERE / "probe_1516.py")
        if row["read"] in ("saved_colors","tempo_events","tempo_mode"):
            used["reader"] = sha256(HERE / ("probe_970.py" if row["read"] == "saved_colors" else "probe_304.py"))
        if row_key(row) in fingerprints:
            raise ValueError(f"duplicate recipe {row_key(row)}")
        if row.get("case") == "grid-labels":
            used["grid"] = sha256(HERE / "probe_menu_interruptions.py")
        if row.get("case") == "2set":
            used["source"] = sha256(HERE.parent / "logic_input_source.py")
        data = canonical([common, row, used])
        fingerprints[row_key(row)] = hashlib.sha256(data.encode()).hexdigest()
    return fingerprints


def read_result(path):
    def unique(pairs):
        data = dict(pairs)
        if len(data) != len(pairs):
            raise ValueError(f"duplicate result field in {path}")
        return data

    report = json.loads(path.read_text(), object_pairs_hook=unique)
    if not isinstance(report, dict):
        raise ValueError(f"invalid report in {path}")
    return report


def valid_run_metadata(report):
    # Unversioned reports are readable but never reusable.
    if "mode" not in report and "fingerprints" not in report:
        return True
    keys = report.get("fingerprints")
    return (report.get("mode") in ("front", "behind", "typing") and isinstance(keys, dict)
            and keys.keys() == report["results"].keys()
            and all(isinstance(key, str) and re.fullmatch("[0-9a-f]{64}", key) for key in keys.values()))


def current_results(directory, digest, mode, expected, fingerprints, locale=None):
    """A completed retry replaces only failures it actually saw at resume."""
    passed, failures, replaced = set(), {}, {}
    for path in Path(directory).rglob("results.json"):
        report = read_result(path)
        if (report["sha256"] != digest or report.get("mode") != mode
                or (locale is not None and report["locale"] != locale)):
            continue
        selected, results, language = report["selected"], report["results"], report["locale"]
        if selected == [] and results == {} and report.get("fingerprints") == {} and report.get("complete") is True:
            continue
        if (not isinstance(selected, list) or not selected or not isinstance(results, dict)
                or sorted(selected) != sorted(results) or (locale is None and not set(selected) <= expected.keys())):
            raise ValueError(f"inconsistent selection in {path}")
        keys = report.get("fingerprints")
        if not isinstance(keys, dict):
            continue
        identity = hashlib.sha256(json.dumps(report, sort_keys=True).encode()).hexdigest()
        valid = (report["complete"] is True and language in LOCALES and "error" not in report
                 and valid_run_metadata(report)
                 and set(results.values()) <= {"pass", "fail", "no reader", "parser only"})
        for op in expected.keys() & results.keys():
            if keys.get(op) != fingerprints[op]:
                continue
            key = (language, op)
            if valid and results[op] == expected[op]:
                passed.add(key)
                replaced.setdefault(key, set()).update(report.get("supersedes", {}).get(op, []))
            else:
                failures.setdefault(key, set()).add(identity)
    unresolved = {key: ids for key, ids in failures.items() if ids - replaced.get(key, set())}
    return passed - unresolved.keys(), unresolved


def remaining_rows(directory, locale, digest, mode, rows, fingerprints, supersedes=None):
    if locale not in LOCALES or not Path(directory).is_dir():
        raise ValueError("resume requires a results directory and a known locale")
    rows = [r for r in rows if locale in row_locales(r)]
    expected = {row_key(r): "parser only" if parser_only(r) else "pass" for r in rows}
    reusable, failed = current_results(directory, digest, mode, expected, fingerprints, locale)
    if supersedes is not None:
        supersedes.update({op: sorted(ids) for (_, op), ids in failed.items()})
    return [r for r in rows if (locale, row_key(r)) not in reusable]


def run_rows(it, rows, states, results):
    reset, retry_cleanup, baseline = False, False, None
    pending = []
    it.prepared = None
    for index, row in enumerate(rows):
        op, begin = row["op"], time.monotonic()
        key = row_key(row)
        if os.environ.get("LPM_LANGUAGE_TRACE"):
            with open(os.environ["LPM_LANGUAGE_TRACE"], "a", encoding="utf-8") as trace:
                trace.write(json.dumps({"kind": "row", "row": key}) + "\n")
        timing = it.timing = RowTiming(begin, key)
        following = rows[index + 1] if index + 1 < len(rows) else None
        it.share_next = not it.behind and can_share(row, following)
        reader = missing_reader(row)
        if reader:
            reset = True
            it.timing = None
            results[key] = "no reader"
            print("no reader", key, reader)
            continue
        wrong, lost, before, after = [], [], None, None
        original = windows = None
        it.adjustments = ExitStack()
        try:
            if retry_cleanup and baseline is not None:
                it.cleanup(baseline)
                retry_cleanup = False
            original = it.overlays()
            baseline = original
            # An organize plan needs the saved order of the tracks, which only an unchanged project has.
            if reset or (index and (row.get("read") in ("saved_colors", "tempo_events", "tempo_mode") or op == "project.organize_plan")):
                it.recover()
            if (op in OSC_ROWS) != vars(it).get("surface_on", False):
                it.switch_surface(op in OSC_ROWS)
            if row.get("case") == "2set":
                with it.korean_input():
                    wrong, lost, before, after = it.row(row, states)
            else:
                wrong, lost, before, after = it.row(row, states)
            if wrong or lost:
                windows = it.shown_windows()
        except Exception as error:
            source = traceback.extract_tb(error.__traceback__)[-1]
            window = it.window_evidence()
            it.note(op=key, exception=traceback.format_exc(limit=-6), window=window)
            wrong.append(f"{Path(source.filename).name}:{source.lineno} {type(error).__name__}: {error} AX={window}")
            lost.append("exception")
        finally:
            timing.switch("cleanup")
            if original is not None:
                try:
                    try:
                        it.cleanup(original)
                    finally:
                        it.adjustments.close()
                except Exception as error:
                    retry_cleanup = True
                    source = traceback.extract_tb(error.__traceback__)[-1]
                    lost.append(f"cleanup: {Path(source.filename).name}:{source.lineno} {error} AX={it.window_evidence()}")
        reset = bool(wrong or lost or op in NO_PROJECT)
        timing.switch(None)
        it.timing = None
        pending.append(dict(row=key, verdict="parser only" if parser_only(row) else "pass",
                            phases={k: round(v, 4) for k, v in timing.phases.items()},
                            functions={k: round(v, 4) for k, v in timing.functions.items()},
                            receive_seconds={k: round(v, 4) for k, v in timing.receive_seconds.items()},
                            wrong=wrong, lost=lost, before=before, after=after, windows=windows,
                            seconds=round(timing.since - begin, 1)))
        # Do not publish a pass until the shared preparation is undone and
        # the original project's tracks and regions have been compared.
        if not reset and it.prepared is not None:
            continue
        it.prepared = None
        for record in pending:
            if lost and record is not pending[-1]:
                record["lost"].append("shared fixture restoration unproved")
            errors = record["wrong"] + record["lost"]
            if errors:
                record["verdict"] = "fail"
            results[record["row"]] = record["verdict"]
            it.note(**record)
            print(record["verdict"], record["row"], f"{record['seconds']}s", "; ".join(errors), flush=True)
        pending.clear()
    return True


def live(args, *, probe_rows=None):
    try:
        table = read_table()
        if not isinstance(table["states"], dict) or not isinstance(table["recipes"], list):
            raise ValueError("invalid recipe table")
        candidates = table["recipes"] if probe_rows is None else probe_rows
        rows = select_rows(candidates, args.only, args.release, getattr(args, "locale", None))
        resume = getattr(args, "resume", None)
        resumed_parser = resume is not None and any(parser_only(row) for row in rows)
        if resume is not None and args.release:
            raise ValueError("a release cannot reuse earlier results")
        if args.release and not rows:
            print("No qualified script-owned recipes. Skipping the release recipe step.")
            return 0
        if not rows:
            return 0
        digest = sha256(args.binary)
        if args.release:
            campaign = os.environ.get("LPM_RECIPE_RESULTS") or (Path(args.out) / "languages" if args.out else None)
            if not campaign or not Path(campaign).is_dir():
                raise ValueError("missing ten-language release recipe results")
            missing = {row["op"] for row in rows} - eligible(campaign, digest)
            if missing:
                raise ValueError(f"missing ten-language candidate passes for {sorted(missing)}")
        if not args.release:
            fingerprints = recipe_fingerprints(rows, table["states"])
            mode = "typing" if getattr(args, "typing", False) else "behind" if getattr(args, "behind", False) else "front"
            supersedes = {}
            if resume is not None:
                pending = remaining_rows(resume, args.locale, digest, mode, rows, fingerprints, supersedes)
                if not pending:
                    print(f"{args.locale}: no missing or changed rows, no new evidence")
                    return int(any(parser_only(r) for r in rows))
                rows = pending
    except (OSError, ValueError, KeyError, IndexError, TypeError, AttributeError) as error:
        print(f"cannot read qualification inputs: {error}", file=sys.stderr)
        return 1
    # Logic answers with the resolved path (/private/var/...), and the rows compare it with this one. release.sh passes a
    # folder under /var: the last row of the 3.24.0 check failed on nothing else (2026-12-31).
    out = Path(args.out or tempfile.mkdtemp(prefix="lpm-recipes-", dir=Path.home() / "Music")).resolve()
    out.mkdir(parents=True, exist_ok=True)
    path = out / "results.json"
    results = {row_key(r): "not run" for r in rows}
    report = dict(sha256=digest, locale=None, selected=list(results), results=results, complete=False)
    if not args.release:
        report.update(mode=mode, fingerprints={op: fingerprints[op] for op in results}, run_id=os.urandom(16).hex())
        if supersedes:
            report["supersedes"] = supersedes
    if path.exists():
        raise SystemExit(f"results already exist in {out}; choose a fresh directory")
    with path.open("x") as handle:
        json.dump(report, handle)
    try:
        finished = session(args, out, rows, table["states"], report)
        if sha256(args.binary) != report["sha256"]:
            raise RuntimeError("binary changed during qualification")
        report["complete"] = finished and "not run" not in results.values()
    except (Exception, SystemExit, KeyboardInterrupt) as error:
        source = traceback.extract_tb(error.__traceback__)[-1]
        report["error"] = f"{Path(source.filename).name}:{source.lineno} {type(error).__name__}: {error}"
        print(report["error"], file=sys.stderr)
    finally:
        signal.alarm(0)
        path.write_text(json.dumps(report, indent=2) + "\n")
        for op, status in results.items():
            if status == "not run":
                print(status, op)
    good = list(results.values()).count("pass")
    print(f"{good} of {len(results)} rows passed; records in {out}")
    includes_parser = resumed_parser or any(parser_only(row) for row in rows)
    return 0 if report["complete"] and good == len(results) and not includes_parser else 1


def release_fixture(it):
    sys.path.insert(0, str(HERE.parent))
    try:
        import release_pipeline as pipeline
    finally:
        sys.path.pop(0)
    record = read_result(pipeline.fixture_record())
    fixture = Path(record["path"])
    if (fixture.parent != pipeline.fixture_dir().resolve() or fixture.suffix != ".logicx"
            or not fixture.name.startswith("fx-release-pipeline-") or not record["token"]
            or it.read_document_count() != 1 or it.osa("get path of front document") != str(fixture)
            or not pipeline.created_by_pipeline(record)):
        raise ValueError("cannot prove ownership of the open release fixture")
    it.osa("close (first document whose path is " + json.dumps(str(fixture), ensure_ascii=False) + ") saving no")
    return fixture


def session(args, out, rows, states, report):
    it, copy = Live(args.binary, out, args.behind or args.typing, args.typing), out / "Recipes.logicx"

    for number in (signal.SIGALRM, signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, it.stop)
    signal.alarm(args.limit)
    opened = False
    count = ["osascript", "-e", 'if application "Logic Pro" is not running then return 0',
             "-e", 'if application "Logic Pro" is running then tell application "Logic Pro" to get count of documents']
    fixture = FIXTURE
    if args.release:
        fixture = release_fixture(it)
    try:
        if subprocess.run(count, capture_output=True, text=True, timeout=20, check=True).stdout.strip() != "0":
            raise SystemExit("cannot verify that Logic has no open documents")
        shutil.copytree(fixture, copy)
        shutil.copytree(fixture, out / "Second.logicx")
        it.owned_documents.add(str(out / "Second.logicx"))
        if not args.release:
            original = fixture_files(fixture)
            if (fixture_files(copy) != original or fixture_files(out / "Second.logicx") != original
                    or recipe_fingerprints(rows, states) != report["fingerprints"]):
                raise RuntimeError("qualification inputs changed during preparation")
        (out / "bounces").mkdir()
        (out / "resume").mkdir()
        it.names["resume"] = str(out / "resume")
        note = b"\x00\x90\x3c\x64\x83\x60\x80\x3c\x00"
        parts = [b"\x00\xff\x03\x05" + name + note * n + b"\x00\xff\x2f\x00" for name, n in ((b"First", 1), (b"Other", 2))]
        (out / "in.mid").write_bytes(b"MThd" + struct.pack(">IHHH", 6, 1, 2, 480) + b"".join(b"MTrk" + struct.pack(">I", len(p)) + p for p in parts))
        # Equal support in adjacent sixth-octave bands. Sparse partials over
        # empty bands can outrank the loudest tone by local prominence.
        bed = [(2560 * 2 ** (k / 6), 500) for k in range(-22, 17) if k]
        it.names.update(tone=tone(out / "tone.wav", (1000, 16000)), tone2=tone(out / "tone2.wav", (3000, 16000)),
                        resonant=tone(out / "resonant.wav", *bed, (2500, 9000)),
                        uneven=tone(out / "uneven.wav", (440, 20000), steps=(1.0, 0.1)), copy=str(copy), saved=str(out / "Saved.logicx"), second=str(out / "Second.logicx"), bounces=str(out / "bounces"),
                        midi_in=str(out / "in.mid"), midi_out=str(out / "out.mid"))
        it.copy, it.fixture = copy, fixture
        # scan_library writes Resources/library-inventory-disk.json relative to the server.
        if any(row["op"] in ("tracks.scan_library", "tracks.resolve_path") for row in rows):
            it.server_directory = out / "library-scan"
            it.server_directory.mkdir()
            it.binary = os.path.abspath(it.binary)
        it.measure_refresh = any(row["op"] == "system.refresh_cache" for row in rows)
        stopped = [row["op"] for row in rows if row["op"] in STOPPED]
        if stopped:
            it.start()
            it.stopped_checks(stopped)
        it.listen()
        opened = True
        it.open_copy()
        it.bring("com.apple.logic10")
        it.ready()
        report["locale"] = it.locale()
        if getattr(args, "locale", None) and report["locale"] != args.locale:
            raise RuntimeError(f"expected {args.locale}, observed {report['locale']}")
        if not getattr(args, "locale", None):
            rows[:] = observed_rows(rows, report)
            if not rows:
                return True
        if not stopped:
            it.start()
        original = it.overlays()
        try:
            it.call("navigate.capture_markers")
            it.learn()
            return run_rows(it, rows, states, report["results"])
        finally:
            it.cleanup(original)
    finally:
        signal.alarm(0)
        if it.server:
            it.server.stdin.close()
            it.server.wait(15)
        for child in (it.listener, it.typist):
            if child:
                child.terminate()
        if opened:
            it.close_own()


def eligible(directory, digest):
    table = read_table()
    rows = {row_key(r): r for r in table["recipes"]}
    fingerprints = recipe_fingerprints(table["recipes"], table["states"])
    passed, _ = current_results(directory, digest, "front", dict.fromkeys(rows, "pass"), fingerprints)
    blocked = {row["op"] for key, row in rows.items() if parser_only(row) or missing_reader(row)
               or any((language, key) not in passed for language in row_locales(row))}
    return {row["op"] for row in rows.values()} - blocked


def promote(directory, binary):
    operations = eligible(directory, sha256(binary))
    data = json.loads(LIST.read_text())
    entries = data["entries"]
    old = len(entries)
    entries[:] = [e for e in entries if e["operation"] not in operations]
    if len(entries) == old:
        if operations:
            print(f"{old} -> {old} (all eligible operations already off the list)")
            return
        raise SystemExit("no listed operation passed all ten locales on this binary")

    # Match QualificationNotQualifiedList.markdown, preserving its static introduction.
    md = LIST.with_name("NOT_QUALIFIED_ON_LOGIC13.md")
    intro, _ = md.read_text().split("Listed operations:")
    lines = [intro + f"Listed operations: {len(entries)}", "", "## By reason", "",
             "| reason | count |", "|---|---|"]
    counts = Counter(e["reason"] for e in entries)
    lines += [f"| `{key}` | {counts[key]} |" for key in sorted(counts)]
    lines += ["", "## Operations", "", "| operation | reason | detail |", "|---|---|---|"]
    for e in sorted(entries, key=lambda e: (e["reason"], e["operation"])):
        detail = e["detail"].replace("|", "\\|").replace("\n", " ")
        lines.append(f"| `{e['operation']}` | `{e['reason']}` | {detail} |")
    readme = REPO / "README.md"
    summary, n = re.subn(fr"\b{old}(?= of the \d+ operations are \*\*not\*\* qualified)", str(len(entries)), readme.read_text())
    if n != 1:
        raise ValueError("README qualification count disagrees with list")
    md.write_text("\n".join(lines) + "\n")
    readme.write_text(summary)
    LIST.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n")
    print(f"{old} -> {len(entries)}")


def menus():
    it = Live(None, Path(tempfile.mkdtemp()), False)
    labels, root, bad = json.loads(LEDGER.read_text())["labels"], it.menus(), 0
    english = census_menus("en-US")
    for r in read_table()["recipes"]:
        if "path" in r:
            got, why = follow(root, r["path"], labels)
            if got is None or got != follow(english, r["path"], labels)[0]:
                bad += 1
                print("BAD", r["op"], why or "another item than in English")
    print("menus", "bad" if bad else "good", bad)
    return 1 if bad else 0


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("--check", action="store_true")
    p.add_argument("--menus", action="store_true")
    p.add_argument("--labels", default=str(LEDGER))
    p.add_argument("--binary")
    p.add_argument("--behind", action="store_true")
    p.add_argument("--typing", action="store_true")
    selection = p.add_mutually_exclusive_group()
    selection.add_argument("--release", action="store_true")
    selection.add_argument("--only")
    selection.add_argument("--promote", "--update", metavar="DIRECTORY")
    p.add_argument("--resume", metavar="DIRECTORY")
    p.add_argument("--locale", choices=LOCALES)
    p.add_argument("--out")
    p.add_argument("--limit", type=int, default=3600)
    a = p.parse_args()
    if a.resume is not None and (not a.locale or a.release or a.promote is not None or a.check or a.menus or not a.resume):
        p.error("--resume requires --locale and a non-release live run")
    if a.promote is not None:
        if not a.binary or not a.promote:
            p.error("--promote needs a results directory and --binary")
        sys.exit(promote(a.promote, a.binary))
    if a.limit <= 0:
        p.error("--limit must be positive")
    sys.exit(check(a.labels) if a.check else menus() if a.menus else live(a) if a.binary else p.error("--check, --menus or --binary"))
