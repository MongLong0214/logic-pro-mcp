"""Run a single owned project, under the shared coordinator and live test lock."""
import os
import re
from pathlib import Path
import stat
import subprocess
import sys
from contextlib import contextmanager

from . import midi, probe, proof
from .storage import (check_dir, data, digest, key, private_dir, put_json, read_json, require)


# Coordinator lane name passed to LPM_LOGIC_RUN; the song rebuild pipeline runs in its own lane.
LANE = os.environ.get("LPM_LOGIC_LANE", "score-rebuild")


def launch(folder, kind, attempt):
    """The parent waits for the coordinator, without holding the inner lease."""
    require(kind in ("arrangement", "balanced", "edits"), "bad_session")
    command = os.environ.get("LPM_LOGIC_RUN")
    require(sys.platform == "darwin" and command and os.path.isabs(command)
            and os.access(command, os.X_OK), "shared_coordinator_required")
    proc = subprocess.run([command, LANE, "normal", "--", sys.executable, "-B", "-m",
                           "Scripts.score_rebuild.unattended", str(folder), kind, attempt], check=False)
    require(proc.returncode != 77, "system_events_unavailable")
    require(proc.returncode == 0, "native_session_incomplete")


def check_owner():
    from Scripts.verify.live import exclusive
    lock = os.environ.get("LOGIC_LOCK")
    require(lock and os.path.isabs(lock), "shared_lock_required")
    fields = data(Path(lock + ".owner"), 4096).decode("utf-8").split()
    require(fields[:3] == [str(os.getppid()), LANE, "normal"], "coordinator_changed")
    require(read_json(Path(exclusive.lock_path()))["pid"] == os.getpid(), "live_lock_lost")


@contextmanager
def detached(folder):
    """Only sequester the worker's own generated bank and draft directories."""
    fds = []
    try:
        for name in ("Instruments", "Draft"):
            root = check_dir(folder / name)
            fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            info = os.fstat(fd)
            if not (os.path.samestat(info, root.lstat()) and info.st_uid == os.getuid()
                    and stat.S_IMODE(info.st_mode) == 0o700):
                os.close(fd)
                raise RuntimeError("unsafe_bank_identity")
            fds.append(fd)
            os.fchmod(fd, 0)
            require(not os.access(root, os.R_OK), "cannot_isolate_generated_bank")
        yield
    finally:
        for fd in reversed(fds):
            try:
                os.fchmod(fd, 0o700)
            finally:
                os.close(fd)


def read_score(folder):
    from .beat import Clock
    from .arrange import Line, Score
    record = read_json(folder / "Score" / "performance.json")
    value = record["score"]
    require(key(value) == record["measurements"]["performance"], "score_changed")
    clock = Clock.make(value["clock"]["tempi"], value["clock"]["meter"])
    lines = tuple(Line(**dict(v, rows=tuple(map(tuple, v["rows"])), cc=tuple(map(tuple, v["cc"]))))
                  for v in value["lines"])
    score = Score(clock, lines, tuple(map(tuple, value["markers"])))
    from dataclasses import asdict
    require(key(asdict(score)) == key(value), "invalid_clock")
    return score


def stem_passes(score):
    """Bounce split parts through the real output strip as a group as well."""
    groups = {}
    for line in score.lines:
        groups.setdefault(line.part, []).append(line)
    result = {}
    for i, members in groups.items():
        if len(members) > 1:
            label = members[0].role.title() + " Ensemble " + str(i + 1)
            result[label] = [q.region for q in members]
    return result


def minus_one(root, score):
    """Bounces of the mix without one part each, for a build that asks for them (an empty file "render-set" in it): {name: muted regions}."""
    if not (root.parents[2] / "render-set").exists():
        return {}
    silent = {line.region for line in score.lines if line.muted}
    return {"Without " + line.name: silent | {line.region} for line in score.lines if not line.muted}


def outputs(root, score, kind):
    names = ["saved.mid", "reopened.mid", "Mix.wav"]
    if kind != "edits":
        names += ["Silence.wav"] + [line.name + ".wav" for line in score.lines]
        names.extend(label + ".wav" for label in [*stem_passes(score), *minus_one(root, score)])
    require(len(names) == len({name.casefold() for name in names}), "conflicting_output_names")
    return {name: digest(root / name) for name in names}


def project_mutes(score, kind):
    return {line.region: kind != "edits" and line.muted for line in score.lines}


def complete_export(session, label, baseline):
    """Logic omits muted tracks from the all-tracks MIDI export."""
    require(session.mute_state() == baseline, "unexpected_export_mutes")
    if not any(baseline.values()):
        return session.export(label)
    try:
        session.set_mutes(dict.fromkeys(baseline, False))
        return session.export(label)
    finally:
        session.set_mutes(baseline)
        require(session.mute_state() == baseline, "export_mutes_changed")


