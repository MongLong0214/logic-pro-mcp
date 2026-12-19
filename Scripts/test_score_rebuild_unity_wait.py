"""set_unity waits a bounded time for a disabled level slider and names why it gives up."""
import unittest
from unittest import mock

from Scripts.score_rebuild import exchange


class UI:
    def __init__(self, enabled):
        self.enabled = list(enabled)
        self.now = 0.0

    def v(self, e, key):
        if key == "Enabled":
            return self.enabled.pop(0) if len(self.enabled) > 1 else self.enabled[0]
        return None

    def el(self, e, key):
        return None


class TestUnityWait(unittest.TestCase):
    def run_unity(self, ui, label="-3.0 dB", polls=None):
        reads = []

        def readings(s, w, key, voice):
            reads.append(1)
            return "slider", (170.0, label)

        def sleep(t):
            ui.now += t

        with mock.patch.object(exchange, "readings", side_effect=readings), \
                mock.patch.object(exchange, "note"), \
                mock.patch.object(exchange, "write_level", return_value=(173.0, "0.0 dB")) as write, \
                mock.patch.object(exchange.time, "monotonic", side_effect=lambda: ui.now), \
                mock.patch.object(exchange.time, "sleep", side_effect=sleep), \
                mock.patch.object(exchange, "level_agrees", return_value=True):
            ui.log = lambda *a, **k: None
            try:
                exchange.set_unity(ui, "w", "Bass", "voice", (170.0, label))
            finally:
                self.reads = len(reads)
            return write

    def test_enabled_after_some_polls_proceeds(self):
        ui = UI([False, False, False, True])
        write = self.run_unity(ui)
        write.assert_called_once()
        self.assertEqual(self.reads, 4)

    def test_never_enabled_gives_up_after_ten_seconds(self):
        ui = UI([False])
        with self.assertRaisesRegex(Exception, "slider disabled after 10 s"):
            self.run_unity(ui)
        self.assertLessEqual(ui.now, 10.0)
        self.assertGreater(self.reads, 30)

    def test_enabled_but_unparsed_label(self):
        ui = UI([True])
        with self.assertRaisesRegex(Exception, "label unparsed"):
            self.run_unity(ui, label="???")


if __name__ == "__main__":
    unittest.main()
