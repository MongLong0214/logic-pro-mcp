"""Check independent observations between mutations of an owned copy."""
from pathlib import Path

from .diagnostic import check_zones
from .package import file_hash, require


def bind(host, target, instrument, expected, *, stereo):
    """Qualify the generated two-zone probe. Action replies alone prove nothing."""
    path = Path(instrument)
    require(path.is_absolute() and path.suffix == ".exs" and file_hash(path)==expected, "changed_voice")
    fields = ("project","epoch","header","region","strip")
    require(all(target.get(k) is not None for k in fields))
    def confirm():
        state = host.read_focus()
        require(all(state.get(k)==target[k] for k in fields)
                and state.get("inspector")==target["strip"], "focus_changed")
    host.select(target["header"])
    confirm()
    host.load_sampler()
    confirm()
    inserts = host.read_inserts()
    require(inserts.get("instrument") == "Sampler" and inserts.get("active_effects") == [], "unexpected_insert")
    confirm()
    resolved = host.choose_instrument(path)
    require(resolved == path and file_hash(path) == expected, "panel_mismatch")
    confirm()
    host.accept()
    confirm()
    actual = host.loaded()
    require(actual.get("instrument") == "Sampler" and actual.get("name") == path.stem
            and actual.get("file") == path and file_hash(path) == expected, "load_unverified")
    samples, rate = host.diagnostic()
    confirm()
    return check_zones(samples,rate,stereo=stereo)


def verify_reopen(expected, readback):
    require(readback.get("complete") is True and readback.get("staging_available") is False)
    for key in ("project","score","controls","clock","tracks","instruments","markers"):
        require(key in expected and expected[key] is not None and expected[key] == readback.get(key))
    require(readback.get("exported_markers") == expected["markers"], "marker_mismatch")
    require(all(readback.get(key) == [] for key in (
        "audio_regions","external_midi","frozen","hidden","missing_media")), "unverified_playback")
    return True