def seek_level(target, move, minimum, maximum):
    """Bracket the requested dB value from unity using the strip's own readback."""
    require(-12 <= target <= 6 and abs(target) >= .5, "invalid_level_target")
    direction = 1 if target > 0 else -1
    lower, upper = 0, None
    limit = min(64, int(maximum - 173 if direction > 0 else 173 - minimum))
    require(limit > 0, "invalid_level_range")
    distance = min(4, limit)
    for _ in range(10):
        raw = 173 + direction * distance
        actual, label = move(raw)
        require(actual == raw and re.fullmatch(r"[+-]?\d+\.\d+ dB", label or ""),
                "invalid_level_readback")
        db = float(label.split()[0]) * direction
        require(db > 0, "wrong_level_direction")
        # Compare the displayed level and requested trim in hundredths of a dB.
        if abs(round(db * 100) - round(abs(target) * 100)) <= 15:
            return actual, label
        if db < abs(target):
            lower = distance
        else:
            upper = distance
        if upper is None:
            distance = min(distance * 2, limit)
        else:
            distance = (lower + upper) // 2
        require(distance > lower, "level_unreachable")
    require(False, "level_unreachable")


def verify_levels(score, targets, saved, reopened):
    """Compare raw positions and displayed dB, including tracks muted in the mix."""
    lanes = {line.region for line in score.lines}
    require(isinstance(saved, dict) and set(saved) == lanes and saved == reopened
            and set(targets) <= lanes, "reopened_level_changed")
    for lane, value in saved.items():
        if lane not in targets:
            require(value == [173., "0.0 dB"], "unexpected_channel_trim")
            continue
        require(isinstance(value, list) and len(value) == 2 and type(value[0]) in (float, int)
                and isinstance(value[1], str) and re.fullmatch(r"[+-]?\d+\.\d+ dB", value[1]),
                "invalid_level_readback")
        target = targets[lane]
        require((value[0] - 173) * target > 0
                and abs(round(float(value[1].split()[0]) * 100) - round(target * 100)) <= 15,
                "unexpected_channel_trim")


def load_banks(folder, score, hashes):
    """Use explicit sample paths only for import. Draft is inaccessible during reopen."""
    from . import instruments, runner
    from .storage import publish

    bank = private_dir(folder / "Draft" / "Import")
    result = {}
    for line in score.lines:
        source, evidence = runner.program_files(folder, line)
        zones, record = instruments.load(source, evidence)
        target = private_dir(bank / line.name)
        bound = dict(hashes[line.region])
        for sample in record["samples"]:
            name = sample["name"]
            require(publish(target / name, data(source / name)) == bound[name], "sample_changed")
        payload = instruments.encode(line.name, zones, directory=str(target))
        bound[record["patch"]] = publish(target / record["patch"], payload)
        result[line.region] = bound
    return bank, result


