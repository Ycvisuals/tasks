from pathlib import Path
import sys
import tempfile
import unittest
from uuid import uuid4

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import saved_news as news


class SavedNewsSyncTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        self.settings = {
            "dataSource": f"collection://{uuid4()}",
            "view": f"view://{uuid4()}",
            "properties": news.READ_PROPERTIES,
        }
        self.url = "https://example.com/one?article=4"
        self.key = news.article_id(self.url)
        self.entry = {
            "id": self.key, "url": self.url, "title": "כתבת בדיקה", "source": "מקור לבדיקה",
            "section": "AI", "savedAt": "2026-12-07T06:00:00Z", "active": True,
            "changeID": str(uuid4()),
        }
        self.write_entry()

    def write_entry(self):
        news.atomic_json(self.root / news.JOURNAL, {"schemaVersion": 1, "entries": {self.key: self.entry}})

    def readback(self, rows=()):
        return {**self.settings, "pages": [{"start_cursor": None, "result": {"results": list(rows), "has_more": False}}]}

    def row(self, link=None, checked="__YES__"):
        return {"url": f"https://app.notion.com/p/{uuid4()}", news.ARTICLE_ID: self.key,
                news.LINK: link or self.url, news.SAVED: checked}

    def test_create_is_pending_until_readback_matches(self):
        planned = news.plan(self.root, self.settings, self.readback())["operations"]
        self.assertEqual(len(planned), 1)
        self.assertEqual(planned[0]["operation"], "create")
        self.assertEqual(planned[0]["properties"][news.LINK], self.url)
        self.assertEqual(news.ready(self.root), 1)
        result = news.plan(self.root, self.settings, self.readback([self.row()]))
        self.assertFalse(result["operations"])
        self.assertEqual(news.ready(self.root), 0)

    def test_unstar_queues_only_checkbox_and_respects_newer_revision(self):
        row = self.row()
        news.plan(self.root, self.settings, self.readback([row]))
        self.entry.update(active=False, changeID=str(uuid4()))
        self.write_entry()
        update = news.plan(self.root, self.settings, self.readback([row]))["operations"][0]
        self.assertEqual(update["operation"], "update")
        self.assertEqual(update["properties"], {news.SAVED: "__NO__"})
        self.assertEqual(news.ready(self.root), 1)
        row[news.SAVED] = "__NO__"
        news.plan(self.root, self.settings, self.readback([row]))
        self.assertEqual(news.ready(self.root), 0)

    def test_uncertain_create_waits_for_existing_page(self):
        news.atomic_json(self.root / news.CLAIMS, {self.key: self.entry["changeID"]})
        result = news.plan(self.root, self.settings, self.readback())
        self.assertEqual(result["review"], [self.key])
        self.assertFalse(result["operations"])
        news.plan(self.root, self.settings, self.readback([self.row()]))
        self.assertEqual(news.read_json(self.root / news.CLAIMS), {})
        self.assertEqual(news.ready(self.root), 0)

    def test_wrong_database_duplicates_or_incomplete_read_are_rejected(self):
        truncated = self.readback()
        truncated["pages"][0]["result"].update(has_more=True, next_cursor="next")
        for envelope in (truncated, self.readback([self.row(), self.row()]),
                         {**self.readback(), "view": f"view://{uuid4()}"}):
            with self.assertRaises(ValueError):
                news.plan(self.root, self.settings, envelope)

    def test_edited_link_is_never_overwritten(self):
        result = news.plan(self.root, self.settings, self.readback([self.row("https://example.com/other")]))
        self.assertFalse(result["operations"])
        self.assertEqual(result["review"], [self.key])


if __name__ == "__main__":
    unittest.main()
