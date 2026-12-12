"""Read synthetic SMFs and simulate the Logic driver without opening a DAW."""
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

try:
    import mido
except ImportError:
    mido = None

from Scripts.verify.live import score_fixture

if sys.platform == "darwin":
    from Scripts.verify.live import score_reopen as live


@unittest.skipUnless(mido, "live MIDI parser")
class LaneTests(unittest.TestCase):
    def test_preserving_note_counts_does_not_permit_a_swap(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "parts.mid"
            score_fixture.generate(path)
            score_fixture.verify_midi(path, "first")
            doc = mido.MidiFile(path)
            lead, bass = doc.tracks[1:]
            # Keep the control changes at their original absolute times.
            for lane, changes in [(lead, [(4320, 480), (5760, 1560)]),
                                  (bass, [(480, 4320), (1560, 5760)])]:
                absolute, events = 0, []
                for message in lane:
                    absolute += message.time
                    target = absolute
                    if message.type in ("note_on", "note_off") and message.note in (43, 69):
                        target = dict(changes)[absolute]
                        message.note = 43 if lane is lead else 69
                        if message.type == "note_on":
                            message.velocity = 82 if lane is lead else 96
                    events.append((target, message))
                lane.clear()
                previous = 0
                for at, message in sorted(events, key=lambda item: item[0]):
                    lane.append(message.copy(time=at - previous))
                    previous = at
            doc.save(path)
            with self.assertRaisesRegex(ValueError, "note"):
                score_fixture.verify_midi(path, "first")


@unittest.skipUnless(sys.platform == "darwin" and mido, "Logic qualification dependencies")
class DriverTests(unittest.TestCase):
    def setUp(self):
        private = tempfile.TemporaryDirectory()
        self.addCleanup(private.cleanup)
        self.root = Path(private.name)
        with patch.object(live.Host, "__init__", return_value=None):
            fixture = live.Qualification(self.root)
        self.job = fixture
        fixture.ax = Mock()
        fixture.ax.same.side_effect = lambda a, b: a == b

    def test_duplicate_normalized_region_identity(self):
        job = self.job
        job.tracks = Mock(return_value="window")
        job.one = lambda parent, role, name, **kw: name
        rows = ["A", "B"]
        children = {"트랙 헤더": rows, "트랙 콘텐츠": rows,
                    "A": ["QA1750Lead", "QA1750Lead, duplicate"], "B": ["QA1750Bass"]}
        job.find = lambda parent, *args, **kw: children[parent]
        job.value = lambda element, attr: element if attr == "Description" else 0
        with self.assertRaisesRegex(RuntimeError, "generated regions"):
            job.lanes()
