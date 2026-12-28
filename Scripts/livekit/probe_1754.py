#!/usr/bin/env python3
"""Bind the shared populated project, detach staging and listen to both isolated oscillators."""
if __package__:
    from .probe_1752 import run
else:
    from probe_1752 import run
from Scripts.score_project import populated as project
from Scripts.score_project.diagnostic import check_zones
from Scripts.score_rebuild import locales, proof, unattended
from Scripts.score_rebuild.storage import private_dir, put_json, require
from Scripts.score_rebuild_roundtrip import aligned_export, wire_difference
import soundfile as sf


def diagnostics(folder):
    readings = {}
    for name, stereo in (("Split", True), ("Center", False)):
        audio, rate = sf.read(folder/(name + ".wav"), always_2d=True)
        readings[name] = check_zones(audio, rate, stereo=stereo)
    return readings


def mislabeled(folder, score):
    from Scripts.score_rebuild import instruments, runner
    bad = private_dir(folder/"Wrong")
    private_dir(bad/"Draft")
    voices = {line.name: line for line in score.lines}
    for name, line in voices.items():
        source = voices["Center"] if name == "Split" else line
        zones, _ = instruments.load(*runner.program_files(folder, source))
        instruments.save(name, zones, *runner.program_files(bad, line))
    return bad


def cold(s, live):
    require(not s.own and not s.windows() and not s.policy and not s.output and not s.collection
            and live.read_document_count() == 0, "unsafe_restart")
    import live_revisions
    from AppKit import NSRunningApplication
    from Foundation import NSDate, NSRunLoop
    from Scripts.verify.live import cfbridge
    from Scripts.score_rebuild import logic
    logic.check_lock()
    old = s.pid
    live_revisions.restart()
    logic.check_lock()

    def running():
        # Right after a start the launch services can have no answer about Logic for a moment (LB-230).
        NSRunLoop.currentRunLoop().runUntilDate_(NSDate.dateWithTimeIntervalSinceNow_(.1))
        found = NSRunningApplication.runningApplicationsWithBundleIdentifier_("com.apple.logic10")
        return found if len(found) == 1 else None

    app = logic.wait(running, "Logic after its restart", 20)[0]
    pid = app.processIdentifier()
    require(pid != old and live.read_document_count() == 0, "unsafe_restart")
    logic.preflight(pid)
    s.cold_ax = cfbridge.AX(pid, messaging_timeout_s=1.8)
    logic.Session.__init__(s, app, s.cold_ax)


def bind(s, live, folder, hashes, passed, source, aligned, plan, headers, markers, capture=None):
    s.probe_point = "mislabeled-load-rejected"
    s.trace("bind deliberately mislabeled samples")
    home = s.root
    score = s.score
    s.meta["clock"] = dict(tempi=score.clock.tempi, bars=len(score.clock.tempi),
                           endtick=score.clock.end, end=score.clock.starts[-1])
    from Scripts.score_rebuild.storage import Refuse
    bad = mislabeled(folder, score)
    wrong = proof.expected(bad, score)
    s.root = private_dir(home/"Wrong")
    s.instruments, s.hashes = unattended.load_banks(bad, score, wrong)
    rejected = s.root/"Wrong.logicx"
    try:
        project.bind_copy(s, source, rejected, aligned, plan, headers, hashes)
    except Refuse as error:
        if str(error) != "sample_changed":
            raise
        proof.package(rejected, score, wrong)
    else:
        raise Refuse("wrong_voice_accepted")
    passed.add("mislabeled-load-rejected")
    s.probe_point = "collected-samples"
    s.trace("collect and verify generated samples")
    s.root = private_dir(home/"Binding")
    s.instruments, s.hashes = unattended.load_banks(folder, score, hashes)
    bound = s.root/"Bound.logicx"
    primary, levels, initial = project.bind_copy(s, source, bound, aligned, plan, headers, hashes)
    passed.add("collected-samples")
    s.probe_point = "detached-score-markers-strips"
    bound_copy = project.OpenCopy(s, bound)
    s.trace("cold reopen with staging detached", project=str(bound))
    with unattended.detached(folder), unattended.detached(bad):
        cold(s, live)
        project.reopen(s, bound)
        project.check_strips(s, levels)
        require(locales.positions(s) == markers, "native_markers_changed")
        reopened = project.export(s, "reopened")
        aligned_export(aligned, plan, reopened, titles=s.titles)
        if primary != reopened:
            raise ValueError("export_changed " + wire_difference(primary, reopened))
        passed.add("detached-score-markers-strips")
        s.probe_point = "cold-oscillators"
        if capture:
            s.close()
            capture(s, live, folder, hashes, passed, primary, levels, markers, initial, bound_copy)
        else:
            s.trace("capture isolated oscillator diagnostics")
            frames = round(score.clock.starts[-1]*44100)
            targets = {name: dict(range=[0, frames], tracks=[
                dict(id=r, mute=title != name) for r, title in s.titles.items()]) for name in ("Split", "Center")}
            project.bounce_set(s, s.root, targets)
            put_json(folder/"measurements.json", diagnostics(s.root))
            s.close()
        passed.add("cold-oscillators")
    s.probe_point = "package-preservation"
    s.trace("compare saved music and packaged samples")
    bound_copy.check()
    final = proof.package(bound, score, hashes)
    require(initial["mediaDigest"] == final["mediaDigest"], "samples_changed")
    passed.add("package-preservation")


POINTS = ("mislabeled-load-rejected", "collected-samples", "detached-score-markers-strips", "cold-oscillators",
          "package-preservation")

if __name__ == "__main__":
    raise SystemExit(run(POINTS, bind))
