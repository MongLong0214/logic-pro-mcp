"""Measure track selection and creation on a disposable recipe project."""
import re
import time
from contextlib import contextmanager
from probe_299 import call, require
from probe_2001 import run


@contextmanager
def point(check, name):
    try:
        yield
    except TimeoutError:
        raise
    except Exception as error:
        check(name, False, repr(error))


def selection(it, check):
    original = it.read_tracks()
    try:
        with point(check, "exact"):
            for index, name in enumerate(["Bass", "Bass DI"]):
                call(it, "tracks.rename", index=index, name=name)
            call(it, "tracks.select", index=1)
            require(it.read_tracks()[:2] == ["Bass", "Bass DI"] and it.read_tracks_selected() == [1], it.read_tracks())
            call(it, "tracks.select", name="Bass")
            check("exact", it.read_tracks_selected() == [0], it.read_tracks_selected())
        with point(check, "ambiguous"):
            call(it, "tracks.rename", index=1, name="Bass")
            require(it.read_tracks()[:2] == ["Bass", "Bass"], it.read_tracks())
            before = it.read_tracks_selected()
            body, refused = it.call("tracks.select", {"name": "Bass"})
            check("ambiguous", refused and body.get("ambiguous_track_indices") == [0, 1]
                  and it.read_tracks_selected() == before, (body, it.read_tracks_selected()))
    finally:
        for index in (1, 0):
            if it.read_tracks()[index] != original[index]:
                call(it, "tracks.rename", index=index, name=original[index])
        check("restore", it.read_tracks() == original, it.read_tracks())


def contains(it, text, key):
    return any(word.casefold() in (text or "").casefold() for word in it.L.label(key)[1])


def observation(it, row):
    name = it.read_tracks()[row]
    strips = [e for e, _ in it.ax.walk(it.window(), 8) if it.get(e, "AXRole") == "AXLayoutItem"
              and contains(it, it.get(e, "AXHelp"), "inspectorChannelStripHelpPrefix")]
    # The inspector shows the strip of the track and the one it feeds; the track's carries its name.
    def names(strip):
        return [it.get(strip, "AXDescription")] + [
            it.get(e, "AXValue") for e in it.ax.children(strip) if it.get(e, "AXRole") == "AXTextField"]
    strips = [e for e in strips if name in names(e)]
    if len(strips) != 1:
        it.note(inspector_candidates=len(strips))
        strips = []
    tips = [it.get(k, "AXHelp") for e in strips for k in it.ax.children(e)]
    # The mute and fader explanations mention output strips. Only the
    # control name at the start of each help identifies a slot.
    labels = [re.split(r"[.。]", tip, maxsplit=1)[0] for tip in tips if tip]
    has = lambda key: any(contains(it, label, key) for label in labels)
    kinds = []
    if has("inputSlotHelpKeyword"):
        kinds.append("audio")
    if has("midiEffectSlotHelpKeyword"):
        kinds.append("family")
    if has("assignControlHelpKeyword") and not any(has(k) for k in
            ("outputSlotHelpKeyword", "sendSlotHelpKeyword", "audioPluginSlotLabel", "sendOrIOControlLabel")):
        kinds.append("external_midi")
    _, top, _, height = it.ax.frame(it.headers()[row])
    regions = []
    for region in it.regions():
        _, y, _, h = it.ax.frame(region)
        if top <= y + h / 2 < top + height:
            title, help_text = it.region_details([region])[0]
            kind = next((k.lower() for k in ("Drummer", "Midi", "Audio")
                         if contains(it, f"{title} {help_text}", "regionKind" + k)), "unknown")
            regions.append(dict(name=title, help=help_text, kind=kind))
    it.note(row=row, name=name, strip_kinds=kinds, regions=regions, tips=tips)
    return kinds, regions


def other_player(it):
    it.by_menu(["trackMenuBar", "newSessionPlayerTrackMenuItem"])
    dialog = it.dialog_window()
    require(dialog is not None, "no Session Player sheet")
    try:
        buttons = [e for e, _ in it.ax.walk(dialog, 12)
                   if it.get(e, "AXRole") in ("AXRadioButton", "AXButton", "AXCheckBox")]
        def label(e):
            return it.get(e, "AXTitle") or it.get(e, "AXDescription") or ""
        it.note(player_options=[label(e) for e in buttons])
        choices = [e for e in buttons if label(e).casefold() in
                   ("bass player", "bassiste", "베이스 플레이어", "bassiste de session")]
        require(len(choices) == 1, [label(e) for e in buttons])
        if it.get(choices[0], "AXValue") != 1:
            it.ax.perform(choices[0], "AXPress")
            time.sleep(.3)
        require(it.get(choices[0], "AXValue") == 1, "Bass Player selection unreadable")
        create, = [e for e in buttons if it.L.matches(label(e), "createButton")]
        it.ax.perform(create, "AXPress")
        time.sleep(1)
    finally:
        if it.dialog_window() == dialog:
            it.dismiss(dialog)


