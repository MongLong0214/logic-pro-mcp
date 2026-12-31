from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import TestCase
from unittest.mock import patch

from probe_1757 import workspace


class WorkspaceTests(TestCase):
    def test_private_short_user_path_and_cleanup(self):
        with TemporaryDirectory() as home, patch.object(Path, "home", return_value=Path(home)):
            with workspace() as tmp:
                root = Path(tmp)
                self.assertEqual(root.parent, Path(home))
                self.assertLessEqual(len(root.name), 10)
                self.assertEqual(root.stat().st_mode & 0o077, 0)
            self.assertFalse(root.exists())


class HeaderNameTests(TestCase):
    def test_every_language_of_logic(self):
        from Scripts.score_rebuild.logic import quoted
        for header in ("1개의 ‘Bass’ 트랙", "Track 1 “Bass”", "Spur 1 „Bass“", "トラック1の“Bass”", "Piste 1 «\xa0Bass\xa0»",
                       "音軌 1「Bass」", "轨道 1“Bass”", "Pista 1 “Bass”"):
            self.assertEqual(quoted(header), "Bass", header)
        self.assertEqual(quoted("Track 2 “Drums (Kit)”"), "Drums (Kit)")
        self.assertEqual(quoted("Track 2 “Singer’s Keys”"), "Singer’s Keys")
        self.assertIsNone(quoted("Track 2"))
