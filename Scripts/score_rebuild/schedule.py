"""Local batch processing. Immutable checkpoints are scoped by inputs and the complete release."""
from contextlib import ExitStack, contextmanager
import fcntl
import os
from pathlib import Path
import resource
import multiprocessing
import sys
import time

from . import inventory, probe, proof, qualification, runner, transcribe, unattended, midi
from .storage import (key, digest, data, prepare, private_dir, put_json, read_json,
                      regular, require, Refuse)


def entries(manifest):
    root = manifest.absolute().parent
    rows = read_json(manifest)
    require(type(rows) is list and rows, "empty_manifest")
    for item in rows:
        if (type(item) is not dict or set(item) not in ({"mix", "stems"}, {"mix", "stems", "midi"})
                or not all(type(x) is str and x and "\x00" not in x for x in item.values())):
            yield None
        else:
            yield tuple(root / item[k] for k in ("mix", "stems", "midi") if k in item)


@contextmanager
def lease(folder):
    path = folder / ".worker"
    flags = os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK
    with os.fdopen(os.open(path, flags, 0o600), "r+b") as handle:
        st = regular(path)
        require(st.st_nlink == 1 and st.st_uid == os.getuid() and os.path.samestat(st, os.fstat(handle.fileno())),
                "unsafe_worker")
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as exc:
            raise Refuse("job_already_running") from exc
        yield


def peak_bytes():
    factor = 1 if sys.platform == "darwin" else 1024
    return factor * max(resource.getrusage(who).ru_maxrss for who in (resource.RUSAGE_SELF, resource.RUSAGE_CHILDREN))


def _host(folder, kind):
    require(kind in ("arrangement", "balanced", "edits"), "bad_session")
    parent = private_dir(private_dir(folder / "Host") / kind)
    receipts = []
    for child in parent.iterdir():
        require(child.name.isascii() and child.name.isdecimal() and child.is_dir()
                and not child.is_symlink(), "unsafe_host_attempt")
        if os.path.lexists(child / "host.json"):
            receipts.append(private_dir(child))
    require(len(receipts) <= 1, "ambiguous_host")
    if receipts:
        path = receipts[0]
    else:
        path = parent / str(time.time_ns())
        path.mkdir(mode=0o700)
        unattended.launch(folder, kind, path.name)
        private_dir(path)
    result = read_json(path / "host.json")
    require(result["completed"] is True and result["reopenedWithBankDetached"] is True, "incomplete_host")
    return path, result


def routing(score, receipt):
    """Recheck cached readback against the score, including stack order and membership."""
    from .locales import header_order, sections
    headers = receipt.get("headers")
    expected = [list(pair) for pair in header_order(score)]
    require(headers == expected and all(type(row[1]) is bool for row in headers),
            "unverified_track_order")
    require(receipt.get("groups") == sections(score), "unverified_stack_membership")
    return dict(headers=headers, groups=receipt["groups"])


def corrections(report):
    """Only retry a level-only failure within the channel fader's useful range."""
    if report["failures"] != ["track_level_mismatch"]:
        return {}
    changes = {}
    for row in report["lines"]:
        if row["muted"]:
            continue
        error = row["levelErrorDb"]
        if not -6 <= error <= 12:
            return {}
        if abs(error) > .5:
            changes[row["region"]] = round(-error, 2)
    return changes


def audit_mix(folder, lines, report, headroom=True):
    """Compare the reopened stereo output with the sum of its active post-fader solos.
    All files are 24-bit PCM, or all 32-bit float (pre-master bounces, which may exceed full scale: headroom=False,
    the post-master mix is checked separately)."""
    import numpy as np
    import soundfile as sf
    from .storage import reading

    with ExitStack() as stack:
        def stream(name):
            handle = stack.enter_context(reading(folder / (name + ".wav")))
            return stack.enter_context(sf.SoundFile(handle))

        mix = stream("Mix")
        solos = [stream(line.name) for line in lines if not line.muted]
        require(solos and mix.frames > 0 and all(
            f.format.startswith("WAV") and f.channels == 2 and f.frames == mix.frames
            and f.samplerate == mix.samplerate == 44100
            and f.subtype == mix.subtype in ("PCM_24", "FLOAT") for f in [mix, *solos]), "inconsistent_render_clock")
        peak = residual = 0.
        for offset in range(0, mix.frames, 65536):
            count = min(65536, mix.frames - offset)
            block = mix.read(count, dtype="float64")
            require(len(block) == count, "short_track_render")
            peak = max(peak, float(np.max(np.abs(block))))
            for solo in solos:
                samples = solo.read(count, dtype="float64")
                require(len(samples) == count, "short_track_render")
                block -= samples
            residual = max(residual, float(np.max(np.abs(block))))
    report.update(mixPeak=peak, mixResidualPeak=residual)
    if headroom and peak >= .99999:
        report["failures"].append("mix_headroom")
    # Allow one quantization step per independently rounded PCM stream.
    if residual > (1 + len(solos)) * 2 ** -23:
        report["failures"].append("nonadditive_output")


