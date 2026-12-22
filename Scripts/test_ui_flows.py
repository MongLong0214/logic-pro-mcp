import unittest
from pathlib import Path

from Scripts import ui_flows

SCRIPTS = Path(__file__).resolve().parent


class UiFlowsTests(unittest.TestCase):
    def test_nine_controls_each_say_how_to_find_drive_and_read_back(self):
        flows = ui_flows.flows()
        self.assertEqual(len(flows), 9)
        for name, flow in flows.items():
            for key in ("find", "preferred", "fallback", "readback"):
                self.assertIn(key, flow, name)
            self.assertTrue(flow["find"] and flow["preferred"] and flow["readback"], name)

    def test_the_pipeline_reads_labels_from_the_registry(self):
        self.assertEqual(ui_flows.find("track_focus")["title"], "포커스 있음")
        self.assertEqual(ui_flows.menu("bounce_project"), ("파일", "바운스", "프로젝트 또는 섹션…"))
        for name in ("logic.py", "exchange.py", "locales.py"):
            source = (SCRIPTS / "score_rebuild" / name).read_text()
            self.assertNotIn('"포커스 있음"', source, name)
            self.assertNotIn('"바이패스"', source, name)


if __name__ == "__main__":
    unittest.main()
