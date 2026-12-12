"""Select an immutable reference before any candidate is fitted."""
import contextlib
import json
import tempfile

import numpy as np
import soundfile as sf
from scipy.ndimage import median_filter
from scipy.signal import find_peaks

from .media import (Unavailable, active_windows, copy_to_cache, file_hash, identity, inspect_wav,
                    midi_observation, require, same_format, stable_file)
from .provider import PARTS, VOICE, checkpoint_for


def checked_path(root, media):
    path = root / (media["sha256"] + ".wav")
    require(path.parent == root and path.name == media["file"] and file_hash(path) == media["sha256"],
            "artifact_changed")
    return path


def aligned_sum(root, parts):
    """Never time-shift, scale or downmix. Accumulate at double precision."""
    require(parts)
    first = parts[0]["media"]
    active = [p for p in parts if not p["media"]["silent"]]
    require(active)
    for p in parts:
        same_format(first, p["media"])
    require(len({p["part"] for p in parts}) == len(parts) and
            len({p["media"]["pcm_sha256"] for p in active}) == len(active), "duplicate_part")
    if len(active) == 1:
        return active[0]["media"]
    with contextlib.ExitStack() as stack:
        readers = [stack.enter_context(sf.SoundFile(checked_path(root, p["media"]))) for p in active]
        stream = stack.enter_context(tempfile.TemporaryFile(dir=root))
        with sf.SoundFile(stream, "w", format="WAV", subtype="FLOAT",
                          samplerate=first["rate"], channels=2) as output:
            for offset in range(0, first["frames"], 65536):
                count = min(first["frames"] - offset, 65536)
                block = np.zeros((count, 2))
                for src in readers:
                    samples = src.read(count)
                    require(samples.shape == block.shape, "incomplete_audio")
                    block += samples
                output.write(block)
        stream.seek(0)
        path = copy_to_cache(stream, root, 2**31, ".wav")
    result = inspect_wav(path)
    require(not result["silent"])
    return result


def bounds(media, grid, analysis):
    """Native frame intervals for the capture audit. The score owns the final bar map."""
    rate, frames = media["rate"], media["frames"]
    if grid:
        numerator, denominator = grid["meter"]
        step = 240 * rate * numerator / (grid["tempo"] * denominator)
        require(step >= 1 and frames / step < 100000)
        marks = [round(i * step) for i in range(1, int(frames / step) + 1)]
    else:
        marks = [round(t * rate) for t, position in analysis.get("beats", []) if position == 1]
    return sorted({0, frames, *(p for p in marks if 0 < p < frames)})


