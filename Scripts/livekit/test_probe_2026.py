from unittest import TestCase
from unittest.mock import Mock
import probe_2026 as p


class NarrowMixer(TestCase):
    def test_menu_must_prove_tracks_and_all_types(self):
        rows = [(k, 0, "✓" if k == "Tracks" or k in p.TYPES else "") for k in p.MODES + p.TYPES]
        p.check_marks(rows, True)
        p.check_marks(rows[3:], True, "Tracks")
        for mode in ("Single", "All"):
            with self.assertRaises(RuntimeError):
                p.check_marks(rows[3:], True, mode)
        for bad in ([], rows[3:], rows[:-1], rows + [rows[-1]], rows[:-1]+[("MIDI", -25204, None)],
                    rows[:-1]+[("MIDI", -25212, None)], [("Single", 0, "✓")]+rows[1:]):
            with self.assertRaises(RuntimeError):
                p.check_marks(bad, True)
        p.check_marks(rows[:-1]+[("MIDI", -25212, None)], False)

    def test_layouts_are_not_interchangeable(self):
        group = [[("Single", 0), ("Tracks", 1), ("All", 0)]]
        self.assertEqual(p.visible_mode(group, "partial"), "Tracks")
        self.assertIsNone(p.visible_mode([], "full"))
        for groups, layout in (([], "partial"), (group, "full"), (group * 2, "partial"),
                               ([group[0][:2]], "partial")):
            with self.assertRaises(ValueError):
                p.visible_mode(groups, layout)

    def test_arm_only_and_peers(self):
        it = Mock()
        rows = [dict(name=str(i), mute=0, solo=0, armed=int(i == 1)) for i in range(4)]
        it.snapshot.return_value = dict(tracks=rows)
        it.strips.return_value = rows
        p.check_tracks(it, rows)
        for key in ("armed", "mute", "solo", "name"):
            changed = [dict(r) for r in rows]
            changed[3][key] = 1
            it.snapshot.return_value = dict(tracks=changed)
            with self.assertRaises(RuntimeError):
                p.check_tracks(it, rows)

    def test_full_cycle_and_refusal(self):
        from unittest.mock import patch
        it = Mock()
        it.locale.return_value = "en-US"
        it.get.side_effect = lambda _, key: ["strip"] if key == "AXSelectedChildren" else 0
        it.read_tracks_selected.return_value = [0]
        rows = [dict(name=str(i), mute=0, solo=0, armed=0) for i in range(4)]
        it.snapshot.side_effect = lambda: dict(tracks=rows)
        it.strips.side_effect = lambda: rows
        it.settle.side_effect = lambda *args: [r["name"] for r in rows]
        midi = True

        def menu(_, expected=True, toggle=False):
            nonlocal midi
            self.assertEqual(expected, midi)
            if toggle:
                midi = not midi

        def call(op, params):
            if len({r["name"] for r in rows}) != 4:
                return dict(state="C", write_attempted=False, mixer_refusal="mixer_view_folded_and_names_not_unique"), True
            if not midi:
                return dict(state="C", write_attempted=False, mixer_refusal="mixer_type_filter_off"), True
            target = rows[params["index"]]
            if op == "tracks.rename":
                target["name"] = params["name"]
            elif op == "tracks.arm_only":
                for row in rows:
                    row["armed"] = int(row is target)
            else:
                target["armed" if op == "tracks.arm" else op.split(".")[1]] = params["enabled"]
            return dict(state="A"), False

        it.call.side_effect = call
        with patch.object(p, "owned"), patch.object(p, "pane"), patch.object(p, "narrow"), patch.object(p, "menu", menu):
            passed = set()
            p.measure(it, passed)
            self.assertEqual(passed, set(p.POINTS))
            self.assertTrue(midi)
            self.assertEqual(it.call.call_count, 24)