def arrangement(song, folder, score, refs, assets, kind, targets):
    full, result = _host(folder, kind)
    require(result["targets"] == targets, "level_request_changed")
    unattended.verify_levels(score, targets, result.get("savedLevels"), result.get("reopenedLevels"))
    require(result["mutes"] == unattended.project_mutes(score, "arrangement"), "arrangement_mutes")
    title = read_json(folder / "request.json")["project"]
    project = full / (title + ".logicx")
    current = proof.package(project, score, assets)
    require(current["mediaDigest"] == result["final"]["mediaDigest"]
            and current["projectData"] == result["final"]["projectData"], "project_changed")
    require(result["evidence"] == unattended.outputs(full, score, "arrangement"), "render_changed")
    report = qualification.score_card(song, score, refs, full / "saved.mid", full / "reopened.mid",
                                      [full / (line.name + ".wav") for line in score.lines])
    silence = inventory.audio(full / "Silence.wav")
    require(silence.peak < .00001, "unexpected_audio_path")
    if report["reopen"]["markersInExport"] != len(score.markers):
        report["failures"].append("missing_arrangement_markers")
    if song.supplied:
        audit_mix(full, score.lines, report, headroom=not runner.premaster(folder))
        if runner.premaster(folder) and report["mixPeak"] < 0.97:
            report["failures"].append("premaster_mismatch")
    report.update(channelLevels=result["reopenedLevels"],
                  routing=dict(arrangement=routing(score, result)), package=current,
                  project=project.name, silence=silence.peak, host=dict(arrangement=str(full.relative_to(folder))))
    return full, report


def level_pass(song, folder, score, refs, assets):
    full, report = arrangement(song, folder, score, refs, assets, "arrangement", {})
    targets = corrections(report) if song.supplied else {}
    if targets:
        put_json(folder / "initial-audit.json", report)
        put_json(folder / "levels.json", targets)
        full, report = arrangement(song, folder, score, refs, assets, "balanced", targets)
        report["correctionDb"] = targets
    return full, report


def native(song, folder, score, refs):
    assets = proof.expected(folder, score)
    full, report = level_pass(song, folder, score, refs, assets)
    current = report["package"]
    tracks = midi.deliver(score, data(full / "reopened.mid"), folder / "MIDI")
    edits, receipt = _host(folder, "edits")
    study, observations = probe.study(score, read_json(folder / "edit.json"))
    unattended.verify_levels(study, {}, receipt.get("savedLevels"), receipt.get("reopenedLevels"))
    require(receipt["evidence"] == unattended.outputs(edits, study, "edits"), "edit_render_changed")
    edit_project = proof.package(edits / "Instrument Editing Study.logicx", study, assets)
    require(edit_project["projectData"] == receipt["final"]["projectData"]
            and edit_project["mediaDigest"] == current["mediaDigest"], "edit_project_changed")
    edit_export = data(edits / "reopened.mid")
    midi.verify(study, edit_export)
    require(receipt["final"]["mediaDigest"] == current["mediaDigest"], "edit_bank_changed")
    trial = inventory.audio(edits / "Mix.wav")
    checks = probe.measure(inventory.decode(trial, trial.rate), trial.rate, observations)
    report.update(edits=checks, midi=tracks,
                  externalSampleReferences=0, editBounce=trial.sha,
                  editMidi=digest(edits / "reopened.mid"))
    report["failures"].extend("edit_" + item for row in checks for item in row["failures"])
    report["routing"]["edits"] = routing(study, receipt)
    report["host"]["edits"] = str(edits.relative_to(folder))
    put_json(folder / "audit.json", report)
    return "needs_review" if not report["failures"] else "failed_checks"


