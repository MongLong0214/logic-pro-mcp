#!/usr/bin/env python3
"""Capture two strict PCM matrices, including a second project stripped only of notes."""
from functools import partial
from probe_1752 import run
from probe_1754 import bind, diagnostics, POINTS
from Scripts.score_bounces.revision import score_pair
from Scripts.score_rebuild_roundtrip import wire_difference
from Scripts.score_project import populated as project
from Scripts.score_rebuild import locales, proof
from Scripts.score_rebuild.storage import digest, key, put_json, require


def capture(s, live, folder, hashes, passed, primary, levels, markers, initial, bound_copy):
    s.probe_point = "controls-without-notes"
    s.trace("delete notes in a separate copy")
    bound_copy.check()
    bound = s.package
    empty = bound.with_name("No Notes.logicx")
    score = s.score
    project.edit_copy(live, bound, empty, project.delete_notes(primary))
    s.activate()
    silent = proof.package(empty, score, hashes)
    require(silent["mediaDigest"] == initial["mediaDigest"], "samples_changed")
    empty_copy = project.OpenCopy(s, empty)
    project.check_empty_state(bound_copy.music, empty_copy.music)
    project.reopen(s, empty)
    project.check_strips(s, levels)
    require(locales.positions(s) == markers, "markers_changed")
    cleared = project.export(s, "no-notes")
    s.close()
    sample = lambda t: round(score.clock.seconds(t)*44100)
    parts = {l.name: dict(tracks=[l.region], spans=[[sample(a), sample(b)] for a,b,_,_ in l.rows])
             for l in score.lines}
    difference = wire_difference(primary, cleared, delete_notes=True)
    require(not difference, "control_mismatch " + difference)
    ids = score_pair(primary, cleared, parts)
    passed.add("controls-without-notes")
    def inputs():
        return key({p.name: digest(p) for p in folder.glob("*.wav")})
    plan = dict(source=digest(folder/"Supplied.mid"), project=initial["projectData"],
                revision=initial["digest"], inputs=inputs(), voices=initial["mediaDigest"],
                parts=parts, bars=[sample(t) for t in score.clock.bars], padding=4410,
                stage="final", gain_db=0, **ids)

    def verify():
        bound_copy.check()
        empty_copy.check()
        require(proof.package(bound, score, hashes)["mediaDigest"] == initial["mediaDigest"]
                and proof.package(empty, score, hashes)["mediaDigest"] == silent["mediaDigest"]
                and inputs() == plan["inputs"], "revision_changed")

    s.probe_point = "two-pcm-matrices"
    s.trace("capture two complete matrices", plan=plan)
    try:
        result = project.matrices(s, bound, empty, plan, levels, verify, deterministic=True,
                                  exports={"score": primary, "empty_score": cleared})
    except ValueError as error:
        if str(error) == "hidden_audio":
            s.probe_point = "both-silences"
        elif str(error) in ("missing_contribution", "nonadditive_output"):
            s.probe_point = "audible-parts-and-removals"
        elif str(error) in ("nondeterministic_output", "repeated_capture"):
            s.probe_point = "sample-repeat"
        raise
    for point in ("two-pcm-matrices", "audible-parts-and-removals", "both-silences", "sample-repeat"):
        s.probe_point = point
        s.trace("verified", measurements=[r["digest"] for r in result["runs"]])
        passed.add(point)
    s.probe_point = "cold-oscillators"
    s.trace("verify oscillator harmonics on both captures")
    readings = [diagnostics(s.root/name) for name in ("first", "second")]
    put_json(folder/"measurements.json", dict(result, diagnostics=readings))


if __name__ == "__main__":
    raise SystemExit(run(POINTS + ("controls-without-notes", "two-pcm-matrices", "audible-parts-and-removals",
                                   "both-silences", "sample-repeat"), partial(bind, capture=capture)))
