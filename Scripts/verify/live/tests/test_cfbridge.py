"""Exercise CFEqual argument handling without loading macOS frameworks."""

import ctypes
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))

from live.cfbridge import AX  # noqa: E402


class AXComparisonTests(unittest.TestCase):
    def setUp(self):
        self.ax = Mock(spec=["cf"])
        self.ax.cf = Mock(spec=["CFEqual"])

    def test_missing_references_never_reach_cfequal(self):
        for missing in (None, 0, ctypes.c_void_p()):
            for pair in ((missing, 1), (1, missing), (missing, missing)):
                with self.subTest(pair=pair):
                    self.assertIs(AX.same(self.ax, *pair), False)
        self.ax.cf.CFEqual.assert_not_called()

    def test_live_references_use_cfequal_even_when_addresses_differ(self):
        for result in (True, False):
            with self.subTest(result=result):
                self.ax.cf.CFEqual.reset_mock()
                self.ax.cf.CFEqual.return_value = result
                self.assertIs(AX.same(self.ax, 1, 2), result)
                self.ax.cf.CFEqual.assert_called_once_with(1, 2)


if __name__ == "__main__":
    unittest.main()
