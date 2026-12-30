"""Check independent observations between mutations of an owned copy."""
from collections.abc import Mapping
from hashlib import sha256
import math
from pathlib import Path

from .diagnostic import check_zones
from .package import file_hash, require


def _identity(value):
    return (type(value) is int and value >= 0) or (
        isinstance(value, str) and bool(value.strip())
    )


def bind(host, target, instrument, expected, *, stereo):
    """Qualify a two-zone probe on the same project, track and instrument."""
    require(type(stereo) is bool, "invalid_diagnostic")
    require(isinstance(instrument, (str, Path)), "changed_voice")
    path = Path(instrument)
    require(path.is_absolute() and path.suffix == ".exs"
            and expected != sha256(b"").hexdigest() and file_hash(path) == expected,
            "changed_voice")
    fields = ("project", "epoch", "header", "region", "strip")
    require(isinstance(target, Mapping) and all(_identity(target.get(k)) for k in fields))
    # Keep the requested identities even when an adapter reuses a mutable selection.
    pinned = {k: target[k] for k in fields}

    def confirm(*, before_selection=False):
        state = host.read_focus()
        keys = ("project", "epoch") if before_selection else fields
        require(isinstance(state, Mapping)
                and all(type(state.get(k)) is type(pinned[k]) and state[k] == pinned[k] for k in keys),
                "focus_changed")
        if not before_selection:
            require(type(state.get("inspector")) is type(pinned["strip"])
                    and state["inspector"] == pinned["strip"], "focus_changed")

    def inserts():
        state = host.read_inserts()
        require(isinstance(state, Mapping) and state.get("instrument") == "Sampler"
                and state.get("active_effects") == [], "unexpected_insert")
        confirm()

    def loaded():
        confirm()
        state = host.loaded()
        require(isinstance(state, Mapping) and state.get("instrument") == "Sampler"
                and state.get("name") == path.stem and state.get("file") == path
                and file_hash(path) == expected, "load_unverified")
        confirm()
        inserts()

    confirm(before_selection=True)
    host.select(pinned["header"])
    confirm()
    host.load_sampler()
    confirm()
    inserts()
    resolved = host.choose_instrument(path)
    require(resolved == path and file_hash(path) == expected, "panel_mismatch")
    confirm()
    host.accept()
    loaded()
    samples, rate = host.diagnostic()
    loaded()
    return check_zones(samples, rate, stereo=stereo)


def _same_value(expected, observed):
    """MIDI positions and track IDs must not compare equal to UI checkboxes."""
    if type(expected) is not type(observed):
        return False
    if isinstance(expected, (list, tuple)):
        return len(expected) == len(observed) and all(
            _same_value(a, b) for a, b in zip(expected, observed)
        )
    if isinstance(expected, dict):
        keys = {(type(key), key) for key in expected}
        return keys == {(type(key), key) for key in observed} and all(
            _same_value(value, observed[key]) for key, value in expected.items()
        )
    return expected == observed


def _provided(item):
    """Reject missing records even if both observations have the same gap."""
    if isinstance(item, str):
        return bool(item.strip())
    if isinstance(item, dict):
        return bool(item) and all(
            _provided(key) and _provided(value) for key, value in item.items()
        )
    if isinstance(item, (list, tuple)):
        return bool(item) and all(_provided(value) for value in item)
    if type(item) is float:
        return math.isfinite(item)
    return type(item) in (int, bool)


def _tracks(rows):
    """Use stable IDs. A repeated display label is not an ambiguous selection."""
    require(isinstance(rows, (list, tuple)) and rows, "missing_tracks")
    seen = set()
    for row in rows:
        key = row.get("id") if isinstance(row, Mapping) else row
        require(_identity(key) and key not in seen, "ambiguous_track")
        seen.add(key)


def verify_reopen(expected, readback):
    require(isinstance(expected, Mapping) and isinstance(readback, Mapping))
    require(readback.get("complete") is True and readback.get("staging_available") is False)
    for key in ("project", "score", "controls", "clock", "tracks", "instruments", "markers"):
        value = expected.get(key)
        # Empty marker or controller lists are meaningful on an explicitly bare score.
        bare = key in ("markers", "controls") and isinstance(value, (list, tuple)) and not value
        require(isinstance(value, (str, list, tuple, dict)) and (bare or _provided(value)))
        require(_same_value(value, readback.get(key)))
    _tracks(expected["tracks"])
    require(_same_value(expected["markers"], readback.get("exported_markers")), "marker_mismatch")
    require(all(readback.get(key) == [] for key in (
        "audio_regions", "external_midi", "frozen", "hidden", "missing_media"
    )), "unverified_playback")
    return True


def verify_package(package, sealed, samples, expected, readback, exchange, marked,
                   helper_slots, before_cleanup, after_cleanup, reopened):
    """Join the closed package seal, staged marker cleanup and disconnected playback reads."""
    from .exchange import verify_exchange
    from .package import check_samples, fingerprint

    require(fingerprint(package) == sealed, "package_changed")
    require(readback.get("project") == str(Path(package).resolve(strict=True)), "project_identity")
    check_samples(package, samples)
    result = verify_exchange(exchange, marked, helper_slots, before_cleanup=before_cleanup,
                             after_cleanup=after_cleanup, reopened=reopened)
    verify_reopen(expected, readback)
    require(result["reopened"] == readback["score"], "score_changed")
    require(_same_value(reopened.native_markers, readback["markers"]), "marker_mismatch")
    require(fingerprint(package) == sealed, "package_changed")
    return dict(result, package=sealed)