def spectral_blocks(inputs, rate, length, size, hop):
    """Centred Hann frames with a bounded working set. Retain both channels."""
    half = size // 2
    window = np.hanning(size)
    scale = 2 / (size * np.sum(window * window))
    for start in range(0, length, hop * 128):
        count = min(128, (length - start + hop - 1) // hop)
        width = (count - 1) * hop + size
        left, right = max(0, start - half), min(length, start - half + width)
        powers = []
        for source in inputs:
            source.seek(left)
            block = np.zeros((width, 2))
            base = left - start + half
            block[base:base+right-left] = source.read(right-left)
            frames = np.lib.stride_tricks.sliding_window_view(block, size, axis=0)[::hop]
            power = np.abs(np.fft.rfft(frames * window))**2 * scale
            power[:, :, [0, -1]] /= 2
            powers.append(power)
        yield start + hop * np.arange(count), powers


def bands(power, rate, size):
    edges = np.ceil(25 * 2**(np.arange(1, 59) / 6) * size / rate).astype(int)
    edges = np.unique(np.r_[0, edges[edges < power.shape[-1]]])
    return np.add.reduceat(power, edges, axis=-1)


def onsets(flux, hop, rate):
    median = median_filter(flux, size=41)
    mad = median_filter(np.abs(flux - median), size=41)
    threshold = np.maximum(median + 3 * mad, 0.08 * flux.max(initial=0))
    return find_peaks(flux, height=threshold, distance=max(1, round(0.03 * rate / hop)))[0] * hop


def pairing(a, b, tolerance):
    i = j = 0
    matched = []
    while i < len(a) and j < len(b):
        if a[i] < b[j] - tolerance:
            i += 1
        elif b[j] < a[i] - tolerance:
            j += 1
        else:
            matched.append((int(a[i]), int(b[j])))
            i += 1
            j += 1
    return matched


def clock_offset(a, b, hits, rate, hop):
    """Look for a better clock without changing either waveform or its score."""
    total = len(a) + len(b)
    if not total or 2 * hits == total:
        return None
    tolerance = round(rate * .020)
    # Both attack sequences lie on the native analysis grid. Check all
    # plausible local delays, using the same one-to-one matching as at zero.
    best = (hits, 0, 0)
    for lag in range(hop, round(rate * .250) + 1, hop):
        if lag <= tolerance:
            continue
        for delta in (-lag, lag):
            matched = pairing(a, b - delta, tolerance)
            residual = sum(abs(x-y) for x, y in matched)
            if (len(matched), -residual) > best[:2]:
                best = (len(matched), -residual, delta)
    if 2 * (best[0] - hits) >= .2 * total:
        return {"offset_frames": best[2], "f1": 2 * best[0] / total}
    return None


def third_activity(source, start, end, rate):
    return next(active_windows(source, start, end, rate), None) is not None


def compare(root, master, observation, limits, voice=None):
    """Audit before fitting. Differences remain visible even for an exact sum reference."""
    for other in [observation] + ([voice] if voice else []):
        same_format(master, other)
    rate, frames = master["rate"], master["frames"]
    require(limits[0] == 0 and limits[-1] == frames and not master["silent"] and not observation["silent"])
    n = len(limits) - 1
    reports = []
    leakage = energy = 0.0
    flux = [[], []]
    last = [None, None]
    hop = max(1, round(rate * 0.005))
    with contextlib.ExitStack() as stack:
        items = [master, observation] + ([voice] if voice else [])
        sources = [stack.enter_context(sf.SoundFile(checked_path(root, item))) for item in items]
        activity = [[third_activity(src, frames * i // 3, frames * (i+1) // 3, rate)
                     for src in sources[:2]] for i in range(3)]
        third_db = []
        for size in (1024, 8192):
            third_error, third_weight = np.zeros(3), np.zeros(3)
            weight = np.zeros(n)
            error = np.zeros(n)
            for centers, powers in spectral_blocks(sources if size == 1024 else sources[:2],
                                                   rate, frames, size, hop):
                a, b = (bands(p, rate, size) for p in powers[:2])
                if size == 1024:
                    for i, power in enumerate((a, b)):
                        magnitude = np.sqrt(power)
                        prev = last[i] if last[i] is not None else np.zeros_like(magnitude[:1])
                        flux[i].append(np.maximum(np.diff(magnitude, axis=0, prepend=prev), 0).sum((1, 2)))
                        last[i] = magnitude[-1:].copy()
                    if voice:
                        m, s, v = powers
                        dominant = (v > 10 * s) & (s > 1e-9) & (m < 0.1 * s)
                        leakage += float(s[dominant].sum())
                        energy += float(s.sum())
                maximum = np.maximum(a, b)
                threshold = np.maximum(1e-9, maximum.max((1, 2), keepdims=True) * 1e-5)
                w = np.where(maximum >= threshold, np.sqrt(maximum), 0)
                delta = 10 * np.log10(np.maximum(a, 1e-10) / np.maximum(b, 1e-10))
                idx = np.searchsorted(limits, centers, side="right") - 1
                third = np.searchsorted([frames // 3, 2 * frames // 3], centers, side="right")
                mass, loss = w.sum((1, 2)), (w * delta**2).sum((1, 2))
                np.add.at(weight, idx, mass)
                np.add.at(error, idx, loss)
                np.add.at(third_weight, third, mass)
                np.add.at(third_error, third, loss)
            third_db.append([float(np.sqrt(e / w)) if w else None for e, w in zip(third_error, third_weight)])
            reports.append(np.sqrt(np.divide(error, weight, out=np.zeros(n), where=weight > 0)).tolist())
    a, b = (onsets(np.concatenate(series), hop, rate) for series in flux)
    pairs = pairing(a, b, round(rate * 0.020))
    missing = len(a) + len(b) - 2 * len(pairs)
    # Detect a version or origin change in any third, not just a global shift.
    thirds, offsets = [], []
    for i in range(3):
        lo, hi = frames * i // 3, frames * (i + 1) // 3
        left, right = (x[(x >= lo) & (x < hi)] for x in (a, b))
        total = len(left) + len(right)
        hits = len(pairing(left, right, round(rate * .020)))
        thirds.append(2 * hits / total if total else None)
        offsets.append(clock_offset(left, right, hits, rate, hop))
    return dict(unmatched=missing, attacks=[len(a), len(b)], thirds=thirds,
                activity=activity, third_db=third_db, offsets=offsets,
                leakage=leakage / max(energy, 1e-18), short_db=reports[0], long_db=reports[1])


def aligned(audit, exact=False):
    if exact:
        return True
    if len(audit.get("activity", [])) != 3 or len(audit["thirds"]) != 3 or audit["leakage"] >= .01:
        return False
    if audit.get("offsets") != [None, None, None]:
        return False
    anchor = False
    for i, (active, hits) in enumerate(zip(audit["activity"], audit["thirds"])):
        if active == [False, False]:
            continue
        if active != [True, True]:
            return False
        if hits is None:
            # A stationary section needs independent evidence in both windows.
            windows = audit.get("third_db", [])
            if len(windows) != 2 or not all(len(d) == 3 and d[i] is not None and d[i] <= 3 for d in windows):
                return False
        elif hits < .5:
            return False
        else:
            anchor = True
    return anchor


def reject_voice_copy(root, voices, parts):
    """Detect duplicated voices and gain-scaled copies, including inverted polarity."""
    voices = [item for item in voices if not item["media"]["silent"]]
    parts = [item for item in parts if not item["media"]["silent"]]
    if len(voices) > 1 and parts:
        # The omitted lanes of a single take may jointly reproduce a target
        # even when no individual lane has a high enough correlation.
        voices.append({"media": aligned_sum(root, voices)})
    for vocal in voices:
        for part in parts:
            require(vocal["media"]["pcm_sha256"] != part["media"]["pcm_sha256"])
    if not voices or not parts:
        return
    with contextlib.ExitStack() as stack:
        inputs = [stack.enter_context(sf.SoundFile(checked_path(root, p["media"]))) for p in voices + parts]
        frames, rate = inputs[0].frames, inputs[0].samplerate
        for offset in range(0, frames, rate):
            data = np.stack([reader.read(rate) for reader in inputs])
            for i in range(0, data.shape[1], max(1, round(rate / 10))):
                block = data[:, i:i+round(rate/10), :]
                if len(block[0]) < 0.05 * rate:
                    continue
                power = (block**2).sum((1, 2))
                live = power >= block.shape[1] * 2 * 10**-7.5
                normalized = block.reshape(len(inputs), -1) / np.sqrt(np.maximum(power[:, None], 1e-16))
                cross = np.einsum("ij,kj->ik", normalized[:len(voices)], normalized[len(voices):])
                both = live[:len(voices), None] & live[None, len(voices):]
                require(not np.any(both & (np.abs(cross) >= 0.95)))


def valid_parts(parts, epoch):
    require(parts and all(p["epoch"] == epoch for p in parts), "version_mismatch")
    require(len({p["part"] for p in parts}) == len(parts), "duplicate_part")
    active = [p for p in parts if not p["media"]["silent"]]
    require(active and all(p["role"] != "voice" and p["media"]["peak"] < 1 for p in active))
    require(len({p["media"]["pcm_sha256"] for p in active}) == len(active), "duplicate_source")
    return active


def usable_takes(root, epoch, entries, required):
    table = {(e["take"], e["part"]): e for e in entries}
    require(len(table) == len(entries), "duplicate_part")
    for take in (1, 2):
        selected, voices = [], []
        for name in PARTS["twelve"]:
            item = table.get((take, name)) or table.get((3 - take, name))
            if item:
                (voices if name in VOICE else selected).append(item)
        if len(selected) != len(PARTS["twelve"]) - len(VOICE):
            continue
        try:
            active = valid_parts(selected, epoch)
            observation = aligned_sum(root, selected)
            reject_voice_copy(root, voices, active + [{"media": observation}])
        except Unavailable as exc:
            if str(exc) not in ("reference_unresolved", "duplicate_source", "duplicate_part"):
                raise
            continue
        if set(required).issubset({item["part"] for item in active}):
            yield take, selected, voices, active, observation


def mix_options(root, finished, epoch, entries, paired, limits, original=None, *, required=()):
    """Keep each take intact, replacing only missing whole parts from its sibling."""
    require(not finished["silent"], "version_mismatch")
    if callable(paired):
        # Only dispatch the second operation if at least one entire instrument
        # selection already satisfies the same viability checks used for ranking.
        require(next(usable_takes(root, epoch, entries, required), None))
        paired = paired()
    require(len({e["id"] for e in entries + paired}) == len(entries) + len(paired), "duplicate_source")
    for group in (entries, paired):
        require(len({e["group"] for e in group}) <= 1 and
                len({(e["take"], e["part"]) for e in group}) == len(group), "version_mismatch")
        for e in group:
            same_format(finished, e["media"])
    require(all(e["epoch"] == epoch and e["source_sha"] == finished["sha256"]
                for e in entries + paired), "version_mismatch")
    choices = []
    clocks = {}

    def synchronization(parts):
        key = tuple(part["media"]["pcm_sha256"] for part in parts)
        if key not in clocks:
            rendered = aligned_sum(root, parts)
            report = compare(root, finished, rendered, limits)
            clocks[key] = report if aligned(report, finished["pcm_sha256"] == rendered["pcm_sha256"]) else None
        return clocks[key]

    for take, selected, voices, active, observation in usable_takes(root, epoch, entries, required):
        candidates = [(0, original)] if original else [
            (e["take"], e["media"]) for e in paired
            if e["part"] == "instrumental" and not e["media"]["silent"]]
        for master_take, master in candidates:
            if master["peak"] >= 1:
                continue
            witnesses = [v for v in voices if not v["media"]["silent"]]
            independent = [v for v in paired if v["part"] == "vocals" and
                           v["take"] == master_take and not v["media"]["silent"]]
            if not original and not (witnesses or independent):
                continue
            # Use one vocal estimate. Sibling takes must never be layered.
            vocal = aligned_sum(root, independent or witnesses) if not original else None
            try:
                # The selected sum can reproduce a voice distributed across
                # several parts, even when every individual lane is distinct.
                reject_voice_copy(root, witnesses, [{"media": master}])
                reject_voice_copy(root, independent, active + [{"media": observation}, {"media": master}])
            except Unavailable as exc:
                if str(exc) == "reference_unresolved":
                    continue
                raise
            # Agreement between two shifted derivatives says nothing about
            # their origin. Reconstruct each full signal on the source clock.
            try:
                source = synchronization(selected + (witnesses or independent))
                paired_source = synchronization([dict(part="instrumental", media=master)] +
                                                (independent or witnesses)) if master_take else None
            except Unavailable as exc:
                if str(exc) in {"duplicate_part", "reference_unresolved"}:
                    continue
                raise
            if source is None or (master_take and paired_source is None):
                continue
            result = compare(root, master, observation, limits, vocal)
            result["synchronization"] = dict(parts=source, paired=paired_source)
            if not aligned(result, master["pcm_sha256"] == observation["pcm_sha256"]):
                continue
            score = (result["unmatched"], result["leakage"], max(result["short_db"]),
                     max(result["long_db"]), take, master_take)
            provenance = {}
            if master_take:
                chosen = next(e for e in paired if e["take"] == master_take and e["part"] == "instrumental")
                provenance = {key: chosen[key] for key in ("group", "id", "take")}
            choices.append((score, dict(parts=selected, mix=master, lineage=provenance,
                                        reference_class="matched_original" if original else "matched_separation",
                                        audit=result)))
    require(choices)
    return min(choices, key=lambda choice: choice[0])[1]


def studio_mix(root, full, parts, epoch, limits, original=None):
    voices = [p for p in parts if p["role"] == "voice"]
    selected = [p for p in parts if p["role"] != "voice"]
    active = valid_parts(selected, epoch)
    require(all(p["epoch"] == epoch for p in parts), "version_mismatch")
    observation = aligned_sum(root, selected)
    targets = [observation] + ([original] if original else [])
    reject_voice_copy(root, voices, active + [{"media": m} for m in targets])
    result = {}
    if full:
        rendered = aligned_sum(root, parts)
        timing = compare(root, full, rendered, limits)
        require(aligned(timing, full["pcm_sha256"] == rendered["pcm_sha256"]), "version_mismatch")
        result["synchronization"] = timing
    if not voices:
        require(full or original)
        if original is None:
            original = full
    master = original or observation
    require(not master["silent"])
    if original:
        require(master["peak"] < 1)
        report = compare(root, original, observation, limits)
        require(aligned(report, original["pcm_sha256"] == observation["pcm_sha256"]))
        result["instrumental"] = report
    else:
        # A mathematical sum can exceed unity even with unclipped lanes.
        # Preserve every float. This target may be ineligible for a fixed
        # point chain. It is never silently limited or normalized.
        result["sum_pcm_sha256"] = observation["pcm_sha256"]
        result["over_unity"] = observation["peak"] > 1
    return dict(parts=selected, mix=master, lineage={}, audit=result,
                reference_class="matched_original" if original else "matched_stem_sum")


def read_record(path):
    require(path.is_file(), "artifact_changed")
    sig = stable_file(path)
    record = json.loads(path.read_bytes())
    marker = checkpoint_for(path)
    require(isinstance(record, dict) and record and marker and "pending" not in marker
            and marker["digest"] == identity(record)
            and stable_file(path) == sig, "artifact_changed")
    return record


def check_provenance(root, job_key, plan):
    def download(source, media):
        key = identity(dict(id=source, format="wav"))
        record = read_record(root / ("audio_download-" + key + ".json"))
        require(record.get("source") == source and record.get("asset") == media, "artifact_changed")

    source = plan["source"]
    if plan["full"]:
        download(source, plan["full"])
    if plan["master_id"]:
        download(plan["master_id"], plan["mix"])
    if plan["archive"]:
        studio = read_record(root / ("studio-" + job_key + ".json"))
        require(studio.get("version") == plan["epoch"] and studio.get("source") == source
                and studio.get("archive") == plan["archive"] and studio.get("download")
                and studio["download"] not in studio["previous"] and not studio.get("invalidated")
                and len(studio["marks"]) == 4 and all(identity(m) == plan["epoch"] for m in studio["marks"]),
                "version_mismatch")
        return

    def group(mode):
        key = identity(dict(id=source, mode=mode))
        state = read_record(root / ("stems-" + key + ".json"))
        require(state.get("status") in {"partial", "complete"} and state.get("mode") == mode
                and state.get("source") == source and state.get("source_sha") == plan["full"]["sha256"],
                "artifact_changed")
        return state

    stems = group("twelve")
    for part in plan["parts"]:
        require(part["group"] == stems["group"] and any(
            all(part.get(k) == row[k] for k in ("id", "take", "group", "source", "source_sha", "mode", "part"))
            for row in stems["entries"]), "artifact_changed")
        download(part["id"], part["media"])
    if plan["reference_class"] == "matched_separation":
        target = plan["lineage"]
        pair = group("two")
        require(target["group"] == pair["group"] and any(
            row["part"] == "instrumental" and row["id"] == target["id"] and row["take"] == target["take"]
            for row in pair["entries"]), "artifact_changed")
        download(target["id"], plan["mix"])


def validate_plan(root, job_key, plan, *, selecting=False):
    """Cross-check a receipt with the independent pre-transcription job records."""
    selection = read_record(root / ("selection-" + job_key + ".json"))
    intent = read_record(root / ("intent-" + job_key + ".json"))
    require(intent.get("request") == plan.get("request") and
            intent.get("selection") == selection.get("key") == identity(selection["plan"]),
            "reference_changed")
    # Only local evidence and provider MIDI are appended after selection.
    additions = {"observation", "midi", "midi_failure"}
    stripped = [dict((k, v) for k, v in p.items() if k not in additions) for p in plan["parts"]]
    require(identity(dict(plan, parts=stripped)) == selection["key"], "reference_changed")
    target = plan["reference_class"]
    require(target in ("matched_original", "matched_stem_sum", "matched_separation"))
    parts, mix = plan["parts"], plan["mix"]
    active = valid_parts(parts, plan["epoch"])
    check_provenance(root, job_key, plan)
    checked = {}
    for media in [mix, plan["full"]] + [p["media"] for p in parts]:
        if media is None:
            continue
        same_format(mix, media)
        digest = media["sha256"]
        if digest not in checked:
            checked[digest] = inspect_wav(checked_path(root, media))
        require(checked[digest] == media, "artifact_changed")
    over_unity = checked[mix["sha256"]]["peak"] > 1
    require(plan["over_unity"] is over_unity, "reference_changed")
    if plan["archive"]:
        archive = root / (plan["archive"] + ".zip")
        require(archive.parent == root and file_hash(archive) == plan["archive"], "artifact_changed")
    if selecting:
        require(identity(plan) == selection["key"], "reference_changed")
        return

    summary = dict(digest=identity(plan), reference_class=target, over_unity=over_unity,
                   active=len(active), inactive=len(parts)-len(active), midi_files=0,
                   provider_notes=0, local_observations=0, rendered_midi_lanes=0)
    for part in parts:
        if part["media"]["silent"]:
            require(additions.isdisjoint(part), "artifact_changed")
            continue
        key = part.get("observation")
        require(isinstance(key, str), "artifact_changed")
        local = read_record(root / ("observation-" + identity(key) + ".json"))
        require(identity(local) == key and local["source"] == part["media"]["pcm_sha256"]
                and local["rate"] == mix["rate"] and (local["attacks"] or local["spans"] or local["notes"]),
                "artifact_changed")
        summary["local_observations"] += 1
        if "index" in part:
            require({"id", "midi", "midi_failure"}.isdisjoint(part), "artifact_changed")
            if part["role"] == "midi":
                summary["rendered_midi_lanes"] += 1
            continue
        require("id" in part and ("midi" in part) != ("midi_failure" in part), "artifact_changed")
        if "midi" in part:
            smf = part["midi"]
            path = root / (smf["sha256"] + ".mid")
            require(path.parent == root and midi_observation(path, smf["counts"]) == smf, "artifact_changed")
            source = part["id"]
            owner = read_record(root / ("audio_midi-" + identity(dict(id=source)) + ".json"))
            require(owner.get("source") == source and owner.get("asset") == smf, "artifact_changed")
            summary["midi_files"] += 1
            summary["provider_notes"] += sum(smf["counts"])
    return dict(summary, rate=mix["rate"], channels=mix["channels"], frames=mix["frames"],
                checked_wavs=len(checked), mix_pcm_sha256=mix["pcm_sha256"])


def validate_receipt(root, job_key, receipt):
    plan = receipt["plan"]
    require(identity(plan) == receipt["digest"], "reference_changed")
    summary = validate_plan(root, job_key, plan)
    intent = read_record(root / ("intent-" + job_key + ".json"))
    require(intent.get("complete") == summary["digest"] == identity(intent.get("publication")),
            "reference_changed")
    return summary


def freeze(provider, job, plan):
    """Revalidate the frozen decisions and the actual artifacts before publication."""
    digest = identity(plan)
    key = identity(job)
    with provider.transaction("reference", job) as (state, commit):
        if state:
            require(state.get("digest") == digest, "reference_changed")
            validate_receipt(provider.root, key, state)
        else:
            validate_plan(provider.root, key, plan)
            with provider.transaction("intent", job) as (intent, save):
                if "complete" in intent:
                    require(intent["complete"] == digest == identity(intent.get("publication")),
                            "reference_changed")
                else:
                    intent.update(complete=digest, publication=plan)
                    save()
            state.update(digest=digest, plan=plan)
            commit()
    return {"digest": digest, **plan}
