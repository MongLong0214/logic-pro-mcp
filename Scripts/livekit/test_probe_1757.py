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
