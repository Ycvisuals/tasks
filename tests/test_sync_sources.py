import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parents[1] / "scripts"


class LocalSyncSourcesTests(unittest.TestCase):
    def command(self, root, script, *args):
        return subprocess.run(
            [sys.executable, "-B", str(SCRIPTS / script), "--root", root, *args],
            capture_output=True, text=True,
        )

    def test_live_bridge_commands_require_local_configuration(self):
        with tempfile.TemporaryDirectory() as root:
            for script, args in (
                ("notion_sync.py", ("config",)),
                ("page_sync.py", ("finalize", "--expected-revision", "1")),
            ):
                result = self.command(root, script, *args)
                self.assertEqual(result.returncode, 1)
                self.assertIn("sync-sources.json", result.stderr)
            self.assertEqual(list(Path(root).iterdir()), [])

    def test_notion_config_uses_the_selected_local_sources(self):
        def target(suffix):
            return {
                "database": f"https://app.notion.com/p/00000000-0000-4000-8000-{suffix:012d}",
                "dataSource": f"collection://00000000-0000-4000-8000-{suffix + 1:012d}",
                "view": f"view://00000000-0000-4000-8000-{suffix + 2:012d}",
            }

        settings = {"schemaVersion": 1, "tasks": target(23), "assets": target(65)}
        with tempfile.TemporaryDirectory() as root:
            (Path(root) / "sync-sources.json").write_text(json.dumps(settings))
            result = self.command(root, "notion_sync.py", "config")
            self.assertEqual(result.returncode, 0, result.stderr)
            parsed = json.loads(result.stdout)
            for section in ("tasks", "assets"):
                self.assertEqual({k: parsed[section][k] for k in settings[section]}, settings[section])

    def test_page_bridge_rejects_a_different_page_before_creating_a_transaction(self):
        settings = {
            "schemaVersion": 1,
            "page": {
                "pageID": "page_00000000000040008000000000000005",
                "blockID": "00000000-0000-4000-8000-000000000006",
            },
        }
        with tempfile.TemporaryDirectory() as root:
            directory = Path(root)
            (directory / "sync-sources.json").write_text(json.dumps(settings))
            page = directory / "page-fixture.json"
            page.write_text(json.dumps({"content": {
                "page_id": "page_00000000000040008000000000000007", "blocks": [],
            }}))
            result = self.command(root, "page_sync.py", "import", "--page-read", str(page),
                                  "--expected-revision", "1")
            self.assertEqual(result.returncode, 1)
            self.assertIn("wrong/missing Page identity", result.stderr)
            self.assertFalse((directory / "page-sync-transaction.json").exists())