def added(it, op, shared=False):
    before = it.read_tracks()
    if op == "player":
        other_player(it)
        body = {}
    else:
        params = {}
        if op == "duplicate":
            index, = it.read_tracks_selected()
            if shared:
                # A shared name names no track: the server wants the reference then.
                report = call(it, "project.inspect_session", scope="whole_project", domains=["tracks"])
                params = {"target_ref": next(r["track_ref"] for r in report["tracks"]["rows"] if r["track_index"] == index)}
            else:
                params = dict(index=index, expected_name=before[index])
        body, refused = it.call("tracks." + op, params)
    after = it.settle("tracks", lambda names: len(names) == len(before) + 1)
    require(len(after) == len(before) + 1, (body, after))
    try:
        row, = it.read_tracks_selected()
        require(after[:row] + after[row+1:] == before, after)
        for _ in range(10):
            kinds, regions = observation(it, row)
            if (shared or kinds) and (regions or op not in ("player", "create_drummer")):
                break
            time.sleep(.2)
        if op == "player":
            require(len(regions) == 1, regions)
            return regions
        if op == "create_drummer" and len(regions) == 1:
            it.drummer_sample = regions
        shared_result = after.count(after[row]) > 1
        if op == "duplicate":
            # Logic can give a duplicate the source name even for a unique source.
            require((before.count(before[index]) > 1) == shared, before)
        else:
            require(shared_result == shared, after)
        require(not refused and body.get("state") == "A", body)
        if op == "duplicate":
            require(row == index + 1 and body.get("new_track_index") == row
                    and body.get("new_track_name") == after[row], (row, index, body))
        if not shared and op.startswith("create_"):
            family = {"create_audio": "audio", "create_external_midi": "external_midi"}.get(op, "family")
            require(kinds == [family], (op, kinds))
        if shared_result:
            require(body.get("type_verified") is False, body)
            if op == "duplicate":
                require(body.get("observed_track_type") == "unknown", body)
        else:
            require(len(kinds) == 1, kinds)
            expected = kinds[0]
            if expected == "family":
                expected = "software_instrument" if op == "create_instrument" and not regions else \
                    "drummer" if op == "create_drummer" and len(regions) == 1 else "unknown"
            require(body.get("type_verified") is (expected != "unknown")
                    and body.get("observed_track_type") == expected, (body, kinds, regions))
        if op == "create_drummer":
            require(len(regions) == 1 and regions[0]["kind"] == op.removeprefix("create_")
                    and it.L.matches(regions[0]["name"].split(" - ", 1)[0], "trackTypeDrummer"), regions)
        return after[row], regions
    finally:
        require(it.edit_undo("tracks", before, limit=1, changed_now=True), it.read_tracks())


creates = ["create_audio", "create_instrument", "create_drummer", "create_external_midi"]


def measure(it, check):
    with point(check, "restore"):
        selection(it, check)
    samples = {}
    # A new instrument track is called like its patch, and the fixture has such a track.
    for index, name in enumerate(it.read_tracks()):
        if index >= 2:
            call(it, "tracks.rename", index=index, name=f"Fixture {index}")
    for op in creates:
        with point(check, op):
            samples[op] = added(it, op)
            check(op, True, "")
        if op in samples:
            with point(check, op + "-shared"):
                original = it.read_tracks()[0]
                try:
                    call(it, "tracks.rename", index=0, name=samples[op][0])
                    added(it, op, shared=True)
                finally:
                    call(it, "tracks.rename", index=0, name=original)
                check(op + "-shared", True, "")
    for kind in ("audio", "instrument"):
        name = "duplicate-" + kind
        with point(check, name):
            before = it.read_tracks()
            it.call("tracks.create_" + kind)
            require(len(it.read_tracks()) == len(before) + 1, it.read_tracks())
            try:
                index, = it.read_tracks_selected()
                require(observation(it, index)[0] == ["audio" if kind == "audio" else "family"], it.read_tracks())
                call(it, "tracks.rename", index=index, name="ProbeSource")
                call(it, "tracks.select", index=index)
                added(it, "duplicate")
                check(name, True, "")
                with point(check, name + "-shared"):
                    other = 0 if index else 1
                    call(it, "tracks.rename", index=other, name="ProbeSource")
                    call(it, "tracks.select", index=index)
                    added(it, "duplicate", shared=True)
                    check(name + "-shared", True, "")
            finally:
                # The source and any setup renames belong to this copy.
                require(it.edit_undo("tracks", before, limit=3), it.read_tracks())
    with point(check, "players"):
        other = added(it, "player")
        drummer = it.drummer_sample
        it.note(drummer=drummer, other_player=other, same_kind=drummer[0]["kind"] == other[0]["kind"])
        check("players", True, "")


if __name__ == "__main__":
    run(measure, "exact", "ambiguous", "restore", *creates, *(op + "-shared" for op in creates),
        "duplicate-audio", "duplicate-instrument", "duplicate-audio-shared",
        "duplicate-instrument-shared", "players")
