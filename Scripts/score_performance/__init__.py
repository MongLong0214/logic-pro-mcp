"""Align an existing MIDI performance to a verified local audio clock."""
from hashlib import sha256
import json


class InvalidScore(ValueError):
    def __init__(self, code, **detail):
        super().__init__(code)
        self.code = code
        self.detail = detail


def insist(ok, code, **detail):
    if not ok:
        raise InvalidScore(code, **detail)


def digest(value):
    return sha256(json.dumps(value, sort_keys=True, separators=(",", ":"), allow_nan=False).encode()).hexdigest()


def _bar_count(timeline):
    from .timeline import Timeline

    clock = Timeline(timeline["rate"], timeline["frames"], timeline["tempi"],
                     timeline["meters"], timeline["origin"])
    # A pickup and a partial last bar both count. A boundary at the exact
    # end of the audio does not start an additional interval.
    bar = clock.position(clock.end)[0]
    return bar - int(clock.frame(clock.at(bar)) == clock.frames)


def verify_render(manifest, midi, receipt, *, expected_receipt, reference, renders, bars):
    """Require the independently retained score report from a bound render."""
    insist(manifest.get("complete") is True and manifest.get("diagnostics") == [], "incomplete_score")
    insist(sha256(midi).hexdigest() == manifest["sha256"] == receipt["score"], "changed_score")
    insist(digest(receipt) == expected_receipt and receipt.get("alignment") == digest(manifest)
            and receipt["inputs"] == manifest["inputs"],
            "changed_receipt")
    report = receipt["measurement"]
    insist(report["referenceHash"] == reference and report["referenceClass"] == manifest["reference_class"]
            and report["pass"] is True and not report.get("failureCode"), "sound_failed")
    expected = set(manifest["coverage"]) | {"mix"}
    rows = report["comparisons"]
    required_bars = _bar_count(manifest["timeline"])
    insist(type(bars) is int and bars == required_bars and 0 < required_bars <= 100000, "missing_render")
    insist(len(rows) == len(renders) == len(expected)
            and set(renders) == {r["id"] for r in rows} == expected, "missing_render")
    for row in rows:
        insist(row["renderHash"] == renders[row["id"]] and not row["failed"]
                and [bar["number"] for bar in row["bars"]] == list(range(1, required_bars+1))
                and all(not bar["failed"] for bar in row["bars"]), "sound_failed", part=row["id"])
    return expected_receipt
