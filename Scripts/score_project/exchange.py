"""Compare a complete project export with its planned, helper-free exchange score."""
from dataclasses import dataclass
from hashlib import sha256
from struct import error as StructError

from ..score_performance.sequence import compare_export, split_layout
from ..score_performance.wire import inspect_song, payload
from .package import Incomplete, require


@dataclass(frozen=True)
class Observation:
    """A fresh export and two independent host reads, on the export's tick grid."""

    midi: bytes
    native_markers: tuple
    isolated_helper_slots: tuple


def _read(data):
    require(isinstance(data, bytes) and data, "missing_export")
    doc = inspect_song(data)
    split_layout(doc)  # Require an end-of-track event even on identical layouts.
    return doc


def _text(event):
    label = bytes(payload(event["bytes"])).decode("utf-8")
    require(label.strip() and "\x00" not in label, "invalid_marker")
    return label


def _markers(doc):
    events = (event for lane in doc["tracks"] for event in lane)
    rows = [(event["tick"], _text(event)) for event in events if event["bytes"][:2] == [255, 6]]
    require(len(set(rows)) == len(rows), "duplicate_marker")
    return tuple(sorted(rows, key=lambda pair: pair[0]))


def _slots(slots, doc):
    require(isinstance(slots, tuple)
            and all(type(i) is int and 0 < i < len(doc["tracks"]) for i in slots)
            and tuple(sorted(set(slots))) == slots, "ambiguous_helpers")
    return slots


def _without_helpers(doc, slots):
    """The marker fixture uses named regions bounded by two expression controls."""
    planned = set(_markers(doc))
    for i in slots:
        lane = doc["tracks"][i]
        require(len(lane) == 4 and lane[0]["bytes"][:2] == [255, 3], "unexpected_helper")
        name = _text(lane[0])
        left, right = lane[1:3]
        command = left["bytes"]
        require(len(command) == 3 and command[0] >> 4 == 11 and command[1] == 11
                and right["bytes"] == command and left["tick"] < right["tick"],
                "unexpected_helper")
        marker = left["tick"], name
        require(marker in planned, "unmatched_helper")
        planned.remove(marker)
    return dict(doc, tracks=[lane for i, lane in enumerate(doc["tracks"]) if i not in slots])


def _check(take, wanted, slots):
    require(isinstance(take, Observation), "missing_observation")
    doc = _read(take.midi)
    require(_slots(take.isolated_helper_slots, doc) == slots, "helper_isolation")
    require(isinstance(take.native_markers, tuple)
            and all(isinstance(row, tuple) and len(row) == 2 and type(row[0]) is int
                    and isinstance(row[1], str) for row in take.native_markers)
            and take.native_markers == _markers(doc), "marker_mismatch")
    require(len(doc["tracks"]) == len(wanted["tracks"]), "changed_layout")
    compare_export(wanted, doc)
    if slots:
        _without_helpers(doc, slots)
    return sha256(take.midi).hexdigest()


def verify_exchange(exchange, marked, helper_slots, *, before_cleanup, after_cleanup, reopened):
    """Validate an approved pair of SMFs and the three native observations.

    Both planned scores already include the required marker events. Helper
    slots are zero-based SMF track positions, never visible track indices.
    The cleanup decision must survive reopen, including explicit isolation
    when a helper region has to remain in the project.
    """
    try:
        clean, full = _read(exchange), _read(marked)
        slots = _slots(helper_slots, full)
        music = _without_helpers(full, slots)
        require(len(music["tracks"]) == len(clean["tracks"]), "changed_layout")
        compare_export(clean, music)
        _, tracks = split_layout(clean)
        require(tracks, "missing_parts")
        first = _check(before_cleanup, full, slots)
        require(isinstance(after_cleanup, Observation), "missing_observation")
        retained = slots if after_cleanup.isolated_helper_slots else ()
        expected = full if retained else clean
        second = _check(after_cleanup, expected, retained)
        last = _check(reopened, expected, retained)
        return dict(exchange=sha256(exchange).hexdigest(), marked=sha256(marked).hexdigest(),
                    parts=len(tracks), markers=_markers(clean), retained_helpers=retained,
                    before_cleanup=first, after_cleanup=second, reopened=last)
    except Incomplete:
        raise
    except (EOFError, IndexError, OSError, StructError, TypeError, ValueError) as error:
        raise Incomplete("invalid_exchange") from error
