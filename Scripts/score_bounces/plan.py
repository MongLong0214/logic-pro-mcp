"""Order isolated PCM captures from a frozen revision on an owned copy."""
from copy import deepcopy
from hashlib import sha256
import json
import math
import os
from pathlib import Path
import re


class RenderError(ValueError):
    """The working copy or its output could not be independently verified."""


def check(test, code="invalid_revision"):
    if not test:
        raise RenderError(code)


def digest(value):
    try:
        raw = json.dumps(value, sort_keys=True, separators=(",", ":"), allow_nan=False)
    except (TypeError, ValueError):
        raise RenderError("invalid_value") from None
    return sha256(raw.encode()).hexdigest()


def _text(value):
    return isinstance(value, str) and value and value.strip() == value and "\0" not in value


def _tracks(plan):
    check(isinstance(plan, dict))
    for field in ("source", "project", "revision", "score", "empty_score", "inputs", "controls", "voices"):
        check(_text(plan.get(field)))
    check(plan["source"] != plan["project"] and plan["score"] != plan["empty_score"])
    bars, padding = plan.get("bars"), plan.get("padding")
    check(isinstance(bars, list) and len(bars) >= 2 and bars[0] == 0
          and all(type(n) is int for n in bars)
          and all(a < b for a, b in zip(bars, bars[1:]))
          and type(padding) is int and 0 < padding < bars[-1])
    gain = plan.get("gain_db")
    check(plan.get("stage") in ("final", "pre_master") and type(gain) in (float, int)
          and (type(gain) is int or math.isfinite(gain)))
    check(plan.get("mix_law", "sum") in ("sum", "shared_processing"))
    parts, tracks = plan.get("parts"), {}
    check(isinstance(parts, dict) and parts)
    paths = {"mix", "muted", "no_notes"}
    for part, desc in parts.items():
        check(_text(part) and re.fullmatch("[A-Za-z0-9_][A-Za-z0-9_-]{0,63}", part))
        key = part.casefold()
        check(not key.startswith("remove-") and key not in paths)
        paths.add(key)
        check(isinstance(desc, dict))
        for field in ("spans", "tracks"):
            check(isinstance(desc.get(field), list) and desc[field])
        for span in desc["spans"]:
            check(isinstance(span, (list, tuple)) and len(span) == 2)
            start, end = span
            check(type(start) is type(end) is int and 0 <= start < end <= bars[-1] - padding)
        for track in desc["tracks"]:
            check(_text(track) and track not in tracks)
            tracks[track] = part
    return tracks


def jobs(plan):
    tracks = _tracks(plan)
    end = plan["bars"][-1]
    parts = set(plan["parts"])
    matrix = [("mix", parts)]
    matrix.extend((p, {p}) for p in plan["parts"])
    matrix.extend(("remove-" + p, parts - {p}) for p in plan["parts"])
    matrix.extend([("muted", set()), ("no_notes", parts)])
    result = {}
    for name, sounding in matrix:
        before_master = name in parts and plan["stage"] == "pre_master"
        result[name] = dict(
            project=plan["project"], revision=plan["revision"], voices=plan["voices"],
            source=plan["source"], inputs=plan["inputs"], controls=plan["controls"],
            score=plan["empty_score" if name == "no_notes" else "score"],
            range=[0, end], cycle=False, gain_db=0 if before_master else plan["gain_db"],
            stage="pre_master" if before_master else "final",
            tracks=[dict(id=t, part=p, mute=p not in sounding) for t, p in tracks.items()],
            format=dict(rate=44100, channels=2, bits=24, container="WAVE", interleaved=True,
                        offline=True, normalize=False, dither=False, tail=False, second_pass=False,
                        import_project=False, import_library=False))
    return result


def _confirmed(host, target):
    observed = deepcopy(host.observe())
    check(isinstance(observed, dict) and isinstance(observed.get("tracks"), list), "target_changed")
    for track in observed["tracks"]:
        check(isinstance(track, dict) and type(track.get("mute")) is bool
              and track.pop("region", None) is track["mute"]
              and track.pop("inspector", None) is track["mute"], "mute_unconfirmed")
    check(digest(target) == digest(observed), "target_changed")


def recover(host, plan, directory):
    from .recovery import restore

    jobs(plan)
    restore(host, deepcopy(plan), Path(directory))


def render(host, plan, directory):
    """The PCM host owns path creation, target-bound UI actions and live readback."""
    from .pcm import inventory, validated_stamp
    from .recovery import begin, discard_partial, owned, restore
    from .revision import confirm_inputs
    from .verify import measure

    frozen = deepcopy(plan)
    matrix = jobs(frozen)
    directory = Path(directory)
    state = deepcopy(host.snapshot())
    owned(state, frozen)
    confirm_inputs(host, frozen)
    directory.mkdir(mode=0o700, exist_ok=False)
    baseline = begin(directory, frozen, state)
    captured = {}
    try:
        for name, target in matrix.items():
            owned(host.snapshot(), frozen)
            path = directory / (name + ".wav")
            host.set_target(deepcopy(target))
            _confirmed(host, target)
            check(inventory(directory, baseline) == captured, "changed_inventory")
            check(not os.path.lexists(path), "existing_output")
            try:
                actual = host.bounce(path)
                check(actual == path, "filename_changed")
                captured[path.name] = validated_stamp(path, frozen["bars"][-1])
            except BaseException:
                # Only the new, reserved output may be incomplete. Check its
                # containing directory and never follow an alias on cleanup.
                discard_partial(path, baseline)
                raise
            _confirmed(host, target)
            check(inventory(directory, baseline) == captured, "changed_inventory")
    except BaseException as capture_error:
        try:
            restore(host, frozen, directory, expected=baseline, snapshot=state)
        except BaseException as restore_error:
            raise restore_error from capture_error
        raise
    else:
        restore(host, frozen, directory, expected=baseline, snapshot=state)
    confirm_inputs(host, frozen)
    check(digest(plan) == digest(frozen), "changed_plan")
    check(inventory(directory) == captured, "changed_inventory")
    return measure(directory, frozen, captured=captured)