def _work(s, folder, kind, score, path, hashes):
    from . import exchange, logic, locales
    from .storage import publish
    targets = read_json(folder / "levels.json") if kind == "balanced" else {}
    active = {line.region for line in score.lines if not line.muted}
    require(type(targets) is dict and set(targets) <= active and bool(targets) == (kind == "balanced")
            and all(type(v) in (int, float) and -12 <= v <= 6 and abs(v) >= .5
                    for v in targets.values()), "invalid_level_plan")
    s.root = path.parent
    s.package = path
    s.created = False
    s.instruments, s.hashes = load_banks(folder, score, hashes)
    s.titles = {line.region: line.name for line in score.lines}
    s.score = score
    s.src = folder / ("Arrangement.mid" if kind != "edits" else "Edit Study.mid")
    require(data(s.src) == midi.smf(score), "input_midi_changed")
    lanes = dict(s.titles)
    s.src = s.root / "Import Layout.mid"
    publish(s.src, midi.host_import(score))
    if score.markers:
        lanes.update({label: None for _, label in score.markers})
    if midi.pickup(score.clock):
        lanes[midi.LEAD] = None
    s.meta = dict(lanes=lanes, digest=digest(s.src),
                  clock=dict(tempi=score.clock.tempi, bars=len(score.clock.tempi),
                             endtick=score.clock.end, end=score.clock.starts[-1]))
    s.log("initial", dict(kind=kind, pid=s.pid, midi=s.meta["digest"]))
    try:
        require(logic.front(s.pid), "Logic lost focus")
        s.settings()
        require(logic.front(s.pid), "Logic lost focus")
        s.create(s.src)
        if midi.pickup(score.clock):
            locales.cut_lead(s)
            s.probe("after cut_lead")
        if score.markers:
            locales.markers(s)
            s.probe("after markers")
        locales.remove_empty(s)
        s.probe("after remove_empty")
        saved_levels = exchange.install(s, targets)
        s.probe("after exchange.install")
        layout = locales.assemble(s)
        s.probe("after assemble")
        baseline = project_mutes(score, kind)
        s.set_mutes(baseline)
        s.probe("after set_mutes")
        s.save_as(path, True)
        require(s.path == path and s.doc(s.project()) == path, "saved_path_changed")
        before = complete_export(s, "saved", baseline)
        s.restore_collection()
        s.close()
        initial = proof.package(path, score, hashes)
        put_json(s.root / "package.json", initial)
        s.created = False
        with detached(folder):
            s.settings()
            s.reopen(path)
            require(s.doc(s.project()) == path and s.mute_state() == baseline, "unexpected_project")
            require(locales.verify_headers(s) == layout, "reopen_layout_changed")
            membership = locales.verify_members(s)
            reopened_levels = {}
            for lane, title in s.titles.items():
                exchange.browser(s, False)
                s.focus(lane)
                exchange.verify_strip(s, lane, title, reopened_levels)
            verify_levels(score, targets, saved_levels, reopened_levels)
            after = complete_export(s, "reopened", baseline)
            require(before == after, "midi_changed")
            require(s.mute_state() == baseline, "mix_mutes_changed")
            from .runner import premaster
            depth = "32비트 부동소수" if kind != "edits" and premaster(folder) else "24비트"
            s.bounce("Mix", depth=depth)
            if kind != "edits":
                for lane, title in s.titles.items():
                    s.set_mutes({name: name != lane for name in s.titles})
                    s.bounce(title, depth=depth)
                for label, regions in stem_passes(score).items():
                    s.set_mutes({name: name not in regions for name in s.titles})
                    s.bounce(label, depth=depth)
                for label, muted in minus_one(s.root, score).items():
                    s.set_mutes({name: name in muted for name in s.titles})
                    s.bounce(label, depth=depth)
                s.set_mutes({name: True for name in s.titles})
                s.bounce("Silence", depth=depth)
                s.set_mutes(baseline)
            s.restore_output()
            s.close()
        final = proof.package(path, score, hashes)
        require(final["mediaDigest"] == initial["mediaDigest"] and
                final["projectData"] == initial["projectData"], "saved_data_changed")
        logic.clear_host(s.ax)
        evidence = outputs(s.root, score, kind)
        put_json(s.root / "host.json", dict(completed=True, targets=targets, mutes=baseline, initial=initial, final=final,
                                           savedLevels=saved_levels, reopenedLevels=reopened_levels,
                                           export=after, evidence=evidence, headers=layout, groups=membership,
                                           reopenedWithBankDetached=True))
    finally:
        # Never issue a general close, a blanket discard, or a click on an
        # unknown window. The AX owner and the saved path must both match.
        if not getattr(s, "lost_front", False):
            if s.own and s.created and s.path != path and not s.package.exists() and s.in_project():
                # Preserve a failed import under its own name before relinquishing
                # the desktop. Never discard an untitled document by title alone.
                locales.draft(s)
                s.save_as(s.root / "Unfinished Arrangement.logicx")
                s.restore_collection()
                s.close()
            if s.own and s.path == path and s.in_project() and s.doc(s.own) == path:
                s.restore_output()
                s.restore_collection()
                s.close()
            if not s.own and not s.windows():
                s.revert_policy()


def one_session(folder, kind, attempt, *, monitor=None):
    from Scripts.verify.live import exclusive, cfbridge
    from AppKit import NSRunningApplication
    from . import logic
    from .runner import revision
    require(kind in ("arrangement", "balanced", "edits"), "bad_session")
    base = private_dir(check_dir(folder))
    require(read_json(folder / "settings.json") == revision(), "settings_changed")
    score = read_score(folder)
    title = read_json(folder / "request.json")["project"]
    from .storage import display
    require(display(title, 110) == title and title.endswith(" - Instrumental Rebuild v01"), "invalid_name")
    if kind == "edits":
        score, _ = probe.study(score, read_json(folder / "edit.json"))
        title = "Instrument Editing Study"
    hashes = proof.expected(folder, score)
    env = {}
    with exclusive.claim("instrumental score reconstruction", 45, env) as held:
        require(held, "live_lane_busy")
        check_owner()
        require(logic.available() and logic.idle() >= 120, "host_busy")
        app = logic.one(NSRunningApplication.runningApplicationsWithBundleIdentifier_("com.apple.logic10"),
                        "running Logic")
        ax = cfbridge.AX(app.processIdentifier(), messaging_timeout_s=1.8)
        logic.base, logic.owner = base, check_owner
        try:
            require(ax.ax.AXIsProcessTrusted(), "accessibility_required")
            logic.clear_host(ax)
            logic.preflight(app.processIdentifier())
            require(attempt.isascii() and attempt.isdecimal(), "unsafe_attempt")
            root = private_dir(check_dir(folder / "Host" / kind / attempt))
            require(not any(root.iterdir()), "host_attempt_exists")
            from contextlib import nullcontext
            with monitor(app.processIdentifier(), kind) if monitor else nullcontext() as budget:
                def check():
                    check_owner()
                    if budget is not None:
                        budget.check()
                logic.owner = check
                from .storage import Preferences
                session = logic.Session(app, ax)
                session.preferences = Preferences(base.parents[1])
                _work(session, folder, kind, score, root / (title + ".logicx"), hashes)
        finally:
            logic.base = logic.owner = None
            ax.close()


if __name__ == "__main__":
    from .storage import Refuse
    try:
        one_session(Path(sys.argv[1]), sys.argv[2], sys.argv[3])
    except Refuse as exc:
        if str(exc) == "system_events_unavailable":
            raise SystemExit(77) from None
        raise