def process(pair, out, freeze, offline, emit):
    require(pair is not None, "invalid_manifest_row")
    mix, stems = pair[:2]
    base = prepare(out, pair)
    song = inventory.collect(mix, stems)
    if len(pair) == 3:
        from . import refine
        try:
            song = refine.bind(song, pair[2])
        except refine.MissingMidiParts as exc:
            return dict(status="failed", reason=str(exc), missingMidi=exc.missing,
                        belowThresholdWithoutMidi=exc.skipped)
        emit("midi", dict(parts=sum(map(bool, song.supplied)),
                          belowThresholdWithoutMidi=list(song.skipped),
                          missingStem=[p.name for p in song.parts if p.clip is None]))
    fingerprint = key(freeze)
    folder = private_dir(base / fingerprint / song.digest)
    request = dict(input=song.digest, revision=fingerprint,
                   project=song.title + " - Instrumental Rebuild v01")
    with lease(folder):
        put_json(folder / "request.json", request)
        score, preview = runner.prepare(song, folder, freeze, emit)
        song = transcribe.settle(song, read_json(folder / "Score" / "performance.json")["measurements"])
        if song.supplied:
            from dataclasses import replace
            from .storage import publish
            for line in score.lines:
                publish(folder / "Draft MIDI" / (line.region + ".mid"), midi.smf(replace(score, lines=(line,))))
        if not offline:
            inventory.verify(song)
        status = "pending_host" if offline else native(song, folder, score, base / "References")
        inventory.verify(song)
        require(runner.revision() == freeze, "release_changed")
        return dict(status=status, song=song.digest, location=str(folder.relative_to(base)),
                    clips=len(song.parts), programs=len(score.lines), predictedPeak=preview["forecastPeak"])


def _entry(channel, pair, root, freeze, offline):
    with channel:
        try:
            require(runner.revision() == freeze, "release_changed")
            result = process(pair, root, freeze, offline,
                             lambda stage, row: channel.send((stage, row)))
        except Exception as exc:
            reason = str(exc) if isinstance(exc, Refuse) else type(exc).__name__
            result = dict(status="failed", reason=reason)
        result.update(processHighWaterBytes=peak_bytes())
        channel.send((None, result))


def _isolated(row, root, freeze, offline, emit):
    ctx = multiprocessing.get_context("spawn")
    reader, writer = ctx.Pipe(duplex=False)
    worker = ctx.Process(target=_entry, args=(writer, row, root, freeze, offline))
    result = None
    with reader, writer:
        worker.start()
        writer.close()
        try:
            while True:
                stage, item = reader.recv()
                if stage is None:
                    result = item
                    break
                emit(stage, item)
        except EOFError:
            pass
        finally:
            worker.join()
    require(worker.exitcode == 0 and result, "worker_interrupted")
    return result


def run(rows, out, offline=False, emit=lambda *_: None):
    """An item-level rejection does not cancel subsequent songs."""
    out = Path(out).absolute()
    rows = list(rows)
    require(rows, "empty_manifest")
    # Validate every directory relationship before creating files under the output.
    sources = [Path(v).absolute() for row in rows if row for v in row]
    for p in sources:
        source = p.resolve()
        require(not (out == source or out in source.parents or source in out.parents), "unsafe_workspace")
    root = private_dir(out)
    freeze = runner.revision()
    book = private_dir(root / "Attempts" / str(time.time_ns()))
    put_json(book / "settings.json", freeze)
    records = []
    for index, row in enumerate(rows, 1):
        started = time.monotonic()
        try:
            result = _isolated(row, root, freeze, offline, emit)
        except Exception as exc:
            reason = str(exc) if isinstance(exc, Refuse) else type(exc).__name__
            result = dict(status="failed", reason=reason)
        result.update(index=index, elapsedSeconds=time.monotonic() - started)
        put_json(book / ("%04d.json" % index), result)
        emit("result", result)
        records.append(result)
    put_json(book / "results.json", records)
    return records
